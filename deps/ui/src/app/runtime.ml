(* Runtime services — the mutable side of the app, mirroring cljs
   frontend.state atoms: the worker client and the LUI app handle. *)

let worker : Worker_client.t option ref = ref None
type video_timestamp = No_video | Player_pending | Playback_time of int
let video_timestamp : (unit -> video_timestamp) ref = ref (fun () -> No_video)
let app_send : (Action.t -> bool) ref = ref (fun _ -> false)
let app_flush : (unit -> unit) ref = ref (fun () -> ())

(* the live reducer model — wired to Lui_app.model in main.ml; feature
   modules read current model fields through this instead of shadowing
   them in local refs *)
let read_model : (unit -> Model.t) ref = ref (fun () -> Model.initial)

let model () = !read_model ()

let model_source : Model.t Signal.signal option ref = ref None
let app_scheduler : Signal.scheduler option ref = ref None

let model_signal () =
  match !model_source with
  | Some source -> source
  | None -> invalid_arg "The app model signal is not initialized"

let repo () = Option.value (model ()).Model.repo ~default:""

let short_graph_name repo =
  let prefix = "logseq_db_" in
  let len = String.length prefix in
  if String.length repo > len && String.starts_with ~prefix repo then
    String.sub repo len (String.length repo - len)
  else repo

let route () = (model ()).Model.route

(* mirrors of model fields for non-view consumers (sdk bridge, events) *)
let current_repo = Subs_state.current_repo
(* the subscribed-data stores live in the subs package (logseq_subs) —
   these aliases keep every consumer on the same refs *)
let current_page = Subs_state.current_page
let current_route = Subs_state.current_route

