(* Reactive RTC glue — port of
   frontend/handler/db_based/rtc_flows.cljs +
   rtc_background_tasks.cljs: the latest rtc-log (with its
   download/upload/misc projections), the logout stop, and the
   50ms-debounced trigger-start-rtc sources (login, graph switch,
   document-visible, network-online, manual trigger) feeding the
   auto-start-rtc background task.

   Not ported: the cljs rtc-try-restart watchdog gated on
   last-stop-exception-ex-data.type = :rtc.exception/ws-timeout. The
   OCaml worker never broadcasts that field — it self-reconnects on ws
   close/stale (deps/db-worker sync_client.ml schedule_reconnect), and
   the only closed-state broadcast a UI watchdog could see is also what
   an explicit db-sync-stop emits, so gating on it would fight the
   (Dev) RTC Stop command. The trigger sources below cover the cases
   the watchdog existed for. The mobile-app-active source is likewise
   dropped — no mobile surface in the web UI.

   Wiring follows the codebase's hook-ref idiom (module cycles are
   forbidden): Worker_events.dispatch calls Runtime.rtc_log_handler,
   Boot_graph_ready calls Runtime.rtc_graph_ready, Login_view calls
   notify_login. init() installs the DOM listeners; called from
   js_app/main.ml. *)

let logged_in () = Ui_services.storage_get "id-token" <> None

(* cljs user.cljs parse-jwt — the id-token's middle base64url segment.
   Decode locally rather than through window.atob: this module is shared
   by the browser bundle and native probes, where no browser global exists. *)
let atob_ text =
  let value = function
    | 'A' .. 'Z' as char -> Char.code char - Char.code 'A'
    | 'a' .. 'z' as char -> Char.code char - Char.code 'a' + 26
    | '0' .. '9' as char -> Char.code char - Char.code '0' + 52
    | '+' -> 62
    | '/' -> 63
    | char -> invalid_arg (Printf.sprintf "invalid base64 character: %C" char)
  in
  let len = String.length text in
  if len mod 4 <> 0 then invalid_arg "invalid base64 length";
  let output = Buffer.create ((len / 4) * 3) in
  let rec loop offset =
    if offset < len then begin
      let c0 = value text.[offset] in
      let c1 = value text.[offset + 1] in
      let has_c2 = not (Char.equal text.[offset + 2] '=') in
      let has_c3 = not (Char.equal text.[offset + 3] '=') in
      let c2 = if has_c2 then value text.[offset + 2] else 0 in
      let c3 = if has_c3 then value text.[offset + 3] else 0 in
      Buffer.add_char output (Char.chr ((c0 lsl 2) lor (c1 lsr 4)));
      if has_c2 then
        Buffer.add_char output
          (Char.chr (((c1 land 0x0f) lsl 4) lor (c2 lsr 2)));
      if has_c3 then
        Buffer.add_char output
          (Char.chr (((c2 land 0x03) lsl 6) lor c3));
      loop (offset + 4)
    end
  in
  loop 0;
  Buffer.contents output

let jwt_claim claim =
  match Ui_services.storage_get "id-token" with
  | None -> None
  | Some tok -> (
      match String.split_on_char '.' tok with
      | [ _; payload; _ ] -> (
          let b64 =
            String.map
              (fun c -> match c with '-' -> '+' | '_' -> '/' | c -> c)
              payload
          in
          let pad =
            match String.length b64 mod 4 with
            | 2 -> "==" | 3 -> "=" | _ -> ""
          in
          try
            match
              Js.Json.decodeObject (Js.Json.parseExn (atob_ (b64 ^ pad)))
            with
            | Some o -> (
                match Js.Dict.get o claim with
                | Some v -> Js.Json.decodeString v
                | None -> None)
            | None -> None
          with _ -> None)
      | _ -> None)

let jwt_claim_list claim =
  match Ui_services.storage_get "id-token" with
  | None -> []
  | Some tok -> (
      match String.split_on_char '.' tok with
      | [ _; payload; _ ] -> (
          let b64 =
            String.map
              (fun c -> match c with '-' -> '+' | '_' -> '/' | c -> c)
              payload
          in
          let pad =
            match String.length b64 mod 4 with
            | 2 -> "==" | 3 -> "=" | _ -> ""
          in
          try
            match
              Js.Json.decodeObject (Js.Json.parseExn (atob_ (b64 ^ pad)))
            with
            | Some o -> (
                match Js.Dict.get o claim with
                | Some v -> (
                    match Js.Json.decodeArray v with
                    | Some xs ->
                        List.filter_map Js.Json.decodeString
                          (Array.to_list xs)
                    | None -> [])
                | None -> [])
            | None -> []
          with _ -> [])
      | _ -> [])

