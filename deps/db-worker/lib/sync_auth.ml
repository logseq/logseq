(* frontend.worker.sync.auth — ws/http base urls + token refresh. *)

open Db_worker_effect.Infix

let str_field name (w : Wire.t) : string option =
  match Wire.get name w with
  | Some (Wire.String s) when s <> "" -> Some s
  | _ -> None

let ws_base_url (config : Wire.t) : string option = str_field "ws-url" config

let http_base_url (config : Wire.t) : string option =
  match str_field "http-base" config with
  | Some b -> Some b
  | None ->
      (match ws_base_url config with
       | Some ws_url ->
           let base =
             if String.length ws_url > 6
                && String.sub ws_url 0 6 = "wss://" then
               "https://" ^ String.sub ws_url 6 (String.length ws_url - 6)
             else if String.length ws_url > 5
                     && String.sub ws_url 0 5 = "ws://" then
               "http://" ^ String.sub ws_url 5 (String.length ws_url - 5)
             else ws_url
           in
           let suffix = "/sync/%s" in
           if Sync_transport.ends_with base suffix then
             Some (String.sub base 0 (String.length base - String.length suffix))
           else Some base
       | None -> None)

let id_token_expired_impl (token : string option) : bool =
  match token with
  | Some t ->
      (match Sync_util.jwt_exp t with
       | Some exp_s ->
         (* exp is JWT seconds; compare in ms like cljs *)
         Time.compare_epoch_ms
           (Time.epoch_ms_of_float (exp_s *. 1000.))
           (Time.epoch_ms_of_float (Sync_state.time_ms ()))
         <= 0
       | None -> true)
  | None -> true

(* test seam — cljs with-redefs [sync-auth/id-token-expired?] *)
let id_token_expired_fn = ref id_token_expired_impl

let id_token_expired (token : string option) : bool =
  !id_token_expired_fn token

let oauth_token_url () : string option =
  match Worker_state.state_get "auth/oauth-token-url" with
  | Some (Wire.String s) when s <> "" -> Some s
  | _ ->
      (match Worker_state.state_get "auth/oauth-domain" with
       | Some (Wire.String d) when d <> "" ->
           Some ("https://" ^ d ^ "/oauth2/token")
       | _ -> None)

let state_string key : string option =
  match Worker_state.state_get key with
  | Some (Wire.String s) when s <> "" -> Some s
  | _ -> None

(* cljs worker-state/auth-credentials. Nil and absence are the same lookup
   result in the cljs state map, so canonicalize both to None here. *)
type auth_credentials =
  { refresh_token : Wire.t option
  ; oauth_token_url : Wire.t option
  ; oauth_domain : Wire.t option
  ; oauth_client_id : Wire.t option
  ; id_token : Wire.t option
  ; access_token : Wire.t option
  }

let canonical_state_value = function
  | Some Wire.Nil | None -> None
  | Some v -> Some v

let state_value key = canonical_state_value (Worker_state.state_get key)

let auth_credentials () : auth_credentials =
  { refresh_token = state_value "auth/refresh-token"
  ; oauth_token_url = state_value "auth/oauth-token-url"
  ; oauth_domain = state_value "auth/oauth-domain"
  ; oauth_client_id = state_value "auth/oauth-client-id"
  ; id_token = state_value "auth/id-token"
  ; access_token = state_value "auth/access-token"
  }

let field_key_name = function
  | Wire.Keyword key | Wire.String key | Wire.Symbol key -> Some key
  | _ -> None

let field_value fields key =
  match
    List.find_map
      (fun (k, v) ->
         match field_key_name k with
         | Some name when name = key -> Some v
         | _ -> None)
      fields
  with
  | Some Wire.Nil | None -> None
  | Some v -> Some v

let desktop_session () = state_string "auth/desktop-session"

let merge_app_state fields =
  (* CLI reads can republish the same credentials through a shared daemon.
     Only replacing or clearing the refresh token relinquishes ownership. *)
  let fields =
    if List.exists (fun (key, _) -> field_key_name key = Some "auth/refresh-token") fields
       && field_value fields "auth/refresh-token" <> state_value "auth/refresh-token"
       && field_value fields "auth/desktop-session" = None
    then (Wire.Keyword "auth/desktop-session", Wire.Nil) :: fields
    else fields
  in
  let same_session =
    match field_value fields "auth/refresh-token" with
    | Some (Wire.String refresh) when refresh <> "" ->
        List.for_all
          (fun key -> field_value fields key = state_value key)
          [ "auth/refresh-token"; "auth/oauth-token-url"
          ; "auth/oauth-domain"; "auth/oauth-client-id" ]
    | _ -> false
  in
  (* The UI can republish its old login after the worker refreshed the pair. *)
  let keep_pair =
    match field_value fields "auth/id-token" with
    | Some (Wire.String token) ->
        let worker_expiry = Option.bind (state_string "auth/id-token") Sync_util.jwt_exp in
        Option.compare Float.compare worker_expiry (Sync_util.jwt_exp token) > 0
    | _ -> false
  in
  let fields =
    if not same_session then fields
    else List.filter
      (fun (k, v) ->
         match field_key_name k with
         | Some ("auth/id-token" | "auth/access-token") -> not keep_pair && v <> Wire.Nil
         | _ -> true)
      fields
  in
  Worker_state.merge_state (Wire.Map fields)

let ex code msg extra =
  Sync_util.ex_info msg ((Wire.Keyword "code", Wire.Keyword code) :: extra)

