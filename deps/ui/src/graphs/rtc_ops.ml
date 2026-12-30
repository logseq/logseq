(* Logseq Sync (RTC) wiring — mirrors frontend/handler/db_based/sync.cljs +
   frontend/config.cljs db-sync values: a sync-app-state broadcast carrying
   git/current-repo + auth tokens, and the db-sync start/stop/ensure-keys
   endpoints. All real sync logic lives in the db-worker. *)

open Promise_ext

(* frontend/config.cljs Cognito values (config.cljs COGNITO-CLIENT-ID /
   OAUTH-TOKEN-URL / COGNITO-URL). The worker needs client-id +
   token-url in its merged app-state for refresh-id&access-token
   (sync_auth.ml), so they ship with every sync-app-state push, not just
   the login one *)
let cognito_url = "https://cognito-idp.us-east-1.amazonaws.com/"
let client_id = "69cs1lgme7p8kbgld8n5kseii6"
let oauth_token_url =
  "https://logseq-prod.auth.us-east-1.amazoncognito.com/oauth2/token"

(* cljs config.cljs custom-url->ws-url: https->wss else ws, strip scheme +
   trailing slashes, append /sync/%s *)
let ws_url () =
  match Ui_services.storage_get "sync-server-url" with
  | Some custom when String.length custom > 0 -> (
      let scheme =
        if String.length custom >= 5 && String.sub custom 0 5 = "https"
        then "wss"
        else "ws"
      in
      let s =
        match String.index_opt custom ':' with
        | Some i
          when i + 2 < String.length custom
               && String.sub custom i 3 = "://" ->
            String.sub custom (i + 3)
              (String.length custom - i - 3)
        | _ -> custom
      in
      Printf.sprintf "%s://%s/sync/%%s" scheme
        (Str_util.strip_trailing_slashes s))
  | _ -> "wss://api.logseq.io/sync/%s"

(* cljs custom-url->http-base: strip trailing slashes *)
let http_base () =
  match Ui_services.storage_get "sync-server-url" with
  | Some custom when String.length custom > 0 ->
      Str_util.strip_trailing_slashes custom
  | _ -> "https://api.logseq.io"

let db_sync_config () =
  Wire.Map
    [ (Wire.Keyword "enabled?", Wire.Bool true)
    ; (Wire.Keyword "ws-url", Wire.String (ws_url ()))
    ; (Wire.Keyword "http-base", Wire.String (http_base ()))
    ]

let set_sync_config () =
  Runtime.invoke1 "thread-api/set-db-sync-config" (db_sync_config ())