(* cljs user/username + user/email + user/user-uuid *)
let username () =
  match jwt_claim "cognito:username" with
  | Some u -> Some u
  | None -> jwt_claim "username"

let email () = jwt_claim "email"
let user_uuid () = jwt_claim "sub"

let graph_session_state = ref None

let graph_session () =
  let identity =
    Option.map (fun token -> Option.value (user_uuid ()) ~default:token)
      (Ui_services.storage_get "id-token")
  in
  match identity, !graph_session_state with
  | Some user, Some (owner, session) when user = owner -> Some session
  | Some user, _ ->
      let session = ref () in
      graph_session_state := Some (user, session);
      Some session
  | None, _ ->
      graph_session_state := None;
      None

let online_collaborators users =
  let self = user_uuid () in
  let seen = Hashtbl.create 8 in
  List.filter
    (fun (user : Model.rtc_user) ->
      if Some user.ru_uuid = self || Hashtbl.mem seen user.ru_uuid then false
      else (Hashtbl.add seen user.ru_uuid (); true))
    users

module Block_editors = Map.Make (String)

let block_editors = ref None

let editor_for_block ctx uuid =
  match !block_editors with
  | None -> Signal.constant ctx.Lui_ui.ui_scheduler None
  | Some editors ->
      Logseq_el.own ctx
        (Signal.map (Block_editors.find_opt uuid) editors)

let bind_editor_presence (ctx : Lui_ui.ui_context) ms =
  Editor_state.ensure ctx;
  let users =
    Logseq_el.own ctx
      (Signal.map (fun (m : Model.t) ->
         match m.rtc with Some r when r.rtc_lock -> r.rtc_online_users | _ -> []) ms)
  in
  let editors =
    Logseq_el.own ctx
      (Signal.map (fun users ->
         let current_user = user_uuid () in
         List.fold_left
           (fun editors (user : Model.rtc_user) ->
             match user.ru_editing_block with
             | Some uuid when current_user <> Some user.ru_uuid
                              && not (Block_editors.mem uuid editors) ->
                 Block_editors.add uuid user editors
             | _ -> editors)
           Block_editors.empty users)
         (Logseq_el.own ctx (Signal.cutoff ( = ) users)))
  in
  block_editors := Some editors;
  let sent = ref None in
  let presence =
    Signal.map2 (fun target (m : Model.t) ->
        let graph =
          match m.repo, m.rtc with
          | Some repo, Some r when r.rtc_lock ->
              let self = user_uuid () in
              let has_collaborator =
                List.exists (fun (user : Model.rtc_user) -> Some user.ru_uuid <> self)
                  r.rtc_online_users
              in
              Some (repo, has_collaborator)
          | _ -> None
        in
        graph, Option.map fst target)
      (Editor_state.editing_target_sig ()) ms
  in
  let subscription =
    Signal.subscribe ~emit_initial:true presence (fun (graph, block) ->
        let next =
          match graph, block with
          | Some (repo, true), Some uuid -> Some (repo, uuid)
          | _ -> None
        in
        if !sent <> next then begin
          let previous = !sent in
          sent := next;
          let payload =
            match next, previous, graph with
            | Some (_, uuid), _, _ -> Some (Wire.String uuid)
            | None, Some (repo, _), Some (active, _) when repo = active -> Some Wire.Nil
            | _ -> None
          in
          Option.iter
            (fun payload ->
              ignore
                (Runtime.invoke1 "thread-api/db-sync-update-presence" payload
                 |> Js.Promise.catch (fun e ->
                     Ui_services.log_error ("Could not update editing presence", e);
                     Js.Promise.resolve Wire.Nil)))
            payload
        end)
  in
  Signal.on_dispose ctx.ui_scope (fun () ->
      (match !block_editors with
       | Some current when current == editors -> block_editors := None
       | _ -> ());
      Signal.dispose_subscription subscription;
      Signal.dispose_signal presence)

(* cljs user.cljs rtc-group? — dev build, a custom sync server, or a
   cognito group from {team, rtc_2025_07_10} *)
let rtc_group () =
  Ui_services.env_dev_build ()
  || Ui_services.storage_get "sync-server-url" <> None
  || List.exists
       (fun g -> g = "team" || g = "rtc_2025_07_10")
       (jwt_claim_list "cognito:groups")

(* resolved worker db-rtc-uuid for the open repo (cljs
   use-db-rtc-uuid): the indicator/collaborators widgets gate on it.
   Refetches when the repo changes or the UUID is unresolved. *)
let db_rtc_uuid : string option ref = ref None
let db_rtc_repo : string option ref = ref None
let db_rtc_request = ref None
let resolved_rtc_repo_views : string option Signal.state list ref = ref []