(* journals view renders several pages at once — editor actions like
   append/find need access to every journal item's blocks *)
let current_journals = Subs_state.current_journals
(* set by the router per route — lets outliner_ops refresh views whose
   content isn't covered by route_page (e.g. the journals list).
   Top-level name pinned: pages/page.ml invokes it directly *)
let reload_current_view : (unit -> unit Js.Promise.t) ref =
  ref (fun () -> Js.Promise.resolve ())

type reload_origin =
  { reload_repo : string
  ; reload_route : Model.route
  ; reload_revision : int
  ; reload_generation : int
  }

type reload_publication =
  { publication_origin : reload_origin
  ; publication_generation : int
  ; publication_revision : int
  }

type reload_result =
  | Reload_published of reload_publication
  | Reload_unchanged of reload_origin
  | Reload_superseded
  | Reload_failed of
      { failure_message : Moji.t
      ; failure_cause : Js.Promise.error option
      }

type publication_receipt = Update.publication

let reload_current_view_owned :
    (reload_origin -> reload_result Js.Promise.t) ref =
  ref (fun _ -> invalid_arg "Owned view reload is not installed")

let refresh_after_ops_owned :
    (reload_origin -> reload_result Js.Promise.t) ref =
  ref (fun _ -> invalid_arg "Owned operation refresh is not installed")

(* the journals list's scroll-end pagination hook — the router installs
   load_more_journals so page.ml stays below the routing layer *)
let journals_load_more : (unit -> unit Js.Promise.t) ref =
  ref (fun () -> Js.Promise.resolve ())

(* delta splices skip their side-fetches through this — Router
   registers the impl *)
let refresh_page_side : (Model.page -> unit) ref = ref (fun _ -> ())

(* set by rtc_flows (avoids a Worker_events -> Rtc_flows -> Rtc_ops ->
   Worker_events module cycle): the rtc-log broadcast feeds its
   latest-entry projections *)
let rtc_log_handler : (Wire.t -> unit) ref = ref (fun _ -> ())
let rtc_stream_restored : (unit -> unit) ref = ref (fun () -> ())

let refresh_full_text_queries : (unit -> unit) ref = ref (fun () -> ())

(* the cycle-breaking callback record lives in subs_state so update.ml
   can reach it without a Runtime dependency *)
type hooks = Subs_state.app_hooks

let hooks = Subs_state.app_hooks

(* whether an editor popup (date picker / link form) is currently open —
   the popup itself is a LUI popover in the overlay layer, so no element
   handle is kept, only the open flag Popups_state.any_open consults *)
let editor_popup_open = ref false

let on_sync = Subs_state.on_sync
let off_sync = Subs_state.off_sync
(* data-change advisory for plugin event subscriptions — the hook lives
   in Subs_state.run_sync_subs so every broadcast path notifies; aliased
   here for the Runtime.* surface *)
let graph_changed_hook = Subs_state.graph_changed_hook

let run_sync_subs = Subs_state.run_sync_subs

let current_graph_uuid = Subs_state.current_graph_uuid
let nav_hash = Subs_state.nav_hash
let sync_hash_graph_id = Subs_state.sync_hash_graph_id
let nav_user_initiated = Subs_state.nav_user_initiated
let mark_nav = Subs_state.mark_nav
let take_nav_mark = Subs_state.take_nav_mark

let load_gen = Subs_state.load_gen

let capture_reload_origin () =
  let m = model () in
  Option.map
    (fun reload_repo ->
      { reload_repo; reload_route = m.Model.route
      ; reload_revision = m.Model.context_revision
      ; reload_generation = !load_gen })
    m.Model.repo

let reload_origin_matches origin m generation =
  m.Model.repo = Some origin.reload_repo
  && m.Model.route = origin.reload_route
  && m.Model.context_revision = origin.reload_revision
  && generation = origin.reload_generation

let reload_origin_current origin =
  reload_origin_matches origin (model ()) !load_gen

let advance_publication origin (publication : publication_receipt) =
  if not (reload_origin_matches origin publication.Update.before
            publication.Update.before_generation)
     || publication.Update.after.Model.repo <> Some origin.reload_repo
     || publication.Update.after.Model.route <> origin.reload_route
  then None
  else
    let after = { origin with
      reload_revision = publication.Update.after.Model.context_revision
    ; reload_generation = publication.Update.after_generation } in
    if reload_origin_current after then Some after else None

let publication_current origin publication =
  Option.is_some (advance_publication origin publication)

let reload_result_current = function
  | Reload_published publication ->
      let origin = publication.publication_origin in
      let m = model () in
      m.Model.repo = Some origin.reload_repo
      && m.Model.route = origin.reload_route
      && m.Model.context_revision = publication.publication_revision
      && !load_gen = publication.publication_generation
  | Reload_unchanged origin -> reload_origin_current origin
  | Reload_superseded | Reload_failed _ -> false

(* set by graphs_ops (avoids a Worker_events -> Graphs_ops -> Boot
   module cycle): remote-graph-gone broadcast refreshes the remote
   list and the all-graphs view *)
let remote_graph_gone : (string option -> unit) ref = ref (fun _ -> ())

(* set by graphs_ops (same cycle-avoidance): worker add-repo broadcast
   appends a downloaded graph to the local list *)
let add_repo : (string -> unit) ref = ref (fun _ -> ())

(* set by graphs_ops: local-graph-gone broadcasts move every native
   window away from a graph deleted through another window *)
let local_graph_gone : (string -> unit) ref = ref (fun _ -> ())

let on_navigate = Subs_state.on_navigate

(* items signals live in the subs package — same store for both
   platforms (the native twin mounts the same mounted-list protocol) *)
let journal_item_key = Subs_state.journal_item_key
let journals_sig = Subs_state.journals_sig
let push_journals_items = Subs_state.push_journals_items
let page_items_sig = Subs_state.page_items_sig
let has_page_items = Subs_state.has_page_items
let set_page_items = Subs_state.set_page_items
let push_page_items = Subs_state.push_page_items
let clear_page_items = Subs_state.clear_page_items
let journal_page_sig = Subs_state.journal_page_sig
let push_journal_page = Subs_state.push_journal_page
let clear_journal_items = Subs_state.clear_journal_items

let after_page_load = Subs_state.after_page_load
let on_page_loaded = Subs_state.on_page_loaded

let nav_load_done_seq = ref 0
let nav_load_done_listeners : (int * (unit -> unit)) list ref = ref []

let add_nav_load_done_listener listener =
  incr nav_load_done_seq;
  let id = !nav_load_done_seq in
  nav_load_done_listeners := (id, listener) :: !nav_load_done_listeners;
  fun () ->
    nav_load_done_listeners :=
      List.filter (fun (listener_id, _) -> listener_id <> id) !nav_load_done_listeners

let notify_nav_load_done () =
  List.iter (fun (_, listener) -> listener ()) !nav_load_done_listeners


(* async flush coalescing: worker-response and sync-sub callbacks each
   ended with Signal.set + Runtime.flush, and a single outliner op queued
   ~70 of them — 70 full stabilize/emit/diff passes on the main thread.
   The public flush schedules one flush via [schedule_flush] instead, so
   callbacks across sequential event-loop tasks share a single pass (a
   0ms timer coalesces across tasks — a microtask only merges callbacks
   inside one task — and still fires in background tabs, unlike rAF).
   Callers that mutate DOM-read state synchronously go through [send]
   (whose tail-flush stays synchronous) — measured outliner ops put
   ~20ms of this deferred work off the event path.
   [schedule_flush] is host-wired (setTimeout on web, Host.set_timeout
   on native) to keep this module free of the dom layer — the dom impl
   already depends on Runtime, so a direct dom call would cycle.
   The default runs the callback inline: an unwired scheduler would
   leave [flush_pending] stuck true and silence every later flush. *)
let schedule_flush : ((unit -> unit) -> unit) ref =
  ref (fun cb -> cb ())

let defer_flush = ref false
let flush_is_deferred () = !defer_flush
let flush_now () = if not (flush_is_deferred ()) then !app_flush ()

let publish_together f =
  if flush_is_deferred () then f ()
  else begin
    defer_flush := true;
    let result = try Ok (f ()) with error -> Error error in
    defer_flush := false;
    match result with
    | Ok value -> flush_now (); value
    | Error error -> raise error
  end

let flush_pending = ref false

let flush () =
  if not (flush_is_deferred ()) && not !flush_pending then begin
    flush_pending := true;
    !schedule_flush (fun () ->
        flush_pending := false;
        flush_now ())
  end

(* Pending-aware state read: with flush deferred, a [Signal.set] only
   stages its value in [pending] until the next stabilize publishes it.
   [Runtime.signal_get] reads the last published value only, so a
   read-modify-write sequence ([set_in]-style) inside one deferred
   window reverts intermediate writes — e.g. cmdk's open_palette ran
   several set_in's and the last one overwrote [pending] from stale
   state, clobbering open_=true back to false. Reads that feed later
   writes must see the staged value. *)
let signal_get (state : 'a Signal.state) : 'a =
  match (Signal.state_pending state) with
  | Some v -> v
  | None -> Signal.get_state state

(* doc-scan scheduling — the native host re-runs registered doc scans
   after a flush only when the tree changed structurally or enough time
   passed since the last scan; prop-only generations coalesce to at most
   one scan per [scan_gate_interval] seconds (MutationObserver batches
   the same way). Every scan walks the whole tree, so running per
   keystroke is what made input lag — this policy is regression-tested
   in test_main. *)
type scan_gate =
  { mutable sg_last_gen : int
  ; mutable sg_structural : bool
  ; mutable sg_last_time : float
  }

let scan_gate_interval = 0.1

let scan_gate () = { sg_last_gen = -1; sg_structural = false; sg_last_time = 0. }

let scan_gate_note_structural g = g.sg_structural <- true

let scan_gate_should g ~gen ~now =
  g.sg_structural
  || (gen <> g.sg_last_gen && now -. g.sg_last_time >= scan_gate_interval)

let scan_gate_mark g ~gen ~now =
  g.sg_structural <- false;
  g.sg_last_gen <- gen;
  g.sg_last_time <- now

(* all actions reach the reducer through !app_send (wired to Lui_app.send
   in main.ml); Update.apply runs the per-action effect pass inside the
   dispatch so there is a single dispatch path *)
let dispatch_action action =
  (match action with
   | Action.Navigate_to _ -> Ui_services.perf_mark "action:navigate"
   | Action.Page_loaded _ -> Ui_services.perf_mark "action:page-loaded"
   | Action.Boot_graph_ready _ -> Ui_services.perf_mark "action:boot-ready"
   | _ -> ());
  !app_send action

let send action =
  ignore (dispatch_action action);
  flush_now ()

(* Physical ownership outlives a canceled drag. Only physical button samples
   change it; Escape and pointer-cancel do not authorize another popup open. *)
let appearance_buttons = ref 0
let observe_appearance_buttons (ev : Ui_services.ev) =
  appearance_buttons := ev.buttons

let appearance_guard_scope : Signal.scope option ref = ref None
let appearance_hidden :
    (Ui_services.el * float * (string option * Model.route * int)) option ref = ref None

let install_appearance_guard ~scope =
  if not (Option.fold ~none:false ~some:(fun current -> current == scope)
      !appearance_guard_scope) then begin
    appearance_guard_scope := Some scope;
    appearance_hidden := None;
    Signal.on_dispose scope (fun () ->
      if Option.fold ~none:false ~some:(fun current -> current == scope)
          !appearance_guard_scope then begin
        appearance_guard_scope := None;
        appearance_hidden := None
      end)
  end

let appearance_target () = Ui_services.dom_by_id "toolbar-dots-btn"

let dismiss_appearance () =
  let current = model () in
  if current.Model.appearance then begin
    appearance_hidden := Option.map (fun target ->
      target, Ui_services.time_now () +. 150.,
      (current.repo, current.route, current.context_revision)) (appearance_target ());
    send (Action.Appearance_set false)
  end

let toggle_appearance () =
  let current = model () in
  if current.Model.appearance then send (Action.Appearance_set false)
  else if !appearance_buttons = 0 then begin
    let suppressed =
      match !appearance_hidden, appearance_target () with
      | Some (owner, until, context), Some target
        when (current.repo, current.route, current.context_revision) = context
             && owner.connected () && target.connected ()
             && Ui_services.time_now () < until && owner.contains target ->
          appearance_hidden := None;
          true
      | Some (_, until, _), _ when Ui_services.time_now () >= until ->
          appearance_hidden := None;
          false
      | _ -> false
    in
    if not suppressed then send (Action.Appearance_set true)
  end

let send_with_publication action =
  let publication =
    Update.capture_publication action (fun () -> dispatch_action action)
  in
  flush_now ();
  publication

(* Convenience for feature modules: update a signal state and flush so the
   DOM re-renders outside the LUI event loop (async callbacks, timers). *)
(* creation-time cover hints: the cover property lands in the db
   asynchronously, so a fast click right after creation would navigate
   without the cover param and the session would never export one.
   The creation flow registers the uuid pair here; after a reload the
   property itself is present and the hint is simply unused. Lives here
   because both editor_actions (writes) and asset_dom (reads) depend on
   runtime, while they cannot depend on each other *)
let whiteboard_cover_hints : (string, string) Hashtbl.t = Hashtbl.create 8

let signal_set (state : 'a Signal.state) (v : 'a) =
  Signal.set state v;
  flush ()

let worker_or_fail () =
  match !worker with
  | Some w -> w
  | None -> failwith "db-worker not started"

let invoke name args =
  Ui_services.perf_mark ("invoke:" ^ name);
  let p = Worker_client.invoke (worker_or_fail ()) name args in
  ignore
    (Js.Promise.then_
       (fun r ->
         Ui_services.perf_mark ("done:" ^ name);
         Js.Promise.resolve r)
       p
     |> Js.Promise.catch (fun _ ->
       (* callers handle the rejection on [p] itself — this side chain
          only stamps the perf mark, so swallow its copy to keep it out
          of unhandledrejection *)
       Js.Promise.resolve Wire.Nil));
  p
let invoke1 name a = invoke name [ a ]
let invoke2 name a b = invoke name [ a; b ]
let invoke3 name a b c = invoke name [ a; b; c ]