(* cljs sync-app-state-payload: worker needs git/current-repo plus auth/*
   tokens to open the websocket on our behalf. *)
let sync_app_state_payload repo =
  (* cljs dissocs :git/current-repo when nil — keeps the worker's
     'sync-app-state: :git/current-repo is nil' error path clean *)
  let repo_pair =
    match repo with
    | Some r -> [ (Wire.Keyword "git/current-repo", Wire.String r) ]
    | None -> []
  in
  Wire.Map
       (repo_pair
       @ [ ( Wire.Keyword "auth/id-token"
           , match Ui_services.storage_get "id-token" with
             | Some s -> Wire.String s
             | None -> Wire.Nil )
         ; ( Wire.Keyword "auth/access-token"
           , match Ui_services.storage_get "access-token" with
             | Some s -> Wire.String s
             | None -> Wire.Nil )
         ; ( Wire.Keyword "auth/refresh-token"
           , match Ui_services.storage_get "refresh-token" with
             | Some s -> Wire.String s
             | None -> Wire.Nil )
         ; (Wire.Keyword "auth/oauth-client-id", Wire.String client_id)
         ; ( Wire.Keyword "auth/oauth-token-url"
           , Wire.String oauth_token_url )
           ])

let sync_app_state repo =
  Runtime.invoke1 "thread-api/sync-app-state" (sync_app_state_payload repo)

let request_init token ?body ~method_ () =
  Fetch.RequestInit.make ~method_
    ~headers:(Fetch.HeadersInit.makeWithArray
      [| ("Authorization", "Bearer " ^ token)
       ; ("content-type", "application/json") |])
    ?body ()

let authenticated_fetch () =
  match Ui_services.storage_get "id-token" with
  | Some saved_token when saved_token <> "" ->
      let refresh_token = Ui_services.storage_get "refresh-token" in
      let session_current () =
        Ui_services.storage_get "id-token" = Some saved_token
        && Ui_services.storage_get "refresh-token" = refresh_token
      in
      let* outcome = Runtime.invoke1 "thread-api/ensure-id&access-token"
          (sync_app_state_payload None) in
      (match Wire.get outcome "id-token" with
       | Some (Wire.String token) when token <> "" ->
           Js.Promise.resolve (fun ?body ~method_ url ->
             if session_current () then
               Fetch.fetchWithInit url (request_init token ?body ~method_ ())
             else Js.Promise.reject (Failure "Sync session changed"))
       | _ -> Js.Promise.reject (Failure "Could not renew sync session"))
  | _ -> Js.Promise.reject (Failure "Missing sync session")

let list_remote_graphs () =
  Runtime.invoke "thread-api/db-sync-list-remote-graphs"
    [sync_app_state_payload (Runtime.model ()).Model.repo; db_sync_config ()]

(* cljs <rtc-stop! => invoke :thread-api/db-sync-stop (no args) *)
let stop_observed () = Runtime.invoke "thread-api/db-sync-stop" []

let stop () =
  ignore
    (stop_observed ()
     |> Js.Promise.catch (fun e ->
            Ui_services.log_error ("db-sync-stop failed", e);
            Js.Promise.resolve Wire.Nil))


let should_start_hook = ref (fun _repo -> true)

type start_result =
  | Started of Wire.t
  | Start_declined
  | Start_unauthenticated

let start_attempt repo =
  (* db-sync-start fails missing-field on list-remote-graphs without an
     auth token — emit! gates on login too, so do the same here for the
     direct callers that bypass it *)
  if Ui_services.storage_get "id-token" = None then
    Js.Promise.resolve Start_unauthenticated
  else if not (!should_start_hook repo) then begin
    stop ();
    Js.Promise.resolve Start_declined
  end else
    (* cljs p/let awaits sync-auth-state + config before db-sync-start:
       on the daemon transport each invoke is its own POST, so an
       un-awaited pair can be dispatched to the worker out of order and
       db-sync-start runs list-remote-graphs before the auth merge *)
    (let* _ = sync_app_state (Some repo) in
     let* _ = set_sync_config () in
     let* w =
       Runtime.invoke1 "thread-api/db-sync-start" (Wire.String repo)
     in
     (* worker failures resolve as error transits — toast the known
        ones (wrong e2ee password, exceed limits) *)
     Rtc_error.report_outcome "db-sync-start" w;
     Js.Promise.resolve (Started w))

(* cljs <rtc-start! => :rtc/sync-auth-state + invoke :thread-api/db-sync-start *)
let start repo =
  ignore
    ((let* _ = start_attempt repo in
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun e ->
            Ui_services.log_error ("db-sync-start failed", e);
            Js.Promise.resolve ()))

let start_observed repo =
  let* result = start_attempt repo in
  match result with
  | Started w -> Js.Promise.resolve w
  | Start_declined -> Js.Promise.reject (Failure "RTC start is unavailable for the current graph state")
  | Start_unauthenticated -> Js.Promise.reject (Failure "RTC start requires an authenticated session")

(* cljs ensure-e2ee-rsa-key-for-cloud! *)
let ensure_rsa_keys () =
  (let* w =
     Runtime.invoke1 "thread-api/db-sync-ensure-user-rsa-keys"
       (Wire.Map [ (Wire.Keyword "ensure-server?", Wire.Bool true) ])
   in
   if Rtc_error.is_error w then begin
     (* wrong e2ee password -> wrong-password toast *)
     ignore (Rtc_error.report w);
     Js.Promise.resolve false
   end
   else Js.Promise.resolve true)
  |> Js.Promise.catch (fun e ->
         Ui_services.log_error ("ensure-user-rsa-keys failed", e);
         Js.Promise.resolve false)

let prepare_rsa_keys () =
  (let* w =
     Runtime.invoke "thread-api/db-sync-prepare-user-rsa-keys"
       [ sync_app_state_payload None; db_sync_config () ]
   in
   Rtc_error.report_outcome "ensure-user-rsa-keys" w;
   Js.Promise.resolve (w = Wire.Bool true))
  |> Js.Promise.catch (fun e ->
         Ui_services.log_error ("ensure-user-rsa-keys failed", e);
         Js.Promise.resolve false)

(* cljs <rtc-download-graph! — resolves false on failure so callers
   can abort the download -> switch -> start chain like the cljs
   rejected-promise path did *)
let download ~schema_version repo uuid e2ee =
  (* the header indicator still shows the last broadcast (which may be an
     idle state from a conn being replaced); drop it so "cloud on idle"
     only reappears once the new graph's conn reports *)
  Worker_events.reset_rtc ();
  Runtime.send Action.Rtc_state_clear;
  Runtime.flush ();
  let schema = Option.fold ~none:Wire.Nil ~some:(fun version -> Wire.String version) schema_version in
  (let* w =
     Runtime.invoke "ui/download-remote-graph"
       [ Wire.String repo; Wire.String uuid; Wire.Bool e2ee
       ; sync_app_state_payload (Some repo); db_sync_config (); schema ]
   in
   if Rtc_error.is_error w then begin
     let codes = Rtc_error.codes_of w in
     if List.mem "graph-download-in-progress" codes then
       Toast.warning (I18n.t "sync/download-in-progress-warning")
     else if List.mem "graph-download-target-exists" codes then
       Toast.warning (I18n.t "sync/download-target-exists-warning")
     else if List.mem "graph-schema-version-mismatch" codes then begin
       Ui_services.log_error ("Incompatible cloud graph schema", w);
       Toast.error (I18n.t "sync/download-schema-version-error")
     end
     else if not (Rtc_error.report w) then begin
       Ui_services.log_error ("download-graph-by-id failed", w);
       let interrupted =
         Rtc_error.fold_maps w ~f:(fun fields ->
           match Wire.map_get_string fields "stage" with
           | Some ("fetch-snapshot-stream" | "stream-snapshot") -> [()]
           | _ -> [])
         <> []
       in
       Toast.error (I18n.t (if interrupted then "sync/download-interrupted-error"
                          else "sync/download-error"))
     end;
     Js.Promise.resolve false
   end
   else Js.Promise.resolve true)
  |> Js.Promise.catch (fun e ->
         Ui_services.log_error ("download-graph-by-id failed", e);
         Toast.error (I18n.t "sync/download-error");
         Js.Promise.resolve false)