let resolved_rtc_repo () =
  Option.bind !db_rtc_uuid (fun _ -> !db_rtc_repo)

let resolved_rtc_repo_signal (ctx : Lui_ui.ui_context) =
  let state = Signal.state ctx.ui_scheduler (resolved_rtc_repo ()) in
  resolved_rtc_repo_views := state :: !resolved_rtc_repo_views;
  Signal.on_dispose ctx.ui_scope (fun () ->
    resolved_rtc_repo_views := List.filter (fun view -> view != state) !resolved_rtc_repo_views);
  Signal.value state

let publish_rtc_repo () =
  let repo = resolved_rtc_repo () in
  List.iter (fun state -> Signal.set state repo) !resolved_rtc_repo_views;
  Runtime.flush ()

let remember_uploaded_graph ~repo ~uuid =
  (* A lookup started before upload can still return the old value. *)
  db_rtc_request := None;
  db_rtc_repo := Some repo;
  db_rtc_uuid := Some uuid;
  publish_rtc_repo ()

let refresh_db_rtc_uuid (repo : string option) =
  match repo, graph_session (), !Runtime.worker with
  | Some r, Some session, Some _
    when rtc_group () && (!db_rtc_repo <> repo || !db_rtc_uuid = None) ->
      let pending =
        match !db_rtc_request with
        | Some (requested_repo, owner) -> requested_repo = r && owner == session
        | None -> false in
      if not pending then begin
        let request = Some (r, session) in
        db_rtc_request := request;
        let changed_repo = !db_rtc_repo <> repo in
        db_rtc_repo := Some r;
        db_rtc_uuid := None;
        if changed_repo then publish_rtc_repo ();
        let finish uuid =
          (* A reply can arrive after a graph or account switch. *)
          if !db_rtc_request == request then begin
            db_rtc_request := None;
            if (Runtime.model ()).Model.repo = repo
               && Option.equal ( == ) (graph_session ()) (Some session) then begin
              db_rtc_uuid := uuid;
              publish_rtc_repo ()
            end
          end;
          Js.Promise.resolve () in
        ignore
          (let open Promise_ext in
          (let* w =
            Runtime.invoke1 "thread-api/get-rtc-graph-uuid"
              (Wire.String r)
          in
          finish (Wire.as_uuid w))
          |> Js.Promise.catch (fun _ -> finish None))
      end
  | _ -> ()

