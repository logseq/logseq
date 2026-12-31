(* Worker broadcast dispatch — Broadcast.to_clients on the worker posts
   `[<kind> <payload>]` transit arrays to the main thread; Worker_client
   decodes the frame and calls this with (kind, payload).

   - "notification"    -> toast push (see Decode.toast_of_wire)
   - "sync-db-changes" -> Subs.on_db_changes (the subs package stashes
     deltas, debounces against UI activity, splices or reloads)
   - anything else     -> Worker_event action for future consumers

   "rtc-sync-state" floods during sync bursts (presence updates,
   pending-tx counts) — dedupe identical states so a no-change
   rebroadcast doesn't pay a flush. *)
open Promise_ext

let last_rtc : Model.rtc option ref = ref None

(* Boot_graph_ready clears Model.rtc; the dedup ref must clear too or an
   unchanged rebroadcast would be dropped and the indicator stay hidden *)
let reset_rtc () = last_rtc := None

(* The worker's search-index build reports progress through this
   remoteInvoke; without a handler the worker->main comlink call hangs
   and the build never settles. Feeds the header's
   .search-index-progress widget — cljs
   persist_db/browser.cljs thread-api/search-index-build-progress *)
let on_index_progress repo (payload : Wire.t) =
  let str k =
    match Wire.get payload k with
    | Some (Wire.String s | Wire.Keyword s) -> s
    | _ -> ""
  in
  let status = str "status" in
  let stage = str "stage" in
  let previous = (Runtime.model ()).Model.index_build in
  let build_id =
    match Wire.get payload "build-id" with
    | Some (Wire.String s) -> Some s
    | _ -> None
  in
  let notify_completion =
    status = "completed"
    && previous.ib_notify_repo = Some repo
  in
  Runtime.send
    (Action.Search_index_progress
       { Model.ip_repo = repo
       ; ip_status = status
       ; ip_stage = stage
       ; ip_progress =
           Option.value (Wire.map_get_int payload "progress") ~default:0
       ; ip_build_id = build_id
       });
  Runtime.flush ();
  if notify_completion then
    Toast.show ~kind:"success" (I18n.t "search/indices-rebuilt-success");
  match status, build_id with
  | "completed", Some bid ->
      (* Index writes do not advance the graph basis. Idle also follows
         failed builds, so only a successful FTS completion invalidates rows. *)
      if stage = "search-index" && Runtime.repo () = repo
         && not (previous.ib_repo = repo && previous.ib_build_id = build_id
                 && previous.ib_status = "completed")
      then !Runtime.refresh_full_text_queries ();
      ignore
        (Ui_services.timers_timeout
           (fun () ->
             Runtime.send (Action.Search_index_hide (repo, bid));
             Runtime.flush ())
           1500)
  | _ -> ()

let dispatch kind payload =
  match kind with
  | "thread-api/search-index-build-progress" -> (
      (* daemon path — the native worker Broadcast.to_clients the same
         [repo, payload] args the browser worker sends via remoteInvoke *)
      match Wire.args_list payload with
      | [ Wire.String repo; progress ] -> on_index_progress repo progress
      | _ -> ())
  | "notification" -> (
      match
        Decode.toast_of_wire
          ~translate:(fun key args ->
            match args with [] -> I18n.t key | xs -> I18n.tf key xs)
          payload
      with
      | Some t ->
          Toast.show ?key:t.Model.toast_key ?duration:t.toast_duration ~kind:t.toast_kind
            t.toast_text
      | None -> ())
  | "daemon-shutdown-blocked" ->
      if payload = Wire.String (Runtime.repo ()) then
        Toast.show ~key:kind ~duration:10000 ~kind:"warning"
          (I18n.t "graph/db-worker-in-use-warning")
  | "daemon-stream-restored" ->
      if payload = Wire.String (Runtime.repo ()) then begin
        Subs.on_stream_restored ();
        !Runtime.rtc_stream_restored ()
      end
  | "sync-db-changes" ->
      Subs.on_db_changes payload;
      if Ui_services.env_native_block_controls () then Asset_dom.retry_pending ()
  | "rtc-sync-state" -> (
      let rtc = Decode.rtc_of_wire payload in
      match !last_rtc with
      | Some prev when prev = rtc -> ()
      | _ ->
          last_rtc := Some rtc;
          (* a fresh client means earlier asset-download requests may have
             been dropped — give pending imgs another chance *)
          Asset_dom.retry_pending ();
          Runtime.send (Action.Rtc_state rtc);
          Runtime.flush ())
  | "rtc-log" -> !Runtime.rtc_log_handler payload
  | "rtc-asset-upload-download-progress" -> (
      (* cljs :rtc/asset-upload-download-progress — per-asset
         {direction,loaded,total}; accumulated for the indicator
         popup's asset rows *)
      match
        ( Wire.map_get_string payload "repo"
        , Wire.map_get_string payload "asset-id"
        , Wire.get payload "progress" )
      with
      | Some repo, Some asset_id, Some progress -> (
          match
            ( Option.bind (Wire.get progress "direction") (function
                | Wire.Keyword d | Wire.String d -> Some d
                | _ -> None)
            , Wire.map_get_int progress "loaded"
            , Wire.map_get_int progress "total" )
          with
          | Some direction, Some loaded, Some total ->
              Asset_progress.note ~repo ~asset_id ~direction
                ~loaded ~total;
              Runtime.flush ()
          | _ -> ())
      | _ -> ())
  | "db-worker/ui-request" -> Ui_requests.handle payload
  | "db-worker/account-ui-request-ended" ->
      Option.iter Dialogs_state.expire_ui_request (Wire.as_string payload)
  | "asset-file-write-finish" -> (
      (* worker finished writing a downloaded asset to pfs — refresh any
         mounted media that requested the download *)
      match
        ( Wire.map_get_string payload "repo"
        , Wire.map_get_string payload "asset-id" )
      with
      | Some repo, Some asset_id ->
          Asset_dom.on_asset_write_finish ~repo':repo ~asset_id
      | _ -> ())
  | "remote-graph-gone" ->
      (* cljs :rtc/remote-graph-gone: refresh remote graph list *)
      !Runtime.remote_graph_gone (Wire.map_get_string payload "repo")
  | "local-graph-gone" -> (
      (* unsafe-unlink-db removes the shared database for every attached
         window; the initiating window suppresses this echo and runs its
         own delete flow, other windows navigate away here *)
      match Wire.map_get_string payload "repo" with
      | Some repo -> !Runtime.local_graph_gone repo
      | None -> ())
  | "add-repo" -> (
      (* cljs :add-repo -> state/add-repo! — worker broadcasts this after
         a remote-graph download completes *)
      match Wire.map_get_string payload "repo" with
      | Some repo -> !Runtime.add_repo repo
      | None -> ())
  | _ -> Runtime.send (Action.Worker_event (kind, payload))


(* UI-side deferral for the debounced reload — see Subs.fire_reload:
   typing, menus/popups, recent pointer input, and the editing-session
   cadence cap (a route reload landing mid-interaction remounts the
   element under the pointer and the click misses or hits the wrong
   row) *)
let last_ui_input_ms = Editor_state.last_ui_input_ms

(* each full-route reload pays a worker fetch plus ~280ms of whole-tree
   rebuild+flush; while an editor is open during an RTC flood that cost
   starves keystroke dispatch, so reloads are capped to a much slower
   cadence — a block left in edit mode still refreshes eventually *)
let edit_reload_min_ms = 8000.0
let edit_input_idle_ms = Editor_state.edit_input_idle_ms

let ui_busy ~now ~last_fire =
  let editing_active =
    Editor_state.ready () && Editor_state.editing () <> None
  in
  let typing_active =
    editing_active
    && now -. !Editor_state.last_edit_input_ms < edit_input_idle_ms
  in
  let edit_throttled =
    editing_active && now -. last_fire < edit_reload_min_ms
  in
  let ui_active =
    editing_active && now -. !last_ui_input_ms < edit_input_idle_ms
  in
  Editor_state.structure_pending () || typing_active || edit_throttled || ui_active
  (* The slash menu closes before an asynchronous portable command finishes. *)
  || Plugin_host.command_pending ()
  (* Inspect overlays only when the state guards would otherwise allow reload. *)
  || Ui_services.dom_query
      "#ui__ac, .cp__cmdk__modal, .ui__popover-content, .ls-context-menu-content, #date-time-picker, .ls-editor-link-form, .ls-property-dialog"
     <> None

let init () =
  (* Keep the initial Today query out of the startup frame too. *)
  Editor_state.note_ui_input ();
  (* the subscription pipeline's touch points into the app — one place
     to read every edge between worker events and the UI *)
  Subs_state.i18n := I18n.t;
  Subs.install_hooks
    { Subs.reload = (fun () ->
        if !Quick_add_state.standalone then ignore (Quick_add_state.refresh ())
        else Router.reload ())
    ; refresh_page_side = (fun p -> !Runtime.refresh_page_side p)
    ; prune_overrides = Editor_state.prune_overrides
    ; invalidate_pull_uuids =
        (fun uuids ->
          Render_inline.invalidate_pull_uuids uuids;
          Editor_state.bump_invalidation ())
    ; invalidate_pull_caches =
        (fun () ->
          Render_inline.invalidate_pull_caches ();
          Editor_state.bump_invalidation ())
    ; fire_db_hooks = Plugin_host.fire_db_hooks
    ; helpers_of = Outliner_ops.delta_helpers
    ; ui_busy
    ; schedule =
        (fun f -> ignore (Ui_services.timers_timeout f 150))
    ; publish_page =
        (fun p -> (let _ = Ui_services.perf_mark "worker_events:page-loaded" in Runtime.send (Action.Page_loaded p)))
    ; publish_journals =
        (fun js -> Runtime.send (Action.Journals_loaded js))
    ; resync_editing =
        (fun () -> ignore (Outliner_ops.resync_open_editor ()))
    ; refetch_page =
        (fun p ->
          (* the subs pipeline works in Ui_task — adapt at the boundary
             where the fetch goes through the worker's promise API *)
          Subs_state.task_of_promise
            (match !Runtime.current_repo with
             | None -> Js.Promise.resolve None
             | Some repo -> (
                 let* blocks =
                   match !Runtime.current_route with
                   | Some (Model.Block_zoom uuid) ->
                       let* v =
                         Outliner_ops.fetch_zoom_blocks repo uuid
                       in
                       Outliner_ops.blocks_of_tree_wire repo p v
                   | _ -> Outliner_ops.fetch_page_blocks repo p
                 in
                 let* p' =
                   let refresh_title = match !Runtime.current_route with
                     | Some (Model.Block_zoom _) -> false
                     | _ -> true in
                   Outliner_ops.resolve_page_tags ~refresh_title repo
                     { p with
                       Model.page_blocks =
                         Model.merge_blocks p.Model.page_blocks blocks
                     }
                 in
                 Js.Promise.resolve (Some p'))))
    };
  (* the worker's search-index build reports progress through this
     remoteInvoke; without a handler the worker->main comlink call hangs
     and the build never settles. Feeds the header's
     .search-index-progress widget — cljs
     persist_db/browser.cljs thread-api/search-index-build-progress *)
  Worker_client.register_api "thread-api/search-index-build-progress"
    (fun args ->
      (match args with
       | [ Wire.String repo; payload ] -> on_index_progress repo payload
       | _ -> ());
      Js.Promise.resolve Wire.Nil);
  Runtime.on_navigate := (fun destination ->
      Subs.clear_pending_deltas ();
      if not (Option.exists Layout_state.owns_editor destination) then begin
        Editor_actions.flush_edit ();
        Editor_actions.structure_owner := None;
        Option.iter Editor_actions.retire_split !Editor_actions.active_split_batch;
        Editor_actions.cancel_pending_focus ();
        if Editor_state.ready () && not (Option.exists Layout_state.owns_selection destination) then
          Editor_actions.clear_selection ~scope:"main" ()
      end);
  List.iter (fun event ->
    Ui_services.dom_on_document_event ~capture:true event
      (fun _ -> Editor_state.note_ui_input ()))
    ["pointerdown"; "keydown"; "wheel"; "scroll"];
  (* A hidden or unloading document can suspend the debounce timer. Send the
     pending edit while the worker is still reachable. *)
  let flush_pending_if_safe () =
    if not (Editor_state.structure_pending ()) then
      match !Outliner_ops.pending_save with
      | Some save when not (!Outliner_ops.autocomplete_owns_save_block save.uuid) ->
          ignore (Outliner_ops.flush_pending_save ())
      | _ -> ()
  in
  Ui_services.dom_on_document_event "visibilitychange" (fun _ ->
    if not (Ui_services.dom_document_visible ()) then flush_pending_if_safe ());
  let flush_pending_for_unload () =
    if not (Editor_state.structure_pending ()) then
      ignore (Outliner_ops.flush_pending_save_for_unload ())
  in
  List.iter
    (fun event -> Ui_services.dom_on_window_event event (fun _ -> flush_pending_for_unload ()))
    [ "pagehide"; "beforeunload" ];
  Ui_services.dom_on_document_event "ls:toast" (fun ev ->
      let text =
        Option.value (ev.Ui_services.detail "msg") ~default:""
      and kind =
        Option.value (ev.Ui_services.detail "cls") ~default:"info"
      and key = ev.Ui_services.detail "key" in
      Toast.show ?key ~kind text);
  Ui_services.dom_on_document_event "ls:toast-close" (fun ev ->
      (* sdk close_msg targets one notification by its show_msg key;
         a missing key clears nothing — Toasts_clear stays internal *)
      match ev.Ui_services.detail "key" with
      | Some key ->
          Runtime.send (Action.Toast_dismiss_key key);
          Runtime.flush ()
      | None -> ())