(* <refresh-id&access-token -> (id-token, access-token) *)
let refresh_id_and_access_token () : (string option * string option) Db_worker_effect.t =
  let refresh_token = state_string "auth/refresh-token" in
  let token_url = oauth_token_url () in
  let oauth_client_id = state_string "auth/oauth-client-id" in
  (match refresh_token with
   | None ->
       raise (ex "missing-refresh-token" "worker auth refresh requires refresh token" [])
   | _ -> ());
  (match token_url with
   | None ->
       raise (ex "missing-oauth-token-url" "worker auth refresh requires oauth token url" [])
   | _ -> ());
  (match oauth_client_id with
   | None ->
       raise (ex "missing-oauth-client-id" "worker auth refresh requires oauth client id" [])
   | _ -> ());
  let token_url = Option.get token_url in
  let form =
    "grant_type=refresh_token&client_id="
    ^ Sync_transport.uri_encode (Option.get oauth_client_id)
    ^ "&refresh_token=" ^ Sync_transport.uri_encode (Option.get refresh_token)
  in
  Http.send
    { Http.url = token_url
    ; method_ = "POST"
    ; headers = [ ("content-type", "application/x-www-form-urlencoded") ]
    ; body = Some form }
  >>= fun (resp : Http.response) ->
  let data =
    if resp.body = "" then Wire.Map []
    else Json_codec.parse resp.body
  in
  if resp.status >= 200 && resp.status < 300 then
    Db_worker_effect.pure
      ( str_field "id_token" data, str_field "access_token" data )
  else
    raise
      (ex "auth-refresh-failed" "worker auth refresh failed"
         [ Wire.Keyword "status", Wire.Int resp.status
         ; Wire.Keyword "token-url", Wire.String token_url
         ; Wire.Keyword "body", data ])

(* <resolve-ws-token — expired tokens refresh in every owner, including the
   CLI/node owner. [current] lets a start/reconnect cancel a late write after
   stop or replacement. *)
let resolve_ws_token_with ~(current : unit -> bool) () :
    string option Db_worker_effect.t =
  let token = Sync_util.auth_token () in
  if id_token_expired token then begin
    let credentials = auth_credentials () in
    refresh_id_and_access_token () >>= fun (id_token, access_token) ->
    Sync_state.with_graph_access (fun () ->
      if not (current ()) then Db_worker_effect.pure None
      else begin
        if credentials <> auth_credentials () then
          raise
            (ex "auth-session-changed" "worker auth changed during refresh" []);
        (match id_token with
         | None ->
             raise
               (ex "auth-refresh-empty-id-token"
                  "worker auth refresh returned empty id-token" [])
         | _ -> ());
        let pairs =
          (Wire.Keyword "auth/id-token", Wire.String (Option.get id_token))
          ::
          (match access_token with
           | Some a -> [ (Wire.Keyword "auth/access-token", Wire.String a) ]
           | None -> [])
        in
        Worker_state.merge_state (Wire.Map pairs);
        Db_worker_effect.pure id_token
      end)
  end else Db_worker_effect.pure token

let resolve_ws_token_impl () = resolve_ws_token_with ~current:(fun () -> true) ()

(* test seam — cljs with-redefs [sync-auth/<resolve-ws-token]. The public
   zero-argument seam stays stable for older call sites; sync lifecycle uses
   the guarded implementation below. *)
let resolve_ws_token_fn = ref resolve_ws_token_impl

let resolve_ws_token () = !resolve_ws_token_fn ()
let resolve_ws_token_guarded current = resolve_ws_token_with ~current ()

let get_user_uuid (id_token : string option) : string option =
  match id_token with
  | Some t -> Sync_util.jwt_payload_field t "sub"
  | None -> None

(* cljs sync-auth/auth-headers — nil (no header) when there is no token *)
let auth_headers () : (string * string) list =
  match Sync_util.auth_token () with
  | Some token -> [ "authorization", "Bearer " ^ token ]
  | None -> []

(* with-auth-headers: merge auth headers into a request record *)
let with_auth_headers (headers : (string * string) list) (req : Http.request)
    : Http.request =
  { req with headers = headers @ req.headers }

(* Snapshot, on-demand and journal transfers share graph permissions across
   reconnects. Ignore late errors from a superseded credential. *)
type asset_denial =
  { credential : string option
  ; started : Time.monotonic_ms
  ; status : int }

let asset_denials : (string, asset_denial) Hashtbl.t = Hashtbl.create 4

let denial_active credential now denial =
  denial.credential = credential && Time.diff_monotonic_ms denial.started now < 60_000.

let active_asset_denial graph_id =
  Sync_state.with_graph_access (fun () ->
      let now = Time.monotonic_now () in
      match Hashtbl.find_opt asset_denials graph_id with
      | Some denial when denial_active (Sync_util.auth_token ()) now denial ->
          Some (denial, now)
      | Some _ -> Hashtbl.remove asset_denials graph_id; None
      | None -> None)

let asset_denial_status graph_id =
  Option.map (fun (denial, _) -> denial.status) (active_asset_denial graph_id)

let asset_denial_remaining_ms graph_id =
  match active_asset_denial graph_id with
  | Some (denial, now) ->
      let remaining = 60_000. -. Time.diff_monotonic_ms denial.started now in
      Some (max 1 (int_of_float (ceil remaining)))
  | None -> None

let note_asset_status graph_id credential status =
  if status = 401 || status = 403 then
    Sync_state.with_graph_access (fun () ->
        if credential = Sync_util.auth_token () && Option.is_none (asset_denial_status graph_id) then begin
          Worker_log.warn "db-sync/asset-access-denied"
            [ "graph-id", graph_id; "status", string_of_int status ];
          let started = Time.monotonic_now () in
          Hashtbl.filter_map_inplace
            (fun _ entry -> if denial_active credential started entry then Some entry else None)
            asset_denials;
          Hashtbl.replace asset_denials graph_id { credential; started; status }
        end)