(* -- rtc-log + type projections (cljs rtc-log / rtc-download-log /
   rtc-upload-log / rtc-misc-log): latest entry per class. The cljs
   detail-log accumulators feed the rtc indicator's details popover,
   which isn't ported — these keep the flow state for it. -- *)
let last_log : Wire.t option ref = ref None
let download_log : Wire.t option ref = ref None
let upload_log : Wire.t option ref = ref None
let misc_log : Wire.t option ref = ref None

let transfer_logs = ref ([], [])
let log_revision = ref None

let log_signal ~scheduler =
  let state =
    match !log_revision with
    | Some state -> state
    | None ->
        let state = Signal.state scheduler 0 in
        log_revision := Some state;
        state
  in
  Signal.value state

(* created-at of the latest rtc.log/push-local-update — feeds the
   indicator details popover's last-synced row (cljs misc-logs scan) *)
let last_sync_ms : int64 option ref = ref None

let kw (w : Wire.t) key = Option.bind (Wire.get w key) Wire.as_keyword

let wire_ms = function
  | Wire.Date_ms ms | Wire.Int64 ms -> Some ms
  | Wire.Int n -> Some (Int64.of_int n)
  | _ -> None

(* latest log sub-type per class — cljs *downloading?/*uploading?
   atoms (downloading-detail / uploading-detail stay visible until a
   *-completed log lands) *)
let downloading_now = ref false
let uploading_now = ref false

let flow_flags_changed () =
  let downloading =
    match !download_log with
    | Some l -> kw l "sub-type" <> Some "download-completed"
    | None -> false
  and uploading =
    match !upload_log with
    | Some l -> kw l "sub-type" <> Some "upload-completed"
    | None -> false
  in
  if downloading <> !downloading_now || uploading <> !uploading_now
  then begin
    downloading_now := downloading;
    uploading_now := uploading;
    Runtime.send (Action.Rtc_flow_flags { downloading; uploading })
  end

(* cljs rtc-log skips {:sub-type :skip, :type :rtc.log/apply-remote-update} *)
let on_log (log : Wire.t) =
  if not
       (kw log "sub-type" = Some "skip"
       && kw log "type" = Some "rtc.log/apply-remote-update")
  then begin
    last_log := Some log;
    if kw log "type" = Some "rtc.log/push-local-update" then
      last_sync_ms := Option.bind (Wire.get log "created-at") wire_ms;
    let add_stage terminal logs =
      if kw log "sub-type" = Some terminal then []
      else
        match logs with
        | last :: _ when Wire.get last "graph-uuid" <> Wire.get log "graph-uuid" -> [log]
        | last :: rest when kw log "sub-type" = Some "download-bytes"
                          && kw last "sub-type" = Some "download-bytes" ->
            log :: rest
        | _ -> log :: List.take 19 logs
    in
    let downloads, uploads = !transfer_logs in
    (match kw log "type" with
     | Some "rtc.log/download" ->
         download_log := Some log;
         transfer_logs := add_stage "download-completed" downloads, uploads
     | Some "rtc.log/upload" ->
         upload_log := Some log;
         transfer_logs := downloads, add_stage "upload-completed" uploads
     | _ -> misc_log := Some log);
    flow_flags_changed ();
    Option.iter (fun state -> Signal.update state succ) !log_revision;
    Runtime.flush ()
  end



(* -- trigger-start-rtc: every source emits through [emit], which
   debounces 50ms (cljs clearTimeout + re-arm) so a burst — e.g. login
   landing next to a graph switch — starts sync once. emit! is gated
   on a logged-in user, like cljs. -- *)
let emit_timeout : int option ref = ref None
let start_deferred = ref false

(* the auto-start-rtc-if-possible background task: start sync for the
   emitted repo, else the current one — db-sync-start is idempotent and
   no-ops for graphs without a remote id *)
let start repo =
  if not !start_deferred then match repo, (Runtime.model ()).Model.repo with
  | Some r, _ -> Rtc_ops.start r
  | None, Some r -> Rtc_ops.start r
  | None, None -> ()

let emit repo =
  if logged_in () then begin
    (match !emit_timeout with
     | Some id -> Ui_services.timers_clear_timeout id
     | None -> ());
    emit_timeout :=
      Some (Ui_services.timers_timeout (fun () -> start repo) 50)
  end

let defer_start () =
  start_deferred := true;
  fun () ->
    start_deferred := false;
    emit None

(* Login writes storage. Notify mounted views on their own schedulers. *)
let auth_views : int Signal.state list ref = ref []
let on_auth_changed = ref (fun () -> ())

let auth_signal (ctx : Lui_ui.ui_context) =
  let state = Signal.state ctx.ui_scheduler 0 in
  auth_views := state :: !auth_views;
  Signal.on_dispose ctx.ui_scope (fun () ->
    auth_views := List.filter (fun view -> view != state) !auth_views);
  Signal.value state

let bump_auth () =
  ignore (graph_session ());
  !on_auth_changed ();
  List.iter (fun s -> Signal.set s (Runtime.signal_get s + 1)) !auth_views;
  Runtime.flush ()

(* cljs current-login-user watch -> [:login] *)
let notify_login () =
  bump_auth ();
  emit None

(* cljs current-repo watch -> [:graph-switch repo], also fired by
   trigger-rtc-start callers like :graph/restored — both land on
   Boot_graph_ready here. The cljs repo watcher also pushed
   sync-app-state on every switch (the worker tracks
   git/current-repo), so push it even though start() does too for
   remote graphs *)
let notify_repo_switch repo =
  ignore (Rtc_ops.sync_app_state (Some repo));
  emit (Some repo)

(* cljs trigger-rtc-start — manual start callers *)
let trigger_start repo = emit (Some repo)

(* cljs document-visibility-state watch ->
   :document-visible&rtc-not-running *)
let on_visible () =
  if Ui_services.dom_document_visible () then emit None

(* cljs network-online? watch -> :network-online&rtc-not-running *)
let on_online () = if Ui_services.env_online () then emit None

let sign_out () =
  let open Promise_ext in
  let* () = Platform.clear_auth_tokens () in
  (* Native clear already invalidated the matching session on all workers.
     An unconditional stop here could stop a concurrent login. *)
  if not Platform.desktop then
    ignore
      (Runtime.invoke1 "thread-api/sync-app-state"
         (Wire.Map
            [ (Wire.kw "auth/id-token", Wire.String "")
            ; (Wire.kw "auth/access-token", Wire.String "")
            ; (Wire.kw "auth/refresh-token", Wire.String "")
            ]));
  bump_auth ();
  if not Platform.desktop then Rtc_ops.stop ();
  Js.Promise.resolve ()

let () =
  Runtime.rtc_log_handler := on_log;
  Runtime.rtc_stream_restored := (fun () -> emit None);
  Runtime.hooks.rtc_graph_ready <- notify_repo_switch

let init () =
  Ui_services.dom_on_window_event "online" (fun _ -> on_online ());
  Ui_services.dom_on_document_event "visibilitychange" (fun _ ->
      on_visible ())
