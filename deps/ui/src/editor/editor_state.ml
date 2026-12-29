(* Editor/outliner UI state, owned by the editor area. One LUI signal holds
   the whole ui record: which block is being edited (and its live buffer so a
   remount can restore the buffer verbatim), the block-selection set with
   its anchor, and the collapsed set mirrored from :block/collapsed? (the
   shared Model.block drops that flag, so we read it from the raw wire
   ourselves in Outliner_ops.refresh). *)

module Hosts = Stdlib.Map.Make (String)
module String_set = Stdlib.Set.Make (String)

(* [scope] is the container the edit started in ("main" or
   "sidebar") — the same block can render in both trees, so only the
   initiating scope mounts the editor (cljs keys the editor by
   container-local edit-input-id) *)
(* base: the committed title the editor opened with — resync only
   overwrites a still-pristine buffer when the stored title changed
   externally; a divergent buffer is typed-not-yet-saved text.
   model: the Edit_model the logseq-editor surface renders —
   [buffer] always mirrors [model.source]; offsets are platform units
   (UTF-16 code units under Melange — DOM offsets count code units —
   UTF-8 bytes on native) *)

(* module-init constant: the runtime's unit kind is a host fact read
   before services install — keep the raw platform value here *)
let edit_units : Edit_model.units =
  match Platform.edit_units with
  | `Bytes -> Edit_model.Bytes
  | `U16 -> Edit_model.U16

(* Object identity keeps signal equality from comparing callback closures. *)
type draft_owner =
  < changed : string -> unit
  ; submit : string -> unit
  ; dismiss : unit
  ; current : bool
  ; asset_target : string >

type editing_owner = Persisted | Explicit_draft of draft_owner

type drag_owner = { uuid : string; scope : string }
type drag_preview =
  { source : drag_owner
  ; target : (drag_owner * Block_drag.zone) option
  }

let drag_owner ~scope uuid : drag_owner = { uuid; scope }

(* Logical block selection is orthogonal to DOM focus: a selected outliner
   normally leaves document.activeElement on <body>. Overlays and explicit
   drafts snapshot this complete selection context so their editor can
   temporarily replace it without losing the user's keyboard anchor. *)
type selection_snapshot =
  { snapshot_selected : String_set.t
  ; snapshot_hosts : (string * string) Hosts.t
  ; snapshot_scope : string
  ; snapshot_footer : string option
  ; snapshot_anchor : string option
  ; snapshot_anchor_owner : (string * string) option
  ; snapshot_action_bar : bool
  }

type draft_selection_return =
  { draft_snapshot : selection_snapshot
  ; draft_context : string * Model.route
  }

type editing =
  { uuid : string; buffer : string; scope : string; base : string
  ; model : Edit_model.t
  ; submit_on_enter : bool
  ; reopen : (int -> unit) option
      (* transient editor owners (such as a detached table-title popup)
         supply the activation needed to recreate their editor source at a
         requested caret after the session has been committed *)
  ; owner : editing_owner
  ; selection_return : draft_selection_return option
  ; epoch : int ref
      (* identity for one edit session: shared through {e with} rebuilds,
         fresh per mk_editing — lets queued input shadows tell "already
         applied to this session" from "a different record was restored" *)
  }

let is_draft e = match e.owner with Explicit_draft _ -> true | Persisted -> false

let replay_current before after =
  match before, after with
  | Some before, Some after when is_draft before || is_draft after ->
      before.epoch == after.epoch
  | Some before, None when is_draft before -> false
  | None, Some after when is_draft after -> false
  | _ -> true

let equal_editing a b =
  match a, b with
  | None, None -> true
  | Some a, Some b ->
      a.epoch == b.epoch && a.model == b.model && a.uuid = b.uuid
      && a.scope = b.scope && a.buffer = b.buffer && a.base = b.base
      && a.submit_on_enter = b.submit_on_enter && a.owner = b.owner
  | _ -> false

(* republish with a new model — keeps buffer mirroring model.source *)
let with_model e model =
  { e with buffer = model.Edit_model.source; model }


type t =
  { editing : editing option
  ; selected : String_set.t
  ; selected_hosts : (string * string) Hosts.t
  ; selection_scope : string
  ; selected_footer : string option
  ; anchor : string option (* selection focus end for shift-arrow *)
  ; anchor_owner : (string * string) option
  ; action_bar : bool
  ; collapsed : String_set.t
  ; expanded : String_set.t
    (* cljs temp-collapsed? inverse: user-expanded overrides a
       block_default_collapsed render flag without persisting *)
  ; collapsed_ui : String_set.t (* per-scope overrides: "scope\x00uuid" *)
  ; expanded_ui : String_set.t
  ; inv_tick : int
      (* bumped by Render_inline cache invalidations via worker_events —
         lets painted rows recheck their rendered-ref gens without
         subscribing the whole state record *)
  ; drag : drag_preview option
      (* Native affordances retain the presented source and target owners.
         The web dnd-kit path renders its own indicator. *)
  }

let initial =
  { editing = None
  ; selected = String_set.empty
  ; selected_hosts = Hosts.empty
  ; selection_scope = "main"
  ; selected_footer = None
  ; anchor = None
  ; anchor_owner = None
  ; action_bar = false
  ; collapsed = String_set.empty
  ; expanded = String_set.empty
  ; collapsed_ui = String_set.empty
  ; expanded_ui = String_set.empty
  ; inv_tick = 0
  ; drag = None
  }

include State_cell.Make (struct
  type nonrec t = t
  let name = "editor"
end)

(* focus request consumed after the next DOM flush — ops remount the page
   subtree, so the logseq-editor input must be re-focused once it exists
   again *)
type focus_request =
  { focus_uuid : string
  ; mutable focus_caret : int
  ; focus_armed_ms : float
  ; focus_input_seq : int
  ; focus_reveal_row : bool
  ; mutable focus_click : (float * float * float) option
  ; mutable focus_owner : (string * int ref) option
  }

let pending_focus : focus_request option ref = ref None

(* Add-block creation stages its editing record imperatively rather than
   through enter_edit's structure operation. Publish that narrow entry window
   explicitly so keystrokes typed during the mouse press can remain queued
   while the pre-stage flush drains the old editor. *)
let add_block_entry_in_flight = ref false

type read_hit =
  | Math_hit of Edit_runs.math_hit
  | Text_hit of { offset : int; source : string }

(* (uuid, ms, clientX, clientY, read hit) of the latest mousedown that a click
   will run enter_edit for — the sink mounts after the pointer already
   landed, so its pointer emit is lost; apply_focus hit-tests these
   coords once the input can map them *)
let click_point : (string * float * float * float * read_hit option) option ref = ref None

(* the mounted edit surface's overlay frame — editor_surface registers it
   so caret moves outside apply_input (click hit-test, set_caret) can
   re-measure the caret/selection overlay *)
let active_frame : Edit_input.frame Signal.state option ref = ref None

(* Shared surfaces must not depend on commands that mount those surfaces. *)
let surface_input : (Edit_input.frame Signal.state -> string -> Edit_input.event -> unit) ref =
  ref (fun _ _ _ -> failwith "Editor input handler is not installed")

(* block uuid whose input last reported the conduit's "focus" event —
   native `Editor_sink.is_focused` reads this (the DOM-level
   document.activeElement tracker only exists on the web profile) *)
let focused_block : string option ref = ref None

(* Page-title editing uses a standalone Edit_model rather than the
   outliner editing record. Track its live source separately so plugin
   editing reads keep the same contract while that editor is mounted. *)
let standalone_editor : (string * string) option ref = ref None
let get_standalone_buffer () = Option.map snd !standalone_editor
let get_standalone_uuid () = Option.map fst !standalone_editor

(* editing keys that arrive while a structure op's editor is still
   remounting (keydown landed on <body>): queued here and replayed by
   focus_pending once the refreshed model and DOM exist. Waiting actions
   are still tied to an edit entry that has not landed yet; forced drains
   must defer them instead of treating their requeue as a stuck replay. *)
type focus_replay_result =
  | Focus_replay_consumed
  | Focus_replay_waiting

type focus_action_kind =
  | Focus_action_entry
  | Focus_action_input
  | Focus_action_control
  | Focus_action_racing_key

type focus_action =
  { focus_action_run : unit -> focus_replay_result
  ; focus_action_kind : focus_action_kind
  }

let make_focus_action kind focus_action_run =
  { focus_action_run; focus_action_kind = kind }

let pending_focus_actions : focus_action list ref = ref []

(* The pending list is stored newest-first. Appending to the end of that
   representation puts an action at the front of logical replay order.
   Waiting input uses this to stay ahead of newer input; a deferred click
   entry also uses it because queued text cannot be interpreted before that
   entry has had a chance to open its editor. *)
let enqueue_focus_action_first action =
  pending_focus_actions := !pending_focus_actions @ [ action ]

(* A click entry is a prerequisite for racing keys that physically preceded
   it, but it must not jump ahead of ordinary input already accepted by the
   previous editor. Insert it at the first queued racing key in logical
   replay order. *)
let enqueue_focus_entry_before_racing action =
  let rec split prefix_rev logical =
    match logical with
    | x :: rest when x.focus_action_kind = Focus_action_racing_key ->
        List.rev prefix_rev, x :: rest
    | x :: rest -> split (x :: prefix_rev) rest
    | [] -> List.rev prefix_rev, []
  in
  let before, after = split [] (List.rev !pending_focus_actions) in
  pending_focus_actions := List.rev (before @ action :: after)

(* Structural edits depend on the preceding worker transaction. Input
   received while it commits is replayed in order against the resulting
   editing session, including keystrokes aimed at a retired sink. The
   owner remains published while its finish callback drains input, but
   only the committing phase closes the input gate. *)
type structure_phase =
  | Structure_committing
  | Structure_finishing

type structure_operation =
  { structure_token : unit ref
  ; structure_completion : unit Js.Promise.t
  ; mutable structure_phase : structure_phase
  }

let structure_owner : structure_operation option ref = ref None

let structure_pending () =
  match !structure_owner with
  | Some operation -> operation.structure_phase = Structure_committing
  | None -> false

let clear_structure_owner operation =
  match !structure_owner with
  | Some current when current == operation -> structure_owner := None
  | _ -> ()

let optimistic_input_seq = ref 0
let optimistic_input_replay : (int * (unit -> unit)) list ref = ref []

let pending_edit_actions : (unit -> unit) Queue.t = Queue.create ()

(* count of real (non-shadow) items still sitting in
   [pending_edit_actions] — text input during the gate paints live and
   leaves a shadow that only replays onto a restored record, so a
   shadow alone must not defer the next keystroke *)
let pending_edit_real : int ref = ref 0

let enqueue_edit_action ~real f =
  if real then incr pending_edit_real;
  Queue.add
    (fun () ->
      if real then decr pending_edit_real;
      f ())
    pending_edit_actions

let drain_edit_actions () =
  while not (structure_pending ()) && not (Queue.is_empty pending_edit_actions) do
    (Queue.take pending_edit_actions) ()
  done

(* wall-clock of the last editing key/input event; worker_events
   defers a sync reload only while the editor is being actively typed in,
   so an idle-but-editing page does not starve remote updates *)
let last_edit_input_ms : float ref = ref 0.0
let last_ui_input_ms = ref 0.
let edit_input_idle_ms = 750.
let note_ui_input () = last_ui_input_ms := Ui_services.time_now ()

let journal_query_delay_ms () =
  let last = max !last_ui_input_ms !last_edit_input_ms in
  let remaining = if last = 0. then 0. else
    edit_input_idle_ms -. (Ui_services.time_now () -. last) in
  if remaining > 0. then int_of_float (ceil remaining)
  else if structure_pending () || !pending_focus_actions <> []
          || not (Queue.is_empty pending_edit_actions) then 50
  else 0

(* monotone input counter — wall-clock has ms granularity and two rapid
   keys land in the same tick, so input-quiet checks sequence on this *)
let edit_input_seq = ref 0

let note_input () =
  incr edit_input_seq;
  last_edit_input_ms := Ui_services.time_now ()

(* an armed forward-merge plan holds the input seq it armed under; a
   later input supersedes it before the deferred commit fires *)
let merge_plan_seq : int option ref = ref None

let clipboard : Ui_services.block_clipboard option ref = ref None

(* cljs has a single editing block: entering block edit dismisses any
   inline secondary editor (e.g. a property value cell) and vice versa.
   editor_actions binds [close_block_editor] to blur_commit;
   properties_value binds [close_property_editor] to its commit thunk. *)
let close_block_editor : (unit -> unit) ref = ref (fun () -> ())
let close_property_editor : (unit -> unit) ref = ref (fun () -> ())

(* Page titles and graph files own their drafts outside block editing.
   A native close need not send blur to the mounted route editor. *)
let commit_route_draft : (unit -> unit Js.Promise.t) ref =
  ref (fun () -> Js.Promise.resolve ())

let on_window_close ~scope commit =
  commit_route_draft := commit;
  Signal.on_dispose scope (fun () ->
    if !commit_route_draft == commit then
      commit_route_draft := (fun () -> Js.Promise.resolve ()))

(* Owners release block-attached popups after the live buffer is saved. *)
let edit_exit_handlers : (scope:string -> string -> unit) list ref = ref []
let on_edit_exit f = edit_exit_handlers := f :: !edit_exit_handlers
let notify_edit_exit ~scope uuid = List.iter (fun f -> f ~scope uuid) !edit_exit_handlers
let caret_changed : (string -> unit) ref = ref (fun _ -> ())
let edit_markup_changed : (string -> unit) ref = ref (fun _ -> ())

(* A caret-only input measures unchanged text before publication. The web
   flush consumes this exact model identity to avoid measuring it twice. *)
let premeasured_model : Edit_model.t option ref = ref None

(* Virt_list binds this to its item-key scroller — editor_actions pulls
   the editing row back into the virtual window when its editor can't
   mount (the row scrolled out or an insert landed below the edge) *)
let scroll_key_into_view : (string -> unit) ref = ref (fun _ -> ())

(* state transforms deferred until the first block_row mounts the state —
   an empty page mounts no rows, so click-to-add on .block-add-button must
   queue its edit-mode entry here. They fold into [initial] before the
   state is created: a staged Signal.set inside mount would only publish on
   the next stabilize, producing a patch batch out of order *)
let on_init : (t -> t) list ref = ref []

let defer_init f = on_init := f :: !on_init

let ensure (ctx : Lui_ui.ui_context) =
  match !st with
  | Some _ -> ()
  | None ->
      let init =
        List.fold_left (fun acc f -> f acc) initial (List.rev !on_init)
      in
      on_init := [];
      st := Some (Signal.state ctx.ui_scheduler init)

(* the state as a read-only signal for dyn/if_/class_signal consumers *)

(* per-field derived signals, created once alongside the coarse record —
   every mounted row leaves ~15 subscriptions behind, so a bare [S.set]
   dirtied ~1k tasks on large pages (~80ms). Rows subscribe a field
   instead: an [editing] change only runs editing subscribers *)
type collapse_view =
  { cv_collapsed : String_set.t
  ; cv_expanded : String_set.t
  ; cv_collapsed_ui : String_set.t
  ; cv_expanded_ui : String_set.t
  }

let equal_collapse_view a b =
  String_set.equal a.cv_collapsed b.cv_collapsed
  && String_set.equal a.cv_expanded b.cv_expanded
  && String_set.equal a.cv_collapsed_ui b.cv_collapsed_ui
  && String_set.equal a.cv_expanded_ui b.cv_expanded_ui

let title_settings (model : Model.t) =
  let limit = match Wire.get model.graph_config "block/title-max-length" with
    | Some (Wire.Int n) -> n
    | _ -> 10_000 in
  let fold = Wire.get model.graph_config "outliner/block-title-collapse-enabled?"
             = Some (Wire.Bool true) in
  limit, fold

type field_sigs =
  { editing_sig : editing option Signal.signal
  ; editing_target_sig : (string * string) option Signal.signal
  ; selected_sig : String_set.t Signal.signal
  ; selection_sig : (string * String_set.t) Signal.signal
  ; anchor_sig : string option Signal.signal
  ; action_bar_sig : bool Signal.signal
  ; collapse_sig : collapse_view Signal.signal
  ; title_settings_sig : (int * bool) Signal.signal
  ; invalidation_sig : int Signal.signal
  ; drag_sig : drag_preview option Signal.signal
  }

let field_sigs_opt : field_sigs option ref = ref None

let field_sigs () =
  match !field_sigs_opt with
  | Some f -> f
  | None ->
      let s = signal () in
      let f =
        { editing_sig =
            Signal.cutoff equal_editing (Signal.map (fun st -> st.editing) s)
        ; editing_target_sig =
            Signal.cutoff ( = )
              (Signal.map (fun st ->
                Option.map (fun editing -> editing.uuid, editing.scope) st.editing) s)
        ; selected_sig =
            Signal.cutoff String_set.equal
              (Signal.map (fun st -> st.selected) s)
        ; selection_sig =
            Signal.cutoff
              (fun (scope_a, selected_a) (scope_b, selected_b) ->
                scope_a = scope_b && String_set.equal selected_a selected_b)
              (Signal.map (fun st -> st.selection_scope, st.selected) s)
        ; anchor_sig =
            Signal.cutoff ( = ) (Signal.map (fun st -> st.anchor) s)
        ; action_bar_sig =
            Signal.cutoff ( = ) (Signal.map (fun st -> st.action_bar) s)
        ; collapse_sig =
            Signal.cutoff equal_collapse_view
              (Signal.map
                 (fun (st : t) ->
                   { cv_collapsed = st.collapsed
                   ; cv_expanded = st.expanded
                   ; cv_collapsed_ui = st.collapsed_ui
                   ; cv_expanded_ui = st.expanded_ui
                   })
                 s)
        ; title_settings_sig =
            (match !Runtime.model_source with
             | Some source when Signal.signal_owner source == Signal.signal_owner s ->
                 Signal.cutoff ( = ) (Signal.map title_settings source)
             | _ -> Signal.constant (Signal.signal_owner s) (title_settings (Runtime.model ())))
        ; invalidation_sig =
            Signal.cutoff ( = ) (Signal.map (fun st -> st.inv_tick) s)
        ; drag_sig =
            Signal.cutoff ( = ) (Signal.map (fun st -> st.drag) s)
        }
      in
      field_sigs_opt := Some f;
      f

let editing_sig () = (field_sigs ()).editing_sig
let editing_target_sig () = (field_sigs ()).editing_target_sig

let selected_sig () = (field_sigs ()).selected_sig
let selection_sig () = (field_sigs ()).selection_sig
let anchor_sig () = (field_sigs ()).anchor_sig
let action_bar_sig () = (field_sigs ()).action_bar_sig
let collapse_sig () = (field_sigs ()).collapse_sig
let title_settings_sig () = (field_sigs ()).title_settings_sig
let invalidation_sig () = (field_sigs ()).invalidation_sig
let drag_sig () = (field_sigs ()).drag_sig

(* Render_inline cache invalidation dirtied painted rows' ref gens —
   fold a tick into the state so row invalidation signals emit on the
   next flush. Silent: the caller's update flow already flushes *)
let bump_invalidation () =
  match !st with
  | Some st -> Signal.update st (fun s -> { s with inv_tick = s.inv_tick + 1 })
  | None -> ()

(* Membership is shared by UUID, but explicit embed selections also
   identify a placement. Forget that placement as soon as it is deselected. *)
let update_selection f (before : t) =
  let after = f before in
  let after =
    if after.anchor = before.anchor && after.selection_scope = before.selection_scope
       && after.selected == before.selected then after
    else {after with anchor_owner = None} in
  if Hosts.is_empty after.selected_hosts || after.selected == before.selected then after
  else {after with selected_hosts = Hosts.filter (fun uuid _ ->
    String_set.mem uuid after.selected) after.selected_hosts}

let set f =
  Signal.update (state ()) (update_selection f);
  Ui_services.request_flush ()
let set_silent f = Signal.update (state ()) (update_selection f)

(* The fixed endpoint and the structural target can be different occurrences
   of one UUID. A new selection drops the old endpoint unless explicitly kept. *)
let set_with_anchor_owner owner f =
  Signal.update (state ()) (fun before ->
    let after = update_selection f before in
    {after with anchor_owner = if after.anchor = None then None else owner});
  Ui_services.request_flush ()

(* reads fall back to `initial` before the first editor mounts — e.g. on
   an empty page only the title editor exists, but renderers still query
   selection/editing state *)
let read () =
  match !st with Some s -> Runtime.signal_get s | None -> initial

(* imperative access to the in-flight drag — set only on target/zone
   transitions, never per mousemove *)
let drag () = (read ()).drag
let set_drag v = set (fun st -> { st with drag = v })

(* imperative readers get the pending (not-yet-published) value:
   Signal.update composes onto it, so a published snapshot can lag the
   edit buffer by several keystrokes during a remount window — caret
   math and mount renders must see the latest *)
let editing () =
  match !st with
  | Some s -> (
      match (Signal.state_pending s) with
      | Some v -> v.editing
      | None -> (read ()).editing)
  | None -> initial.editing

let editing_uuid () =
  match editing () with Some e -> Some e.uuid | None -> None

(* A non-selecting edit exit is often the first half of opening an overlay:
   the pointer focus moves to its trigger before the dialog layer mounts.
   Keep that logical session until the next exit boundary chooses either a
   selection or another non-selecting edit exit. This is the full-session
   counterpart of Editor_actions.last_edit_uuid. *)
let last_exited_editing : editing option ref = ref None

let note_exited_editing e = last_exited_editing := Some e
let clear_exited_editing () = last_exited_editing := None
let exited_editing () = !last_exited_editing

let selection_state () = if ready () then value () else initial
let selection_snapshot () =
  let st = selection_state () in
  if String_set.is_empty st.selected && st.selected_footer = None then None
  else
    Some
      { snapshot_selected = st.selected
      ; snapshot_hosts = st.selected_hosts
      ; snapshot_scope = st.selection_scope
      ; snapshot_footer = st.selected_footer
      ; snapshot_anchor = st.anchor
      ; snapshot_anchor_owner = st.anchor_owner
      ; snapshot_action_bar = st.action_bar
      }
let selected () = (selection_state ()).selected
let selection_scope () = (selection_state ()).selection_scope
let interaction_scope () =
  match editing () with Some e -> e.scope | None -> selection_scope ()
let is_selected uuid = String_set.mem uuid (selected ())
(* Like master, a range that includes both a source and an embed acts on
   the first embed. A source outside the range cannot supply an owner. *)
let add_selection_row (ids, hosts) (uuid, owner) =
  let hosts = match Hosts.find_opt uuid hosts with
    | Some (host, _) when host <> uuid -> hosts
    | _ -> Hosts.add uuid owner hosts in
  String_set.add uuid ids, hosts

let collapsed () = (read ()).collapsed
let is_collapsed uuid = String_set.mem uuid (collapsed ())
let is_expanded uuid = String_set.mem uuid (read ()).expanded

type block_source_kind = Outliner | Journal_list | Field_editor

type block_source =
  { source_scope : string
  ; source_kind : block_source_kind
  ; source_blocks : unit -> Model.block list
  ; focused_root : string option
  ; publish_blocks : (Model.block list -> unit) option
  ; source_page_is_library : bool
  ; sync_committed_titles : bool
  }

let extra_sources : block_source list ref = ref []

let make_block_source ~scope ~kind ?focused_root ?publish_blocks
    ?(page_is_library = false) ?(sync_committed_titles = false) source_blocks =
  { source_scope = scope; source_kind = kind; source_blocks;
    focused_root; publish_blocks; source_page_is_library = page_is_library;
    sync_committed_titles }

let add_block_source ~scope ~kind ?focused_root ?publish_blocks
    ?page_is_library ?sync_committed_titles source_blocks =
  extra_sources := make_block_source ~scope ~kind ?focused_root
      ?publish_blocks ?page_is_library ?sync_committed_titles source_blocks
    :: !extra_sources

let block_source scope =
  List.find_opt (fun source -> source.source_scope = scope) !extra_sources

let rec selection_owner_scope scope =
  match block_source scope with
  | Some source -> (match source.source_blocks () with
      | {Model.block_original = Some (_, owner); _} :: _ ->
          (* Static list rows project their root embed in the same scope that
             owns the host row. That self-reference is the fixed point, not a
             recursive owner chain. *)
          if owner = scope then scope else selection_owner_scope owner
      | _ -> scope)
  | None -> scope

(* The panes of a split. Each one is a separate place to work, even when
   two of them show the same blocks. *)
let pane_scope_prefix = "pane-"
let is_pane_scope scope = String.starts_with ~prefix:pane_scope_prefix scope

(* The scope of the pane with focus, installed by the layout. *)
let focused_pane_scope : (unit -> string option) ref = ref (fun () -> None)

(* Embeds of a block follow its selection. Another pane does not. *)
let is_selected_in_view ~scope uuid (selection, selected) =
  String_set.mem uuid selected
  && (scope = selection
      ||
      let view = selection_owner_scope scope and owner = selection_owner_scope selection in
      let surface scope = scope = "main" || is_pane_scope scope
        || String.starts_with ~prefix:"zoom-" scope in
      view = owner || not (surface view && surface owner)
      || not (is_pane_scope view || is_pane_scope owner))

(* The first line of a block. Rows of two panes can share an id, so rows in
   a pane carry a second one. *)
let row_id ~scope uuid =
  if is_pane_scope scope then scope ^ "-ls-block-" ^ uuid else "ls-block-" ^ uuid

(* per-scope collapse: cljs scopes UI collapse overrides by container
   (the same block can render collapsed in the page but expanded as a
   sidebar/zoom root); "scope\x00uuid" keys the override sets *)
let collapse_key scope uuid = selection_owner_scope scope ^ "\x00" ^ uuid
let occurrence_collapse_key scope uuid = "occurrence:" ^ scope ^ "\x00" ^ uuid

let occurrence_collapse_keys scope uuid =
  let owner = selection_owner_scope scope in
  List.filter_map (fun source ->
    if selection_owner_scope source.source_scope = owner
    then Some (occurrence_collapse_key source.source_scope uuid) else None) !extra_sources

let scoped_collapse ~scope uuid ~expanded_ui ~collapsed_ui =
  let has_expanded = not (String_set.is_empty expanded_ui) in
  if not has_expanded && String_set.is_empty collapsed_ui then None
  else
    let owner_key = collapse_key scope uuid in
    if has_expanded
       && (String_set.mem owner_key expanded_ui
           || String_set.mem (occurrence_collapse_key scope uuid) expanded_ui) then Some false
    else if String_set.mem owner_key collapsed_ui then Some true
    else None

(* cljs get-block-collapsed: the per-scope UI override wins, then the
   global expanded override, then the persisted :block/collapsed? datom *)
let collapsed_in ~scope (st : t) uuid =
  match scoped_collapse ~scope uuid ~expanded_ui:st.expanded_ui ~collapsed_ui:st.collapsed_ui with
  | Some value -> value
  | None -> not (String_set.mem uuid st.expanded) && String_set.mem uuid st.collapsed

let is_collapsed_in ?(scope = "main") uuid = collapsed_in ~scope (read ()) uuid

let collapsed_ui_transform ~scope uuid v (st : t) =
  let k = collapse_key scope uuid in
  let expanded_ui = List.fold_left (fun expanded key -> String_set.remove key expanded)
      st.expanded_ui (occurrence_collapse_keys scope uuid) in
  { st with
    collapsed_ui =
      (if v then String_set.add k st.collapsed_ui
       else String_set.remove k st.collapsed_ui)
  ; expanded_ui =
      (if v then String_set.remove k expanded_ui
       else String_set.add k expanded_ui)
  }

let expand_occurrence_transform ~scope uuid (st : t) =
  {st with expanded_ui = String_set.add (occurrence_collapse_key scope uuid) st.expanded_ui}

let set_collapsed ?(scope = "main") uuid v =
  if ready () then set (collapsed_ui_transform ~scope uuid v)
  else defer_init (collapsed_ui_transform ~scope uuid v)

(* A page that becomes a pane mounts again. For that moment its content may
   continue from what was on screen. *)
let became_pane = ref neg_infinity
let becoming_pane () = Ui_services.time_now () -. !became_pane < 1000.

let copy_collapse ~from ~into =
  became_pane := Ui_services.time_now ();
  let translate = List.map (fun key -> key from "", key into "")
      [ collapse_key; occurrence_collapse_key ] in
  let copy keys = String_set.fold (fun key keys ->
    List.fold_left (fun keys (prefix, target) ->
      if String.starts_with ~prefix key then
        String_set.add (target ^ String.sub key (String.length prefix)
          (String.length key - String.length prefix)) keys
      else keys) keys translate) keys keys in
  if ready () then
    set_silent (fun st -> { st with collapsed_ui = copy st.collapsed_ui;
                                    expanded_ui = copy st.expanded_ui })

let clear_collapse_scope ?(descendants=false) ~scope () =
  let prefixes = collapse_key scope "" :: occurrence_collapse_keys scope ""
    @ (if descendants then [scope ^ ":"; "occurrence:" ^ scope ^ ":"] else []) in
  let has_prefix s =
    List.exists (fun prefix ->
    String.length s >= String.length prefix
    && String.sub s 0 (String.length prefix) = prefix) prefixes
  in
  if ready () && selection_owner_scope scope = scope then
    set_silent (fun st ->
        { st with
          collapsed_ui = String_set.filter (fun key -> not (has_prefix key)) st.collapsed_ui
        ; expanded_ui = String_set.filter (fun key -> not (has_prefix key)) st.expanded_ui
        })

(* cljs block.cljs mounts a container's root block with
   set-collapsed-block! false — a zoomed/sidebar root always shows its
   children there even when the db datom is collapsed *)
let expand_root ~scope uuid = set_collapsed ~scope uuid false

(* render-time collapse: scoped overrides first, then persisted flag ||
   view default, minus the explicit user-expand override *)
let effective_collapse ~scope uuid default ~expanded ~collapsed ~expanded_ui ~collapsed_ui =
  if String_set.mem uuid expanded then false
  else match scoped_collapse ~scope uuid ~expanded_ui ~collapsed_ui with
    | Some value -> value
    | None -> default || String_set.mem uuid collapsed

let effective_collapsed_in ~scope uuid default (st : t) =
  effective_collapse ~scope uuid default ~expanded:st.expanded ~collapsed:st.collapsed
    ~expanded_ui:st.expanded_ui ~collapsed_ui:st.collapsed_ui

let effective_collapsed_in_view ~scope uuid default (v : collapse_view) =
  effective_collapse ~scope uuid default ~expanded:v.cv_expanded ~collapsed:v.cv_collapsed
    ~expanded_ui:v.cv_expanded_ui ~collapsed_ui:v.cv_collapsed_ui

let effective_collapsed ?(scope = "main") (b : Model.block) =
  match b.Model.block_uuid with
  | None -> false
  | Some u ->
      effective_collapsed_in ~scope u b.Model.block_default_collapsed
        (read ())
let anchor () = (selection_state ()).anchor
let selection_active () =
  let state = selection_state () in
  state.selected_footer <> None || not (String_set.is_empty state.selected)

(* Master :editor/start-pos — armed by arrow movement and cleared after
   outliner txs / exit. Without a recorded movement the pre-mutation
   model already has the insertion point, including after autosave. *)
let editor_start_pos : int option ref = ref None

let clear_editor_start_pos () = editor_start_pos := None

let note_editor_start_pos_from_arrow pos = editor_start_pos := Some pos

(* History cursors travel with their transaction, including the editing scope
   and selection. The worker keeps the before/after pair opaque. Master's
   get-editor-info shape uses start-pos/end-pos; caret remains for LUI
   callers that still read it. *)
let history_editing (e : editing) =
  let end_pos = e.model.Edit_model.caret in
  Wire.Map
    [ Wire.Keyword "block-uuid", Wire.Uuid e.uuid
    ; Wire.Keyword "scope", Wire.String e.scope
    ; Wire.Keyword "start-pos",
        Wire.Int (Option.value !editor_start_pos ~default:end_pos)
    ; Wire.Keyword "end-pos", Wire.Int end_pos
    ; Wire.Keyword "caret", Wire.Int end_pos
    ; Wire.Keyword "anchor",
        (match e.model.Edit_model.anchor with Some a -> Wire.Int a | None -> Wire.Nil)
    ]

let history_cursor ?scope () =
  match editing () with
  | Some e when not (is_draft e) ->
      history_editing (match scope with None -> e | Some scope -> {e with scope})
  | _ ->
      let st = selection_state () in
      let hosts = match scope with
        | Some destination when destination <> st.selection_scope -> []
        | _ -> Hosts.bindings st.selected_hosts in
      Wire.Map
      [ Wire.Keyword "scope", Wire.String (Option.value scope ~default:st.selection_scope)
      ; Wire.Keyword "selected-blocks", Wire.List
          (List.map (fun u -> Wire.Uuid u) (String_set.elements st.selected))
      ; Wire.Keyword "selected-hosts", Wire.List
          (List.map (fun (uuid, (host, owner)) ->
             Wire.Map
               [ Wire.Keyword "block/uuid", Wire.Uuid uuid
               ; Wire.Keyword "host/uuid", Wire.Uuid host
               ; Wire.Keyword "scope", Wire.String owner ])
             hosts)
      ; Wire.Keyword "selection-anchor",
          (match st.anchor with Some u -> Wire.Uuid u | None -> Wire.Nil)
      ]

(* Captured before an unmatched keydown or source mutation and consumed by
   the next outliner op (matching master's :editor/start-pos lifecycle). *)
let history_input_before : Wire.t option ref = ref None

let history_cursor_matches_editing (e : editing) cursor =
  Wire.map_get_uuid cursor "block-uuid" = Some e.uuid
  && Wire.map_get_string cursor "scope" = Some e.scope

let record_history_start ?(force = false) (e : editing) =
  if not (is_draft e) then
    let valid =
      match !history_input_before with
      | Some prev -> history_cursor_matches_editing e prev
      | None -> false
    in
    if force || not valid then
      history_input_before := Some (history_editing e)

let consume_history_before_editing (e : editing) =
  let before =
    match !history_input_before with
    | Some prev when not (is_draft e) && history_cursor_matches_editing e prev ->
        prev
    | _ -> history_editing e
  in
  history_input_before := None;
  before

let consume_history_before () =
  let current = history_cursor () in
  let before =
    match !history_input_before, editing () with
    | Some prev, Some e when not (is_draft e) && history_cursor_matches_editing e prev ->
        prev
    | _ -> current
  in
  history_input_before := None;
  before, current
let restore_history : (Wire.t -> unit Js.Promise.t) ref =
  ref (fun _ -> Js.Promise.resolve ())

(* -- model helpers over (Runtime.model ()).Model.route_page -- *)

let page_blocks () =
  match (Runtime.model ()).Model.route_page with
  | Some p -> p.Model.page_blocks
  | None ->
      (* journals view renders every journal item's blocks in the same
         page flow *)
      List.concat_map (fun (p : Model.page) -> p.Model.page_blocks)
        (Runtime.model ()).Model.journals

(* blocks a row actually displays: a :block/link (embed) block renders the
   linked page's fetched blocks in place of its own children — so lookups
   and visible order must consult block_embed_children for them *)
let children_of (b : Model.block) =
  let kids =
    match b.Model.block_original, b.Model.block_link with
    | Some _, _ -> b.Model.block_children
    | None, Some _ -> b.Model.block_embed_children
    | None, None -> b.Model.block_children
  in
  (* whiteboard cover assets are sync-only children — the preview already
     renders the cover image inside the parent block, so the child itself
     must never surface in the outline *)
  match b.Model.block_cover with
  | Some cover ->
      List.filter (fun (c : Model.block) -> c.Model.block_uuid <> Some cover) kids
  | None -> kids

let has_query_body (b : Model.block) =
  List.mem "logseq.class/Query" b.block_tag_idents
  || List.mem "logseq.class/Cards" b.block_tag_idents

let can_fold_title (b : Model.block) =
  let title = b.block_title in
  String.contains title '\n' && snd (title_settings (Runtime.model ()))
  && not (b.block_is_query || has_query_body b)
  && b.block_display_type <> Some "code" && b.block_display_type <> Some "math"
  && Str_util.source_fence_at title 0 = None
  && not (String.starts_with ~prefix:"> " title || String.starts_with ~prefix:"|" title)
  && not (Str_util.contains_ci title "{{query" || Str_util.contains_ci title "#+begin_query")

let can_fold_block b =
  children_of b <> [] || b.Model.block_db_collapsable || has_query_body b || can_fold_title b

let rendered_block ~scope (b : Model.block) =
  match b.block_link, b.block_embed_children with
  | Some _, [target] ->
      {target with Model.block_original = Some (Option.get b.block_uuid, scope);
        block_order_list = b.block_order_list;
        block_order_index = b.block_order_index;
        block_order_marker = b.block_order_marker;
        block_default_collapsed = false}
  | Some _, [] -> {b with Model.block_original = Some (Option.get b.block_uuid, scope)}
  | Some _, _ -> invalid_arg "Expected one linked embed root"
  | None, _ -> b

(* Static rows do not re-run children_of for every descendant, so project
   nested embeds recursively before handing a snapshot tree to them. *)
let rec rendered_block_tree ~scope (b : Model.block) =
  let b = rendered_block ~scope b in
  let children = List.map (rendered_block_tree ~scope) b.Model.block_children in
  if List.for_all2 ( == ) children b.block_children then b
  else { b with block_children = children }

let static_row_scope ~scope ~nested (b : Model.block) =
  match b.block_original with
  | Some (host, _) when nested -> scope ^ ":embed:" ^ host
  | _ -> scope

let rec find_in_tree ~projection blocks uuid =
  match blocks with
  | [] -> None
  | b :: rest -> (
      if Model.block_has_uuid uuid b then Some b
      else match projection, b.block_original, b.block_embed_children with
        | Some scope, None, [target] when b.block_link <> None && Model.block_has_uuid uuid target ->
            Some (rendered_block ~scope b)
        | _ ->
            match find_in_tree ~projection (children_of b) uuid with
            | Some _ as r -> r
            | None -> find_in_tree ~projection rest uuid)

let find_in blocks uuid = find_in_tree ~projection:None blocks uuid

(* Field sources support editing lookup but do not own an outliner
   presentation. The distinction is explicit at each registration. *)
let clear_occurrence_expansion ~scope =
  let prefix = occurrence_collapse_key scope "" in
  if ready () then set_silent (fun st -> {st with expanded_ui = String_set.filter (fun key ->
    String.length key < String.length prefix
    || String.sub key 0 (String.length prefix) <> prefix) st.expanded_ui})

let remove_block_source ~scope =
  extra_sources := List.filter (fun source -> source.source_scope <> scope) !extra_sources;
  clear_occurrence_expansion ~scope

let register_block_source ~scope ~kind ?focused_root ?publish_blocks
    ?page_is_library ?sync_committed_titles source =
  add_block_source ~scope ~kind ?focused_root ?publish_blocks
    ?page_is_library ?sync_committed_titles source;
  fun () ->
    extra_sources := List.filter (fun entry ->
      entry.source_scope <> scope || entry.source_blocks != source) !extra_sources;
    if Option.is_none (block_source scope) then clear_occurrence_expansion ~scope

let is_page_scope scope =
  let page_scope =
    match Runtime.route () with
    | Model.Block_zoom uuid -> "zoom-" ^ uuid
    | _ -> "main"
  in
  scope = "main" || scope = page_scope

let journals_in_scope scope =
  if Option.exists (fun source -> source.source_kind = Journal_list) (block_source scope)
  then Some (Runtime.model ()).Model.journals
  else if is_page_scope scope then
    let model = Runtime.model () in
    match model.Model.route_page with
    | Some _ -> None
    | None -> Some model.journals
  else None

let builtin_blocks_in_scope scope =
  if is_page_scope scope then Some (page_blocks ())
  else match scope with
    | "quick-add" -> Some (Quick_add_state.value ()).Quick_add_state.blocks
    | _ -> None

let shows_journals () =
  List.exists (fun source -> source.source_kind = Journal_list) !extra_sources

let blocks_in_scope scope =
  match builtin_blocks_in_scope scope with
  | Some blocks -> blocks
  | None ->
      match List.find_opt (fun source -> source.source_scope = scope) !extra_sources with
      | Some source -> source.source_blocks ()
      | None -> []

let outliner_blocks_in_scope scope =
  match builtin_blocks_in_scope scope with
  | Some _ as blocks -> blocks
  | None ->
      match block_source scope with
      | Some { source_kind = (Outliner | Journal_list); source_blocks; _ } -> Some (source_blocks ())
      | Some { source_kind = Field_editor; _ } | None -> None

(* A focused view owns just its root. A sibling inserted from another
   view belongs to the containing page, outside this projection. *)
let project_outline root blocks =
  match root with
  | None -> blocks
  | Some uuid -> Option.to_list (find_in blocks uuid)

let iter_writable_outlines f =
  List.iter (function
    | {source_kind = Outliner; publish_blocks = Some publish; source_blocks;
       focused_root; _} -> f focused_root (source_blocks ()) publish
    | _ -> ()) !extra_sources

let rec owner_in_scope ~project ~scope uuid =
  let find_owner = find_in_tree ~projection:(if project then Some scope else None) in
  let found = match journals_in_scope scope with
    | Some journals ->
        List.find_map (fun page -> find_owner page.Model.page_blocks uuid) journals
    | None -> Option.bind (outliner_blocks_in_scope scope) (fun blocks -> find_owner blocks uuid)
  in
  match found with
  | Some {Model.block_original = Some original; _} -> original
  | None ->
      let owner = selection_owner_scope scope in
      if owner = scope then uuid, scope else owner_in_scope ~project ~scope:owner uuid
  | Some _ -> uuid, scope

let original_owner_in_scope = owner_in_scope ~project:false
let original_uuid_in_scope ~scope uuid = fst (original_owner_in_scope ~scope uuid)

let selected_owner_in_scope ~scope uuid =
  let st = selection_state () in
  if scope <> st.selection_scope || not (String_set.mem uuid st.selected) then
    original_owner_in_scope ~scope uuid
  else match Hosts.find_opt uuid st.selected_hosts with
    | Some owner -> owner
    | None ->
        (* The anchor already has an exact editing or navigation scope.
           Only intermediate range members need the outline projection. *)
        owner_in_scope ~project:(st.anchor <> Some uuid) ~scope uuid

let range_anchor_owner ~scope uuid =
  let st = selection_state () in
  match st.anchor, st.anchor_owner, st.editing with
  | Some anchor, Some owner, _ when anchor = uuid && scope = st.selection_scope -> owner
  | None, _, Some e when e.uuid = uuid -> original_owner_in_scope ~scope:e.scope uuid
  | _ -> selected_owner_in_scope ~scope uuid

(* Every mounted embedded root owns a narrow editing scope. Selection keeps
   the surrounding outline scope for navigation, so editing must rediscover
   the exact mounted occurrence from its structural host. *)
let embedded_occurrence_scope ~owner ~host uuid =
  List.find_map (fun source ->
    if selection_owner_scope source.source_scope <> owner then None
    else
      match source.source_blocks () with
      | root :: _
        when Model.block_has_uuid uuid root
          && (match root.Model.block_original with
              | Some (original, _) -> original = host
              | None -> false) ->
          Some source.source_scope
      | _ -> None) !extra_sources

let local_asset_file uuid (b : Model.block) =
  match b.block_asset_type, b.block_asset_url with
  | Some ext, (None | Some "") when ext <> "" -> Some (uuid ^ "." ^ ext)
  | _ -> None

let find uuid =
  let model = Runtime.model () in
  let in_page page = find_in page.Model.page_blocks uuid in
  match (match model.Model.route_page with
    | Some page -> in_page page
    | None -> List.find_map in_page model.Model.journals) with
  | Some _ as r -> r
  | None ->
      let rec go = function
        | [] -> None
        | source :: fs -> (
            match find_in (source.source_blocks ()) uuid with Some _ as r -> r | None -> go fs)
      in
      go !extra_sources
      |> (fun r ->
           match r with
           | Some _ -> r
           | None ->
               (* quick-add dialog blocks live outside the current page
                  tree *)
               find_in (Quick_add_state.value ()).Quick_add_state.blocks
                 uuid)

let markup_of_display_type = function
  | Some ("code" | "math") -> false
  | _ -> true

let edit_markup_for_uuid uuid =
  match find uuid with
  | Some b -> markup_of_display_type b.Model.block_display_type
  | None -> true

let edit_markup_watch :
    (Model.t Signal.signal * Signal.subscription) option ref =
  ref None

let quick_edit_markup_watch :
    (Quick_add_state.t Signal.signal * Signal.subscription) option ref =
  ref None

let sync_edit_markup () =
  if ready () then
    match (value ()).editing with
    | Some e ->
        let markup =
          match find e.uuid with
          | Some b -> markup_of_display_type b.Model.block_display_type
          | None -> e.model.Edit_model.markup
        in
        if e.model.Edit_model.markup <> markup then begin
          set (fun st ->
              match st.editing with
              | Some current when current.uuid = e.uuid && current.epoch == e.epoch ->
                  let model = Edit_model.set_markup current.model markup in
                  if model == current.model then st
                  else { st with editing = Some (with_model current model) }
              | _ -> st);
          !edit_markup_changed e.uuid
        end
    | None -> ()

let watch_edit_markup_source source =
  Signal.subscribe ~emit_initial:false source (fun _ ->
      (* Model observers run while the graph is settling. Queue the
         editor rebuild as an effect for the next stabilization round. *)
      Signal.enqueue_effect (Signal.signal_owner source) sync_edit_markup)

let install_quick_edit_markup_watch () =
  if Quick_add_state.ready () then
    let source = Quick_add_state.signal () in
    match !quick_edit_markup_watch with
    | Some (current, _) when current == source -> ()
    | previous ->
        Option.iter (fun (_, sub) -> Signal.dispose_subscription sub) previous;
        quick_edit_markup_watch := Some (source, watch_edit_markup_source source)

let install_edit_markup_watch () =
  (* Standalone Quick Capture has no underlying route reload; its block
     tree publishes only through Quick_add_state. *)
  install_quick_edit_markup_watch ();
  match !Runtime.model_source with
  | None -> ()
  | Some source -> (
      match !edit_markup_watch with
      | Some (current, _) when current == source -> ()
      | previous ->
          Option.iter (fun (_, sub) -> Signal.dispose_subscription sub) previous;
          edit_markup_watch := Some (source, watch_edit_markup_source source))

let mk_editing ?(caret = 0) ?(submit_on_enter = false) ?reopen ?(owner = Persisted)
    ?(selection_return = None) ~uuid ~buffer ~scope ~base () =
  install_edit_markup_watch ();
  Editor_sink.invalidate uuid;
  let model =
    Edit_model.select
      (Edit_model.create ~markup:(edit_markup_for_uuid uuid) ~units:edit_units buffer)
      ~anchor:caret ~focus:caret
  in
  { uuid; buffer; scope; base; model; submit_on_enter; reopen; owner; selection_return
  ; epoch = ref 0 }

(* One subscription per editor. A keystroke only visits mounted copies of
   the edited UUID. The editor itself receives a stable focus flag, while
   other occurrences receive the new title. *)
type occurrence_registry =
  { source : editing option Signal.signal
  ; listeners : (string, (unit -> unit) list) Hashtbl.t
  ; subscription : Signal.subscription
  }

let occurrence_registries : occurrence_registry list ref = ref []

let notify_occurrences listeners uuid =
  Option.iter (List.iter (fun update -> update ())) (Hashtbl.find_opt listeners uuid)

let occurrence_registry () =
  let source = editing_sig () in
  match List.find_opt (fun r -> r.source == source) !occurrence_registries with
  | Some registry -> registry
  | None ->
      let listeners = Hashtbl.create 64 in
      let previous = ref (Signal.get source) in
      let subscription = Signal.subscribe ~emit_initial:false source (fun next ->
        let last = !previous in
        previous := next;
        match last, next with
        | Some old, Some current when old.uuid = current.uuid ->
            if old.scope <> current.scope || old.buffer <> current.buffer then
              notify_occurrences listeners current.uuid
        | _ ->
            Option.iter (fun e -> notify_occurrences listeners e.uuid) last;
            Option.iter (fun e -> notify_occurrences listeners e.uuid) next) in
      let registry = {source; listeners; subscription} in
      occurrence_registries := registry :: !occurrence_registries;
      registry

let set_standalone_editor next =
  let previous = !standalone_editor in
  standalone_editor := next;
  let notify (uuid, _) =
    List.iter (fun r -> notify_occurrences r.listeners uuid) !occurrence_registries
  in
  if Option.map fst previous <> Option.map fst next then Option.iter notify previous;
  if previous <> next then Option.iter notify next

let observe_occurrence (ctx : Lui_ui.ui_context) uuid read =
  ensure ctx;
  let registry = occurrence_registry () in
  let listeners = registry.listeners in
  let value = Signal.state ctx.ui_scheduler (read ()) in
  let update () =
    let next = read () in
    if Runtime.signal_get value <> next then Signal.set value next
  in
  let callbacks () = Option.value (Hashtbl.find_opt listeners uuid) ~default:[] in
  Hashtbl.replace listeners uuid (update :: callbacks ());
  Signal.on_dispose ctx.ui_scope (fun () ->
    (match List.filter (fun f -> f != update) (callbacks ()) with
     | [] -> Hashtbl.remove listeners uuid
     | rest -> Hashtbl.replace listeners uuid rest);
    Signal.dispose_signal (Signal.value value);
    if Hashtbl.length listeners = 0 then begin
      Signal.dispose_subscription registry.subscription;
      occurrence_registries := List.filter (fun r -> r != registry) !occurrence_registries
    end);
  Signal.value value

(* Autocomplete knows the selected class before the transaction returns.
   Keep previews out of the document and retire each request independently. *)
let pending_tags = ref []

let preview_tag ~repo ~uuid ~id ~title =
  let request = repo, uuid, id, title in
  let publish tags =
    pending_tags := tags;
    List.iter (fun r -> notify_occurrences r.listeners uuid) !occurrence_registries;
    Runtime.flush ()
  in
  publish (request :: !pending_tags);
  fun () -> publish (List.filter (fun tag -> tag != request) !pending_tags)

let pending_tags_for uuid =
  List.fold_left (fun tags (repo, owner, id, title) ->
    if owner = uuid && repo = Runtime.repo () && not (List.mem_assoc id tags)
    then (id, title) :: tags else tags) [] !pending_tags

let pending_tags_signal ctx uuid =
  observe_occurrence ctx uuid (fun () -> pending_tags_for uuid)

let editing_occurrence ctx ~scope uuid =
  observe_occurrence ctx uuid (fun () ->
    Option.exists (fun e -> e.uuid = uuid && e.scope = scope) (editing ()))

let live_title ?scope uuid =
  match editing (), !standalone_editor with
  | Some e, _ when e.uuid = uuid && scope <> Some e.scope -> Some e.buffer
  | _, Some (id, title) when id = uuid -> Some title
  | _ -> None

let mirror_occurrence ctx ?scope uuid =
  observe_occurrence ctx uuid (fun () -> live_title ?scope uuid)

(* committed edit buffers, applied to rendered titles immediately — the
   page model only catches up once the worker transact+refresh lands, and
   a stale paint between the two shows a blank/reverted title *)
type title_override =
  { displayed : string
  ; revision : int option
  ; stored : string option
  }

let display_overrides : (string, title_override) Hashtbl.t = Hashtbl.create 8

(* Field editors and query rows can outlive their worker snapshot.
   Index callbacks by block so a commit only touches its mounted copies. *)
let committed_title_listeners : (string, (string -> unit) list) Hashtbl.t = Hashtbl.create 32

let title_listeners uuid =
  Option.value (Hashtbl.find_opt committed_title_listeners uuid) ~default:[]

let on_committed_title uuid f =
  Hashtbl.replace committed_title_listeners uuid (f :: title_listeners uuid);
  fun () ->
    match List.filter (fun other -> other != f) (title_listeners uuid) with
    | [] -> Hashtbl.remove committed_title_listeners uuid
    | remaining -> Hashtbl.replace committed_title_listeners uuid remaining

let rec replace_block_title uuid title (b : Model.block) =
  let children = replace_block_titles uuid title b.Model.block_children in
  let embeds = replace_block_titles uuid title b.Model.block_embed_children in
  let self = Model.block_has_uuid uuid b && b.Model.block_title <> title in
  if self || children != b.Model.block_children || embeds != b.Model.block_embed_children then
    { b with Model.block_title = (if self then title else b.Model.block_title)
           ; block_children = children
           ; block_embed_children = embeds }
  else b

and replace_block_titles uuid title blocks =
  let rec go acc changed = function
    | [] -> if changed then List.rev acc else blocks
    | b :: rest ->
        let next = replace_block_title uuid title b in
        go (next :: acc) (changed || next != b) rest
  in
  go [] false blocks

let notify_committed_title uuid title =
  List.iter (fun f -> f title) (title_listeners uuid);
  (* Extra-page outliners (preview, sidebar) keep their own trees. A page
     refresh only reloads the current route, so those sources opt into a
     title patch before display overrides drop. Per-row snapshots such as
     linked references keep their mount and paint via snapshot_mirror. *)
  List.iter (function
    | { source_kind = Outliner; sync_committed_titles = true
      ; publish_blocks = Some publish; source_blocks; _ } ->
        let blocks = source_blocks () in
        let next = replace_block_titles uuid title blocks in
        if next != blocks then publish next
    | _ -> ()) !extra_sources

(* Keep the accepted title until this particular snapshot is replaced.
   The page can acknowledge a save before the query has fetched its rows. *)
let snapshot_mirror (ctx : Lui_ui.ui_context) ~scope uuid =
  let committed = Signal.state ctx.ui_scheduler None in
  Signal.on_dispose ctx.ui_scope (on_committed_title uuid (fun title ->
    Signal.set committed (Some title)));
  Signal.own_signal ctx.ui_scope (Signal.map2 (fun live saved ->
    match live with Some _ -> live | None -> saved)
    (mirror_occurrence ctx ~scope uuid) (Signal.value committed))

let override_title ?revision uuid title =
  Hashtbl.replace display_overrides uuid { displayed = title; revision; stored = None };
  notify_committed_title uuid title

let retire_title_override uuid title =
  match Hashtbl.find_opt display_overrides uuid with
  | Some { displayed; revision = None; _ } when displayed = title ->
      Hashtbl.remove display_overrides uuid;
      List.iter (fun r -> notify_occurrences r.listeners uuid) !occurrence_registries
  | _ -> ()

let settle_title_override uuid ~revision ~displayed ~stored =
  match Hashtbl.find_opt display_overrides uuid with
  | Some { revision = Some owner; _ } when owner <= revision ->
      if Option.exists (fun b -> b.Model.block_title = stored) (find uuid) then
        Hashtbl.remove display_overrides uuid
      else Hashtbl.replace display_overrides uuid { displayed; revision = Some revision; stored = Some stored }
  | _ -> ()

let unsaved_title_override uuid title =
  match Hashtbl.find_opt display_overrides uuid with
  | Some { displayed; revision = Some _; stored = None } -> displayed = title
  | _ -> false

let title_for uuid fallback =
  Option.fold ~none:fallback ~some:(fun value -> value.displayed)
    (Hashtbl.find_opt display_overrides uuid)

let title_too_long uuid (block : Model.block) =
  let title = title_for uuid block.block_title in
  let limit, _ = title_settings (Runtime.model ()) in
  block.block_display_type <> Some "code"
  && String.length title > limit && Ui_text.utf16_length title > limit

let title_signal (ctx : Lui_ui.ui_context) uuid title =
  match uuid with
  | None -> Signal.constant ctx.ui_scheduler title
  | Some id ->
      observe_occurrence ctx id (fun () ->
        match live_title id with
        | Some live -> live
        | None -> title_for id title)

let clear_overrides ?through () =
  match through with
  | None -> Hashtbl.reset display_overrides
  | Some revision ->
      Hashtbl.filter_map_inplace (fun _ override ->
          match override.revision with
          | Some owner when owner > revision -> Some override
          | _ -> None)
        display_overrides

(* Text submissions own their preview until their specific stored title
   is visible. Earlier deltas can touch the same block during a later edit. *)
let prune_overrides touched =
  let dead u override =
    match override.revision with
    | Some _ ->
        Option.exists (fun title ->
          Option.exists (fun b -> b.Model.block_title = title) (find u)) override.stored
    | None ->
        List.mem u touched ||
        Option.fold ~none:true ~some:(fun b -> b.Model.block_title = override.displayed) (find u)
  in
  Hashtbl.fold
    (fun u t acc -> if dead u t then u :: acc else acc)
    display_overrides []
  |> List.iter (Hashtbl.remove display_overrides)

(* CodeMirror buffer/focus providers for code-fence blocks, wired by
   Code_mirror.install — refs so Editor_actions needs no CM module dep *)
let code_buffer_of : (string -> string option) ref = ref (fun _ -> None)

let code_focus : (caret:int -> string -> bool) ref =
  ref (fun ~caret:_ _ -> false)

(* Live CodeMirror instance presence for a block uuid — decides the
   raw-mode reenter on Escape. Wired per-platform by Code_mirror.install. *)
let code_instance_live : (string -> bool) ref = ref (fun _ -> false)

(* cljs :editor/raw-mode-block — Esc from CodeMirror re-enters the
   plain block editor for this uuid instead of remounting CM *)
let raw_code_uuid : string option ref = ref None

(* Queued by Code_mirror.on_escape; consumed in exit_edit finish so the
   re-enter happens after the CM session is cleared. *)
let pending_raw_reenter : string option ref = ref None

let set_raw_code uuid = raw_code_uuid := uuid

let is_raw_code uuid =
  match !raw_code_uuid with Some u -> u = uuid | None -> false

let rec sibling_index uuid index = function
  | [] -> None
  | block :: _ when Model.block_has_uuid uuid block -> Some index
  | _ :: rest -> sibling_index uuid (index + 1) rest

(* returns (parent, index) of uuid among its siblings *)
let rec find_parent_in blocks uuid =
  match blocks with
  | [] -> None
  | parent :: rest -> (
      let children = children_of parent in
      match sibling_index uuid 0 children with
      | Some i -> Some (Some parent, i)
      | None -> (
          match find_parent_in children uuid with
          | Some _ as r -> r
          | None -> find_parent_in rest uuid))

let find_parent_among tops uuid =
  (* top-level: parent = None (page) *)
  match sibling_index uuid 0 tops with
  | Some i -> Some (None, i)
  | None -> find_parent_in tops uuid

let find_journal_parent journals uuid =
  let rec root_index offset = function
    | [] -> None
    | page :: rest ->
        let roots = page.Model.page_blocks in
        match sibling_index uuid offset roots with
        | Some index -> Some (None, index)
        | None -> root_index (offset + List.length roots) rest
  in
  (* The combined journal outline checks every top-level row before
     any descendants, including another occurrence beneath an embed. *)
  match root_index 0 journals with
  | Some _ as root -> root
  | None -> List.find_map (fun page -> find_parent_in page.Model.page_blocks uuid) journals

let find_parent_in_scope ~scope uuid =
  match journals_in_scope scope with
  | Some journals -> find_journal_parent journals uuid
  | None -> find_parent_among (blocks_in_scope scope) uuid

let find_siblings_in_scope ~scope uuid =
  let tops = blocks_in_scope scope in
  match find_parent_among tops uuid with
  | None -> None
  | Some (parent, index) ->
      let siblings = match parent with
        | Some block -> children_of block
        | None -> tops in
      Some (siblings, index)

let has_siblings_on_both_sides ~scope uuid =
  let interior siblings index = index > 0 && index < List.length siblings - 1 in
  match journals_in_scope scope with
  | None -> (
      match find_siblings_in_scope ~scope uuid with
      | Some (siblings, index) -> interior siblings index
      | None -> false)
  | Some journals -> (
      match find_journal_parent journals uuid with
      | Some (Some parent, index) -> interior (children_of parent) index
      | Some (None, index) when index > 0 ->
          let length = List.fold_left (fun n page -> n + List.length page.Model.page_blocks)
            0 journals in
          index < length - 1
      | _ -> false)

let find_parent uuid = find_parent_in_scope ~scope:(interaction_scope ()) uuid

(* DFS over visible (non-collapsed-subtree) blocks *)
let map_visible ~scope f =
  let rec go ~scope ~depth acc blocks =
    match blocks with
    | [] -> acc
    | b :: rest ->
        let row_scope = static_row_scope ~scope ~nested:(depth > 0) b in
        let acc = f ~scope:row_scope ~depth b :: acc in
        let acc =
          if effective_collapsed ~scope:row_scope b then acc
          else go ~scope:row_scope ~depth:(depth + 1) acc (children_of b)
        in
        go ~scope ~depth acc rest
  in
  List.rev (go ~scope ~depth:0 [] (blocks_in_scope scope))

let flat_visible ?(scope = "main") () =
  map_visible ~scope (fun ~scope:_ ~depth:_ b -> b)

let flat_all () =
  let rec go acc blocks =
    match blocks with
    | [] -> acc
    | b :: rest -> go (go (b :: acc) (children_of b)) rest
  in
  List.rev (go [] (page_blocks ()))

let neighbor_of ?(scope = "main") uuid dir =
  let exception Found of Model.block option in
  let previous = ref [] and wants_next = ref false in
  let rec scan = function
    | [] -> ()
    | (block :: rest as siblings) ->
        if !wants_next then raise_notrace (Found (Some block));
        if Model.block_has_uuid uuid block then
          (match dir with
           | `Prev ->
               let previous = match !previous with head :: _ -> Some head | [] -> None in
               raise_notrace (Found previous)
           | `Next -> wants_next := true);
        previous := siblings;
        (match children_of block with
         | _ :: _ as children when not (effective_collapsed ~scope block) -> scan children
         | _ -> ());
        scan rest in
  try
    (match journals_in_scope scope with
     | Some journals ->
         (* Preserve the scan across days without copying their root lists. *)
         List.iter (fun page -> scan page.Model.page_blocks) journals
     | None -> scan (blocks_in_scope scope));
    None
  with Found neighbor -> neighbor

let prev_visible ?(scope = "main") uuid = neighbor_of ~scope uuid `Prev
let next_visible ?(scope = "main") uuid = neighbor_of ~scope uuid `Next

let prev_sibling ?scope uuid =
  let scope = Option.value scope ~default:(interaction_scope ()) in
  match find_siblings_in_scope ~scope uuid with
  | Some (siblings, index) when index > 0 -> List.nth_opt siblings (index - 1)
  | _ -> None
