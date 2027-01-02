(* Block-editor behaviors: enter/exit edit mode, split/merge, indent,
   move, selection, clipboard, undo. All mutations flow through
   Outliner_ops (apply-outliner-ops) followed by a page refresh. *)

module S = Editor_state
module Ops = Outliner_ops

let structural_uuid ~scope uuid = fst (S.selected_owner_in_scope ~scope uuid)

let closest sel t =
  match t with Some el -> el.Ui_services.closest sel | None -> None

let ( let* ) p f = Js.Promise.then_ f p

(* ---- buffer + focus ---- *)

(* A browser code editor exposes the body. Raw source blocks also own
   a declaration, delimiters and any text following the fence. *)
let code_document block =
  let title = block.Model.block_title in
  if Ops.is_source_block block then title, Fun.id
  else
    match Str_util.src_block_with_save title with
    | Some (_, original, save, _) ->
        original, (fun body -> if original = body then title else save body)
    | None -> title, Fun.id

let code_source uuid body =
  match S.find uuid with
  | Some block ->
      let _, save = code_document block in
      save body
  | None -> body

let live_buffer uuid =
  (* code-fence blocks edit inside a mounted CodeMirror — its doc, not
     the block model, holds the live value. For the logseq-editor
     surface e.buffer is authoritative: it always mirrors
     e.model.source *)
  match !(S.code_buffer_of) uuid with
  | Some v -> code_source uuid v
  | None -> (
      match S.editing () with
      | Some e when e.uuid = uuid -> e.buffer
      | _ -> "")

(* -- edit model ---------------------------------------------------------- *)

let edit_model uuid =
  match S.editing () with
  | Some e when e.uuid = uuid -> Some e.S.model
  | _ -> None

(* republish the editing record with a new model — the view repaints off
   editing_sig. Guards uuid so ops that swapped the editing block
   mid-event aren't clobbered by a stale publish *)
let update_model uuid f =
  match (S.value ()).S.editing with
  | Some e when e.S.uuid = uuid ->
      let model = f e.S.model in
      if model != e.S.model then begin
        let source_changed = model.Edit_model.source <> e.S.model.Edit_model.source in
        let caret_moved = model.Edit_model.caret <> e.S.model.Edit_model.caret in
        if source_changed then begin
          (match e.S.owner with
           | S.Persisted -> S.record_history_start e
           | S.Explicit_draft _ -> ());
          Editor_sink.invalidate uuid
        end else if caret_moved then
          S.note_editor_start_pos_from_arrow model.Edit_model.caret;
        S.set (fun st -> {st with S.editing = Some (S.with_model e model)});
        (match e.S.owner, S.editing () with
         | S.Explicit_draft owner, Some live
           when source_changed && live.S.epoch == e.S.epoch && owner#current ->
             owner#changed model.source
         | _ -> ());
        if caret_moved && not source_changed then !(S.caret_changed) uuid
      end
  | _ -> ()

let caret_of uuid =
  match edit_model uuid with
  | Some m -> m.Edit_model.caret
  | None -> 0

let needs_measured_overlay model =
  not (Ui_services.env_paints_caret ()) || Edit_model.has_selection model

let refresh_editor_frame ?(waiting = false) ?(flush = true) uuid model frame =
  let needs_overlay = needs_measured_overlay model in
  let measured =
    if waiting || not needs_overlay then Edit_input.empty_frame
    else match Editor_sink.conduit uuid with
      | Some conduit -> Edit_input.measure conduit model
      | None -> Edit_input.empty_frame
  in
  let has_caret = Option.is_some measured.Edit_input.caret in
  let has_selection =
    not (Edit_model.has_selection model) || measured.Edit_input.selection <> []
  in
  if (waiting || not needs_overlay || has_caret)
     && measured <> Runtime.signal_get frame then begin
    Signal.set frame measured;
    if flush then Runtime.flush ()
  end;
  not waiting && (not needs_overlay || (has_caret && has_selection))

(* ordered selection span — collapsed caret gives (c, c) *)
let sel_span_of (m : Edit_model.t) =
  match m.anchor with
  | Some a -> (min a m.caret, max a m.caret)
  | None -> (m.caret, m.caret)

let sel_span uuid =
  match edit_model uuid with
  | Some m -> sel_span_of m
  | None -> (0, 0)

(* the mousedown that opened an edit lands before the sink exists —
   hit-test its recorded coords against the now-mounted runs so the
   caret lands on the click point instead of the enter_edit default *)
let click_offset uuid (_, x, y) =
      match
        ( Editor_sink.conduit uuid
        , Ui_services.dom_by_id ("edit-block-" ^ uuid) )
      with
      | Some conduit, Some el -> (
          match closest ".block-editor" (Some el) with
          | None -> None
          | Some c when c.Ui_services.rect_pending () -> None
          | Some c ->
              let l, t, _w, _h = c.Ui_services.rect () in
              conduit.Edit_input.offset_at
                ~x:(int_of_float x - int_of_float l)
                ~y:(int_of_float y - int_of_float t))
      | _ -> None

let initial_click_pending uuid =
  match !S.pending_focus with
  | Some request -> request.S.focus_uuid = uuid && Option.is_some request.S.focus_click
  | None -> false

let cancel_pending_focus () =
  (* Racing input and deferred enter actions belong to a newer click rather
     than to the focus/edit session being cancelled. Retain them so the old
     session's exit cannot erase the user's next editing intent. *)
  let cancelled, retained =
    List.partition
      (fun action ->
        action.S.focus_action_kind <> S.Focus_action_racing_key
        && action.S.focus_action_kind <> S.Focus_action_entry)
      !S.pending_focus_actions
  in
  if cancelled <> [] then
    Ui_services.log_error "queued editor actions cancelled because their editing context ended";
  S.pending_focus := None;
  S.pending_focus_actions := retained

let focus_owned (request : S.focus_request) (editing : S.editing) =
  request.S.focus_uuid = editing.S.uuid
  && match request.S.focus_owner with
     | Some (scope, epoch) -> scope = editing.S.scope && epoch == editing.S.epoch
     | None -> true

(* splice [lo, hi) -> text; caret lands after the inserted text *)
let splice_range uuid lo hi text =
  update_model uuid (fun m -> Edit_model.splice m lo hi text)

(* replace the buffer without touching caret/selection beyond clamping —
   external resyncs (undo/redo, remote tx) go through set_source *)
let sync_buffer uuid v =
  update_model uuid (fun m -> Edit_model.set_source m v)

(* focus recovery runs one pass per Runtime.flush (wired in main.ml):
   the .ed-input a pending arm waits for mounts through a DOM patch, and
   every patch path ends in a flush — so a pass after each flush is the
   only retry the flow needs. Queued keys replay one per pass: a
   replayed nav/structural op re-enters edit mode asynchronously
   (enter_edit awaits the title ref before updating S.editing), so the
   rest wait for the next pass rather than applying against the stale
   editing block *)
let perf_keys =
  lazy
    (match Sys.getenv_opt "LOGSEQ_PERF" with
     | Some _ -> true
     | None -> false)

let focus_attempts = ref 0

(* at most one retry timer in flight: apply_focus is also invoked per
   flush and per re-arm, and when every call scheduled its own timer a
   sink that can't mount multiplied parallel retry chains instead of
   retrying once at a time *)
let retry_timer_armed = ref false

(* exponential backoff: a row that mounts a patch or two later clears
   on the early 12ms tries; a sink that can't mount yet backs off
   (12ms x8, 24ms x8, 48ms x8, 96ms x8, then ~200ms) instead of
   flooding the event loop *)
let retry_delay_ms attempts = min 200 (12 lsl (min 4 (attempts / 8)))

(* replayed keys can re-enter the queue through the flush their op
   triggers — the gate keeps a nested pass from replaying twice *)
let drain_gate = ref false

(* the arm the focus op was last emitted for — re-emitting every retry
   saturates the host's op queue while the focus event still hasn't had
   a turn, which is exactly what keeps ae from resolving. The arm
   identity (not just the uuid) keys the dedup and every arm-site resets
   it: a second edit on the same block mounts a NEW input element that
   still needs its own emit *)
let last_focus_emitted : S.focus_request option ref = ref None

let note_focus_blur uuid =
  match !S.pending_focus, S.editing () with
  | Some request, Some editing
    when focus_owned request editing && initial_click_pending uuid ->
      last_focus_emitted := Some request
  | _ -> ()

(* Accepted clicks retain their point until geometry arrives; explicit
   pointer input supersedes that point without overwriting its selection. *)
let resolve_initial_click (request : S.focus_request) (editing : S.editing) =
  match request.S.focus_click with
  | None -> true
  | Some point ->
      if !S.last_edit_input_ms > request.S.focus_armed_ms
         || !S.edit_input_seq <> request.S.focus_input_seq
      then (
        request.S.focus_click <- None;
        request.S.focus_caret <- editing.S.model.Edit_model.caret;
        true)
      else match click_offset request.S.focus_uuid point with
      | None -> false
      | Some offset ->
          let offset = Edit_model.pointer_offset editing.S.model offset in
          let model = Edit_model.select editing.S.model ~anchor:offset ~focus:offset in
          S.set_silent (fun st ->
              match st.S.editing with
              | Some current when current.S.epoch == editing.S.epoch
                                  && current.S.scope = editing.S.scope ->
                  { st with editing = Some (S.with_model current model) }
              | _ -> st);
          request.S.focus_caret <- model.Edit_model.caret;
          request.S.focus_click <- None;
          true

let rec apply_focus () =
  (* a stale retry timer can fire after its arm was consumed or replaced;
     queued keys belong to the next landing, not the void — replay them
     against the live editing state instead of dropping the presses *)
  match !S.pending_focus with
  | None -> drain_pending_focus_actions ()
  | Some request -> (
      let uuid = request.S.focus_uuid in
      let caret = request.S.focus_caret in
      let armed_ms = request.S.focus_armed_ms in
      match S.editing () with
      | Some editing when Option.is_some request.S.focus_owner
                          && not (focus_owned request editing) ->
          cancel_pending_focus ();
          last_focus_emitted := None;
      | None when Option.is_some request.S.focus_owner -> cancel_pending_focus ()
      | None ->
          if !(S.code_focus) ~caret uuid then begin
            S.pending_focus := None;
            focus_attempts := 0;
            last_focus_emitted := None;
            drain_pending_focus_actions ()
          end else retry_focus ()
      | Some editing when editing.S.uuid <> uuid -> retry_focus ()
      | Some editing ->
        request.S.focus_owner <- Some (editing.S.scope, editing.S.epoch);
      if !(S.code_focus) ~caret uuid then (
        (* CodeMirror-backed code block: cm.focus() + setCursor landed *)
        S.pending_focus := None;
        focus_attempts := 0;
        last_focus_emitted := None;
        drain_pending_focus_actions ())
      else
        (* emit the focus op once per target: calling focus() on the
           conduit input is cheap but re-emitting every retry still
           floods the event loop on a row that can't mount. The emit
           waits until the sink can focus — on web the input mounts a
           patch or two after pending_focus arms, and an emit fired
           into the void would never be repeated *)
        if
          (match !last_focus_emitted with Some emitted -> emitted != request | None -> true)
          && Editor_sink.can_focus uuid
        then begin
          last_focus_emitted := Some request;
          Editor_sink.focus_input uuid
        end;
        (* emitting focus_input flushes the sink's focus event through
           apply_input -> Runtime.flush -> focus_pending, which re-enters
           apply_focus on the still-armed pending_focus — a nested call
           can land this arm first. Only land while the arm we matched
           is still the armed one: a nested landing (None) or a newer
           arm must not be stomped by this stale pass's caret *)
        if
          (Editor_sink.is_focused uuid || Option.is_some request.S.focus_click)
          && (match !S.pending_focus with Some current -> current == request | None -> false)
        then (
          (* a pending apply+refresh can still replace the sink after
             landing — only consume the pending state once the input
             really holds focus; otherwise keep retrying so the
             remounted editor gets it *)
          let ready = match S.editing () with
            | Some current when focus_owned request current -> resolve_initial_click request current
            | _ -> false
          in
          if not ready then retry_focus ()
          else begin
          S.pending_focus := None;
          focus_attempts := 0;
          last_focus_emitted := None;
          (* a landing that ran late (remount during a remote-tx
             refresh) must not stomp the caret: if the user typed
             since this focus was requested, the stored caret is
             stale — keep where the model put it *)
          if !S.last_edit_input_ms <= armed_ms then
            (match S.editing () with
             | Some e when Edit_model.selection_range e.S.model <> None -> ()
             | Some e when e.S.model.pending_closer = `Quote_space
                           && e.S.model.caret = request.S.focus_caret -> ()
             | _ -> set_caret uuid request.S.focus_caret);
          (* the sink's runs prop and first layout can lag the landing —
             a split/merge's remount by far more than a patch or two —
             and the immediate measure then yields no caret rect, so the
             caret bar never paints until the next input event: keep
             re-measuring until the overlay has a caret rect (or this
             block stops editing). refresh_overlay reports whether a
             caret rect actually landed — checking the active frame
             directly would read a STALE frame while the new overlay is
             still mounting *)
          let rec retry_measure attempt =
            ignore
              (Ui_services.timers_timeout
                 (fun () ->
                   match S.editing () with
                   | Some e when e.S.epoch == editing.S.epoch && e.S.scope = editing.S.scope ->
                       if (not (refresh_overlay uuid)) && attempt < 25 then
                         retry_measure (attempt + 1)
                   | _ -> ())
                 (if attempt = 0 then 0 else 40))
          in
          if needs_measured_overlay editing.S.model then retry_measure 0;
          drain_pending_focus_actions ()
          end)
        else if !S.pending_focus = None then ()
        else (
          if Lazy.force perf_keys then
            Printf.eprintf "PERF focus-retry t=%f uuid=%s\n%!"
              (Ui_services.time_now () /. 1000.) uuid;
          retry_focus ()))

and retry_focus () =
  incr focus_attempts;
  let waiting_for_click =
    match !S.pending_focus with
    | Some request -> Option.is_some request.S.focus_click
    | None -> false
  in
  if !focus_attempts < 50 then begin
    (* the editing row can sit outside the virtual window — a scroll
       jump (Home/End, a remount, an insert below the viewport edge)
       unmounts it and focus retries would spin forever on a sink
       that can't render. Pulling its item key back into the rendered
       range remounts the row so focus can land *)
    if !focus_attempts = 1 || !focus_attempts mod 10 = 5 then
      (match !S.pending_focus with
       | Some request when request.S.focus_reveal_row ->
           (* flat stream keys are the block's own uuid — no more
              top-level key like the nested list had *)
           !(S.scroll_key_into_view) request.S.focus_uuid
       | Some _ | None -> ());
    schedule_focus_retry (retry_delay_ms !focus_attempts)
  end
  else (
    (* Geometry may never arrive after a remount. Keep the model caret
       and release the queue, including clicks targeting other blocks. *)
    S.pending_focus := None;
    focus_attempts := 0;
    last_focus_emitted := None;
    Ui_services.log_error
      (if waiting_for_click then "initial click position unavailable; keeping the current caret"
       else {js|focus retry budget exhausted — editor sink never mounted|js});
    drain_pending_focus_actions ())

and schedule_focus_retry delay =
  if not !retry_timer_armed then begin
    retry_timer_armed := true;
    ignore (Ui_services.timers_timeout
      (fun () -> retry_timer_armed := false; apply_focus ()) delay)
  end

and drain_pending_focus_actions () =
  if !drain_gate
     || (match !S.pending_focus with
         | Some request -> Option.is_some request.S.focus_click
         | None -> false)
  then ()
  else
    match List.rev !S.pending_focus_actions with
    | [] -> ()
    | f :: rest ->
        drain_gate := true;
        S.pending_focus_actions := List.rev rest;
        (try ignore (f.S.focus_action_run ()) with e -> Ui_services.log_error ("queued key replay failed", e));
        drain_gate := false;
        if !S.pending_focus_actions <> [] then schedule_focus_retry (retry_delay_ms 0)

and refresh_overlay ?frame ?model ?(flush = true) uuid =
  if flush && initial_click_pending uuid then apply_focus ();
  let frame = match frame with Some _ -> frame | None -> !S.active_frame in
  match frame, !S.active_frame, S.editing () with
  | Some fr, Some active, Some e when fr == active && e.S.uuid = uuid ->
      let model = Option.value model ~default:e.S.model in
      refresh_editor_frame ~waiting:(initial_click_pending uuid) ~flush uuid model fr
  | _ -> false

and set_caret uuid pos =
  update_model uuid (fun m -> Edit_model.select m ~anchor:pos ~focus:pos);
  ignore (refresh_overlay uuid)

(* flush-time pass over pending focus — main.ml and the test driver run
   one pass per UI flush; the retry loop rides the same entry point *)
let focus_pending () = apply_focus ()

let make_focus_request ?click ?owner ?(reveal_row = true) uuid caret =
  let owner = match owner with
    | Some _ -> owner
    | None when S.ready () ->
        (match S.editing () with
         | Some e when e.S.uuid = uuid -> Some (e.S.scope, e.S.epoch)
         | _ -> None)
    | None -> None
  in
  { S.focus_uuid = uuid; focus_caret = caret; focus_armed_ms = !S.last_edit_input_ms
  ; focus_input_seq = !S.edit_input_seq; focus_reveal_row = reveal_row && Option.is_none click
  ; focus_click = click; focus_owner = owner }

let arm_focus ?(schedule = true) request =
  S.pending_focus := Some request;
  last_focus_emitted := None;
  (* pending_focus_actions intentionally kept: keys queued during the
     remount window belong to the next focus landing as well *)
  focus_attempts := 0;
  (* usually the input already exists — land right away; otherwise
     the arm rides the next flush pass *)
  if schedule then ignore (Ui_services.timers_timeout apply_focus 0)

let request_focus uuid caret = arm_focus (make_focus_request uuid caret)

let restore_selection_snapshot (snapshot : S.selection_snapshot) =
  S.set_with_anchor_owner snapshot.snapshot_anchor_owner (fun st ->
      { st with
        S.selected = snapshot.S.snapshot_selected
      ; selected_hosts = snapshot.S.snapshot_hosts
      ; selection_scope = snapshot.S.snapshot_scope
      ; selected_footer = snapshot.S.snapshot_footer
      ; anchor = snapshot.S.snapshot_anchor
      ; action_bar = snapshot.S.snapshot_action_bar
      })

let projected_rows ~scope =
  let scope = S.selection_owner_scope scope in
  let main_scope = Outline_viewport_state.scope_of_route (Runtime.route ()) in
  if scope <> main_scope then None else
  let model = Runtime.model () in
  let rows = match Outline_viewport_state.current_rows model with
    | Some rows -> rows
    | None ->
        let pages = match model.Model.route_page with Some page -> [page] | None -> model.journals in
        let sections = List.mapi (fun index page ->
          {Outliner_projection.section_key = string_of_int index; repository = model.repo;
            scope; page; is_last = false}) pages in
        let projection = Outliner_projection.create ~children_of:S.children_of
            ~expanded:(fun ~scope block -> not (S.effective_collapsed ~scope block)) sections in
        Outliner_projection.rows projection in
  Some rows

let empty_journal ~scope owner =
  Option.exists (List.exists (fun page ->
    page.Model.page_uuid = Some owner && page.page_blocks = []
    && not page.page_outline_pending)) (S.journals_in_scope scope)

let visible_selection_snapshot (snapshot : S.selection_snapshot) =
  let scope = snapshot.snapshot_scope in
  let module Set = S.String_set in
  (* The range anchor can be a visible row toggled out of the selection.
     If it disappeared, start at the first surviving row in outline order. *)
  let keep (acc : S.selection_snapshot) = function
    | None -> acc
    | Some uuid as row ->
        let selected = Set.mem uuid snapshot.snapshot_selected in
        if not selected && row <> snapshot.snapshot_anchor then acc
        else
          let anchor =
            if row = snapshot.snapshot_anchor
               || (acc.snapshot_anchor = None && snapshot.snapshot_anchor <> None)
            then row else acc.snapshot_anchor
          in
          {acc with snapshot_anchor = anchor;
            snapshot_selected = if selected then Set.add uuid acc.snapshot_selected
                                else acc.snapshot_selected}
  in
  let empty = {snapshot with snapshot_selected = Set.empty;
    snapshot_anchor = None; snapshot_footer = None} in
  let current =
    match projected_rows ~scope with
    | Some rows ->
        List.fold_left (fun acc -> function
          | Outliner_projection.Block row -> keep acc row.block.block_uuid
          | Header section -> keep acc section.page.page_uuid
          | Footer section when section.page.page_uuid = snapshot.snapshot_footer ->
              {acc with S.snapshot_footer = snapshot.snapshot_footer}
          | Footer _ -> acc) empty rows
    | None when Option.is_some (S.outliner_blocks_in_scope scope) ->
        List.fold_left (fun acc block -> keep acc block.Model.block_uuid)
          {empty with snapshot_footer = snapshot.snapshot_footer} (S.flat_visible ~scope ())
    | None -> empty
  in
  let current =
    {current with
     snapshot_anchor_owner = (if current.snapshot_anchor = snapshot.snapshot_anchor
       then snapshot.snapshot_anchor_owner else None);
     snapshot_hosts =
       S.Hosts.filter (fun uuid _ -> Set.mem uuid current.snapshot_selected)
         current.snapshot_hosts}
  in
  (* A footer that survives after every originally selected row disappeared
     is a degraded mixed selection, not a standalone footer choice. *)
  if not (Set.is_empty current.snapshot_selected)
     || (Set.is_empty snapshot.snapshot_selected
         && Option.exists (empty_journal ~scope) current.snapshot_footer)
  then Some current
  else None

(* Explicit drafts are inline editing sessions rather than dialog layers,
   but they use the same logical selection snapshot. Restoration waits one
   turn so a dismissal can first finish closing its composer or installing
   the replacement editor used by the empty-comment Enter flow. *)
let schedule_draft_selection_restore (editing : S.editing) =
  match editing.S.owner, editing.S.selection_return with
  | S.Explicit_draft _, Some return ->
      let structure_at_dismiss = !S.structure_owner in
      Ui_services.timers_later ~ms:0 (fun () ->
          let repo, route = return.S.draft_context in
          let context_current =
            Runtime.repo () = repo && Runtime.route () = route
          in
          (* The submit operation may still own the structure gate when it
             dismisses its draft; only a newer operation or queued input is
             a replacement editing context. *)
          let replacement_structure =
            match structure_at_dismiss, !S.structure_owner with
            | None, Some _ -> true
            | Some before, Some now ->
                not (before.S.structure_token == now.S.structure_token)
            | _ -> false
          in
          let superseded =
            Option.is_some (S.editing ())
            || S.selection_active ()
            || replacement_structure
            || not (Queue.is_empty S.pending_edit_actions)
          in
          if context_current && not superseded then
            Option.iter restore_selection_snapshot
              (visible_selection_snapshot return.S.draft_snapshot))
  | _ -> ()

let dismiss_draft ?(notify = true) (editing : S.editing) =
  match editing.S.owner, S.editing () with
  | S.Explicit_draft owner, Some live when live.S.epoch == editing.S.epoch ->
      (match !S.pending_focus with
       | Some request when focus_owned request editing -> S.pending_focus := None
       | _ -> ());
      Editor_sink.invalidate editing.S.uuid;
      S.history_input_before := None;
      S.set (fun st -> {st with S.editing = None});
      S.notify_edit_exit ~scope:editing.scope editing.S.uuid;
      if notify then owner#dismiss;
      schedule_draft_selection_restore editing
  | _ -> ()

let submit_draft uuid =
  match S.editing () with
  | Some e when e.S.uuid = uuid ->
      (match e.S.owner with
       | S.Explicit_draft owner when owner#current
           && not (Edit_model.composing e.S.model)
           && not (S.structure_pending ()) && !S.pending_edit_real = 0
           && !S.pending_focus_actions = [] -> owner#submit e.S.buffer
       | _ -> ())
  | _ -> ()

let draft_contains_target target =
  match S.editing (), closest ".ls-comments-area" target with
  | Some {S.owner = S.Explicit_draft owner; _}, Some area ->
      area.Ui_services.id () = "area-" ^ owner#asset_target
  | _ -> false

let split_reconcile_delay_ms = 125

type split_commit =
  { persist : context:Model.t -> current:(unit -> bool) -> Wire.t option Js.Promise.t
  ; save : Ops.queued_save option
  ; context : Model.t
  ; restore : S.editing
  ; replay_after : int
  ; reconcile_delay_ms : int
  }

type split_batch =
  { owner : Ops.refresh_owner
  ; commits : split_commit Queue.t
  ; mutable running : bool
  ; mutable input_ready : bool
  ; mutable wake_reconcile : (unit -> unit) option
  ; mutable committed : int
  ; mutable restore : S.editing option
  ; mutable replay_after : int
  ; mutable last_response : Wire.t option
  }

let active_split_batch : split_batch option ref = ref None
(* A retired operation must not release a newer context's input gate. *)
let structure_owner = S.structure_owner

let split_owned batch =
  match !active_split_batch with Some active -> active == batch | None -> false

let split_current batch =
  if not (split_owned batch) then (batch.owner.cursor <- None; false)
  else Ops.refresh_current ~owner:batch.owner (Runtime.model ())

let split_input_pending () =
  match !active_split_batch with
  | Some batch -> batch.running && split_current batch
  | None -> false

(* Input may stay local only while the active split batch still owns the
   optimistic editor. The flag belongs to that batch rather than to the
   global editing session. *)
let optimistic_split_input_ready () =
  match !active_split_batch with
  | Some batch -> batch.input_ready
  | None -> false

let wake_split_reconciliation batch =
  Option.iter (fun wake -> wake ()) batch.wake_reconcile

let enqueue_after_structure action =
  S.enqueue_edit_action ~real:true action;
  Option.iter wake_split_reconciliation !active_split_batch

let retire_split batch =
  batch.owner.cursor <- None;
  if split_owned batch then begin
    active_split_batch := None;
    batch.input_ready <- false;
    S.optimistic_input_replay := []
  end;
  wake_split_reconciliation batch

type structure_guard =
  { structure_current : unit -> bool
  ; structure_owned : unit -> bool
  ; structure_refresh : unit -> unit Js.Promise.t
  ; structure_finish : unit -> unit
  }

let run_structure ?recover ?current_guard ~restore p finish =
  let context = Runtime.repo (), Runtime.route () in
  let owner = ref () in
  let started_at = Ui_services.time_now () in
  Ui_services.perf_mark "editor:structure-start";
  (match current_guard with
   | None -> Option.iter retire_split !active_split_batch
   | Some _ -> ());
  let context_current () =
    match current_guard with
    | Some guard -> guard.structure_current ()
    | None -> context = (Runtime.repo (), Runtime.route ())
  in
  let owned () =
    (match !structure_owner with
     | Some active -> active.S.structure_token == owner
     | None -> false)
    && match current_guard with
    | Some guard -> guard.structure_owned ()
    | None -> true
  in
  let claimed = Option.is_none current_guard || context_current () in
  (* Native promises can settle inline. Publish the owner and its completion
     before attaching callbacks, so release can recognize this operation. *)
  let completion = ref None in
  let owner_complete =
    let* finished = Js.Promise.make (fun ~resolve ~reject:_ ->
        completion := Some (fun result -> resolve (fun () -> result) [@u])) in
    finished ()
  in
  ignore (owner_complete |> Js.Promise.catch (fun error ->
    Ui_services.log_error ("editor structure failed", error);
    Js.Promise.resolve ()));
  let operation : S.structure_operation =
    { S.structure_token = owner
    ; S.structure_completion = owner_complete
    ; S.structure_phase = S.Structure_committing
    }
  in
  if claimed then structure_owner := Some operation;
  let current () = owned () && context_current () in
  let release () =
    if owned () then operation.S.structure_phase <- S.Structure_finishing
  in
  let drain () =
    if owned () && (Option.is_none current_guard || current ()) then begin
      Runtime.flush_now ();
      if owned () then S.drain_edit_actions ();
      if owned () then Ops.resume_pending_save ()
    end
  in
  let settled = p |> Js.Promise.catch (fun _ ->
      let restore = match recover with Some f -> f (current ()) | None -> restore in
      let recovery =
        if not (current ()) then Js.Promise.resolve () else
        match current_guard with
        | Some guard -> guard.structure_refresh ()
        | None -> Ops.refresh_page ()
      in
      let* () =
        match current_guard with
        | None -> recovery
        | Some _ -> recovery |> Js.Promise.catch (fun _ ->
            p)
      in
      if current () then (
        let restore =
          match restore, S.editing () with
          (* A failed commit must never resurrect its older session over
             another live editor. A live row created by that failed commit
             disappears during rollback, though, so it cannot be kept. *)
          | Some _, Some live when Option.is_some (S.find live.S.uuid) -> Some live
          | _ -> restore
        in
        S.set (fun st -> { st with S.editing = restore });
        match restore with
        | Some e -> request_focus e.S.uuid e.S.model.Edit_model.caret
        | None -> S.pending_focus := None);
      release ();
      drain ();
      p) in
  let finished =
    let* () = settled in
     Ui_services.perf_mark (Printf.sprintf "editor:structure-settled duration=%.1fms queued=%d"
       (Ui_services.time_now () -. started_at) (Queue.length S.pending_edit_actions));
     ignore (Ui_services.perf_mark "struct:resolved");
     release ();
     if current () then finish ();
     drain ();
     ignore (Ui_services.perf_mark "struct:drained");
     Js.Promise.resolve ()
  in
  let complete = match current_guard with
    | None -> finished
    | Some guard ->
        (let* () = finished in
         guard.structure_finish ();
         Js.Promise.resolve ())
        |> Js.Promise.catch (fun _ ->
            release ();
            guard.structure_finish ();
            finished)
  in
  ignore
    (complete
     |> Js.Promise.then_ (fun () ->
          S.clear_structure_owner operation;
          Js.Promise.resolve ())
     |> Js.Promise.catch (fun _ ->
          S.clear_structure_owner operation;
          Js.Promise.resolve ()));
  (Option.get !completion) complete

(* Arm the optimistic editor now and again after canonical rows land. *)
let with_focus_after ?recover ~restore uuid caret p =
  S.click_point := None;
  request_focus uuid caret;
  run_structure ?recover ~restore p (fun () ->
    match S.editing () with
    | Some e when e.S.uuid = uuid -> request_focus uuid e.S.model.Edit_model.caret
    | _ -> ())

(* persisted/worker truth; display_title layers committed-but-unrefreshed
   buffers on top so exit-edit paints the saved text on the first frame *)
let model_title uuid =
  match S.find uuid with Some b -> b.Model.block_title | None -> ""

let display_title uuid = S.title_for uuid (model_title uuid)

let buffer_needs_save uuid buf =
  let saved = match S.editing () with
    (* Autosave acknowledges the untrimmed buffer. Compare the exit title
       with what was actually saved, including any leading blank line. *)
    | Some e when e.S.uuid = uuid -> e.S.base
    | _ -> model_title uuid in
  buf <> saved
  (* Returning to the base text can still supersede a save in flight. *)
  || Option.is_some (Ops.pending_autosave_revision uuid)
  || S.unsaved_title_override uuid (Ops.normalized_title uuid buf)

let commit_result ?(after = fun () -> ()) uuid buf =
  if buffer_needs_save uuid buf then (
    let save = Ops.accept_save uuid buf in
    let title = Ops.normalized_title uuid buf in
    S.override_title ~revision:save.Ops.revision uuid title;
    Ops.save_committed ~after save)
  else (
    let origin = Runtime.capture_reload_origin () in
    Option.iter Ops.release_save (Ops.take_pending_save_for uuid);
    if buf <> model_title uuid then
      Ops.refresh_page_then (fun () -> after (); Js.Promise.resolve ())
    else (
      (match origin with
       | Some origin when Runtime.reload_origin_current origin -> after ()
       | _ -> ());
      Js.Promise.resolve ()))

let commit uuid buf = ignore (commit_result uuid buf)

let save_if_dirty uuid =
  match S.editing () with
  | Some e when e.S.uuid = uuid && S.is_draft e -> dismiss_draft e
  | _ -> commit uuid (Ops.trim_title uuid (live_buffer uuid))

(* deferred blur: committing synchronously on mousedown re-renders the
   tree between mousedown and mouseup, so the browser retargets the click
   to a common ancestor and enter_edit never runs. Defer one tick; a
   click into another block runs enter_edit first (save_if_dirty commits
   the old buffer) and clears this via clear_pending_blur. *)
let pending_blur_uuid : string option ref = ref None

let clear_pending_blur () = pending_blur_uuid := None

(* the marked container region ([data-cid]) containing an element —
   "main" when the target isn't inside one (page blocks are the default
   surface); scope keys the per-container editing entry *)
let scope_of_el el =
  match closest "[data-cid]" (Some el) with
  | Some host -> (
      match host.Ui_services.attr "data-cid" with
      | Some c -> c
      | None -> "main")
  | None -> "main"

let scope_of_uuid uuid =
  let shows scope = S.is_pane_scope scope
    && Option.is_some (Ui_services.dom_by_id (S.row_id ~scope uuid)) in
  match List.find_opt shows
      (Option.to_list (!S.focused_pane_scope ()) @ [S.interaction_scope ()]) with
  | Some scope -> scope
  | None ->
      match Ui_services.dom_by_id ("ls-block-" ^ uuid) with
      | Some el -> scope_of_el el
      | None -> "main"

(* Text may be waiting on asynchronous caret geometry. Replay it while
   the editor that accepted it still owns the buffer. *)
let drain_navigation_input = ref (fun () -> ())

let enter_edit_at ?(vertical_navigation = false) ?scope ?(submit_on_enter = false) ?reopen uuid position =
  (* A measured arrow owns the queued keystrokes until its destination
     is ready. Draining here would replay them against the source block. *)
  if not vertical_navigation && S.editing_uuid () <> Some uuid then
    !drain_navigation_input ();
  if Ui_services.env_publishing () then () else
  let context = Runtime.repo (), Runtime.route () in
  let scope, uuid = match scope with
    | Some scope -> scope, uuid
    | None ->
        (* Programmatic edits can name the link, which has no editor of its own. *)
        let scope = scope_of_uuid uuid in
        match S.find uuid with
        | Some ({Model.block_link = Some _; _} as link) ->
            let scope, root = Outliner_projection.displayed_block ~scope link in
            scope, Option.get root.block_uuid
        | _ -> scope, uuid in
  if (match S.find uuid with
      | Some b -> Model.journal_entity b
      | None -> false)
  then ()
  else
  let click, read_hit = match !S.click_point with
    | (Some (u, ms, x, y, read_hit) as point) when u = uuid && Ui_services.time_now () -. ms < 1500. ->
        if !S.click_point == point then S.click_point := None;
        Some (ms, x, y), read_hit
    | _ -> None, None
  in
  (* A pointer hit already identifies a visible title. Revealing the enclosing
     virtual row can scroll its query results into view before focus lands. *)
  let reveal_row = Option.is_none click in
  let rec enter () =
  clear_pending_blur ();
  if (match S.editing () with Some e -> e.S.uuid = uuid && e.S.scope = scope | None -> false)
  then ()
  else if (match S.editing () with Some e -> initial_click_pending e.S.uuid | None -> false) then
    let rec deferred_enter () =
      if context <> (Runtime.repo (), Runtime.route ()) then
        S.Focus_replay_consumed
      else if (match S.editing () with Some e -> initial_click_pending e.S.uuid | None -> false) then begin
        S.enqueue_focus_action_first
          (S.make_focus_action S.Focus_action_entry deferred_enter);
        S.Focus_replay_waiting
      end else begin
        enter ();
        S.Focus_replay_consumed
      end
    in
    S.enqueue_focus_entry_before_racing
      (S.make_focus_action S.Focus_action_entry deferred_enter)
  else if S.structure_pending () then
    enqueue_after_structure (fun () ->
      if context = (Runtime.repo (), Runtime.route ()) then
        enter ())
  else (
  (* single editing surface (cljs): a block editor opening commits any
     open property-value editor first *)
  !(S.close_property_editor) ();
  (match S.editing () with
  | Some e when e.uuid <> uuid || e.scope <> scope -> save_if_dirty e.uuid
  | _ -> ());
  match S.find uuid with
      | Some b ->
          (* stored titles are id-ref form; the edit buffer shows page names
             (cljs id-ref->title-ref) *)
          let restore = S.editing () in
          let origin = Runtime.capture_reload_origin () in
          let current () =
            match origin with
            | Some origin -> Runtime.reload_origin_current origin
            | None -> false
          in
          let math_block = b.Model.block_display_type = Some "math" in
          (* Native preserves its usual click mapping where there is no
             glyph hit. Web opens the bare source at the default caret. *)
          let click =
            if math_block && not (Ui_services.env_native_block_controls ())
            then None else click
          in
          let read_source = display_title uuid in
          let p =
            (let* buffer = Ops.title_on_entry uuid read_source in
            if current () then (
            (* Resolve the end position after title/reference conversion. *)
            let caret = position buffer in
            let read_offset =
              match read_hit with
              | Some (S.Math_hit hit) ->
                  Edit_runs.math_caret ~block:math_block ~read_source buffer hit
              | Some (S.Text_hit { offset; source })
                when source = read_source && source = buffer
                     && offset >= 0 && offset <= String.length buffer ->
                  Some offset
              | _ -> None in
            let caret, click =
              match read_offset with
              | Some offset -> offset, None
              | None -> caret, click
            in
            (if Lazy.force perf_keys then
               Printf.eprintf "PERF editing-set src=enter_edit uuid=%s\n%!" uuid);
            let editing = S.mk_editing ~caret ~submit_on_enter ?reopen ~uuid ~buffer ~scope ~base:buffer () in
            S.history_input_before := None;
            S.clear_editor_start_pos ();
            arm_focus ~schedule:false
              (make_focus_request ?click ~owner:(scope, editing.S.epoch) ~reveal_row uuid caret);
            S.set (fun st ->
                { st with
                  S.editing = Some editing
                ; selection_scope = scope
                ; selected = S.String_set.empty
                ; selected_footer = None
                ; anchor = None
                ; action_bar = false
                });
            ignore (Ui_services.timers_timeout apply_focus 0));
            Js.Promise.resolve ()) in
          run_structure ~restore p (fun () ->
              if current () then
              match S.editing () with
              | Some e when e.S.uuid = uuid && e.S.scope = scope ->
                  (match !S.pending_focus with
                   | Some request when focus_owned request e ->
                       if Option.is_some request.S.focus_click then apply_focus ()
                       else arm_focus request
                   | None when reveal_row -> request_focus uuid e.S.model.Edit_model.caret
                   | None -> ()
                   | Some _ -> ())
              | _ -> ())

  | None -> ())
  in enter ()

let enter_edit ?scope ?submit_on_enter ?reopen uuid caret =
  enter_edit_at ?scope ?submit_on_enter ?reopen uuid (fun buffer ->
    if caret = -1 then String.length buffer else caret)

(* Re-entering a still-live session must not reset its caret, but an
   explicit caller can still request focus for it. *)
let focus_or_enter_edit ?submit_on_enter ?reopen ~scope uuid caret =
  match S.editing () with
  | Some e when e.S.uuid = uuid && e.S.scope = scope ->
      request_focus uuid e.S.model.Edit_model.caret
  | _ -> enter_edit ?submit_on_enter ?reopen ~scope uuid caret

let committed_caret (e : S.editing) =
  Ops.caret_after_title_trim e.uuid e.buffer e.model.caret

(* Dialogs capture the editing record before their host commits and unmounts
   the textarea. Re-enter through the same session semantics used by search
   cancellation: transient owners recreate themselves and regular editors keep
   Enter behavior plus the post-trim logical caret. *)
let restore_editing_session (e : S.editing) =
  let caret = committed_caret e in
  match e.S.reopen with
  | Some reopen -> reopen caret
  | None ->
      focus_or_enter_edit ~submit_on_enter:e.S.submit_on_enter ~scope:e.S.scope
        e.S.uuid caret

let () = Dialogs_state.set_editing_restore_hook restore_editing_session
let () = Dialogs_state.set_selection_restore_hook restore_selection_snapshot

(* block that was under edit most recently — cljs keeps state/editing
   until another edit starts; our mousedown-blur commits earlier, so
   context commands (e.g. Add comment via cmdk) still need the block *)
let last_edit_uuid : string option ref = ref None

let settle_pending_click () =
  match !S.pending_focus, S.editing () with
  | Some request, Some editing when focus_owned request editing ->
      (* An unmount can precede the first layout. Use the current caret
         if the click can no longer be measured, and keep the keystrokes. *)
      if not (resolve_initial_click request editing) then request.S.focus_click <- None
  | _ -> ()

let replay_focus_action action rest =
  settle_pending_click ();
  let before = !S.pending_focus_actions in
  S.pending_focus_actions := List.rev rest;
  drain_gate := true;
  match action.S.focus_action_run () with
  | result ->
      drain_gate := false;
      (match result with
       | S.Focus_replay_consumed ->
           if not (S.structure_pending ()) && List.length !S.pending_focus_actions >= List.length before then
             failwith "Editor input has not reached its editing session"
       | S.Focus_replay_waiting -> ());
      result
  | exception error ->
      drain_gate := false;
      S.pending_focus_actions := before;
      raise error

let rec drain_exit_input () =
  !drain_navigation_input ();
  if not !drain_gate then
    match List.rev !S.pending_focus_actions with
    | [] -> ()
    | action :: rest ->
        (match replay_focus_action action rest with
         | S.Focus_replay_consumed -> drain_exit_input ()
         | S.Focus_replay_waiting -> ())

(* cljs insert-as-sibling?: every insert whose owning page is Library lands
   as a sibling *page* — library children are always page-typed. The owning
   page belongs to the edit's scope, not necessarily to the main route. *)
let library_context ~scope () =
  let scope = S.selection_owner_scope scope in
  if S.is_page_scope scope then
    Option.exists (fun p -> p.Model.page_is_library) (Runtime.model ()).Model.route_page
  else Option.exists (fun source -> source.S.source_page_is_library) (S.block_source scope)

let blank_library_entry e block buf =
  block.Model.block_is_page && String.trim buf = ""
  && String.trim block.block_title = "" && String.trim e.S.base = ""
  && not (Edit_model.composing e.S.model) && library_context ~scope:e.S.scope ()

let discard_library_entry uuid =
  Option.iter Ops.release_save (Ops.take_pending_save_for uuid);
  Ops.apply_and_refresh [ Ops.delete_blocks ~discard_empty_library_page:true [uuid] ]

let escape_edit_exit_depth = ref 0

let with_escape_edit_exit f =
  incr escape_edit_exit_depth;
  Fun.protect
    ~finally:(fun () -> decr escape_edit_exit_depth)
    f

let escape_edit_exit_in_progress () = !escape_edit_exit_depth > 0

let protected_comment (block : Model.block) =
  Comments_ops.is_comments_area block || block.block_is_comment

let preserve_empty_title (block : Model.block) =
  protected_comment block || block.block_asset_type <> None

(* The same UUID may appear in another outline without its children.
   Only the first value in this property can be deleted without a merge. *)
let text_value_root ~scope uuid =
  if not (Property_navigation.is_text_outline scope) then None
  else match S.outliner_blocks_in_scope scope with
    | Some (b :: _) when Model.block_has_uuid uuid b -> Some b
    | _ -> None

let empty_text_value (e : S.editing) =
  not (Edit_model.composing e.model) && live_buffer e.uuid = ""
  && match text_value_root ~scope:e.scope e.uuid with
     | Some b ->
         b.block_children = [] && b.block_link = None && not b.block_is_page
         && b.block_order_list = None && not (preserve_empty_title b || Ops.is_source_block b)
     | None -> false

let rec exit_edit_impl mode =
  if not (Option.exists initial_click_pending (S.editing_uuid ())) then drain_exit_input ();
  let before = S.editing () in
  if S.structure_pending () then
    enqueue_after_structure (fun () ->
      if S.replay_current before (S.editing ()) then exit_edit_impl mode)
  else if S.ready () then
    match S.editing () with
    | None -> ()
    | Some e when S.is_draft e -> dismiss_draft e
    | Some e when initial_click_pending e.S.uuid ->
        S.pending_focus_actions :=
          S.make_focus_action S.Focus_action_control (fun () ->
            if S.replay_current before (S.editing ()) then exit_edit_impl mode;
            S.Focus_replay_consumed)
          :: !S.pending_focus_actions
    | Some e when mode = `Clear_value && not (empty_text_value e) -> ()
    | Some e ->
        last_edit_uuid := Some e.uuid;
        cancel_pending_focus ();
        let buf = Ops.trim_title e.uuid (live_buffer e.uuid) in
        let discard =
          Option.exists (fun b -> blank_library_entry e b buf) (S.find e.uuid)
        in
        let select = mode = `Select && not discard in
        if mode <> `Blur then S.clear_exited_editing () else S.note_exited_editing e;
        let finish_exit () =
          match S.editing () with
          (* same session + same buffer text: safe to exit. Physical
             model identity is too strict — arrow-key dispatch swaps the
             session model for a refresh_lines-derived twin (same
             source, new lines table), which used to leave finish_exit
             dead. Input typed mid-commit changes source and still
             aborts the exit *)
          | Some current when current.S.uuid = e.uuid && current.S.scope = e.scope
                              && current.S.epoch == e.S.epoch
                              && String.equal current.S.model.Edit_model.source
                                   e.S.model.Edit_model.source ->
              (if Lazy.force perf_keys then
                 Printf.eprintf "PERF editing-clear src=exit_edit uuid=%s\n%!" e.uuid);
              Editor_sink.invalidate e.uuid;
              S.clear_editor_start_pos ();
              let reenter =
                match !(S.pending_raw_reenter) with
                | Some u when u = e.uuid && not select ->
                    S.pending_raw_reenter := None;
                    S.set_raw_code (Some u);
                    Some u
                | _ ->
                    S.pending_raw_reenter := None;
                    S.set_raw_code None;
                    None
              in
              S.set (fun st ->
                  { st with
                    S.editing = None
                    (* Escape selects in the editing outliner. Modifier
                       selection (Ctrl/Shift on another container) already
                       switched selection_scope — keep that scope so
                       Delete / range ops resolve the selected UUIDs. *)
                  ; selection_scope =
                      (if select then e.scope else st.selection_scope)
                  ; selected_footer = (if select then None else st.selected_footer)
                  ; selected =
                      (if select then S.String_set.singleton e.uuid else st.selected)
                  ; selected_hosts =
                      (if select then S.Hosts.singleton e.uuid
                         (S.original_owner_in_scope ~scope:e.scope e.uuid)
                       else st.selected_hosts)
                  ; anchor = (if select then Some e.uuid else st.anchor)
                    (* Escape / shift+arrow-from-edit select without the
                       action bar (master show-action-bar! checks selection
                       before exit lands). Non-select exits preserve any
                       bar the caller already set (shift-click range). *)
                  ; action_bar =
                      (if select then false else st.action_bar)
                  });
              S.notify_edit_exit ~scope:e.scope e.uuid;
              (* Publish the cleared target before re-entering raw mode; the
                 same uuid/scope pair would otherwise coalesce and the row
                 would never observe the raw-mode transition. *)
              if reenter <> None then Runtime.flush_now ();
              Option.iter (fun u -> enter_edit ~scope:e.scope u (-1)) reenter
          | _ -> ()
        in
        (* Exit belongs to the editing session, even when its route changes
           while the save is pending. A newer session must remain intact. *)
        let p =
          if discard || mode = `Clear_value then (
            let* () =
              if discard then discard_library_entry e.uuid
              else Ops.apply_and_refresh [Ops.delete_blocks [e.uuid]] in
            finish_exit ();
            Js.Promise.resolve ())
          else commit_result ~after:finish_exit e.uuid buf
        in
        run_structure ~restore:(Some e) p (fun () -> ())

(* click outside the editor commits without selecting *)
let exit_edit ~select = exit_edit_impl (if select then `Select else `Commit)

let exit_editing_session (expected : S.editing) after =
  let rec exit () =
    match S.editing () with
    | Some current when current.S.epoch == expected.S.epoch
                        && current.S.uuid = expected.S.uuid
                        && current.S.scope = expected.S.scope ->
        if S.structure_pending () then enqueue_after_structure exit
        else if initial_click_pending current.S.uuid then
          (* Replay the continuation with the exit, once the click lands. *)
          S.pending_focus_actions :=
            S.make_focus_action S.Focus_action_control (fun () ->
                exit ();
                S.Focus_replay_consumed)
            :: !S.pending_focus_actions
        else begin
          exit_edit ~select:false;
          (* A clean editor may have exited synchronously even though its
             structure promise is still settling. *)
          if S.structure_pending () && S.editing () <> None
          then enqueue_after_structure after
          else after ()
        end
    | _ -> after ()
  in
  exit ()

let () = Dialogs_state.set_editing_exit_hook exit_editing_session

let blur_commit () = exit_edit_impl `Blur

(* route change: persist the live buffer without refreshing — the
   navigation itself reloads whatever route is current *)
let flush_edit () =
  drain_exit_input ();
  clear_pending_blur ();
  if S.ready () then
    match S.editing () with
    | None -> ()
  | Some e when S.is_draft e -> dismiss_draft e
  | Some e ->
      cancel_pending_focus ();
      let buf = Ops.trim_title e.uuid (live_buffer e.uuid) in
      let save =
        if buffer_needs_save e.uuid buf then Some (Ops.accept_save e.uuid buf)
        else (
          Option.iter Ops.release_save (Ops.take_pending_save_for e.uuid);
          None)
      in
      (if Lazy.force perf_keys then
         Printf.eprintf "PERF editing-clear src=flush uuid=%s\n%!" e.uuid);
      Editor_sink.invalidate e.uuid;
      S.clear_editor_start_pos ();
      S.set (fun st -> { st with S.editing = None });
      Option.iter (fun save ->
          match !active_split_batch with
          | Some batch when batch.running && batch.input_ready ->
              (* The final row still depends on this batch's accepted inserts. *)
              Queue.add
                { persist = (fun ~context:_ ~current:_ -> Js.Promise.resolve None)
                ; save = Some save; context = save.Ops.context; restore = e
                ; replay_after = !S.optimistic_input_seq
                ; reconcile_delay_ms = split_reconcile_delay_ms }
                batch.commits
          | _ -> ignore (Ops.save_pending save)) save

(* property value cells open their own inline editor — entering one
   exits block editing just like a click into another block *)
let () = S.close_block_editor := blur_commit

(* Run the context commit in the same turn that observes a clean editor. *)
let after_pending_input ?(dismiss_drafts = true) ?(keep_editor = fun () -> false) commit =
  let context = Runtime.repo (), Runtime.route () in
  let editing = S.editing () in
  let rec drain () =
    if context = (Runtime.repo (), Runtime.route ()) then !drain_navigation_input ();
    if context <> (Runtime.repo (), Runtime.route ()) then
      Js.Promise.reject (Failure "Editor context changed before input drained")
    else if not (S.replay_current editing (S.editing ())) then
      Js.Promise.reject (Failure "Draft activation changed before input drained")
    else if S.structure_pending () then
      let operation = Option.get !structure_owner in
      let* () = operation.S.structure_completion in
      drain ()
    else if not (Queue.is_empty S.pending_edit_actions) then begin
      S.drain_edit_actions ();
      drain ()
    end else if !drain_gate then
      Js.Promise.reject (Failure "Editor input replay is still active")
    else match List.rev !S.pending_focus_actions with
    | action :: rest ->
        (match replay_focus_action action rest with
         | S.Focus_replay_consumed -> drain ()
         | S.Focus_replay_waiting ->
             let* _ = Js.Promise.make (fun ~resolve ~reject:_ ->
               ignore (Ui_services.timers_timeout (fun () -> resolve Wire.Nil [@u]) (retry_delay_ms 0))) in
             drain ()
         | exception error -> Js.Promise.reject error)
    | [] ->
        let* () = Ops.flush_pending_save () in
        (* A blur can unmount the editor before title parsing has even
           reached the worker. Wait for the origin graph's queue as well. *)
        if Ops.saves_in_flight (fst context) then begin
          let* () = Ops.await_saves (fst context) in
          drain ()
        end else
        if context <> (Runtime.repo (), Runtime.route ())
           || not (S.replay_current editing (S.editing ()))
           || S.structure_pending () || not (Queue.is_empty S.pending_edit_actions)
           || !S.pending_focus_actions <> [] then drain () else
        match S.editing () with
        | Some _ when keep_editor () -> commit ()
        | Some e when S.is_draft e ->
            clear_pending_blur ();
            if dismiss_drafts then dismiss_draft e;
            commit ()
        | Some e ->
            let buffer = Ops.trim_title e.S.uuid (live_buffer e.S.uuid) in
            if buffer <> e.S.base then begin
              let* saved = Ops.save_pending_result (Ops.accept_save e.S.uuid buffer) in
              match saved with
              | None ->
                  (match S.editing () with
                   | Some live when live.S.epoch == e.S.epoch
                       && live.S.buffer = e.S.buffer && live.S.base = e.S.base ->
                       Js.Promise.reject (Failure "Editor save made no progress before context change")
                   | _ -> drain ())
              | Some _ ->
              S.set_silent (fun st ->
                  match st.S.editing with
                  | Some live when live.S.epoch == e.S.epoch && live.S.buffer = e.S.buffer ->
                      { st with S.editing = Some { live with S.base = buffer } }
                  | _ -> st);
              drain ()
            end else begin
              clear_pending_blur ();
              cancel_pending_focus ();
              Editor_sink.invalidate e.S.uuid;
              S.history_input_before := None;
              S.clear_editor_start_pos ();
              S.set (fun st -> { st with S.editing = None });
              commit ()
            end
        | None -> commit ()
  in
  drain ()

let enter_draft ~uuid ~scope ~buffer ~(owner : S.draft_owner) =
  if not (Ui_services.env_publishing ()) && owner#current then begin
    let context = Runtime.repo (), Runtime.route () in
    let selection_return =
      match S.selection_snapshot () with
      | None -> None
      | Some snapshot ->
          Some { S.draft_snapshot = snapshot; draft_context = context }
    in
    let install () =
      if context = (Runtime.repo (), Runtime.route ()) && owner#current then begin
        !(S.close_property_editor) ();
        S.history_input_before := None;
        let caret = String.length buffer in
        let editing = S.mk_editing ~caret ~owner:(S.Explicit_draft owner)
            ~selection_return ~uuid ~scope ~buffer ~base:buffer () in
        S.set (fun st -> {st with S.editing = Some editing;
          selection_scope = scope; selected = S.String_set.empty;
          selected_footer = None; anchor = None; action_bar = false});
        arm_focus (make_focus_request ~owner:(scope, editing.S.epoch) uuid caret)
      end;
      Js.Promise.resolve ()
    in
    ignore (after_pending_input install |> Js.Promise.catch (fun error ->
      Ui_services.log_error ("Draft editor activation failed", error);
      if owner#current then owner#dismiss;
      Js.Promise.resolve ()))
  end

let schedule_blur_commit ?(keep = fun () -> false) () =
  match S.editing () with
  | None -> ()
  | Some e ->
      pending_blur_uuid := Some e.uuid;
      ignore
        (Ui_services.timers_timeout
          (fun () ->
            match !pending_blur_uuid with
            | Some u ->
                let finish () =
                  if !pending_blur_uuid = Some u then begin
                    pending_blur_uuid := None;
                    match S.editing () with
                    | Some e' when e'.uuid = u && S.replay_current (Some e) (Some e') ->
                        if not (keep ()) then blur_commit ()
                    | _ -> ()
                  end
                in
                if initial_click_pending u then
                  S.pending_focus_actions :=
                    S.make_focus_action S.Focus_action_control (fun () ->
                      finish (); S.Focus_replay_consumed)
                    :: !S.pending_focus_actions
                else finish ()
            | None -> ())
          0)

(* ---- structure ops ---- *)

let ordered_block (block : Model.block) = block.block_order_list = Some "number"

let has_own_order_list (block : Model.block) = Option.is_some block.block_order_list

let focused_outliner_root scope =
  if S.is_page_scope scope then
    match Runtime.route () with Model.Block_zoom root -> Some root | _ -> None
  else Option.bind (S.block_source scope) (fun source -> source.S.focused_root)

let can_outdent_empty uuid parent index =
  index = List.length parent.Model.block_children - 1
  && match focused_outliner_root (S.interaction_scope ()) with
     | Some root -> uuid <> root && not (Model.block_has_uuid root parent)
     | None -> true

(* A trailing empty item under an ordered parent can continue at the parent level. *)
let drop_own_order_list uuid block buffer parent =
  has_own_order_list block && String.trim buffer = ""
  && match Lazy.force parent with
  | Some (Some parent, index) ->
      not (has_own_order_list parent && can_outdent_empty uuid parent index)
  | _ -> true

(* optimistic model edits apply to whichever store the block lives in:
   the standalone page route, or the day page inside current_journals.
   The worker delta stays authoritative and splices the real record over
   these placeholders when it lands *)
let optimistic_edit ?owner ?(before_publish = fun () -> ())
    (f : Model.page -> Model.page option) =
  let rec splice_journals acc = function
    | [] -> ()
    | (p : Model.page) :: rest -> (
        match f p with
        | Some p' ->
            before_publish ();
            Ops.send_refresh ?owner
              (Action.Journals_spliced (List.rev_append acc (p' :: rest)))
        | None -> splice_journals (p :: acc) rest)
  in
  match !Runtime.current_page with
  | None -> splice_journals [] !Runtime.current_journals
  | Some page ->
      Option.iter (fun page' ->
        before_publish ();
        Page_delta.mark_own_commit page';
        (let _ = Ui_services.perf_mark "optimistic:page-loaded" in
         Ops.send_refresh ?owner (Action.Page_loaded page'))) (f page);
      (* A pane can show the journals before the route follows its focus. *)
      if S.shows_journals () then splice_journals [] (Runtime.model ()).Model.journals

(* Apply the same splice to each mounted copy, staging the new editor
   exactly once before the first changed outline is published. *)
let optimistic_structure_edit ?owner ?(before_publish = fun () -> ()) transform =
  let staged = ref false in
  let stage () =
    if not !staged then (staged := true; before_publish ())
  in
  let splice root blocks =
    match transform blocks with
    | None -> None
    | Some next ->
        let projected = S.project_outline root next in
        match blocks, projected with
        | [old], [fresh] when old == fresh -> None
        | _ -> Some projected
  in
  Runtime.publish_together (fun () ->
    let root = focused_outliner_root "main" in
    optimistic_edit ?owner ~before_publish:stage (fun page ->
      Option.map (fun blocks -> { page with Model.page_blocks = blocks })
        (splice root page.Model.page_blocks));
    S.iter_writable_outlines (fun root blocks publish ->
      match splice root blocks with
      | None -> ()
      | Some next -> stage (); publish next))

(* The worker knows the graph hierarchy, not the UI's focused root. *)
let within_focused_root ~outdent uuid =
  match focused_outliner_root (S.selection_owner_scope (S.interaction_scope ())) with
  | Some root ->
      uuid <> root
      && (not outdent
          || match S.find_parent uuid with
             | Some (Some parent, _) -> parent.Model.block_uuid <> Some root
             | _ -> true)
  | _ -> true

let outline_rows ~scope =
  Option.map (List.filter_map (function Outliner_projection.Block row -> Some row | _ -> None))
    (projected_rows ~scope)

(* Structural edits are sent while the editor is still mounted at the
   origin. Redo must restore the destination, including the link's own
   nested scope when moving an embed root. *)
let move_history_opts ~scope ~destination ~original ~owner opts =
  if destination = owner then Ops.current_history_opts opts
  else
    let scope =
      if scope = owner then destination
      else
        let link = Option.get (S.find_in (S.blocks_in_scope owner) original) in
        Outliner_projection.embedded_scope ~scope:destination link in
    let before, _ = S.consume_history_before () in
    Ops.history_opts ~opts ~before ~after:(S.history_cursor ~scope ()) ()

(* Some moves are resolved by the worker against siblings on a different
   page. After refresh, only a unique occurrence can disambiguate a missing
   target, both for the original move and for history replay. *)
let visible_scope ~scope ~matches ~target =
  Option.bind (outline_rows ~scope) (fun rows ->
    let candidates = List.filter matches rows in
    match List.find_opt target candidates, candidates with
    | Some row, _ | None, [row] -> Some row.Outliner_projection.scope
    | _ -> None)

(* Follow a moved row only while the original editor or selection still owns
   it. Check the refreshed outline because a rejected or no-op move stays put. *)
let follow_move ?reveal ~scope ~destination ~original ~owner uuid =
  let editing = S.editing () and selected = S.selected () in
  let outline = S.selection_owner_scope scope in
  let moved_scope () =
    if destination = owner && scope = outline then Some scope
    else
      let matches row =
        let block = row.Outliner_projection.block in
        Model.block_has_uuid uuid block &&
        match block.block_original with
        | None -> original = uuid
        | Some (link, _) -> original = link in
      let target row =
        match row.Outliner_projection.block.block_original with
        | None -> row.scope = destination
        | Some (_, host) -> host = destination in
      visible_scope ~scope:outline ~matches ~target in
  fun () ->
    let show () = Option.iter !(S.scroll_key_into_view) reveal in
    match editing, S.editing () with
    | Some old, Some current when current.S.epoch == old.S.epoch
        && current.scope = scope && current.uuid = uuid ->
        Option.iter (fun destination ->
          if destination <> scope then begin
            S.set (fun st -> {st with S.editing = Some {current with scope = destination};
              selection_scope = destination});
            request_focus uuid current.model.caret
          end;
          show ()) (moved_scope ())
    | None, None when S.selection_scope () = scope && S.selected () == selected ->
        Option.iter (fun destination ->
          if destination <> scope then
            S.set (fun st -> {st with S.selection_scope = destination; selected_hosts = S.Hosts.empty});
          show ()) (moved_scope ())
    | _ -> ()

(* Only predict a single run of siblings. The worker resolves physical
   ancestry for mixed selections, which can include other copies in embeds. *)
let indent_sibling_run ~scope = function
  | [] -> false
  | [_] -> true
  | first :: _ as uuids ->
      match S.find_siblings_in_scope ~scope first with
      | None -> false
      | Some (siblings, index) ->
          let rec matches ids rows = match ids, rows with
            | [], _ -> true
            | id :: ids, row :: rows -> Model.block_has_uuid id row && matches ids rows
            | _, [] -> false in
          matches uuids (List.drop index siblings)

let apply_indent_outdent ~focus uuids indent =
  let scope = S.interaction_scope () in
  let original, owner = S.selected_owner_in_scope ~scope focus in
  let parent_original, destination =
    if indent then
      match S.prev_sibling ~scope:owner original with
      | Some ({Model.block_link = Some _; _} as link) ->
          None, Outliner_projection.embedded_scope ~scope:owner link
      | _ -> None, owner
    else
      match S.find_parent_in_scope ~scope:owner original with
      | Some (Some {Model.block_original = Some (link, host); _}, _) -> Some link, host
      | Some (Some p, _) when p.Model.block_link <> None -> p.block_uuid, owner
      | _ -> None, owner in
  let follow = follow_move ~scope ~destination ~original ~owner focus in
  let uuids = List.map (structural_uuid ~scope) uuids in
  (match S.editing (), !S.editor_start_pos with
   | Some e, None -> S.note_editor_start_pos_from_arrow e.S.model.Edit_model.caret
   | _ -> ());
  let opts = move_history_opts ~scope ~destination ~original ~owner (Wire.Map []) in
  let logical =
    match Wire.get (Runtime.model ()).Model.graph_config "editor/logical-outdenting?" with
    | Some (Wire.Bool b) -> b
    | _ -> false
  in
  let sibling_run = parent_original = None && indent_sibling_run ~scope:owner uuids in
  let operation =
    (* Quick Add filters roots by author. The stored left sibling may be hidden. *)
    if indent && owner = "quick-add" then
      match S.find_parent_in_scope ~scope:owner original with
      | Some (None, _) when sibling_run ->
          Option.bind (S.prev_sibling ~scope:owner original) (fun previous ->
            Option.map (Ops.move_blocks_bottom uuids)
              (S.rendered_block ~scope:owner previous).Model.block_uuid)
      | Some (Some _, _) -> Some (Ops.indent_outdent ~logical uuids true)
      | _ -> None
    else Some (Ops.indent_outdent ?parent_original ~logical uuids indent)
  in
  if sibling_run && Option.is_some operation then
    optimistic_structure_edit (fun blocks ->
        if indent then Model.indent_in_blocks blocks uuids
        else Model.outdent_in_blocks ~logical blocks uuids);
  match operation with
  | None -> Js.Promise.resolve ()
  | Some op ->
      let* () = Ops.apply_and_refresh ~opts [op] in
      follow ();
      Js.Promise.resolve ()

(* cljs keydown-new-block: Enter on an empty last child outdents it
   instead of inserting a sibling (when no right sibling exists) *)
let outdent_empty_last_child uuid e parent =
  if String.trim (live_buffer uuid) <> "" then false
  else
    match Lazy.force parent with
    | Some (Some parent, idx) when can_outdent_empty uuid parent idx ->
        with_focus_after ~restore:(Some e) uuid e.S.model.Edit_model.caret
          (apply_indent_outdent ~focus:uuid [uuid] false);
        true
    | _ -> false
(* cljs compute-fst-snd-block-text: the new block's half is triml'd *)
let ltrim s =
  let n = String.length s in
  let rec go i =
    if
      i < n
      && (s.[i] = ' ' || s.[i] = '\t' || s.[i] = '\r' || s.[i] = '\n'
         || s.[i] = '\012')
    then go (i + 1)
    else i
  in
  String.sub s (go 0) (n - go 0)

(* Keep optimistic row changes until the ordered commit batch catches up.
   Intermediate deltas could replace future placeholders or remount the
   active editor during repeated keys. *)
let split_batch_for () =
  match !active_split_batch with
  | Some batch when split_current batch && batch.input_ready -> batch
  | previous ->
      let entry = Option.get (Runtime.capture_reload_origin ()) in
      Option.iter retire_split previous;
      let batch =
        { owner = Ops.refresh_owner entry; commits = Queue.create (); running = false
        ; input_ready = false
        ; wake_reconcile = None; committed = 0
        ; restore = None; replay_after = 0; last_response = None }
      in
      active_split_batch := Some batch;
      batch

let enqueue_split batch ~context ~save ~restore ~reconcile_delay_ms persist =
  Queue.add { persist; save; context; restore; replay_after = !S.optimistic_input_seq;
              reconcile_delay_ms }
    batch.commits;
  if batch.running then wake_split_reconciliation batch
  else (
    batch.running <- true;
    if split_current batch then batch.input_ready <- true;
    let current () = split_current batch in
    let quick_add = restore.S.scope = "quick-add" in
    let refresh_quick_add () =
      Quick_add_state.refresh ~current:(fun () ->
        current () && Dialogs_state.is_open "quick-add") ()
    in
    let persist_save job =
      match job.save with
      | None -> Js.Promise.resolve ()
      | Some save -> Ops.save_pending ~current ~refresh_quick_add:(not quick_add) save
    in
    let rec drain_saves () =
      if Queue.is_empty batch.commits then Js.Promise.resolve () else
      let job = Queue.take batch.commits in
      let operation = let* () = persist_save job in drain_saves () in
      operation |> Js.Promise.catch (fun _ ->
          let* () = drain_saves () |> Js.Promise.catch (fun later ->
              Ui_services.log_error ("split origin save failed", later);
              Js.Promise.resolve ()) in
          operation)
    in
    let reconcile () =
      if not (current ()) then Js.Promise.resolve () else (
        batch.input_ready <- false;
        if quick_add then refresh_quick_add ()
        else
          let* () = Ops.refresh_via_delta ~owner:batch.owner batch.last_response in
          Ops.require_refresh_success batch.owner)
    in
    let rec drain reconcile_delay_ms =
      ignore (current ());
      if Queue.is_empty batch.commits then (
        if not (current ()) || not (Ui_services.env_paints_caret ())
           || !S.pending_edit_real > 0 || batch.committed >= 64 then
          reconcile ()
        else
          (* Keep fast repeats in the same optimistic view. Persist new
             commits immediately and merge their canonical rows together. *)
          let* () = Js.Promise.make (fun ~resolve ~reject:_ ->
            let resume value = batch.wake_reconcile <- None; resolve value [@u] in
            let timer = Ui_services.timers_timeout resume reconcile_delay_ms in
            batch.wake_reconcile <- Some (fun () ->
              Ui_services.timers_clear_timeout timer;
              resume ())) in
          if Queue.is_empty batch.commits then reconcile () else drain reconcile_delay_ms)
      else (
        let job = Queue.take batch.commits in
        batch.restore <- Some job.restore;
        batch.replay_after <- job.replay_after;
        let operation = let* () = persist_save job in
         let* response = job.persist ~context:job.context ~current in
         batch.committed <- batch.committed + 1;
         if current () then batch.last_response <- response;
         drain job.reconcile_delay_ms in
        operation |> Js.Promise.catch (fun _ ->
            let* () = drain_saves () |> Js.Promise.catch (fun later ->
                Ui_services.log_error ("split origin save failed", later);
                Js.Promise.resolve ()) in
            operation))
    in
    let recover is_current =
      if split_owned batch && is_current then begin
        batch.input_ready <- false;
        (match S.editing () with
         | Some e -> Option.iter Ops.release_save (Ops.take_pending_save_for e.S.uuid)
         | None -> ());
        let queued = Queue.copy S.pending_edit_actions in
        Queue.clear S.pending_edit_actions;
        List.rev !S.optimistic_input_replay
        |> List.iter (fun (seq, replay) ->
            if seq > batch.replay_after then
              S.enqueue_edit_action ~real:true (fun () -> if current () then replay ()));
        S.optimistic_input_replay := [];
        Queue.iter (fun f -> Queue.add f S.pending_edit_actions) queued
      end;
      batch.restore
    in
    let current_guard =
      { structure_current = current
      ; structure_owned = (fun () -> split_owned batch)
      ; structure_refresh = (fun () ->
          if quick_add then refresh_quick_add ()
          else (
            batch.owner.outcome <- None;
            Option.iter (fun editing ->
              match S.block_source editing.S.scope with
              | Some { S.publish_blocks = Some _; _ } ->
                  Runtime.run_sync_subs [Subs_state.watch_key_uuid "entity" editing.S.uuid]
              | _ -> ()) batch.restore;
            let* () = Ops.refresh_page_then ~owner:batch.owner
                (fun () -> Js.Promise.resolve ()) in
            Ops.require_refresh_success batch.owner))
      ; structure_finish = (fun () -> retire_split batch)
      }
    in
    let p = drain reconcile_delay_ms in
    run_structure ~recover ~current_guard ~restore:(Some restore) p (fun () ->
        S.optimistic_input_replay := [];
        match S.editing () with
        | Some e -> request_focus e.S.uuid e.S.model.Edit_model.caret
        | None -> ()))

let can_split_optimistically uuid =
  match S.editing (), S.find uuid with
  | Some e, Some b when e.S.uuid = uuid ->
      String.trim e.S.buffer <> "" ||
      (let parent = lazy (S.find_parent uuid) in
       not (ordered_block b || drop_own_order_list uuid b e.S.buffer parent)
       && match Lazy.force parent with
       | Some (Some parent, idx) -> not (can_outdent_empty uuid parent idx)
       | _ -> true)
  | _ -> false

let split_at_cursor uuid =
  match (S.editing (), S.find uuid) with
  | Some e, Some b when e.uuid = uuid ->
      let parent = lazy (S.find_parent uuid) in
      let perf = Sys.getenv_opt "LOGSEQ_PERF" <> None in
      let t_last = ref (if perf then Ui_services.time_now () else 0.) in
      let mark name =
        if perf then (
          let now = Ui_services.time_now () in
          Printf.eprintf "[perf] split.%s %.1fms\n%!" name
            (now -. !t_last);
          t_last := now)
      in
      mark "entry";
      let buf = e.S.buffer
      and pos, selection_end = sel_span_of e.S.model in
      if blank_library_entry e b buf then
        exit_edit ~select:false
      else if (ordered_block b && String.trim buf = "")
              || drop_own_order_list uuid b buf parent then (
        let remove = Ops.remove_block_property uuid "logseq.property/order-list-type" in
        let apply =
          if buffer_needs_save uuid buf then Ops.apply_parsed_and_refresh ~rest:[remove] [uuid, buf]
          else Ops.apply_and_refresh [remove] in
        with_focus_after ~restore:(Some e) uuid 0 apply)
      else if outdent_empty_last_child uuid e parent then ()
      else
        let pos = max 0 (min pos (String.length buf)) in
        let prefix = String.sub buf 0 pos in
        let suffix = ltrim (String.sub buf selection_end (String.length buf - selection_end)) in
        let focused_root = focused_outliner_root e.scope = Some uuid in
        let above = not focused_root && String.trim prefix = ""
                    && String.trim suffix <> "" in
        let source = Ops.is_source_block b in
        let head = if above then (if selection_end <> pos then suffix else buf) else prefix in
        let before = if source then head else String.trim head in
        let after = if above then "" else suffix in
        let new_uuid = Ui_services.env_random_uuid () in
        let collapsed_or_leaf =
          b.Model.block_children = [] || S.is_collapsed_in ~scope:e.S.scope uuid in
        let insert_target, source_scope =
          if collapsed_or_leaf
          then S.original_owner_in_scope ~scope:e.S.scope uuid
          else uuid, e.S.scope in
        let library = library_context ~scope:source_scope () in
        let sibling = not focused_root && (above || library || collapsed_or_leaf) in
        let expand_parent =
          if focused_root && Option.is_some (Property_navigation.field_owner e.scope)
             && S.effective_collapsed ~scope:e.scope b then (
            S.set_collapsed ~scope:e.scope uuid false;
            [Ops.collapse_expand [uuid, false]])
          else [] in
        mark "prelude";
        let opts = Ops.history_opts ~opts:(Ops.op_opts "insert-blocks")
            ~before:(S.consume_history_before_editing e)
            ~after:(S.history_editing
              (S.mk_editing ~uuid:new_uuid ~buffer:after ~scope:source_scope ~base:after ())) () in
        (* Capture this block's debounce now, before the next editor can
           schedule a save for a UUID the worker has not inserted yet. *)
        let context = Runtime.model () in
        let batch = split_batch_for () in
        let save = Ops.take_pending_save () in
        (* Splitting at the end of a clean, unchanged row needs only
           the insertion. Avoid re-parsing and writing its title. *)
        let native_editor = Ui_services.env_paints_caret () in
        let insert_only = native_editor && save = None && not source && not library && not above
          && before = b.block_title && before = e.S.base && after = ""
          && Ops.pending_autosave_revision uuid = None in
        let persist ~context ~current =
          (* UI ownership may expire, but accepted edits retain their origin. *)
          let origin_repo = Option.get context.Model.repo in
          let prepare_next = Ops.block_map_parsed_source ~page:library ~origin_repo
              ~source:false new_uuid after in
          let prepare_source =
            if insert_only then Js.Promise.resolve [] else
              let* block = Ops.block_map_parsed_source ~origin_repo ~source uuid before in
              Js.Promise.resolve [Ops.op "save-block" [block; Wire.Map []]] in
          let* source_ops = prepare_source in
          let* next = prepare_next in
          Ops.submit_result ~current context opts
            (source_ops @ expand_parent @ [Ops.insert_blocks [next] insert_target ~sibling]
            @ if above then [ Ops.move_blocks [ insert_target ] new_uuid ~sibling:true ] else [])
        in
        mark "ops";
        let editing = S.mk_editing ~uuid:new_uuid ~buffer:after ~scope:source_scope ~base:after () in
        let set_editor set =
          (* Paint the saved title during the handoff to the new editor. *)
          if not insert_only then S.override_title uuid (Ops.normalized_title uuid before);
          set (fun st -> {st with S.editing = Some editing}) in
        let staged = ref false in
        (* Publish the row splice and its editor handoff in one signal flush. *)
        let before_publish () =
          if native_editor && split_current batch then begin
            staged := true;
            set_editor S.set_silent
          end in
        let display_before = if insert_target = uuid then before else
            (Option.get (S.find insert_target)).Model.block_title in
        let new_block = Model.empty_block ~uuid:new_uuid ~title:after ~is_page:library in
        optimistic_structure_edit ~owner:batch.owner ~before_publish (fun blocks ->
          Model.split_insert_blocks ~above ~inherit_order_list:true blocks
            ~uuid:insert_target ~before:display_before ~new_block ~sibling);
        mark "splice";
        if split_current batch then begin
          if not !staged then set_editor S.set;
          if Lazy.force perf_keys then
            Printf.eprintf "PERF editing-set src=split uuid=%s\n%!" new_uuid;
          S.click_point := None;
          request_focus new_uuid 0;
        end;
        enqueue_split batch ~context ~save ~restore:e
          ~reconcile_delay_ms:split_reconcile_delay_ms persist;
        mark "focus-arm"
  | _ -> ()

(* shift+Enter on a code surface (or any non-splitting editor) appends a
   fresh sibling after the block — cljs insert-new-block! *)
let insert_sibling_after ?(after_insert = fun _ -> Js.Promise.resolve ())
    ?(force_sibling = false) ?source uuid =
  let active =
    match S.editing () with
    | Some e when e.uuid = uuid -> Some e
    | _ -> None
  in
  match active, source, S.find uuid with
  | None, None, _ -> ()
  | _, _, None -> ()
  | active, source, Some b ->
      (match S.editing () with
       | Some current when current.S.uuid <> uuid -> save_if_dirty current.S.uuid
       | _ -> ());
      let source =
        match source with Some source -> source | None -> live_buffer uuid
      in
      let scope =
        match active with Some e -> e.S.scope | None -> scope_of_uuid uuid
      in
      let buf = Ops.trim_title uuid source in
      let new_uuid = Ui_services.env_random_uuid () in
      let library = library_context ~scope () in
      let sibling =
        force_sibling || library || S.is_collapsed_in ~scope uuid
        || b.Model.block_children = []
      in
      let p =
        let* m = Ops.block_map_parsed uuid buf in
        let* () =
          Ops.apply_and_refresh ~opts:(Ops.op_opts "insert-blocks")
            [ Ops.op "save-block" [ m; Wire.Map [] ]
            ; Ops.insert_blocks
                [ Ops.block_map ~title:"" ~page:library new_uuid ]
                uuid ~sibling ]
        in
        after_insert new_uuid
      in
      optimistic_structure_edit (fun blocks ->
          Model.split_insert_blocks blocks ~uuid ~before:buf
            ~new_block:
              (Model.empty_block ~uuid:new_uuid ~title:"" ~is_page:library)
            ~sibling);
      (* the exit-edit repaint lands before the worker delta — pin the
         saved title so the row doesn't flash the stale title *)
      S.override_title uuid (Ops.normalized_title uuid buf);
      (* S.set (not silent): the old sink must unmount before the
         next keypress, or keystrokes keep landing in the stale editor *)
      (if Lazy.force perf_keys then
         Printf.eprintf "PERF editing-set src=sibling uuid=%s\n%!" new_uuid);
      S.set (fun st ->
          { st with
            S.editing =
              Some
                (S.mk_editing ~uuid:new_uuid ~buffer:"" ~scope
                   ~base:"" ())
          });
      with_focus_after ~restore:active new_uuid 0 p

let move_children_ops (b : Model.block) target_uuid =
  match
    List.filter_map (fun c -> c.Model.block_uuid) b.Model.block_children
  with
  | [] -> []
  | uuids -> [ Ops.move_blocks uuids target_uuid ~sibling:false ]

let is_parent_of (parent : Model.block) uuid =
  List.exists
    (fun c -> c.Model.block_uuid = Some uuid)
    parent.Model.block_children

let same_parent a_uuid b_uuid =
  match (S.find_parent a_uuid, S.find_parent b_uuid) with
  | Some (p1, _), Some (p2, _) -> (
      match (p1, p2) with
      | None, None ->
          (match S.journals_in_scope (S.interaction_scope ()) with
           | None -> true
           | Some journals ->
               List.exists (fun (page : Model.page) ->
                 let roots = page.page_blocks in
                 List.exists (Model.block_has_uuid a_uuid) roots
                 && List.exists (Model.block_has_uuid b_uuid) roots) journals)
      | Some p, Some q -> p.Model.block_uuid = q.Model.block_uuid
      | _ -> false)
  | _ -> false

(* A block with children can merge only within its sibling list. *)
let boundary_merge_allowed (source : Model.block) (target : Model.block) =
  not (protected_comment source || protected_comment target)
  && (source.block_children = [] ||
      match source.block_uuid, target.block_uuid with
      | Some source, Some target -> same_parent source target
      | _ -> false)

(* Library rows are page nodes. Concatenating two of them would fuse two
   pages and reparent one page's children, so only the explicit empty-row
   deletion paths may cross this boundary. *)
let library_page_boundary ~scope (source : Model.block) (target : Model.block) =
  library_context ~scope () && source.block_is_page && target.block_is_page

let discard_library_entry_and_focus (editing : S.editing) neighbor caret =
  run_structure ~restore:(Some editing) (discard_library_entry editing.uuid)
    (fun () -> enter_edit ~scope:editing.scope neighbor caret)

let merge_source ~markup left right =
  let whitespace = function ' ' | '\t' | '\r' | '\n' -> true | _ -> false in
  let trailing_link_kind () =
    match List.find_opt
      (fun (r : Edit_runs.run) -> r.kind <> Edit_runs.Delim)
      (List.rev (Edit_runs.runs left)) with
      | Some { Edit_runs.cls; _ } ->
          let classes = String.split_on_char ' ' cls in
          if List.mem "ed-url" classes then `Bare_url
          else if List.mem "ed-tag" classes
                  || List.exists
                    (fun c -> List.mem c [ "ed-page-ref"; "ed-block-ref"; "ed-link" ])
                    classes
          then `Closed_link
          else `No_link
      | _ -> `No_link
  in
  let link_kind = trailing_link_kind () in
  let ends_in_link =
    match link_kind with
    | `Bare_url | `Closed_link -> true
    | `No_link -> false
  in
  let ends_in_bare_tag =
    String.contains left '#' && Title_refs.ends_in_bare_tag left
  in
  let separator =
    markup && left <> "" && right <> ""
    && not (whitespace left.[String.length left - 1] || whitespace right.[0])
    (* Some bare tags render as plain text or span multiple runs. *)
    && (ends_in_link || ends_in_bare_tag)
    (* Closed refs and tags cannot continue through punctuation. Bare URLs
       can: comma and semicolon are valid URL bytes, so they still need a
       separator to preserve the original link extent. A tag can only start
       after a name boundary; use the actual final byte because emphasis
       delimiters may follow the trailing token. *)
    && (link_kind = `Bare_url
        || (right.[0] = '#'
            && (left.[String.length left - 1] = '#'
                || not (Title_refs.is_name_end left.[String.length left - 1])))
        || not (Title_refs.is_name_end right.[0]))
  in
  let prefix = left ^ (if separator then " " else "") in
  prefix ^ right, String.length prefix

let page_embed scope =
  not (S.is_page_scope scope) && S.is_page_scope (S.selection_owner_scope scope)

let remove_embedded_leaf scope (block : Model.block) uuid =
  if page_embed scope && block.block_children = [] && block.block_link = None then
    optimistic_structure_edit (fun blocks -> Model.delete_in_blocks blocks uuid)

let with_empty_previous editing (previous : Model.block) previous_uuid f =
  let uuid = editing.S.uuid in
  let route_scope = match Runtime.route () with
    | Model.Block_zoom id -> "zoom-" ^ id
    | _ -> "main" in
  if Ui_services.env_paints_caret () && S.selection_owner_scope editing.S.scope = route_scope
     && previous.block_children = [] && previous.block_link = None
     && not (preserve_empty_title previous)
     && String.trim (S.title_for previous_uuid previous.block_title) = "" then
    let apply page = f page ~before:uuid previous_uuid in
    match !Runtime.current_page with
    | Some page -> apply page
    | None -> List.find_map apply (Runtime.model ()).Model.journals
  else None

let empty_previous_splice editing previous previous_uuid =
  with_empty_previous editing previous previous_uuid (fun page ~before uuid ->
    Option.map ignore (Model.block_followed_by page ~before uuid))

let can_backspace_optimistically uuid =
  match S.editing () with
  | Some editing when editing.S.uuid = uuid && Ui_services.env_paints_caret () ->
      (match S.prev_visible ~scope:editing.S.scope uuid with
       | Some ({Model.block_uuid = Some previous_uuid; _} as previous) ->
           Option.is_some (with_empty_previous editing previous previous_uuid
             (fun page ~before uuid ->
               match Model.block_followed_by page ~before uuid with
               | Some next when not (ordered_block next || preserve_empty_title next) -> Some ()
               | _ -> None))
       | _ -> false)
  | _ -> false

(* Backspace at caret 0: merge current into previous visible block *)
let merge_prev uuid =
  let remove_number e buf =
    with_focus_after ~restore:(Some e) uuid 0
      (Ops.apply_parsed_and_refresh
         ~rest:[Ops.remove_block_property uuid "logseq.property/order-list-type"]
         [uuid, buf]) in
  let editing = S.editing () in
  let scope = match editing with Some e -> e.scope | None -> "main" in
  let root = text_value_root ~scope uuid in
  let current = match root with Some _ -> root | None -> S.find uuid in
  match editing, current, S.prev_visible ~scope uuid with
  | Some e, Some b, None
    when e.uuid = uuid && ordered_block b && not (preserve_empty_title b) ->
      if Runtime.route () <> Model.Block_zoom uuid then remove_number e (live_buffer uuid)
  | Some e, Some _, None when e.uuid = uuid && Option.is_some root ->
      exit_edit_impl `Clear_value
  | Some e, Some b, Some prev when e.uuid = uuid -> (
      match prev.Model.block_uuid with
      | None -> ()
      | Some prev_uuid ->
          let buf = live_buffer uuid in
          if preserve_empty_title b then ()
          else if ordered_block b then remove_number e buf
          else if blank_library_entry e b buf then
            discard_library_entry_and_focus e prev_uuid (-1)
          else if library_page_boundary ~scope:e.scope b prev then (
            if prev.block_title = "" && same_parent uuid prev_uuid
               && S.title_for prev_uuid prev.block_title = ""
               && Ops.pending_autosave_revision prev_uuid = None then
              with_focus_after ~restore:(Some e) uuid 0 (discard_library_entry prev_uuid))
          else if not (boundary_merge_allowed b prev) then ()
          else match empty_previous_splice e prev prev_uuid with
          | Some () ->
            let context = Runtime.model () in
            let batch = split_batch_for () in
            let save = Ops.take_pending_save () in
            let opts = Ops.history_opts ~opts:(Ops.op_opts "delete-blocks")
              ~before:(S.consume_history_before_editing e) ~after:(S.history_cursor ()) () in
            optimistic_structure_edit ~owner:batch.owner (fun blocks ->
              Model.delete_in_blocks ~before:uuid blocks prev_uuid);
            (* Reconcile a confirmed blank deletion before the next slower repeat. *)
            enqueue_split batch ~context ~save ~restore:e ~reconcile_delay_ms:16
              (fun ~context ~current ->
                Ops.submit_result ~current context opts [Ops.delete_blocks [prev_uuid]])
          | None when
            String.trim prev.Model.block_title = ""
            && not (preserve_empty_title prev)
            && not (is_parent_of prev uuid)
          -> (
            (* empty prev: current moves after it, prev dies *)
            let delete = Ops.delete_blocks [prev_uuid] in
            let ops =
              if same_parent uuid prev_uuid then (
                optimistic_structure_edit (fun blocks -> Model.delete_in_blocks blocks prev_uuid);
                [delete])
              else [Ops.move_blocks [uuid] prev_uuid ~sibling:true; delete] in
            if buf <> e.S.model.Edit_model.source then
              S.set (fun st ->
                { st with
                  S.editing =
                    Some
                      (S.with_model e (Edit_model.set_source e.S.model buf))
                });
            with_focus_after ~restore:(Some e) uuid 0
              (Ops.apply_and_refresh
                 ~opts:(Ops.history_opts ~opts:(Ops.op_opts "delete-blocks")
                   ~before:(S.consume_history_before_editing e) ~after:(S.history_cursor ()) ()) ops))
          | None when buf = "" && b.block_title = "" && e.base = ""
                      && b.block_children = [] && b.block_link = None
                      && not (Ops.is_source_block b || Ops.is_source_block prev)
                      && Ops.pending_autosave_revision uuid = None
                      && Ops.pending_autosave_revision prev_uuid = None
                      && ((e.scope = "main" && Ui_services.env_paints_caret ())
                          || page_embed e.scope)
                      && not (String.contains prev.block_title '[')
                      && S.title_for prev_uuid prev.block_title = prev.block_title ->
              (* Backspace on an empty leaf only removes the leaf. Keep
                 the previous title and hand off focus in the same splice. *)
              let before = S.consume_history_before_editing e in
              let operation =
                let title = prev.block_title in
                let caret = String.length title in
                let target = S.mk_editing ~caret ~uuid:prev_uuid ~buffer:title
                    ~scope:e.scope ~base:title () in
                let opts = Ops.history_opts ~opts:(Ops.op_opts "delete-blocks")
                    ~before ~after:(S.history_editing target) () in
                optimistic_structure_edit ~before_publish:(fun () ->
                  S.set_silent (fun st -> {st with S.editing = Some target}))
                  (fun blocks -> Model.delete_in_blocks blocks uuid);
                request_focus prev_uuid caret;
                Ops.apply_and_refresh ~opts [Ops.delete_blocks [uuid]] in
              run_structure ~restore:(Some e) operation (fun () -> ())
          | None -> (
            (* title_for (override ?? model): prev's commit may still be
               in flight — the debounced save's delta only lands with
               this op, and the model title would drop typed text *)
            let ptitle = S.title_for prev_uuid prev.Model.block_title in
            let merge = merge_source ~markup:(not (Ops.is_source_block prev)) in
            (* the merged-away row repaints before the delete lands — pin
               its live buffer so it doesn't flash the stale title *)
            S.override_title uuid (Ops.normalized_title uuid buf);
            let context = Runtime.repo (), Runtime.route () in
            let p = (let* sop =
                 Ops.save_block_parsed ~retract_attributes:(not (preserve_empty_title prev))
                   prev_uuid (fst (merge ptitle buf))
               in
               let ops =
                 move_children_ops b prev_uuid
                 @ [ Ops.delete_blocks [ uuid ]; sop ]
               in
               let* pbuf = Ops.title_for_edit (String.trim ptitle) in
               let merged, caret = merge pbuf buf in
              if context <> (Runtime.repo (), Runtime.route ()) then Js.Promise.resolve ()
              else (
              S.set (fun st ->
                  { st with
                    S.editing =
                      Some
                        (S.mk_editing ~caret ~uuid:prev_uuid ~buffer:merged
                           ~scope:e.scope ~base:merged ()) });
              remove_embedded_leaf e.scope b uuid;
              request_focus prev_uuid caret;
              Ops.apply_and_refresh
                ~opts:(Ops.history_opts ~opts:(Ops.op_opts "delete-blocks")
                  ~before:(S.consume_history_before_editing e) ~after:(S.history_cursor ()) ()) ops)) in
            run_structure ~restore:(Some e) p (fun () ->
              if S.editing_uuid () = Some prev_uuid then
                request_focus prev_uuid (caret_of prev_uuid))))
  | _ -> ()

(* children of b except [except_uuid] -> move under target *)
let move_children_except_ops (b : Model.block) except_uuid target_uuid =
  match
    List.filter_map
      (fun c ->
        if c.Model.block_uuid = Some except_uuid then None
        else c.Model.block_uuid)
      b.Model.block_children
  with
  | [] -> []
  | uuids -> [ Ops.move_blocks uuids target_uuid ~sibling:false ]

(* the merge itself, once the surface has gone quiet *)
let merge_next_now uuid =
  match
    ( S.editing ()
    , S.find uuid
    , S.next_visible ~scope:(match S.editing () with Some e -> e.scope | None -> "main") uuid )
  with
  | Some e, Some b, Some next when e.uuid = uuid -> (
      match next.Model.block_uuid with
      | None -> ()
      | Some next_uuid ->
          let buf = live_buffer uuid in
          (* cljs boundary-merge-allowed?(next-block, current-block): a
             next-block with children cannot merge/delete across a parent
             boundary — gates both the empty-delete and the merge path *)
          if S.effective_collapsed ~scope:e.scope b
             || b.Model.block_is_page <> next.Model.block_is_page
             || not (boundary_merge_allowed next b) then ()
          else if library_page_boundary ~scope:e.scope b next then (
            if blank_library_entry e b buf && not (preserve_empty_title b) then
              discard_library_entry_and_focus e next_uuid 0)
          else if String.trim buf = "" && not (preserve_empty_title b) then (
            (* cljs input-empty + delete-concat: the empty current block
               is deleted, its children reparented to next, next is
               edited at caret 0 *)
            let ops =
              move_children_except_ops b next_uuid next_uuid
              @ (if is_parent_of b next_uuid then
                   [ Ops.move_blocks [ next_uuid ] uuid ~sibling:true ]
                 else [])
              @ [ Ops.delete_blocks [ uuid ] ]
            in
            (* the row repaints before the delete lands — pin its live
               (empty) buffer so it doesn't flash the stale title *)
            S.override_title uuid (Ops.normalized_title uuid buf);
            let context = Runtime.repo (), Runtime.route () in
            let p = (let* nbuf =
                 Ops.title_for_edit
                   (String.trim
                      (S.title_for next_uuid next.Model.block_title))
               in
              if context <> (Runtime.repo (), Runtime.route ()) then Js.Promise.resolve ()
              else (
              S.set (fun st ->
                  { st with
                    S.editing =
                      Some
                        (S.mk_editing ~uuid:next_uuid ~buffer:nbuf
                           ~scope:e.scope ~base:nbuf ()) });
              remove_embedded_leaf e.scope b uuid;
              request_focus next_uuid 0;
              Ops.apply_and_refresh
                ~opts:(Ops.history_opts ~opts:(Ops.op_opts "delete-blocks")
                  ~before:(S.consume_history_before_editing e) ~after:(S.history_cursor ()) ()) ops)) in
            run_structure ~restore:(Some e) p (fun () ->
              if S.editing_uuid () = Some next_uuid then request_focus next_uuid 0))
          else (
            let ops =
              move_children_ops next uuid @ [ Ops.delete_blocks [ next_uuid ] ]

            in
            let context = Runtime.repo (), Runtime.route () in
            let p = (let* nbuf =
                 Ops.title_for_edit
                   (String.trim
                      (S.title_for next_uuid next.Model.block_title))
               in
               let merged, caret = merge_source ~markup:(not (Ops.is_source_block b)) buf nbuf in
              if context <> (Runtime.repo (), Runtime.route ()) then Js.Promise.resolve ()
              else (
              S.set (fun st ->
                  { st with
                    S.editing =
                      Some
                        (S.mk_editing ~caret ~uuid
                           ~buffer:merged ~scope:e.scope ~base:merged ())
                  });
              remove_embedded_leaf e.scope next next_uuid;
              request_focus uuid caret;
              Ops.apply_parsed_and_refresh
                   ~opts:(Ops.history_opts ~opts:(Ops.op_opts "delete-blocks")
                     ~before:(S.consume_history_before_editing e) ~after:(S.history_cursor ()) ())
                   ~retract_attributes:(not (preserve_empty_title b))
                   ~rest:ops [ (uuid, merged) ])) in
            run_structure ~restore:(Some e) p (fun () ->
              if S.editing_uuid () = Some uuid then request_focus uuid (caret_of uuid))))
  | _ -> ()

(* Delete at end: merge next visible block into current. The merge only
   commits once the surface is input-quiet: a keystroke still in flight
   (queued behind a structure op, or dispatched between the arming key
   and the deferred commit) supersedes the plan — a continuous second
   Delete must not produce a merge at all. A merge_next arriving while
   a plan is armed is part of the same burst: the armed plan already
   supersedes it. *)
let merge_next uuid =
  match !S.merge_plan_seq with
  | Some _ -> ()
  | None ->
      let plan = !S.edit_input_seq in
      S.merge_plan_seq := Some plan;
      let context = Runtime.repo (), Runtime.route () in
      ignore
        (Ui_services.timers_timeout
           (fun () ->
             match !S.merge_plan_seq with
             | Some s when s = plan ->
                 S.merge_plan_seq := None;
                 if !S.edit_input_seq = plan
                    && context = (Runtime.repo (), Runtime.route ())
                 then merge_next_now uuid
             | _ -> ())
           0)

(* ---- selection ---- *)

type selection_row =
  { id : string
  ; owner : string * string
  ; depth : int
  ; footer : string option
  }

let selection_rows ~scope =
  let row ~scope ~depth ?footer (block : Model.block) =
    Option.map (fun id ->
      {id; owner = Option.value block.block_original ~default:(id, scope); depth; footer})
      block.block_uuid in
  match outline_rows ~scope with
  | Some rows -> List.filter_map (fun (r : Outliner_projection.block_row) ->
      row ~scope:r.scope ~depth:r.depth ?footer:r.page_uuid r.block) rows
  | None ->
      S.map_visible ~scope:(S.selection_owner_scope scope) (fun ~scope ~depth b ->
        row ~scope ~depth b) |> List.filter_map Fun.id

let flat_uuids () =
  List.map (fun row -> row.id) (selection_rows ~scope:(S.interaction_scope ()))

let selection_forest () =
  let model = Runtime.model () in
  let scope = S.selection_owner_scope (S.selection_scope ()) in
  let main_scope =
    scope = "main"
    || match Runtime.route () with Model.Block_zoom u -> scope = "zoom-" ^ u | _ -> false
  in
  if not main_scope then
    (match S.outliner_blocks_in_scope scope with Some blocks -> blocks | None -> [])
  else
    let pages = match model.Model.route_page with Some p -> [p] | None -> model.journals in
    List.concat_map
      (fun (p : Model.page) -> match p.page_uuid with
         | Some uuid ->
             [{ (Model.empty_block ~uuid ~title:p.page_title ~is_page:true) with
                Model.block_db_id = p.page_db_id
              ; block_icon = p.page_icon
              ; block_children = p.page_blocks }]
         | None -> p.page_blocks)
      pages

type selected_snapshot =
  { selection : S.String_set.t
  ; scope : string
  ; uuids : string list
  ; blocks : Model.block list
  ; roots : Model.block list
  ; unresolved : S.String_set.t
  }

let matches_selection hosts uuid owner =
  match S.Hosts.find_opt uuid hosts with
  | Some placement -> placement = owner
  | None -> true

let selected_snapshot ?(for_delete = false) () =
  let state = S.selection_state () in
  let selection = state.selected in
  let seen = ref S.String_set.empty and ordered = ref [] in
  let blocks = ref [] and roots = ref [] in
  let remaining = ref (S.String_set.cardinal selection) in
  let rec walk ~nested scope under_selected = function
    | (raw : Model.block) :: rest when !remaining > 0 ->
      let child_scope, b, original =
        match raw.block_original, raw.block_link, raw.block_embed_children with
        | None, Some _, [target] ->
            Outliner_projection.embedded_scope ~scope raw, target, Some (Option.get raw.block_uuid, scope)
        | _ -> S.static_row_scope ~scope ~nested raw, raw, raw.block_original in
      let selected = Option.exists (fun u -> S.String_set.mem u selection) b.block_uuid in
      (match b.block_uuid with
       | Some u when selected && not (S.String_set.mem u !seen)
                     && matches_selection state.selected_hosts u
                          (Option.value original ~default:(u, scope)) ->
           decr remaining;
           seen := S.String_set.add u !seen;
           ordered := u :: !ordered;
           blocks := b :: !blocks;
           if not under_selected then roots := b :: !roots
       | _ -> ());
      if !remaining > 0 then (
        (* Only the chosen occurrence supplies the host, but all projections
           share its children. A real page detaches without its children. *)
        let covers_children = selected && (not for_delete || not b.block_is_page
          || Option.is_some original) in
        walk ~nested:true child_scope (under_selected || covers_children) (S.children_of b));
      walk ~nested scope under_selected rest
    | _ -> ()
  in
  if !remaining > 0 then
    walk ~nested:false (S.selection_owner_scope state.selection_scope) false (selection_forest ());
  let unresolved = S.String_set.diff selection !seen in
  (* Selection membership survives virtualization and transient model reloads. *)
  { selection; scope = S.selection_scope (); roots = List.rev !roots
  ; blocks = List.rev !blocks; unresolved
  ; uuids = List.rev !ordered @ S.String_set.elements unresolved }

(* Worker operations consume document order, never UUID sort order. *)
let selected_uuids () =
  (selected_snapshot ()).uuids

let index_of lst u =
  let rec go i = function
    | x :: _ when x = u -> i
    | _ :: rest -> go (i + 1) rest
    | [] -> -1
  in
  go 0 lst

(* the page-title row is a selectable .ls-block that sits above every
   block without being part of the flat list — a selection anchored on
   it extends down into the blocks *)
let anchor_is_page_title anchor =
  let model = Runtime.model () in
  let pages = match model.Model.route_page with Some p -> [p] | None -> model.journals in
  List.exists (fun (p : Model.page) -> p.page_uuid = Some anchor) pages

(* range anchor..head (inclusive) in visible order; [] when either
   endpoint isn't a visible block (e.g. a journal row's page uuid from a
   co-mounted virt list extending on the same scroller) *)
let selection_range ?head_scope ?head_owner anchor head =
  let scope = S.selection_scope () in
  let rows = List.map (fun r -> r.id, r.owner) (selection_rows ~scope) in
  let index uuid owner =
    List.find_index (fun (u, host) -> u = uuid && Option.fold ~none:true ~some:((=) host) owner) rows in
  let start = S.range_anchor_owner ~scope anchor in
  let finish = match head_owner with
    | Some _ as owner -> owner
    | None -> Option.map (fun scope -> S.original_owner_in_scope ~scope head) head_scope in
  let ia = match index anchor (Some start) with
    | None -> index anchor None
    | found -> found in
  match ia, index head finish with
  | Some a, Some b ->
      let lo, hi = min a b, max a b in
      List.filteri (fun i _ -> i >= lo && i <= hi) rows
  | None, Some b when anchor_is_page_title anchor ->
      (anchor, start) :: List.filteri (fun i _ -> i <= b) rows
  | _ -> []

let range_between anchor head = List.map fst (selection_range anchor head)

(* Down skips the current subtree. Up finds the preceding visible row. *)
let selection_neighbor ~selected rows uuid up =
  let unselected row = not (S.String_set.mem row.id selected) in
  let rec scan previous = function
    | [] -> None
    | row :: rest when row.id = uuid ->
        if up then previous
        else List.find_opt (fun next -> next.depth <= row.depth && unselected next) rest
    | row :: rest -> scan (if unselected row then Some row else previous) rest in
  scan None rows

(* Grow by explicit endpoints; reversing direction removes the active one. *)
let extend_selection up =
  let sel = S.selected () in
  if (S.read ()).S.selected_footer <> None then
    (if up then S.set (fun st -> {st with S.selected_footer = None}))
  else
  match S.anchor () with
  | None -> ()
  | Some anchor -> (
      let scope = S.selection_scope () in
      let owners = (S.selection_state ()).selected_hosts in
      let rows = selection_rows ~scope
        |> List.filter (fun r -> matches_selection owners r.id r.owner) in
      let uuids = List.map (fun row -> row.id) rows in
      let visible = S.String_set.of_list uuids in
      let ordered = List.filter
        (fun u -> S.String_set.mem u visible)
        (selected_uuids ()) in
      let head =
        match ordered with
        | [] -> None
        | first :: rest ->
            let last = List.fold_left (fun _ u -> u) first rest in
            (* The active endpoint is opposite the fixed anchor, regardless
               of the next arrow's direction. A disjoint selection starts
               a new range from its anchor. *)
            Some
              (if first = anchor
                  || (anchor_is_page_title anchor && not (List.mem anchor uuids))
               then last
               else if last = anchor then first
               else anchor)
      in
      match head with
      | None -> (
          (* only the title row selected: ArrowDown enters the block
             list from the top *)
          match (up, uuids) with
          | false, first :: _ when anchor_is_page_title anchor ->
              let range = selection_range anchor first in
              S.set (fun st ->
                  { st with
                    S.selected = S.String_set.of_list (List.map fst range)
                  ; selected_hosts = S.Hosts.of_list range
                  ; anchor = Some anchor
                  ; action_bar = true
                  });
              !(S.scroll_key_into_view) first
          | _ -> ())
      | Some h when h <> anchor
          && (if up then index_of uuids h > index_of uuids anchor
              else index_of uuids h < index_of uuids anchor) ->
          S.set (fun st ->
              { st with S.selected = S.String_set.remove h sel; action_bar = true })
      | Some h -> (
          let nbr = selection_neighbor ~selected:sel rows h up in
          match nbr with
          | None ->
              if not up then
                Option.iter (fun row -> S.set (fun st ->
                  {st with S.selected_footer = row.footer}))
                  (List.find_opt (fun row -> row.id = h) rows);
              (* head is the topmost flat block: cljs
                 navigable-sibling-block treats .ls-page-title as a
                 block, so shift+up past it conj's the title row into
                 the selection *)
              if up && S.selection_scope () = "main" then
                (match Ui_services.dom_query ".ls-page-title .ls-block" with
                 | Some tb -> (
                     match tb.Ui_services.attr "data-blockid" with
                     | Some t when not (S.String_set.mem t sel) ->
                         S.set (fun st ->
                             { st with
                               S.selected = S.String_set.add t sel
                             ; action_bar = true
                             })
                     | _ -> ())
                 | None -> ())
          | Some row ->
              let base = if h = anchor then S.String_set.singleton anchor else sel in
              S.set (fun st ->
                { st with
                  S.selected = S.String_set.add row.id base
                ; selected_hosts = S.Hosts.add row.id row.owner st.selected_hosts
                ; anchor = Some anchor
                ; action_bar = true
                });
              !(S.scroll_key_into_view) row.id))

let select_occurrence ~scope ~owner uuid =
  S.set (fun st ->
      { st with
        S.selected = S.String_set.singleton uuid
      ; selected_hosts = S.Hosts.singleton uuid owner
      ; selected_footer = None
      ; selection_scope = scope
      ; anchor = Some uuid
      ; action_bar = false
      })

let select_single_in ~scope uuid =
  select_occurrence ~scope ~owner:(S.original_owner_in_scope ~scope uuid) uuid

let select_single uuid = select_single_in ~scope:(scope_of_uuid uuid) uuid

let select_all () =
  let scope = S.interaction_scope () in
  match selection_rows ~scope with
  | [] -> ()
  | first :: _ as rows ->
      let selected, selected_hosts = List.fold_left (fun acc row ->
        S.add_selection_row acc (row.id, row.owner))
        (S.String_set.empty, S.Hosts.empty) rows in
      S.set (fun st ->
          { st with
            S.selected; selected_hosts
          ; selected_footer = None
          ; selection_scope = scope
          ; anchor = Some first.id
          ; action_bar = false
          });
      Option.iter (fun _ -> exit_edit ~select:false) (S.editing ())

let clear_selection ?scope () =
  S.set (fun st ->
      { st with
        S.selected = S.String_set.empty
      ; selected_footer = None
      ; selection_scope = (match scope with Some scope -> scope | None -> st.selection_scope)
      ; anchor = None
      ; action_bar = false
      })

(* cljs editor-handler/show-action-bar!: pointer gestures and
   shift+arrow selection raise the popover; bare selection changes
   (Escape, mod+a, click-clear) leave it hidden *)
let show_action_bar () =
  S.set (fun st -> { st with S.action_bar = true })

let hide_action_bar () =
  S.set (fun st -> { st with S.action_bar = false })

(* shift+arrow arriving during the pending-focus window replays here once
   focus lands: exit edit into selection without the action bar. Master
   show-action-bar! runs before exit-editing lands, so a single-block
   selection from editing never raises the bar; further shift+arrows go
   through extend_selection, which does. *)
let shift_arrow_select up =
  match S.editing () with
  | Some _ -> exit_edit ~select:true
  | None -> extend_selection up

(* cljs editor/select-parent: with a selection, move it to the first
   block's parent (all blocks when the parent is the page); without one,
   select all blocks *)
let select_parent () =
  let scope = S.selection_scope () in
  let zoom_root =
    match Runtime.route () with
    | Model.Block_zoom uuid when scope = "zoom-" ^ uuid -> Some uuid
    | _ -> None
  in
  match selected_uuids () with
  | u :: _ when Some u = zoom_root ->
      (* The zoom root is the top of the visible outliner. Master keeps
         repeated select-parent there instead of widening to hidden page
         siblings. *)
      ()
  | u :: _ -> (
      match S.find_parent u with
      | Some (Some p, _) -> (
          match p.Model.block_uuid with
          | Some pu -> select_single_in ~scope pu
          | None -> select_all ())
      | _ -> select_all ())
  | [] -> select_all ()

(* A visible row belongs to an occurrence. A link and the title it displays
   have different UUIDs, and two links can display the same title. *)
let navigation_rows ~vertical rows =
  let module P = Outliner_projection in
  List.filter_map (function
        | P.Block row -> Some (`Block (row.block, row.scope))
        | P.Footer {page = {page_blocks = []; page_outline_pending = false;
                            page_uuid = Some owner; _}; scope; _}
          when vertical && (Runtime.model ()).Model.route_page = None ->
            Some (`Footer (owner, scope))
        | _ -> None) rows

let navigation_targets ~scope ~vertical =
  match projected_rows ~scope with
  | Some rows -> navigation_rows ~vertical rows
  | None -> S.map_visible ~scope:(S.selection_owner_scope scope)
      (fun ~scope ~depth:_ block -> `Block (block, scope))

let visible_neighbor ~scope ~selection ~vertical uuid up =
  let placement = if selection then S.Hosts.find_opt uuid (S.selection_state ()).selected_hosts
    else None in
  let matches = function
    | `Block (block, row_scope) ->
        Model.block_has_uuid uuid block &&
        (match placement with
         | Some owner -> Option.value block.block_original ~default:(uuid, row_scope) = owner
         | None -> scope = row_scope)
    | `Footer (owner, row_scope) -> owner = uuid && scope = row_scope in
  let rec scan previous = function
    | [] -> None
    | row :: rest when matches row -> if up then previous else List.nth_opt rest 0
    | row :: rest -> scan (Some row) rest in
  scan None (navigation_targets ~scope ~vertical)

let select_footer ~scope owner =
  if empty_journal ~scope owner then begin
    S.set (fun st -> {st with S.selected = S.String_set.empty; selected_footer = Some owner;
      selection_scope = scope; anchor = None; action_bar = false});
    !(S.scroll_key_into_view) owner
  end

let navigation_scope () =
  let scope = S.selection_scope () in
  if scope = "main" || S.is_pane_scope scope then
    match !S.focused_pane_scope () with
    | Some pane -> pane
    | None -> Outline_viewport_state.scope_of_route (Runtime.route ())
  else scope

let initial_selection_available () =
  S.editing () = None
  &&
  (let scope = navigation_scope () in
   let st = S.selection_state () in
   S.String_set.is_empty st.S.selected
   && st.S.selected_footer = None
   && Option.is_some (S.outliner_blocks_in_scope scope)
   && navigation_targets ~scope ~vertical:true <> [])

(* move selection up/down one block (single-block arrow nav in normal
   mode, plain move for shift-extend callers) *)
let move_selection_focus up =
  let scope = navigation_scope () in
  if scope <> S.selection_scope () then clear_selection ~scope ();
  let uuids = match selected_uuids (), (S.value ()).selected_footer with
    | [], Some owner -> [owner]
    | uuids, _ -> uuids in
  let target = match (if up then uuids else List.rev uuids) with
    | cur :: _ -> visible_neighbor ~scope ~selection:true ~vertical:true cur up
    | [] when Option.is_none (S.outliner_blocks_in_scope scope) -> None
    | [] ->
        let rows = navigation_targets ~scope ~vertical:true in
        List.nth_opt (if up then List.rev rows else rows) 0 in
  match target with
  | Some (`Footer (owner, scope)) -> select_footer ~scope owner
  | Some (`Block (b, scope)) ->
      Option.iter (fun u ->
        select_occurrence ~scope ~owner:(Option.value b.block_original ~default:(u, scope)) u;
        !(S.scroll_key_into_view) u) b.Model.block_uuid
  | None -> ()

(* ---- block structure ops ---- *)

let indent_or_outdent ~indent =
  let sel = S.selected () in
  let uuids =
    if Option.is_none (S.outliner_blocks_in_scope (S.interaction_scope ())) then []
    else match S.editing_uuid () with
    | Some u when not (S.String_set.mem u sel) -> [u]
    | Some _ | None ->
        let snapshot = selected_snapshot () in
        if not (S.String_set.is_empty snapshot.unresolved) then []
        else if indent && snapshot.scope = "quick-add" then
          List.filter_map (fun b -> b.Model.block_uuid) snapshot.roots
        else snapshot.uuids
  in
  let uuids = List.filter (within_focused_root ~outdent:(not indent)) uuids
  in
  match uuids with
  | [] -> ()
  | focus :: _ ->
      (* cljs expand-collapsed-indent-target!: indenting under a
         collapsed sibling expands it — clear the local collapsed
         override so the indented block stays visible *)
      if indent then begin
        let scope = S.interaction_scope () in
        let owners = List.map (S.selected_owner_in_scope ~scope) uuids in
        let moving = S.String_set.of_list (List.map fst owners) in
        List.iter
          (fun (original, scope) ->
            match S.prev_sibling ~scope original with
            | Some s when Option.exists (fun id -> S.String_set.mem id moving) s.Model.block_uuid -> ()
            | Some s -> (
                let target_scope = match s.Model.block_link with
                  | Some _ -> Some (Outliner_projection.embedded_scope ~scope s)
                  | None -> None in
                let s = S.rendered_block ~scope s in
                match s.Model.block_uuid with
                | Some su ->
                    S.set_silent (fun st ->
                      match target_scope with
                      | Some scope -> S.expand_occurrence_transform ~scope su st
                      | None ->
                        S.collapsed_ui_transform ~scope su
                          false
                          { st with
                            S.collapsed =
                              S.String_set.remove su st.S.collapsed
                          })
                | None -> ())
            | None -> ())
          owners
      end;
      let caret = match S.editing () with
        | Some e when e.S.uuid = focus -> e.S.model.Edit_model.caret
        | _ -> 0
      in
      let restore = S.editing () in
      let operation = apply_indent_outdent ~focus uuids indent in
      match restore with
      | Some _ -> with_focus_after ~restore focus caret operation
      | None -> run_structure ~restore operation (fun () -> ())

(* At the first or last child, the worker can move the run into the
   adjacent parent's linked target. Keep the exact destination occurrence. *)
let move_destination ~scope uuid up =
  match S.find_parent_in_scope ~scope uuid with
  (* The host may show other journals or copies of the source. Only the
     refreshed outline knows whether a move left this linked root. *)
  | Some (Some {Model.block_original = Some _; _}, _) -> scope
  | Some (Some ({Model.block_uuid = Some parent; _} as block), index)
    when (if up then index = 0 else index + 1 = List.length block.block_children) ->
      (match S.find_siblings_in_scope ~scope parent with
       | Some (siblings, i) when not up || i > 0 ->
           (match List.nth_opt siblings (if up then i - 1 else i + 1) with
            | Some ({Model.block_link = Some _; _} as link) ->
                Outliner_projection.embedded_scope ~scope link
            | _ -> scope)
       | _ -> scope)
  | _ -> scope

let move_up_down_tail = ref (Js.Promise.resolve ())

let move_blocks_up_down ?uuid up =
  let context = Runtime.repo (), Runtime.route () in
  let scope = S.interaction_scope () in
  let move () =
    if context <> (Runtime.repo (), Runtime.route ())
       || scope <> S.interaction_scope () then Js.Promise.resolve ()
    else
      let uuids =
        match uuid, S.editing () with
        | Some uuid, Some e when e.S.uuid = uuid -> [ uuid ]
        | Some _, _ -> []
        | None, _ ->
            let snapshot = selected_snapshot () in
            if S.String_set.is_empty snapshot.unresolved then snapshot.uuids else []
      in
      let uuids = List.filter (within_focused_root ~outdent:false) uuids in
      match uuids with
      | [] -> Js.Promise.resolve ()
      | focus :: _ ->
          let original, owner = S.selected_owner_in_scope ~scope focus in
          let reveal = if up then focus else List.hd (List.rev uuids) in
          let uuids = List.map (structural_uuid ~scope) uuids in
          let edge = if up then original else List.hd (List.rev uuids) in
          let destination = move_destination ~scope:owner edge up in
          let follow = follow_move ~reveal ~scope ~destination ~original ~owner focus in
          let opts = move_history_opts ~scope ~destination ~original ~owner
              (Ops.op_opts "move-blocks-up-down") in
          optimistic_structure_edit ~before_publish:(fun () -> !(S.before_row_move) ~scope reveal)
            (fun blocks -> Model.reorder_in_blocks blocks uuids (if up then `Up else `Down));
          let* saves =
            match uuid with
            | Some uuid ->
                let* save = Ops.save_block_parsed uuid (live_buffer uuid) in
                Js.Promise.resolve [ save ]
            | None -> Js.Promise.resolve []
          in
          (* Selection is UUIDs plus container scope, not DOM rows: keep
             it intact across refresh, never reselect over a click/Escape. *)
          let* () = Ops.apply_and_refresh ~opts
            (saves @ [ Ops.move_up_down uuids up ]) in
          follow ();
          Js.Promise.resolve ()
  in
  let pending =
    Js.Promise.then_ move !move_up_down_tail
    |> Js.Promise.catch (fun e ->
           Ui_services.log_error ("move blocks failed", e);
           Js.Promise.resolve ())
  in
  move_up_down_tail := pending

let selection_delete_pending = ref false

let action_context () =
  let model = Runtime.model () in
  model.Model.repo, model.Model.route, model.Model.context_revision

let delete_selected_uuids ~edit_previous ~selected ~scope ~before uuids =
  let context = Runtime.model () in
  let owner = Ops.refresh_owner_for None in
  let current () =
    Ops.refresh_current ?owner context
    && scope = S.selection_scope () && selected == S.selected ()
  in
  match uuids with
  | [] -> ()
  | _ when !selection_delete_pending || not (current ()) -> ()
  | first :: _ ->
      selection_delete_pending := true;
      let prev =
        match S.prev_visible ~scope first with
        | Some p -> p.Model.block_uuid
        | None -> None
      in
      let p =
        let* previous =
          match Option.bind prev S.find with
          | Some b when not (List.mem (Option.get b.Model.block_uuid) uuids) ->
              let* buffer = Ops.title_for_edit (String.trim b.Model.block_title) in
              Js.Promise.resolve (Some (Option.get b.block_uuid, String.length buffer))
          | _ -> Js.Promise.resolve None
        in
        let page_title =
          match previous, scope, context.Model.route, context.Model.route_page with
          | None, "main", Model.Page _, Some page
            when page.Model.page_journal_day = None && not page.page_is_library ->
              (match page.page_uuid with
               | Some uuid when not (List.mem uuid uuids) -> Some uuid
               | _ -> None)
          | _ -> None
        in
        (* Keep an editable destination even when the entire capture is
           deleted. Insert the blank row in the deletion's undo group. *)
        let destination, ops =
          let delete = Ops.delete_blocks uuids in
          if scope <> "quick-add" || previous <> None then previous, [delete]
          else
            let draft = Quick_add_state.value () in
            let remaining = List.find_map (fun (block : Model.block) ->
              match block.block_uuid with
              | Some uuid when not (S.String_set.mem uuid selected) -> Some uuid
              | _ -> None) draft.blocks in
            match remaining, draft.page_uuid with
            | Some uuid, _ -> Some (uuid, 0), [delete]
            | None, Some page ->
                let uuid = Ui_services.env_random_uuid () in
                Some (uuid, 0), [delete; Ops.insert_blocks
                  [Ops.block_map ~title:"" uuid] page ~sibling:false]
            | None, None -> None, [delete]
        in
        let after =
          match destination with
          | Some (uuid, caret) -> Wire.Map
              [ Wire.Keyword "block-uuid", Wire.Uuid uuid
              ; Wire.Keyword "scope", Wire.String scope
              ; Wire.Keyword "caret", Wire.Int caret
              ; Wire.Keyword "anchor", Wire.Nil ]
          | None -> Wire.Map
              ([ Wire.Keyword "scope", Wire.String scope
              ; Wire.Keyword "selected-blocks", Wire.List []
              ; Wire.Keyword "selected-hosts", Wire.List []
              ; Wire.Keyword "selection-anchor", Wire.Nil ]
              @ (match page_title with
                 | Some uuid -> [Wire.Keyword "page-title", Wire.Uuid uuid]
                 | None -> []))
        in
        if not (current ()) then Js.Promise.resolve ()
        else
          let* response = Ops.apply_result ~current
              ~opts:(Ops.history_opts ~before ~after ()) ops in
          match response with
          | None -> Js.Promise.resolve ()
          | Some _ when not (current ()) -> Js.Promise.resolve ()
          | Some _ ->
              (* The worker committed the deletion. Remove rows from mounted
                 outlines before restoring focus, even on a property-only delta. *)
              if scope <> "quick-add" then
                optimistic_structure_edit ?owner (fun blocks ->
                  Model.delete_selected_in_blocks blocks uuids);
              let* () = Ops.refresh_via_delta ?owner response in
              let* () =
                match owner with
                | Some owner -> Ops.require_refresh_success owner
                | None -> Js.Promise.resolve ()
              in
              if current ()
              then (
                S.set (fun st ->
                  { st with
                    selected = S.String_set.empty
                  ; anchor = None
                  ; action_bar = false });
                match destination with
                | Some (uuid, caret) when edit_previous ->
                    enter_edit ~scope uuid (if scope = "quick-add" then caret else -1)
                | Some _ -> ()
                | None ->
                    Option.iter
                      (fun uuid ->
                        Runtime.send Action.Title_edit_start;
                        Runtime.flush ();
                        Editor_sink.focus_input uuid)
                      page_title);
              Js.Promise.resolve ()
      in
      ignore
        ((let* () = p in
          selection_delete_pending := false;
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun error ->
              selection_delete_pending := false;
              Ui_services.log_error ("delete-selection failed", error);
              Js.Promise.resolve ()))

let structural_roots snapshot =
  List.filter_map (fun (b : Model.block) ->
    Option.map (structural_uuid ~scope:snapshot.scope) b.block_uuid) snapshot.roots

let delete_selection_with_focus ~edit_previous () =
  let snapshot = selected_snapshot ~for_delete:true () in
  if S.String_set.is_empty snapshot.unresolved then
    delete_selected_uuids ~edit_previous ~selected:snapshot.selection ~scope:snapshot.scope
      ~before:(S.history_cursor ())
      (structural_roots snapshot)
  else Ui_services.log_error "selection entities unavailable"

let delete_selection () = delete_selection_with_focus ~edit_previous:true ()
let delete_selection_from_block_menu () =
  delete_selection_with_focus ~edit_previous:false ()

(* ---- drag & drop ---- *)

let find_outliner_block ~scope uuid =
  Option.bind (S.outliner_blocks_in_scope scope) (fun blocks -> S.find_in blocks uuid)

type block_drag = {
  source : string;
  scope : string;
  origin : string * Model.route;
  selected : S.String_set.t;
  roots : string list;
}

let block_drag : block_drag option ref = ref None

let rec has_drag_source_parent ?scope sources uuid =
  match (match scope with None -> S.find_parent uuid
    | Some scope -> S.find_parent_in_scope ~scope uuid) with
  | Some (Some p, _) -> (
      match p.Model.block_uuid with
      | Some parent -> S.String_set.mem parent sources || has_drag_source_parent ?scope sources parent
      | None -> false)
  | _ -> false

let is_descendant uuid ancestor =
  has_drag_source_parent (S.String_set.singleton ancestor) uuid

let begin_block_drag ~scope src =
  let selection_scope = S.selection_scope () in
  let selected, roots =
    if S.String_set.mem src (S.selected ())
       && S.selection_owner_scope scope = S.selection_owner_scope selection_scope
       && S.original_owner_in_scope ~scope src = S.selected_owner_in_scope ~scope:selection_scope src then
      let snapshot = selected_snapshot () in
      snapshot.selection,
      (if S.String_set.is_empty snapshot.unresolved then structural_roots snapshot else [])
    else
      S.String_set.singleton src,
      (if find_outliner_block ~scope src <> None then [S.original_uuid_in_scope ~scope src] else [])
  in
  let origin = Runtime.repo (), Runtime.route () in
  block_drag := Some { source = src; scope; origin; selected; roots };
  flush_edit ();
  clear_selection ()

let end_block_drag () = block_drag := None

let dragged_block_uuids src =
  match !block_drag with
  | Some drag when drag.source = src ->
      (* Refreshes republish the current outline even while its pointer
         is held. Keep the drag as long as its route and source survive. *)
      if drag.origin = (Runtime.repo (), Runtime.route ())
         && find_outliner_block ~scope:drag.scope src <> None
      then drag.roots else []
  | _ -> if S.String_set.mem src (S.selected ()) then
    let snapshot = selected_snapshot () in
    if S.String_set.is_empty snapshot.unresolved then
      List.filter_map (fun (b : Model.block) -> b.block_uuid) snapshot.roots
    else []
  else if S.find src <> None then [ src ] else []

let can_drop_dragged_block src tgt =
  let selected = S.selected () in
  let sources =
    match !block_drag with
    | Some drag when drag.source = src -> drag.selected
    | _ -> if S.String_set.mem src selected then selected else S.String_set.singleton src
  in
  let scope = Option.map (fun drag -> drag.scope) !block_drag in
  dragged_block_uuids src <> []
  &&
  S.find src <> None && S.find tgt <> None
  && not (S.String_set.mem tgt sources || has_drag_source_parent ?scope sources tgt)

let insert_dragged_reference ~scope src tgt move_to =
  match Runtime.capture_reload_origin () with
  | None -> ()
  | Some origin ->
      let context = Runtime.model () in
      let opts = Ops.current_history_opts (Wire.Map []) in
      let uuid = Ui_services.env_random_uuid () in
      let sibling direction =
        Runtime.invoke3 "thread-api/get-block-sibling"
          (Wire.String origin.Runtime.reload_repo)
          (Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid tgt ]) (Wire.Keyword direction)
      in
      ignore
        (let* anchor =
           match move_to with
           | "top" ->
               let* left = sibling "left" in
               if not (Runtime.reload_origin_current origin) then
                 Js.Promise.resolve None
               else
                 (match Wire.map_get_uuid left "block/uuid" with
                  | Some uuid -> Js.Promise.resolve (Some (uuid, true))
                  | None ->
                      let* parent = Runtime.invoke2 "thread-api/get-block-parent"
                          (Wire.String origin.Runtime.reload_repo) (Wire.Uuid tgt) in
                      Js.Promise.resolve
                        (Option.map (fun uuid -> uuid, false)
                           (Wire.map_get_uuid parent "block/uuid")))
           | "nested" ->
               let* last = sibling "last-child" in
               (* API insertion appends under the actual target; a blank
                  direct last child is an anchor, not a replacement. *)
               Js.Promise.resolve
                 (Some (match Wire.map_get_uuid last "block/uuid" with
                        | Some uuid -> uuid, true
                        | None -> tgt, false))
           | "sibling" -> Js.Promise.resolve (Some (tgt, true))
           | _ -> invalid_arg "Unknown block drag zone"
         in
         match anchor with
         | Some (target, sibling) when Runtime.reload_origin_current origin ->
             let* block = Ops.block_map_parsed_source
                 ~origin_repo:origin.Runtime.reload_repo ~source:false uuid
                 ("[[" ^ src ^ "]]") in
             if not (Runtime.reload_origin_current origin) then
               Js.Promise.resolve ()
             else
               let* () = Ops.apply_and_refresh ~opts
                   [ Ops.insert_blocks [block] target ~sibling ] in
               (* Refresh may advance the load generation itself. Only
                  enter a new entity still presented by its target owner. *)
               let scope_live =
                 scope = "main"
                 || (match Runtime.route () with
                     | Model.Block_zoom uuid -> scope = "zoom-" ^ uuid
                     | _ -> false)
                 || (scope = "quick-add" && Dialogs_state.ready ()
                     && Dialogs_state.is_open "quick-add")
                 || Option.is_some (S.block_source scope)
               in
               if Ops.context_current context
                  && scope_live
                  && S.find_in (S.blocks_in_scope scope) uuid <> None then
                 enter_edit ~scope uuid (-1);
               Js.Promise.resolve ()
         | _ -> Js.Promise.resolve ())

(* cljs dnd/move-blocks: :top -> first child of the target's parent (page
   when top-level); :nested -> first child of target; :sibling -> after
   target *)
let drop_dragged_block ~alt ~scope:display_scope src target move_to =
  let tgt, scope =
    if move_to = "nested" then target, display_scope
    else S.original_owner_in_scope ~scope:display_scope target in
  if not (can_drop_dragged_block src tgt) then ()
  else
    let selected = S.selected () in
    let count = match !block_drag with
      | Some drag when drag.source = src -> S.String_set.cardinal drag.selected
      | _ -> if S.String_set.mem src selected then S.String_set.cardinal selected else 1 in
    (* Count original blocks before pruning selected descendants. *)
    if alt && count = 1 then insert_dragged_reference ~scope src tgt move_to
    else
    let sources = dragged_block_uuids src in
    if sources = [] then () else
    let project position =
      optimistic_structure_edit (fun blocks -> Model.reorder_in_blocks blocks sources position)
    in
    match move_to with
    | "top" -> (
        match Runtime.capture_reload_origin () with
        | None -> ()
        | Some origin ->
            (* Only the roots of a many-valued property belong to the
               property. Nested children use the ordinary child list. *)
            let property = match S.find_parent_in_scope ~scope tgt with
              | Some (None, _) -> Property_navigation.many_property scope
              | _ -> None in
            let opts = Ops.current_history_opts (Wire.Map []) in
            ignore
              (let* parent =
                 Runtime.invoke2 "thread-api/get-block-parent"
                   (Wire.String origin.Runtime.reload_repo) (Wire.Uuid tgt)
               in
               (* A displayed root may belong to a sidebar page or zoom
                  block. Resolve its real parent without borrowing the
                  main page, and retire the drop if its origin changed. *)
               if not (Runtime.reload_origin_current origin) then
                 Js.Promise.resolve ()
               else
                 match Wire.map_get_uuid parent "block/uuid" with
                 | Some pu ->
                     project (`Before tgt);
                     Ops.apply_and_refresh ~opts [ Ops.move_blocks_top ?property sources pu ]
                 | None -> Js.Promise.resolve ()))
    | "nested" ->
        ignore
          (Ops.apply_and_refresh [ Ops.move_blocks sources tgt ~sibling:false ])
    | _ ->
        project (`After tgt);
        ignore
          (Ops.apply_and_refresh [ Ops.move_blocks sources tgt ~sibling:true ])

(* ---- clipboard ---- *)

let rec has_selected_ancestor sel uuid =
  match S.find_parent uuid with
  | Some (Some p, _) -> (
      match p.Model.block_uuid with
      | Some pu -> S.String_set.mem pu sel || has_selected_ancestor sel pu
      | None -> false)
  | _ -> false

let selected_copy_blocks ~plain snapshot =
  if S.String_set.is_empty snapshot.unresolved then
    Some (if plain then snapshot.blocks else snapshot.roots)
  else (
    Ui_services.log_error "selection entities unavailable";
    None)

let clipboard_attr = function
  | Wire.Keyword attr ->
      not (String.starts_with ~prefix:"block.temp/" attr)
      && not (List.mem attr
        [ "block/alias-source-page-class?"; "block/alias-source-page-id"
        ; "block/alias-source-page-uuid"; "block/comment-threads"; "block/link-id"
        ; "block/page-id"; "block/page-name"; "block/page-uuid"; "block/parent-id"
        ; "block/parent-uuid"; "block/raw-title"; "block/properties"
        ; "logseq.property/description-title"; "logseq.property/query-block?"
        ; "logseq.property/query-id"; "logseq.property.recycle/original-page-title"
        ; "logseq.property/view-for-id"; "logseq.property/views"
        ; "logseq.property.view/gallery-asset-property-ident"
        ; "logseq.property.view/type-id"; "logseq.property.view/type-ident" ])
  | _ -> false

let clipboard_ref value =
  match Wire.get value "db/id", Wire.get value "block/uuid" with
  | Some _, Some (Wire.Uuid _ as uuid) -> Some (Wire.Array [Wire.kw "block/uuid"; uuid])
  | _ -> None

let clipboard_value value =
  match clipboard_ref value, value with
  | Some ref_, _ -> ref_
  | None, (Wire.Array (_ :: _) | Wire.List (_ :: _) | Wire.Set (_ :: _)) ->
      let values = Wire.elems value in
      let refs = List.filter_map clipboard_ref values in
      if List.length refs = List.length values then Wire.Set refs else value
  | _ -> value

let clipboard_attrs = function Wire.Map attrs -> attrs | _ -> []

type clipboard_payload =
  | Clipboard_blocks of bool * Wire.t list
  | Clipboard_embed of string

let encode_block_clipboard ~repo ~cut blocks =
  Edn.to_string (Wire.Map
    [ Wire.kw "graph", Wire.String repo
    ; Wire.kw "embed-block?", Wire.Nil
    ; Wire.kw "op", Wire.Keyword (if cut then "cut" else "copy")
    ; Wire.kw "blocks", Wire.Array (List.map (fun block ->
          let raw_title = Wire.get block "block/raw-title" in
          Wire.Map (List.filter_map (fun (k, v) ->
              if k = Wire.kw "logseq.property/order-list-type" then
                Option.map (fun list_type -> k, Wire.String list_type) (Decode.order_list_type_of_wire block)
              else if k = Wire.kw "block/title" then
                (match raw_title with
                 | Some raw when raw <> Wire.Nil -> Some (k, clipboard_value raw)
                 | _ when v <> Wire.Nil -> Some (k, clipboard_value v)
                 | _ -> None)
              else if clipboard_attr k && v <> Wire.Nil then Some (k, clipboard_value v)
              else None) (clipboard_attrs block))) blocks) ])

let encode_embed_clipboard ~repo uuid =
  Edn.to_string (Wire.Map
    [ Wire.kw "graph", Wire.String repo
    ; Wire.kw "embed-block?", Wire.Bool true
    ; Wire.kw "blocks", Wire.Array
        [ Wire.Map [ Wire.kw "block/uuid", Wire.Uuid uuid ] ] ])

let decode_block_clipboard ~repo data =
  match Edn.parse data with
  | packet when Wire.map_get_string packet "graph" = Some repo ->
      let blocks = Wire.elems (Option.value ~default:Wire.Nil (Wire.get packet "blocks")) in
      if Wire.get packet "embed-block?" = Some (Wire.Bool true) then
        match blocks with
        | [ block ] ->
            (match Wire.get block "block/uuid" with
             | Some (Wire.Uuid uuid) when Wire.is_canonical_uuid_string uuid ->
                 Some (Clipboard_embed uuid)
             | _ -> None)
        | _ -> None
      else if blocks = [] || not (List.for_all (fun block ->
          match Wire.get block "block/uuid", Wire.get block "block/title" with
          | Some (Wire.Uuid _), Some (Wire.String _) -> true
          | _ -> false) blocks) then None
      else
        let cut = Wire.get packet "op" = Some (Wire.Keyword "cut") in
        Some (Clipboard_blocks (cut, List.map (fun block ->
            Wire.Map (List.filter (fun (k, _) -> clipboard_attr k) (clipboard_attrs block))) blocks))
  | _ | exception Edn.Parse_error _ -> None

let block_clipboard ?(include_page_content = false) ~repo ~cut ids =
  let uuids = Wire.List (List.map (fun u -> Wire.Uuid u) ids) in
  let children_opts = Wire.Map (List.map (fun key -> Wire.kw key, Wire.Bool true)
      ["all?"; "children?"; "include-collapsed-children?"; "include-property-block?"]) in
  let entities = Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
      (Wire.Array (List.map (fun id -> Wire.Map
        [Wire.kw "id", Wire.Uuid id; Wire.kw "opts", children_opts]) ids)) in
  let config = Wire.Map
      ([Wire.kw "export-bullet-indentation", Wire.String "\t";
        Wire.kw "date-formatter", Wire.String "MMM do, yyyy";
        Wire.kw "encode-highlight-as-mark?", Wire.Bool true]
       @ Export_page.clipboard_config repo) in
  let export = Export_state.defaults () in
  let options fields =
    Wire.Map ((Wire.kw "include-page-content?", Wire.Bool include_page_content) :: fields) in
  let text = Runtime.invoke "thread-api/export-blocks-as-format"
      [ Wire.String repo; uuids; Wire.Keyword "markdown";
        options [Wire.kw "indent-style", Wire.String export.indent_style;
                 Wire.kw "remove-options", Wire.Set (List.map Wire.kw export.remove_options)];
        config ] in
  let html = Runtime.invoke "thread-api/export-blocks-as-format"
      [ Wire.String repo; uuids; Wire.Keyword "html";
        options []; config ] in
  Subs_state.task_of_promise
    (let* entities = entities in
     let* text = text in
     let* html = html in
     let seen = Hashtbl.create (List.length ids) in
     let blocks = Wire.elems entities
       |> List.concat_map (fun result ->
           match Wire.get result "block" with
           | Some (Wire.Map _ as root) ->
               let children = Wire.elems
                   (Option.value ~default:Wire.Nil (Wire.get result "children")) in
               if Wire.get root "block/name" = None then root :: children else children
           | _ -> failwith "Selected block missing from clipboard export")
       |> List.filter (fun block ->
           let uuid = Option.get (Wire.map_get_uuid block "block/uuid") in
           if Hashtbl.mem seen uuid then false
           else (Hashtbl.add seen uuid (); true)) in
     let text = Option.get (Wire.as_string text) in
     let html = Option.get (Wire.as_string html) in
     Js.Promise.resolve
       {Ui_services.text; html; logseq = encode_block_clipboard ~repo ~cut blocks})

let after_clipboard_write ~current write on_written =
  let settled = ref false in
  let slow_timer = ref None in
  let finish () =
    settled := true;
    match !slow_timer with
    | Some timer ->
        slow_timer := None;
        Ui_services.timers_clear_timeout timer
    | None -> ()
  in
  slow_timer := Some (Ui_services.timers_timeout (fun () ->
      slow_timer := None;
      if not !settled && current () then
        Toast.warning (I18n.t "editor/clipboard-write-slow-warning")) 1000);
  let task = Ui_task.bind write (fun () ->
      finish ();
      if not (current ()) then Ui_task.reject Ui_task.Cancelled
      else (on_written (); Ui_task.resolve ())) in
  ignore (Ui_task.catch task (fun error ->
      finish ();
      (match error with Ui_task.Cancelled -> ()
       | _ ->
           Ui_services.log_error ("clipboard write failed", error);
           if current () then Toast.error (I18n.t "editor/clipboard-write-error"));
      Ui_task.reject error));
  task

let write_clipboard_text ~current text on_written =
  after_clipboard_write ~current (Ui_services.clipboard_write_text text) on_written

let clipboard_action_epoch = ref 0
let cancel_clipboard_actions () = incr clipboard_action_epoch

let clipboard_action_current ?(strict_state = true) () =
  let context = action_context () and state = S.value () in
  let model = Runtime.model () and owner = Ops.refresh_owner_for None in
  let generation = !(Runtime.load_gen) and epoch = !clipboard_action_epoch in
  fun () -> context = action_context () && generation = !(Runtime.load_gen)
            && Ops.refresh_current ?owner model
            && epoch = !clipboard_action_epoch && S.ready ()
            && (not strict_state || S.value () == state)

let save_embed_buffer uuid buffer =
  if not (buffer_needs_save uuid buffer) then Js.Promise.resolve true
  else
    let* saved = Ops.save_pending_result (Ops.accept_save uuid buffer) in
    Js.Promise.resolve (Option.is_some saved)

let embed_marker uuid = "data-logseq-embed=\"" ^ uuid ^ "\""

let copy_embed uuid =
  let custom = Option.is_some (Ui_services.clipboard_read_blocks ()) in
  if not (custom || Ui_services.clipboard_supports_html ()) then
    Toast.warning (I18n.t "editor/cannot-copy-embed")
  else match S.editing () with
  | Some e when e.S.uuid = uuid && not (S.is_draft e) ->
      let repo = Runtime.repo () in
      let current = clipboard_action_current ~strict_state:false () in
      let data = Subs_state.task_of_promise
        (let* saved = save_embed_buffer uuid (live_buffer uuid) in
         if not saved || not (current ()) then Js.Promise.reject Ui_task.Cancelled
         else
           let text = "[[" ^ uuid ^ "]]" in
           let html = "<span " ^ embed_marker uuid ^ ">" ^ text ^ "</span>" in
           Js.Promise.resolve
             { Ui_services.text; html; logseq = encode_embed_clipboard ~repo uuid })
      in
      let written = Ui_services.clipboard_write_blocks ~cut:false data in
      ignore (Ui_task.bind (after_clipboard_write ~current written ignore) (fun () ->
          Ui_task.bind data (fun content ->
              if current () then S.clipboard := Some content;
              Ui_task.resolve ())))
  | _ -> ()

let cut_editing_text uuid =
  match S.editing () with
  | Some editing when editing.S.uuid = uuid && Option.is_some !S.active_frame ->
      let lo,hi = sel_span_of editing.S.model in
      if lo = hi then Ui_task.resolve ()
      else
        let current = clipboard_action_current () in
        let frame = !S.active_frame in
        let epoch = !(editing.S.epoch) in
        let fresh () = current () &&
          (match frame, !S.active_frame with
           | Some original, Some live -> original == live
           | _ -> false) &&
          match S.editing () with
          | Some live -> live.S.uuid = uuid && live.S.epoch == editing.S.epoch
              && !(live.S.epoch) = epoch && live.S.model == editing.S.model
              && live.S.buffer = editing.S.buffer && sel_span_of live.S.model = (lo,hi)
          | None -> false in
        write_clipboard_text ~current:fresh
          (String.sub editing.S.buffer lo (hi-lo)) (fun () ->
            splice_range uuid lo hi "";
            Outliner_ops.schedule_save uuid (live_buffer uuid))
  | _ -> Ui_task.reject Ui_task.Cancelled

let write_selection_copy ?(capture = fun () -> ()) ?(edit_previous = true) ~plain ~cut () =
  let snapshot = selected_snapshot () in
  let hosts = (S.selection_state ()).selected_hosts in
  let before = S.history_cursor () in
  let current = clipboard_action_current ~strict_state:false () in
  match selected_copy_blocks ~plain snapshot with
  | None | Some [] -> ()
  | Some blocks ->
      capture ();
      let current () = current () &&
          S.selection_scope () = snapshot.scope && S.selected () == snapshot.selection
          && (S.selection_state ()).selected_hosts == hosts
          && List.equal (==) (selected_snapshot ()).blocks snapshot.blocks in
      if plain then
        ignore (write_clipboard_text ~current
          (String.concat "\n" (List.map (fun b -> b.Model.block_title) blocks))
          (fun () -> S.clipboard := None))
      else
        (* Moving a projected root must leave its source subtree in place. *)
        let ids = structural_roots snapshot in
        let cut_ids =
          if cut && List.exists (fun b -> b.Model.block_is_page) blocks
          then structural_roots (selected_snapshot ~for_delete:true ())
          else ids in
        let data = block_clipboard ~repo:(Runtime.repo ()) ~cut ids in
        let written = Ui_services.clipboard_write_blocks ~cut data in
        ignore (Ui_task.bind (after_clipboard_write ~current written ignore) (fun () ->
          Ui_task.bind data (fun content ->
              if current () then (
                S.clipboard := Some content;
                if cut then
                  delete_selected_uuids ~edit_previous ~selected:snapshot.selection ~scope:snapshot.scope
                    ~before cut_ids);
              Ui_task.resolve ())))

let cut_block_text uuid =
  match S.find uuid with
  | None -> ()
  | Some block ->
      let current = clipboard_action_current () in
      ignore (write_clipboard_text ~current:(fun () -> current () &&
          match S.find uuid with Some live -> live == block | None -> false)
        block.Model.block_title (fun () ->
          ignore (Ops.apply_and_refresh [ Ops.delete_blocks [ uuid ] ])))

let copy_selection_text ?(plain = false) () = write_selection_copy ~plain ~cut:false ()
let cut_selection_text () = write_selection_copy ~plain:false ~cut:true ()
let cut_selection_from_block_menu () =
  write_selection_copy ~edit_previous:false ~plain:false ~cut:true ()
let copy_selection ev =
  write_selection_copy ~capture:ev.Ui_services.prevent_default ~plain:false ~cut:false ()
let cut_selection ev =
  write_selection_copy ~capture:ev.Ui_services.prevent_default ~plain:false ~cut:true ()

(* ---- external paste (handler.paste.cljs/paste-copied-text) ----

   text/html runs through the html->markdown port (Html_to_md, the DOM
   equivalent of extensions/html-parser); prefer it unless it changes
   outline references. A bare pasted url wraps into {{video}}/{{twitter}}.
   Block-structured text extracts into blocks worker-side; text split
   by blank lines becomes one block per paragraph; anything else is a
   plain text insert. *)

let is_url s =
  let t = String.trim s in
  Str_util.starts_with t "http://" || Str_util.starts_with t "https://"

(* extensions/video.cljs's host set — the regexes also pin the path
   shape, but for macro-wrapping a url the host check is what matters *)
let is_video_url url =
  let s = String.lowercase_ascii (String.trim url) in
  let host =
    let s =
      if Str_util.starts_with s "http://" then String.sub s 7 (String.length s - 7)
      else if Str_util.starts_with s "https://" then
        String.sub s 8 (String.length s - 8)
      else s
    in
    match String.index_opt s '/' with
    | Some i -> String.sub s 0 i
    | None -> s
  in
  let host =
    List.fold_left
      (fun h p -> if Str_util.starts_with h p then String.sub h (String.length p) (String.length h - String.length p) else h)
      host [ "www."; "m."; "player." ]
  in
  List.mem host
    [ "youtube.com"; "youtu.be"; "y2u.be"; "youtube-nocookie.com"
    ; "bilibili.com"; "vimeo.com" ]

let wrap_macro_url url =
  if is_video_url url then Some ("{{video " ^ url ^ "}}")
  else if Str_util.starts_with url "https://twitter.com" || Str_util.starts_with url "https://x.com"
  then Some ("{{twitter " ^ url ^ "}}")
  else None

(* cljs markdown-blocks?: "(^|\n)\s*(?:[-+*]|#+)\s+", a ``` fence line,
   or a $$ line makes the clipboard block-structured *)
let markdown_blocks text =
  let marker t =
    match String.length t with
    | 0 -> false
    | n -> (
        match t.[0] with
        | '-' | '+' | '*' -> n >= 2 && (t.[1] = ' ' || t.[1] = '\t')
        | '#' ->
            let hashes i = i < n && t.[i] = '#' in
            let rec count i = if hashes i then count (i + 1) else i in
            let h = count 0 in
            h >= 1 && h < n && (t.[h] = ' ' || t.[h] = '\t')
        | _ -> false)
  in
  String.split_on_char '\n' text
  |> List.exists (fun l ->
      let t = ltrim l in
      marker t || Str_util.starts_with t "```" || t = "$$")

(* Melange String.sub materializes the whole input before slicing. Scan
   buffer-scale clipboard text with the shared allocation-free matcher
   instead of copying the payload once per position. *)
let index_sub hay needle = Str_util.index_from hay 0 needle

let contains_sub hay needle = index_sub hay needle <> None

(* "(?:\r?\n){2,}" — a blank-line run separates pasted paragraphs *)
let has_paragraph_break text = contains_sub text "\n\n"

(* paste-segmented-text — one "- " block per paragraph *)
let segmented_markdown text =
  let acc, last =
    List.fold_left
      (fun (acc, cur) l ->
        if String.trim l = "" then
          (match cur with
           | [] -> (acc, [])
           | _ -> (List.rev cur :: acc, []))
        else (acc, l :: cur))
      ([], [])
      (String.split_on_char '\n' text)
  in
  let paragraphs =
    List.rev (match last with [] -> acc | _ -> List.rev last :: acc)
  in
  paragraphs
  |> List.filter_map (fun p ->
      let p = String.trim (String.concat "\n" p) in
      if p = "" then None
      else
        let t = ltrim p in
        if
          Str_util.starts_with t "-" && String.length t >= 2
          && (t.[1] = ' ' || t.[1] = '\t')
        then Some p
        else Some ("- " ^ p))
  |> String.concat "\n"

(* Copy/export's space indentation style can represent an outline as lines
   whose structure is carried only by leading tabs. That serialization is
   still block-shaped even though it has no markdown bullet markers; restore
   the bullets before extraction instead of splicing the literal whitespace
   into one title. Only a tab-indented continuation below an unindented
   first line opts in, so ordinary multiline text remains a text splice. *)
let outline_serialization_text text =
  let lines = String.split_on_char '\n' text in
  let nonblank = List.filter (fun line -> String.trim line <> "") lines in
  let starts_tab line = String.length line > 0 && line.[0] = '\t' in
  let starts_space line = String.length line > 0 && (line.[0] = '\t' || line.[0] = ' ') in
  match nonblank with
  | first :: _ :: _
    when not (starts_space first) && List.exists starts_tab nonblank ->
      let bulletize line =
        if String.trim line = "" then line
        else
          let len = String.length line in
          let rec indent_stop i =
            if i < len && (line.[i] = '\t' || line.[i] = ' ') then indent_stop (i + 1)
            else i
          in
          let stop = indent_stop 0 in
          let rest = String.sub line stop (len - stop) in
          (* an already-bulleted serialization (copy/export emits "- item"
             lines) keeps its marker — prefixing another one would paste
             "- - item" and the extra bullet lands in the block title *)
          if String.length rest >= 2 && rest.[0] = '-' && (rest.[1] = ' ' || rest.[1] = '\t') then line
          else String.sub line 0 stop ^ "- " ^ rest
      in
      Some (String.concat "\n" (List.map bulletize lines))
  | _ -> None

(* Clipboard newline normalization: each CRLF pair is one line ending,
   a lone CR is a classic-Mac line ending, and existing LF runs are
   preserved exactly. *)
let normalize_clipboard_newlines text =
  if not (String.contains text '\r') then text
  else
    let len = String.length text in
    let out = Buffer.create len in
    let rec loop i =
      if i < len then
        match text.[i] with
        | '\r' ->
            Buffer.add_char out '\n';
            if i + 1 < len && text.[i + 1] = '\n' then loop (i + 2)
            else loop (i + 1)
        | c ->
            Buffer.add_char out c;
            loop (i + 1)
    in
    loop 0;
    Buffer.contents out

(* HTML spans can split [[page]] and put emphasis inside the brackets.
   Compare occurrences in order, including duplicates and nested names. *)
let outline_refs s =
  (* Keep completed inner links until an outer pair actually closes.
     A dangling opener must not swallow links in later blocks. *)
  let rec scan i stack refs =
    if i >= String.length s then List.rev refs
    else if s.[i] = '\n' then scan (i + 1) [] refs
    else if Str_util.starts_at s i "[[" then scan (i + 2) ((i, refs) :: stack) refs
    else match stack with
      | (start, before) :: rest when Str_util.starts_at s i "]]" ->
          scan (i + 2) rest ((start, i + 2) :: before)
      | _ -> scan (i + 1) stack refs
  in
  scan 0 [] []

let preserve_outline_refs ~html text markdown =
  let rec equal_span rich i j stop =
    i = stop || (text.[i] = rich.[j] && equal_span rich (i + 1) (j + 1) stop)
  in
  match outline_refs text with
  | [] -> markdown
  | _ when not (markdown_blocks text) -> markdown
  | refs ->
      (* Plain text can lack HTML code delimiters. *)
      let code_ranges markdown =
        if not (String.contains markdown '`') then []
        else Title_refs.title_ranges markdown
          |> List.filter (fun (start, _) -> markdown.[start] = '`'
               || Str_util.source_fence_at markdown start <> None)
      in
      let matches rich literals =
        let rec loop plain converted =
          match plain, converted with
          | [], [] -> true
          | (i, stop) :: ps, (j, finish) :: rs ->
              ((stop - i = finish - j && equal_span rich i j stop)
               || List.exists (fun (start, end_) -> start <= j && finish <= end_) literals)
              && loop ps rs
          | _ -> false
        in
        loop refs (outline_refs rich)
      in
      let code = code_ranges markdown in
      if matches markdown code then markdown
      else if code = [] then text
      else
        (* Re-render both ends of split emphasis together, keeping code
           delimiters. Splicing a link can leave an unmatched marker. *)
        match Html_to_md.convert ~emphasis:false html with
        | Some rich when matches rich (code_ranges rich) -> rich
        | _ -> text

let paste_source_text ~text ~html =
  let text = normalize_clipboard_newlines text in
  let html_md =
    match String.trim html with
    | "" -> None
    | _ -> (try Html_to_md.convert html with _ -> None)
  in
  match html_md with
  | Some s when String.trim s <> "" -> preserve_outline_refs ~html text s
  | _ -> (
      if is_url text then
        match wrap_macro_url text with
        | Some m -> m
        | None -> text
      else
        match outline_serialization_text text with
        | Some outline -> outline
        | None -> text)

let link_selection source lo hi =
  let n = String.length source in
  let rec scan i start =
    if i >= n || (i > lo && start = None) then `Outside else
    match source.[i], start with
    | '\n', _ -> scan (i + 1) None
    | '[', None -> scan (i + 1) (Some i)
    | ']', Some first when Str_util.starts_at source i "](" ->
        (match Str_util.markdown_destination source (i + 2) with
         | Some (_, stop) ->
             if i + 2 <= lo && hi <= stop then `Destination
             else if first <= lo && hi <= stop + 1 then `Link
             else scan (stop + 1) None
         | None -> scan (i + 2) None)
    | _ -> scan (i + 1) start
  in
  scan 0 None

let enclosed_at source pos left right =
  let left_len = String.length left and right_len = String.length right in
  pos >= left_len
  && pos + right_len <= String.length source
  && String.sub source (pos - left_len) left_len = left
  && String.sub source pos right_len = right

let block_ref_id text =
  let n = String.length text in
  if n = 40 && String.sub text 0 2 = "((" && String.sub text (n - 2) 2 = "))"
     && Wire.is_canonical_uuid_string (String.sub text 2 36)
  then Some (String.sub text 2 36)
  else None

let paste_editor_text (model : Edit_model.t) ~text ~html =
  let lo, hi = sel_span_of model in
  let selected = String.sub model.source lo (hi - lo) in
  let text = normalize_clipboard_newlines text in
  let text_url = is_url text and selected_url = is_url selected in
  match block_ref_id text with
  | Some uuid when lo = hi && enclosed_at model.source lo "((" "))" -> uuid
  | _ ->
  if String.trim selected <> "" && (text_url || selected_url) then
    match link_selection model.source lo hi with
    | `Destination when text_url -> Str_util.escape_markdown_destination text
    | `Destination | `Link -> text
    | `Outside when text_url && selected_url -> text
    | `Outside when selected_url -> Str_util.markdown_link ~label:text selected
    | `Outside -> Str_util.markdown_link ~label:selected text
  else paste_source_text ~text ~html

(* cljs edit-last-block-after-inserted! — after a paste, editing moves to
   the last inserted block so sequential pastes append in order *)
let edit_last_inserted ?scope resp =
  match Ops.last_inserted_uuid resp with
  | Some u -> enter_edit ?scope u (String.length (model_title u))
  | None -> ()

let paste_session_current () =
  let editing = S.editing () in
  let selection = S.selection_snapshot () in
  fun () ->
    match editing, S.editing () with
    | Some before, Some current -> before.S.epoch == current.S.epoch
    | None, None -> S.selection_snapshot () = selection
    | _ -> false

let paste_context_current () =
  let context = action_context () in
  let generation = !Runtime.load_gen in
  let session_current = paste_session_current () in
  fun () ->
    context = action_context () && generation = !Runtime.load_gen && session_current ()

let after_paste apply =
  let context = Runtime.repo (), Runtime.route () in
  let session_current = paste_session_current () in
  fun resp ->
    if context = (Runtime.repo (), Runtime.route ()) && session_current ()
    then apply resp

let footer_paste_focus owner =
  if (S.value ()).S.selected_footer <> Some owner then ignore
  else after_paste (fun result ->
    match Option.bind (Ops.last_inserted_uuid result) S.find with
    | Some block ->
        let scope, displayed = Outliner_projection.displayed_block ~scope:(S.selection_scope ()) block in
        Option.iter (select_single_in ~scope) displayed.Model.block_uuid
    | None -> ())

(* Slash search has a DB id. A clipboard entry has a stable UUID that
   must first be resolved in the destination graph. *)
let insert_link ?(sibling = true) host target =
  let context = Runtime.model () in
  let repo = Runtime.repo () in
  let session_current = paste_context_current () in
  let buffer = Option.map (fun _ -> live_buffer host) (S.editing ()) in
  let current () =
    session_current () && Ops.context_current context
    && Option.for_all (fun before -> live_buffer host = before) buffer
  in
  let lookup () =
    let* target_id = match target with
      | `Id id -> Js.Promise.resolve (Some id)
      | `Uuid uuid ->
          let* block = Ops.fetch_block_by_uuid repo uuid in
          Js.Promise.resolve (Option.bind block (fun b -> b.Model.block_db_id))
    in
    match target_id with
    | None ->
        if current () then Toast.warning (I18n.t "block/not-found-warning");
        Js.Promise.resolve None
    | Some _ -> Js.Promise.resolve target_id
  in
  ignore
    (let* saved = match buffer with
       | Some text -> save_embed_buffer host text
       | None -> Js.Promise.resolve true
     in
     if not saved || not (current ()) then Js.Promise.resolve () else
     let* target_id = lookup () |> Js.Promise.catch (fun error ->
         Ui_services.log_error ("Embed lookup failed", error);
         if current () then Toast.error (I18n.t "ui/save-changes-error");
         Js.Promise.resolve None)
     in
     match target_id with
     | Some id when current () ->
         let owner = Ops.refresh_owner_for None in
         let focus = footer_paste_focus host in
         let* result = Ops.apply_result_for ~current context
           [ Ops.insert_blocks ~replace_empty_target:(Option.is_some buffer)
               [ Ops.block_map ~title:"" ~link:id (Ui_services.env_random_uuid ()) ]
               host ~sibling ] in
         if Option.is_none result || not (current ()) then Js.Promise.resolve ()
         else begin
           S.set (fun st -> { st with S.editing = None });
           let* () = Ops.refresh_via_delta ?owner result in
           focus result;
           Js.Promise.resolve ()
         end
     | _ -> Js.Promise.resolve ())

let insert_embed ~target_id =
  match S.editing () with
  | Some e when not (S.is_draft e) -> insert_link e.uuid (`Id target_id)
  | _ -> ()

(* The native Paste menu has no DOM paste event. Once its asynchronous
   clipboard read completes, replay the same structured paste pipeline a
   real paste event uses: internal block payloads stay trees, block-shaped
   markdown extracts into outliner blocks, and only unstructured text
   splices into the editing block. *)
let paste_from_clipboard_hook = ref (fun ~cached:_ (_ : Ui_services.ev) -> ())

let synthetic_clipboard_event text =
  { Ui_services.x = 0.; y = 0.; shift = false; meta = false; ctrl = false
  ; alt = false; composing = false; key = None; key_char = None; buttons = 0
  ; button = 0; repeat = false; movement_x = 0.; movement_y = 0.
  ; default_prevented = false; target = None; touches = []
  ; detail = (fun _ -> None); detail_json = (fun _ -> None)
  ; clipboard_get = (fun mime -> if mime = "text/plain" then text else "")
  ; clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot)
  ; clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "")
  ; files = []; has_files = false
  ; prevent_default = ignore; stop_propagation = ignore; stop_immediate = ignore }

let paste_clipboard_text uuid =
  match edit_model uuid with
  | None -> Ui_task.resolve ()
  | Some _ ->
      let current = paste_context_current () in
      Ui_task.bind (Ui_services.clipboard_read_text ()) (fun text ->
          let text = normalize_clipboard_newlines text in
          (if text <> "" && current () then
             match edit_model uuid with
             | Some m ->
                 let lo, hi = sel_span_of m in
                 splice_range uuid lo hi text;
                 Ops.schedule_save uuid (live_buffer uuid)
             | None -> ());
          Ui_task.resolve ())

(* The native Paste menu has no keydown/paste event pair. Run the same
   structured pipeline the synthesized native paste event uses. *)
let paste_clipboard_structured uuid =
  match edit_model uuid with
  | None -> Ui_task.resolve ()
  | Some _ ->
      let current = paste_context_current () in
      Ui_task.bind (Ui_services.clipboard_read_text ()) (fun text ->
          if current () then
            !paste_from_clipboard_hook ~cached:!(S.clipboard)
              (synthetic_clipboard_event text);
          Ui_task.resolve ())

let paste_focus ?(scope = S.interaction_scope ()) () = after_paste (edit_last_inserted ~scope)

let paste_history_opts ~scope ~after_caret =
  (match S.editing () with
   | Some e ->
       S.note_editor_start_pos_from_arrow e.S.model.Edit_model.caret;
       S.record_history_start ~force:true e
   | None -> ());
  let after = Wire.Map
      [ Wire.Keyword "block-uuid", Wire.Keyword "last-inserted-block"
      ; Wire.Keyword "scope", Wire.String scope
      ; Wire.Keyword "caret", after_caret ] in
  let before, _ = S.consume_history_before () in
  Ops.history_opts ~opts:(Ops.op_opts "paste") ~before ~after ()

let paste_copied_blocks ?(scope = S.interaction_scope ()) (cut, blocks) target_uuid ~sibling ~replace_empty =
  (* Master paste-blocks → edit-last-block-after-inserted!: keep editing
     the last pasted block. Stale/failed/superseded sessions retain their
     current editor instead. *)
  let context = Runtime.repo (), Runtime.route () in
  let session_current = paste_session_current () in
  let input_seq = !S.edit_input_seq in
  let focus = paste_focus ~scope () in
  let after_caret = match blocks with
    | [_] when replace_empty -> Wire.Int 0
    | _ -> Wire.Keyword "end" in
  let opts = paste_history_opts ~scope ~after_caret in
  let* resp = Ops.apply_and_refresh_result ~opts
      [ Ops.paste_blocks blocks target_uuid ~cut ~sibling ~replace_empty ] in
  if context = (Runtime.repo (), Runtime.route ()) && session_current ()
     && input_seq = !S.edit_input_seq && Option.is_some (Ops.last_inserted_uuid resp)
  then begin
    (* replace-empty swaps the editing block's entity in place — resync
       the live buffer first so edit_last_inserted's save_if_dirty
       cannot commit the stale "" over the pasted title *)
    let* () =
      if replace_empty then Ops.resync_open_editor ()
      else Js.Promise.resolve ()
    in
    focus resp;
    Js.Promise.resolve resp
  end
  else Js.Promise.resolve resp

(* The extractor emits untagged blocks. A lookup ref as parent points
   to another row in this paste, whose children remain page content. *)
let library_paste_row row =
  match row, Wire.get row "block/parent" with
  | _, Some (Wire.Array _ | Wire.List _) -> row
  | Wire.Map fields, _ ->
      let title = Option.value (Wire.map_get_string row "block/title") ~default:"" in
      Wire.Map (Ops.page_fields title @ fields)
  | _ -> invalid_arg "Expected an extracted block"

(* thread-api/paste-extract-blocks + insert-blocks — the worker turns
   markdown clipboard text into preorder block maps which insert-blocks
   places after [uuid] (cljs keep-uuid? + :outliner-real-op
   :paste-text under :outliner-op :paste) *)
let paste_markdown_blocks ~scope uuid text ~replace_empty ~sibling =
  let current = paste_context_current () in
  let repo = Runtime.repo () in
  let focus = paste_focus ~scope () in
  let library = library_context ~scope () in
  let opts = paste_history_opts ~scope ~after_caret:(Wire.Keyword "end") in
  let* w =
    Runtime.invoke3 "thread-api/paste-extract-blocks"
      (Wire.String repo)
      (Wire.String text)
      (Wire.String uuid)
  in
  if not (current ()) then Js.Promise.resolve () else
  match w with
  | Wire.Array (_ :: _ as maps) -> (
      let maps =
        if library then List.map library_paste_row maps
        else maps
      in
      let* resp =
        Ops.apply_and_refresh_result ~opts
          [ Ops.op "insert-blocks"
              [ Wire.Array maps
              ; Wire.Uuid uuid
              ; Wire.Map
                  [ Ops.kw "sibling?" (Wire.Bool sibling)
                  ; Ops.kw "keep-uuid?" (Wire.Bool true)
                  ; Ops.kw "replace-empty-target?"
                      (Wire.Bool replace_empty)
                  ; Ops.kw "outliner-op" (Wire.Keyword "paste")
                  ; Ops.kw "outliner-real-op"
                      (Wire.Keyword "paste-text") ] ] ]
      in
      (* replace-empty swaps the editing block's entity in place — resync
         the live buffer first so edit_last_inserted's save_if_dirty
         can't commit the stale "" over the pasted title *)
      let* () =
        if replace_empty then Ops.resync_open_editor ()
        else Js.Promise.resolve ()
      in
      focus resp;
      Js.Promise.resolve ())
  | _ -> Js.Promise.resolve ()

let selected_paste_target () =
  let scope = S.selection_scope () in
  match List.rev (selected_uuids ()) with
  | uuid :: _ ->
      let host, owner = S.selected_owner_in_scope ~scope uuid in
      Some (owner, host, true)
  | [] ->
      match (S.value ()).S.selected_footer with
      | Some owner when empty_journal ~scope owner -> Some (scope, owner, false)
      | _ -> None

let external_paste_target () =
  match selected_paste_target () with
  | Some _ as target -> target
  | None ->
      Option.bind (Runtime.model ()).Model.route_page (fun page ->
        match List.rev (S.page_blocks ()) with
        | last :: _ -> Option.map (fun uuid -> "main", uuid, true) last.Model.block_uuid
        | [] -> Option.map (fun uuid -> "main", uuid, false) page.Model.page_uuid)

let paste_lines ~scope uuid ~sibling lines =
  let library = library_context ~scope () in
  let current = paste_context_current () in
  ignore
    (let* blocks = Js.Promise.all (Array.of_list
       (List.map (fun title -> Ops.block_map_parsed ~page:library
           (Ui_services.env_random_uuid ()) (String.trim title)) lines)) in
     if not (current ()) then Js.Promise.resolve () else
     let focus = footer_paste_focus uuid in
     let replace_empty_target =
       match S.find uuid with
       | Some { Model.block_link = Some _; _ } -> Some false
       | _ -> None
     in
     let* result = Ops.apply_and_refresh_result
         [ Ops.insert_blocks ?replace_empty_target (Array.to_list blocks) uuid ~sibling ] in
     focus result;
     Js.Promise.resolve ())

(* splice external clipboard text into the live model at the selection,
   repainting the surface and scheduling the debounced save like a
   typed edit *)
let splice_clipboard_text uuid text =
  match edit_model uuid with
  | Some m ->
      let lo, hi = sel_span_of m in
      update_model uuid (fun _ -> Edit_model.splice m lo hi text);
      Ops.schedule_save uuid (live_buffer uuid)
  | None -> ()

let source_edit_block uuid =
  match S.find uuid with
  | Some block -> Ops.is_source_block block
  | None -> false

(* in-editor paste: when the event text matches what our copy/cut wrote,
   paste the stored trees (cljs internal paste); otherwise the external
   branch — html→markdown wins over plain text, block-shaped text
   extracts into blocks, blank-line text into one block per paragraph,
   and anything else splices at the cursor *)
let paste_into_editor ~clipboard ev =
  let clip_text = ev.Ui_services.clipboard_get "text/plain" in
  let clip_html = ev.Ui_services.clipboard_get "text/html" in
  match (S.editing (), clipboard) with
  | Some e, _ when S.is_draft e ->
      ev.Ui_services.prevent_default ();
      ev.Ui_services.stop_immediate ();
      (* Draft surfaces are single-block text inputs: structured and
         block-shaped clipboard content is flattened into the draft
         instead of creating outliner children. *)
      let text =
        match clipboard with
        | Some _ -> normalize_clipboard_newlines clip_text
        | None -> paste_editor_text e.S.model ~text:clip_text ~html:clip_html
      in
      if text <> "" then splice_clipboard_text e.uuid text
  | Some e, Some (Clipboard_embed uuid) ->
      ev.Ui_services.prevent_default ();
      ev.Ui_services.stop_immediate ();
      insert_link e.uuid (`Uuid uuid)
  | Some e, Some (Clipboard_blocks (cut, blocks)) -> (
      match S.find e.uuid with
      | Some b ->
          ev.Ui_services.prevent_default ();
          (* keep the conduit's own paste listener from splicing the
             text a second time *)
          ev.Ui_services.stop_immediate ();
          let has_children = S.children_of b <> [] in
          let replace_empty =
            String.trim b.Model.block_title = ""
            && String.trim e.S.buffer = ""
            && (not has_children || List.length blocks = 1)
          in
          ignore
            (paste_copied_blocks (cut, blocks) e.uuid
                ~sibling:(not has_children) ~replace_empty)
      | None -> ())
  | Some e, _ ->
      (* external paste while editing (no stored trees, or the event
         text differs from what our copy wrote) *)
      let source_edit = source_edit_block e.uuid in
      let text =
        if source_edit then normalize_clipboard_newlines clip_text
        else paste_editor_text e.S.model ~text:clip_text ~html:clip_html
      in
      if text <> "" then (
        ev.Ui_services.prevent_default ();
        ev.Ui_services.stop_immediate ();
        if String.trim text = "" || source_edit then
          splice_clipboard_text e.uuid text
        else
          let text =
            if markdown_blocks text then text
            else if has_paragraph_break text then
              segmented_markdown text
            else text
          in
          if markdown_blocks text then
            let replace_empty =
              String.trim e.S.buffer = ""
              &&
              match S.find e.uuid with
              | Some b -> String.trim b.Model.block_title = ""
              | None -> false
            in
            ignore
              (paste_markdown_blocks ~scope:e.scope e.uuid text ~replace_empty
                 ~sibling:true)
          else splice_clipboard_text e.uuid text)
  | None, _ -> ()

(* text or html → the extracted-block paste path when the clipboard is
   block-shaped, else the flat per-line insert *)
let paste_external ev ~text ~html =
  let text = paste_source_text ~text ~html in
  if markdown_blocks text || has_paragraph_break text then (
    let text =
      if markdown_blocks text then text else segmented_markdown text
    in
    ev.Ui_services.prevent_default ();
    Option.iter (fun (scope, uuid, sibling) ->
      ignore (paste_markdown_blocks ~scope uuid text ~replace_empty:false ~sibling))
      (external_paste_target ()))
  else
    let lines =
      String.split_on_char '\n' text
      |> List.filter (fun l -> String.trim l <> "")
    in
    match lines with
    | [] -> ()
    | _ ->
        ev.Ui_services.prevent_default ();
        Option.iter (fun (scope, uuid, sibling) ->
          paste_lines ~scope uuid ~sibling lines) (external_paste_target ())

let paste_blocks ~clipboard ev =
  match S.editing () with
  | Some _ -> paste_into_editor ~clipboard ev
  | None -> (
      match clipboard with
      | Some payload ->
          ev.Ui_services.prevent_default ();
          Option.iter (fun (scope, host, sibling) ->
            match payload with
            | Clipboard_embed target -> insert_link ~sibling host (`Uuid target)
            | Clipboard_blocks (cut, blocks) ->
                ignore (paste_copied_blocks ~scope (cut, blocks) host
                          ~sibling ~replace_empty:false)) (selected_paste_target ())
      | None ->
          paste_external ev
            ~text:(ev.Ui_services.clipboard_get "text/plain")
            ~html:(ev.Ui_services.clipboard_get "text/html"))

let html_attr_value html name =
  let attr = name ^ "=\"" in
  match index_sub html attr with
  | None -> None
  | Some pos ->
      let start = pos + String.length attr in
      let rec close i =
        if i >= String.length html then None
        else if html.[i] = '"' then Some i
        else close (i + 1)
      in
      (match close start with
       | None -> None
       | Some finish -> Some (String.sub html start (finish - start)))

(* The marker can only upgrade the exact visible copy-embed text. It carries
   no graph or block payload beyond the UUID already visible as [[uuid]]. *)
let clipboard_embed_from_html ~text html =
  match html_attr_value html "data-logseq-embed" with
  | Some uuid when text = "[[" ^ uuid ^ "]]" && Wire.is_canonical_uuid_string uuid ->
      Some uuid
  | _ -> None

let paste_from_clipboard ~cached ev =
  let repo = Runtime.repo () in
  let text = ev.Ui_services.clipboard_get "text/plain" in
  let decode data =
    match decode_block_clipboard ~repo data with
    | Some (Clipboard_embed uuid) when text <> "[[" ^ uuid ^ "]]" -> None
    | payload -> payload
  in
  let data = ev.Ui_services.clipboard_get "application/logseq" in
  let html = ev.Ui_services.clipboard_get "text/html" in
  if data <> "" then paste_blocks ~clipboard:(decode data) ev
  else
  match clipboard_embed_from_html ~text html with
  | Some uuid -> paste_blocks ~clipboard:(Some (Clipboard_embed uuid)) ev
  | None ->
  let cached =
    Option.bind cached (fun content ->
        if content.Ui_services.text <> text then None
        else match decode content.logseq with
          (* A later ordinary copy can have exactly the same plain text. *)
          | Some (Clipboard_embed uuid)
            when not (contains_sub html (embed_marker uuid)) ->
              None
          | payload -> payload) in
  match cached, Ui_services.clipboard_read_blocks () with
  | Some _ as clipboard, _ -> paste_blocks ~clipboard ev
  | None, None -> paste_blocks ~clipboard:None ev
  | None, Some read ->
      ev.Ui_services.prevent_default ();
      ev.Ui_services.stop_immediate ();
      let current = paste_context_current () in
      let saved = {ev with Ui_services.prevent_default = ignore; stop_immediate = ignore} in
      let read = Ui_task.catch (read ()) (fun _ -> Ui_task.resolve None) in
      ignore (Ui_task.bind read (fun data ->
          if current () then paste_blocks ~clipboard:(Option.bind data decode) saved;
          Ui_task.resolve ()))

let () = paste_from_clipboard_hook := paste_from_clipboard

(* ---- misc ---- *)

(* Only delay an outline reveal when newly visible rows need data.
   The next click cancels the reveal, even while the batch is in flight. *)
let pending_expansions = Hashtbl.create 4

let reveal_children ~scope uuid block reveal =
  let key = S.collapse_key scope uuid in
  if not (S.is_page_scope scope) then reveal ()
  else if Hashtbl.mem pending_expansions key then Hashtbl.remove pending_expansions key
  else
    let height = Outliner_projection.initial_viewport_stop (Ui_services.dom_viewport_height ()) in
    let rows, _ = Outliner_projection.block_prefix ~scope ~height
      ~collapsed:(S.effective_collapsed ~scope) (S.children_of block) in
    let missing = List.filter_map (fun row ->
      match row.Model.block_uuid with
      | Some id when Properties_state.block_needs_area row
                     && not (Properties_state.block_area_primed id) -> Some id
      | _ -> None) rows in
    if missing = [] then reveal () else
    let context = Runtime.model () in
    let token = ref () in
    Hashtbl.replace pending_expansions key token;
    let owned () = Option.exists ((==) token) (Hashtbl.find_opt pending_expansions key) in
    let current () = owned () && Ops.context_current context in
    let finish () =
      let active = current () in
      if owned () then Hashtbl.remove pending_expansions key;
      if active && Option.exists (S.effective_collapsed ~scope) (find_outliner_block ~scope uuid)
      then reveal ();
      Js.Promise.resolve ()
    in
    ignore (Properties_state.prime_block_areas ~current missing
      |> Js.Promise.then_ finish
      |> Js.Promise.catch (fun error ->
           Platform.console_error ("Property preload failed", error);
           finish ()))

let toggle_collapse_block ~scope ~persist (b : Model.block) =
  match b.Model.block_uuid with
  | Some uuid when S.can_fold_block b ->
      let collapse = not (S.effective_collapsed ~scope b) in
      let apply () =
        if not collapse && b.block_default_collapsed && not (S.is_collapsed_in ~scope uuid)
        then
          (* A view-default expansion is local to the occurrence. *)
          S.set (fun st ->
            { st with S.expanded_ui = S.String_set.add (S.collapse_key scope uuid) st.S.expanded_ui })
        else begin
          S.set_collapsed ~scope uuid collapse;
          if persist && not (Ui_services.env_publishing ()) then
            ignore (Ops.apply [ Ops.collapse_expand [ (uuid, collapse) ] ])
        end
      in
      if collapse then apply () else reveal_children ~scope uuid b apply
  | _ -> ()

let toggle_open_block_children ~flat ~scope ~persist (root : Model.block) =
  let rec collect parent_scope (opened, closed as acc) (block : Model.block) =
    let row_scope, block =
      if flat then Outliner_projection.displayed_block ~scope:parent_scope block
      else parent_scope, block in
    let acc =
      match block.block_uuid with
      | Some uuid when S.can_fold_block block ->
          Hashtbl.remove pending_expansions (S.collapse_key scope uuid);
          (* Hidden embeds have no registered occurrence until their parent opens. *)
          let view = if row_scope = scope || Option.is_some (S.block_source row_scope)
            then row_scope else scope in
          if S.effective_collapsed ~scope:view block then opened, S.String_set.add uuid closed
          else S.String_set.add uuid opened, closed
      | _ -> acc
    in
    List.fold_left (collect row_scope) acc (S.children_of block)
  in
  let opened, closed = List.fold_left (collect scope)
      (S.String_set.empty, S.String_set.empty) (S.children_of root) in
  let collapse = not (S.String_set.is_empty opened) in
  let pairs = S.String_set.elements (if collapse then opened else closed)
    |> List.map (fun uuid -> uuid, collapse) in
  if pairs <> [] then begin
    S.set (fun st ->
        List.fold_left
          (fun st (uuid, collapsed) -> S.collapsed_ui_transform ~scope uuid collapsed st)
          st pairs);
    if persist && not (Ui_services.env_publishing ()) then
      ignore (Ops.apply [ Ops.collapse_expand pairs ])
  end

let toggle_collapse ?(scope = "main") uuid =
  match find_outliner_block ~scope uuid with
  | Some b -> toggle_collapse_block ~scope ~persist:true b
  | None -> ()

let set_collapsed ?(scope = "main") uuid collapsed =
  Hashtbl.remove pending_expansions (S.collapse_key scope uuid);
  match find_outliner_block ~scope uuid with
  | Some b when S.can_fold_block b ->
      S.set_collapsed ~scope uuid collapsed;
      if not (Ui_services.env_publishing ()) then
        ignore (Ops.apply [ Ops.collapse_expand [ (uuid, collapsed) ] ])
  | _ -> ()

(* cljs editor/expand! / collapse!: edit mode toggles the open block,
   selection toggles every selected block, and with neither it moves one
   outline level (expand = shallowest collapsed level, collapse =
   deepest expandable level) *)
let collapse_expand ~collapse () =
  let set ~scope u want =
    (* An explicit command must update persistence even when a temporary
       presentation override already displays the requested value. A field
       input scope does not itself identify an outer tree container. *)
    match S.outliner_blocks_in_scope scope with
    | Some blocks when S.find_in blocks u <> None -> set_collapsed ~scope u want
    | Some _ | None -> ()
  in
  match S.editing () with
  | Some e when S.is_draft e -> ()
  | Some e -> set ~scope:e.S.scope e.S.uuid collapse
  | None -> (
      match selected_uuids () with
      | _ :: _ as us ->
          let scope = S.selection_scope () in
          List.iter (fun u -> set ~scope u collapse) us
      | [] ->
          let blocks = S.flat_all () in
          let lvl (b : Model.block) = b.Model.block_level in
          if collapse then (
            let deepest =
              List.fold_left
                (fun acc b ->
                  if S.children_of b <> [] && not (S.effective_collapsed b)
                  then max acc (lvl b)
                  else acc)
                0 blocks
            in
            List.iter
              (fun (b : Model.block) ->
                if lvl b = deepest && S.children_of b <> []
                   && not (S.effective_collapsed b)
                then
                  match b.Model.block_uuid with
                  | Some u -> toggle_collapse u
                  | None -> ())
              blocks)
          else
            let shallowest =
              List.fold_left
                (fun acc b ->
                  if S.effective_collapsed b then min acc (lvl b)
                  else acc)
                max_int blocks
            in
            List.iter
              (fun (b : Model.block) ->
                if lvl b = shallowest && S.effective_collapsed b then
                  match b.Model.block_uuid with
                  | Some u -> toggle_collapse u
                  | None -> ())
              blocks)

(* cljs editor/toggle-collapse!: edit mode toggles the open block,
   selection toggles all selected by the first block's persisted state,
   independently of scoped presentation overrides. Otherwise no-op. *)
let toggle_children_collapse () =
  let scope, cur =
    match S.editing () with
    | Some e when S.is_draft e -> e.S.scope, []
    | Some e -> e.S.scope, [ e.S.uuid ]
    | None -> S.selection_scope (), selected_uuids ()
  in
  let context = Runtime.model () in
  match context.Model.repo, cur with
  | Some repo, u :: _ -> (
      match find_outliner_block ~scope u with
      | Some _ ->
          ignore
            (let* block = Runtime.invoke3 "thread-api/pull"
                 (Wire.String repo)
                 (Wire.String "[:db/id :block/collapsed?]")
                 (Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid u ]) in
             Ops.check_loader_result block;
             if Ops.context_current context then (
               match block with
               | Wire.Map _ ->
                   let want =
                     match Wire.get block "block/collapsed?" with
                     | Some (Wire.Bool collapsed) -> not collapsed
                     | None | Some Wire.Nil -> true
                     | _ -> invalid_arg "toggle_children_collapse: expected a collapse boolean"
                   in
                   List.iter (fun uuid -> set_collapsed ~scope uuid want) cur
               | Wire.Nil -> ()
               | _ -> invalid_arg "toggle_children_collapse: expected a block entity");
             Js.Promise.resolve ())
      | None -> ())
  | _ -> ()

(* cljs editor/toggle-open-blocks: any collapsed block -> expand all,
   else collapse all collapsible blocks *)
let toggle_open_blocks () =
  let scope = match Runtime.route () with
    | Model.Block_zoom uuid -> "zoom-" ^ uuid
    | _ -> "main"
  in
  let folded = S.effective_collapsed ~scope in
  let expandable = List.filter S.can_fold_block (S.flat_all ()) in
  let collapse = not (List.exists folded expandable) in
  let pairs =
    List.filter_map (fun (block : Model.block) ->
        match block.block_uuid with
        | Some uuid when folded block <> collapse -> Some (uuid, collapse)
        | _ -> None)
      expandable
  in
  if pairs <> [] then begin
    S.set (fun st ->
        List.fold_left (fun st (uuid, value) ->
            let st = S.collapsed_ui_transform ~scope uuid value st in
            if value then { st with S.expanded = S.String_set.remove uuid st.S.expanded }
            else st)
          st pairs);
    if not (Ui_services.env_publishing ()) then
      ignore (Ops.apply [ Ops.collapse_expand pairs ])
  end

module History_ui = struct
  let map fields = Wire.Map (List.map (fun (key, value) -> Wire.kw key, value) fields)


  (* The router installs the hash route that produced the currently
     displayed route. Heading deep links commit as block zooms, but history
     must restore their original named URLs. *)
  let route_for_snapshot = ref (fun () -> Runtime.route ())

  let snapshot route =
    let destination, parameters = match route with
      | Model.Home -> "home", []
      | Model.Journals -> "all-journals", []
      | Model.Page name | Model.Block_zoom name -> "page", ["name", Wire.String name]
      | Model.Page_block (name, block_route_name) ->
          "page-block", [ "name", Wire.String name
                        ; "block-route-name", Wire.String block_route_name ]
      | Model.Library -> "page", ["name", Wire.String "Library"]
      | Model.All_pages -> "all-pages", []
      | Model.All_graphs -> "graphs", []
      | Model.Import -> "import", []
      | Model.Bug_report -> "bug-report", []
      | Model.Bug_report_clipboard -> "bug-report-tool", []
      | Model.Settings -> "settings", []
      | Model.Plugins -> "plugins", []
      | Model.Login -> "login", []
      | Model.File path -> "file", ["path", Wire.String path]
      | Model.Plugin_page id -> "plugin", ["id", Wire.String id]
      | Model.Not_found path -> "not-found", ["path", Wire.String path] in
    map ["route-data", map ["to", Wire.Keyword destination;
      "path-params", map parameters; "query-params", Wire.Nil]]

  let current_snapshot () = snapshot (!route_for_snapshot ())

  let href state =
    match Wire.get state "route-data" with
    | None | Some Wire.Nil -> None
    | Some route ->
        match Wire.get route "to" with
        | Some (Wire.Keyword "home") -> Some "#/"
        | Some (Wire.Keyword "all-journals") -> Some "#/all-journals"
        | Some (Wire.Keyword "page") ->
            let parameters = Option.get (Wire.get route "path-params") in
            let name = Option.get (Wire.map_get_string parameters "name") in
            Some ("#/page/" ^ Ui_services.uri_encode_component name)
        | Some (Wire.Keyword "page-block") ->
            let parameters = Option.get (Wire.get route "path-params") in
            let name = Option.get (Wire.map_get_string parameters "name") in
            let block_route_name =
              Option.get (Wire.map_get_string parameters "block-route-name")
            in
            Some ("#/page/" ^ Ui_services.uri_encode_component name
                  ^ "/block/" ^ Ui_services.uri_encode_component block_route_name)
        | _ -> None

  let restoring : string option ref = ref None
  let navigation_started = ref false
  let navigation_target = ref None

  let active_workspace () =
    Option.map (fun (st : Layout_state.t) ->
      (Runtime.signal_get st.layout).Layout_model.active_ws) !Layout_state.st_ref

  let record_states old_state new_state =
    if not (Ui_services.env_publishing ()) && old_state <> new_state then
      match (Runtime.model ()).Model.repo with
      | None -> ()
      | Some repo ->
          let fields = ["old-state", old_state; "new-state", new_state] in
          let fields = match active_workspace () with
            | Some id -> ("workspace-id", Wire.Int id) :: fields
            | None -> fields in
          let payload = Wire.String (Transit.to_string (map fields)) in
          Ops.after_saves repo (fun () ->
            ignore (Js.Promise.resolve ()
              |> Js.Promise.then_ (fun () ->
                Runtime.invoke2 "thread-api/undo-redo-record-ui-state" (Wire.String repo) payload)
              |> Js.Promise.then_ (fun _ -> Js.Promise.resolve ())
              |> Js.Promise.catch (fun error ->
                Ui_services.log_error ("navigation history failed", error);
                Js.Promise.resolve ())))

  let record_navigation ~before ~after =
    let before_snapshot =
      if before = Runtime.route () then current_snapshot () else snapshot before
    in
    let old_state = before_snapshot and new_state = snapshot after in
    let restoring_route = match !restoring with
      | Some path -> href new_state = Some path | None -> false in
    restoring := None;
    if not restoring_route then record_states old_state new_state

  let restore result =
    match Wire.get result "ui-state-str" with
    | None | Some Wire.Nil -> false
    | Some (Wire.String payload) ->
        let states = Transit.of_string payload in
        let key = if Wire.get result "undo?" = Some (Wire.Bool true) then "old-state" else "new-state" in
        let state = Option.get (Wire.get states key) in
        navigation_started := false;
        navigation_target := None;
        (* Undo is graph-wide. A visit from another tab cannot replace
           this tab's route, even when the two tabs show the same page. *)
        (match href state with
         | Some target when Wire.map_get_int states "workspace-id" = active_workspace ()
                            && href (current_snapshot ()) <> Some target ->
             restoring := Some target;
             navigation_started := true;
             navigation_target := Some target;
             Ui_services.nav_set_hash (Runtime.nav_hash target)
         | _ -> ());
        true
    | Some _ -> invalid_arg "Navigation history must contain a Transit string"
end

let history_scope_mounted scope =
  Option.is_some (S.block_source scope)
  || S.is_page_scope scope
  || Option.is_some (S.builtin_blocks_in_scope scope)

let history_scope scope uuid =
  let outline = S.selection_owner_scope scope in
  if outline <> scope then
    let matches row = Model.block_has_uuid uuid row.Outliner_projection.block in
    let target row = row.Outliner_projection.scope = scope in
    Option.value (visible_scope ~scope:outline ~matches ~target) ~default:scope
  else if history_scope_mounted scope then scope
  else
    let page_scope =
      match Runtime.route () with
      | Model.Block_zoom zoom -> "zoom-" ^ zoom
      | _ -> "main"
    in
    if Option.is_some (S.find_in (S.page_blocks ()) uuid) then page_scope
    else scope

let history_scope_contains scope uuid =
  Option.is_some (S.find_in (S.blocks_in_scope scope) uuid)

let wait_restored_navigation () =
  if not !(History_ui.navigation_started) then Js.Promise.resolve ()
  else
    Js.Promise.make (fun ~resolve ~reject:_ ->
        let unregister = ref (fun () -> ()) in
        let remove =
          Runtime.add_nav_load_done_listener (fun () ->
              !unregister ();
              let done_ = () in
              resolve done_ [@u])
        in
        unregister := remove)

let restore_editor_history result =
  let context = action_context () in
  let editing = S.editing () in
  let current () = context = action_context ()
      && (match editing, S.editing () with
          | None, None -> true
          | Some before, Some now -> before.S.uuid = now.S.uuid
              && before.S.scope = now.S.scope && before.S.model == now.S.model
          | _ -> false) in
  let undo = Wire.map_get result "undo?" = Some (Wire.Bool true) in
  match Ops.history_cursor result with
  | None -> Ops.resync_open_editor ~force:true ()
  | Some cursor ->
      S.history_input_before := None;
      S.click_point := None;
      (match Wire.map_get_uuid cursor "block-uuid" with
       | Some uuid ->
           let scope = history_scope (Option.get (Wire.map_get_string cursor "scope")) uuid in
           let restored =
             match Wire.map_get_string result "block-content" with
             | Some content ->
                 S.notify_committed_title uuid content;
                 content
             | None -> model_title uuid
           in
           let* title = Ops.title_for_edit restored in
           if not (current ()) then Js.Promise.resolve () else
           if not (history_scope_mounted scope && history_scope_contains scope uuid)
           then Js.Promise.resolve ()
           else
           (* Master restore-cursor!: undo prefers start-pos, redo end-pos. *)
           let rec position = function
             | [] -> invalid_arg "history cursor has no position"
             | key :: rest ->
                 match Wire.map_get cursor key with
                 | Some (Wire.Int offset) -> offset
                 | Some (Wire.Keyword "end") -> String.length title
                 | None | Some Wire.Nil -> position rest
                 | _ -> invalid_arg "history caret must be an offset or end" in
           let caret = position (if undo then ["start-pos"; "end-pos"; "caret"]
                                 else ["end-pos"; "start-pos"; "caret"]) in
           let submit_on_enter = match S.editing () with
             | Some e when e.S.uuid = uuid && e.S.scope = scope -> e.S.submit_on_enter
             | _ -> Option.fold ~none:false ~some:(fun source ->
                 source.S.source_kind = S.Field_editor) (S.block_source scope) in
           let e = S.mk_editing ~caret ~submit_on_enter ~uuid ~buffer:title ~scope ~base:title () in
           S.clear_editor_start_pos ();
           S.set (fun st -> { st with S.editing = Some e;
             S.selected = S.String_set.empty; anchor = None; action_bar = false });
           request_focus uuid caret;
           Js.Promise.resolve ()
       | None ->
           let selected = match Wire.map_get cursor "selected-blocks" with
             | Some (Wire.List xs) ->
                 List.fold_left (fun acc -> function
                   | Wire.Uuid u -> S.String_set.add u acc
                   | _ -> invalid_arg "history selection must contain UUIDs") S.String_set.empty xs
             | _ -> invalid_arg "history cursor must contain editing or selection state" in
           let selected_hosts =
            match Wire.map_get cursor "selected-hosts" with
            | None -> S.Hosts.empty
            | Some (Wire.List entries) ->
                List.map
                  (fun entry ->
                    match Wire.map_get_uuid entry "block/uuid",
                          Wire.map_get_uuid entry "host/uuid",
                          Wire.map_get_string entry "scope" with
                    | Some uuid, Some host, Some owner -> uuid, (host, owner)
                    | _ -> invalid_arg "history selection host must identify block, host, and scope")
                  entries |> S.Hosts.of_list
            | _ -> invalid_arg "history selection hosts must be a list"
          in
          let anchor = Wire.map_get_uuid cursor "selection-anchor" in
          let scope = Option.get (Wire.map_get_string cursor "scope") in
          let selection_scope = Option.fold ~none:scope ~some:(history_scope scope) anchor in
          S.set (fun st -> { st with S.editing = None; selected; selected_hosts; anchor;
            selection_scope; action_bar = false });
           (match Wire.map_get_uuid cursor "page-title", (Runtime.model ()).Model.route_page with
            | Some uuid, Some page when page.Model.page_uuid = Some uuid
                && page.page_journal_day = None && selection_scope = "main" ->
                Runtime.send Action.Title_edit_start;
                Runtime.flush ();
                Editor_sink.focus_input uuid
            | _ -> ());
           Js.Promise.resolve ())

let restore_history result =
  let has_editor_cursor = Option.is_some (Ops.history_cursor result) in
  let ui_restored = History_ui.restore result in
  if ui_restored && not has_editor_cursor then Js.Promise.resolve () else
  if ui_restored && !(History_ui.navigation_started) then begin
    (* Route loading must not be tied to this structure operation: navigation
       itself waits for pending editor input to finish. Complete undo now,
       then restore the editor cursor once the restored route is mounted. *)
    let restore_after_navigation =
      let* () = wait_restored_navigation () in
      let expected = !(History_ui.navigation_target) in
      History_ui.navigation_target := None;
      let current = History_ui.href (History_ui.current_snapshot ()) in
      if expected <> None && current = expected then restore_editor_history result
      else Js.Promise.resolve () in
    ignore (restore_after_navigation
      |> Js.Promise.catch (fun error ->
        Ui_services.log_error ("history cursor restoration failed", error);
        Js.Promise.resolve ()));
    Js.Promise.resolve ()
  end else
  restore_editor_history result

let () = S.restore_history := restore_history

let history_owner : Ops.refresh_owner option ref = ref None

let run_history operation =
  let context = Runtime.repo (), Runtime.route () in
  let rec run () =
    if context <> (Runtime.repo (), Runtime.route ()) then ()
    else if S.structure_pending () then
      enqueue_after_structure run
    else begin
      let current = Runtime.model () in
      let owner =
        match !history_owner with
        | Some owner when Ops.refresh_current ~owner current -> Some owner
        | _ ->
            let owner = Ops.refresh_owner_for None in
            history_owner := owner;
            owner
      in
      Option.iter (fun owner -> owner.Ops.outcome <- None) owner;
      run_structure ~restore:(S.editing ()) (operation ?owner ()) (fun () -> ())
    end
  in
  run ()

let undo () = run_history Ops.undo
let redo () = run_history Ops.redo

(* the Edit_input route for the open editor — structural intents go to
   the outliner ops; focused/menu have no surface effect yet *)
let route_of uuid : Edit_input.route =
  let draft () = match S.editing () with
    | Some e when e.S.uuid = uuid && S.is_draft e -> Some e
    | _ -> None in
  let submit_on_enter () = match S.editing () with
    | Some e when e.S.uuid = uuid -> e.S.submit_on_enter
    | _ -> false in
  { Edit_input.split_block = (fun () ->
      if Option.is_some (draft ()) then submit_draft uuid
      else if submit_on_enter () then exit_edit ~select:false
      else split_at_cursor uuid)
  ; merge_prev = (fun () -> if Option.is_none (draft ()) then merge_prev uuid)
  ; indent = (fun () -> if Option.is_none (draft ()) then indent_or_outdent ~indent:true)
  ; outdent = (fun () -> if Option.is_none (draft ()) then indent_or_outdent ~indent:false)
  ; cancel = (fun () ->
      with_escape_edit_exit (fun () ->
        match draft () with
        | Some e -> dismiss_draft e
        | None ->
            (* Master: the first Esc in a live code surface persists and
               re-enters the plain block editor in raw mode; a second Esc
               (raw mode, no cm instance) selects. On web the cm keymap
               consumes Esc before this path; on native the shared keydown
               is the only dispatch. *)
            if !(S.code_instance_live) uuid && not (S.is_raw_code uuid) then begin
              S.pending_raw_reenter := Some uuid;
              exit_edit ~select:false
            end
            else begin
              exit_edit ~select:(not (submit_on_enter ()))
            end))
  ; focused =
      (fun b ->
        S.focused_block := (if b then Some uuid else None))
  ; menu = (fun _ -> ())
  }

let conduit_of uuid =
  Option.value (Editor_sink.conduit uuid) ~default:Edit_input.no_conduit

(* fold freshly measured visual lines back into the model (line_bounds,
   first/last_line feed keys and Del_line deletes); empty measurement
   keeps the '\n' table *)
(* Browser line edges omit wrapped spaces and newline separators. Accept
   those gaps, but reject missing text or incomplete/stale measurements. *)
let measured_partitions source rs =
  let len = String.length source in
  let rec whitespace a b =
    a = b || (a < b && List.mem source.[a] [ ' '; '\n'; '\t'; '\r' ] && whitespace (a + 1) b)
  in
  match rs with
  | [] -> false
  | (lo, _) :: _ when lo <> 0 -> false
  | _ ->
      let rec go exp = function
        | [] -> exp = len
        | (a, b) :: tl -> a >= exp && b >= a && b <= len
            && whitespace exp a && go b tl
      in
      go 0 rs

let measure_lines m (conduit : Edit_input.conduit) =
  if Edit_model.composing m then None
  else
    match conduit.line_ranges () with
    | rs when measured_partitions m.Edit_model.source rs -> Some rs
    | _ -> None

let refresh_lines m (conduit : Edit_input.conduit) =
  match measure_lines m conduit with
  | Some rs -> Edit_model.set_lines m rs
  | None -> m

(* wrap the model selection with a markdown marker pair *)

(* arrow up/down inside editor -> move edit focus to neighbor block *)
(* ArrowUp past the first block lands in the page title — cljs
   move-cross-boundary-up-down treats .ls-page-title as a block *)

(* cljs journal titles aren't editable (protected attrs — a save tx
   throws journal-page-protected-attr-updated). Shared by arrow_edge so
   Left at the first journal block does not exit into nowhere. *)
let page_title_focusable () =
  let journal_title =
    match Runtime.route () with
    | Model.Journals | Model.Home -> true
    | _ -> (
        match (Runtime.model ()).Model.route_page with
        | Some p -> p.Model.page_journal_day <> None
        | None -> false)
  in
  (not journal_title) && Option.is_some (Ui_services.dom_query ".ls-page-title")

let focus_page_title () =
  if not (page_title_focusable ()) then None
  else (
      Runtime.send Action.Title_edit_start;
      Runtime.flush ();
      match (Runtime.model ()).Model.route_page with
      | Some p -> (
          match p.Model.page_uuid with
          | Some u -> Editor_sink.focus_input u; Some u
          | None -> None)
      | None -> None)

type arrow_nav_target =
  | Arrow_nav_block of string
  | Arrow_nav_title of string

(* A source offset includes all earlier rows. Carry a grapheme column
   across blocks and resolve it in the converted destination title. *)
let boundary_position ~up (m : Edit_model.t) =
  let goal =
    Edit_model.caret_positions m.units m.source (fst (Edit_model.line_bounds m))
    |> Seq.take_while (fun off -> off < m.caret)
    |> Seq.length
  in
  let units = m.units in
  fun buffer ->
    let len = String.length buffer in
    let lo, hi =
      if up then 1 + Option.value (String.rindex_opt buffer '\n') ~default:(-1), len
      else 0, Option.value (String.index_opt buffer '\n') ~default:len
    in
    match Seq.uncons (Seq.drop goal (Edit_model.caret_positions units buffer lo)) with
    | Some (off, _) -> min off hi
    | None -> hi

let first_page_block scope =
  match S.outliner_blocks_in_scope scope with
  | Some (first :: _) ->
      let scope, block = Outliner_projection.displayed_block ~scope first in
      Option.map (fun uuid -> Property_navigation.Field {scope; uuid}) block.block_uuid
  | _ -> None

let title_target ~horizontal (owner : Property_navigation.owner) =
  match Property_navigation.edge owner ~up:false with
  | None when not horizontal -> first_page_block owner.scope
  | stop -> stop

(* Move through the rendered properties between the owner and its first
   child. Horizontal movement reaches here only at an empty selection on
   a buffer edge. enter_edit saves the old draft and clamps the caret
   against the resolved title, including expanded page references. *)
let move_to_neighbor ?(vertical_navigation = false) ~horizontal ~up ~position origin =
  let module N = Property_navigation in
  let edit ~scope ~field uuid =
    (* Reveal the destination before replacing the current editor so the
       next frame already includes the new focus. *)
    let page_outline () =
      if S.is_page_scope scope then Option.is_some (Runtime.model ()).Model.route_page
      else Option.exists (fun source -> source.S.source_kind = S.Outliner) (S.block_source scope) in
    if Platform.desktop && vertical_navigation && page_outline () then
      !(S.scroll_key_into_view) uuid;
    enter_edit_at ~vertical_navigation ~scope ~submit_on_enter:field uuid position;
    Some (Arrow_nav_block uuid) in
  let title () =
    if page_title_focusable () then (
      exit_edit ~select:false;
      Option.map (fun target -> Arrow_nav_title target) (focus_page_title ()))
    else None in
  let visit = function
    | N.Field {scope; uuid} ->
        let field = Option.exists (fun source -> source.S.source_kind = S.Field_editor)
            (S.block_source scope) in
        edit ~scope ~field uuid
    | N.Control {id; edit} ->
        exit_edit ~select:false;
        !(S.close_property_editor) ();
        Option.iter (fun (el : Ui_services.el) ->
          el.scroll_into_view_nearest ();
          if not (edit && Property_navigation.activate_property id) then el.focus ())
          (Ui_services.dom_by_id id);
        None in
  let comment_panel_row ~scope (block : Model.block) =
    if Comments_ops.is_comments_area block || Comments_ops.is_comment block then true
    else
      let parent =
        match block.Model.block_uuid with
        | Some uuid -> (
            match S.find_parent_in_scope ~scope uuid with
            | Some (parent, _) -> parent
            | None -> None)
        | None -> None
      in
      Comments_ops.is_comment ?parent block
  in
  let rec editing_neighbor ~scope uuid =
    match visible_neighbor ~scope ~selection:false ~vertical:(not horizontal) uuid up with
    | Some (`Block (block, target_scope)) when comment_panel_row ~scope:target_scope block ->
        (* Comments chrome and replies do not own generic persisted editors;
           their composers use explicit draft owners. Continue to the next
           outliner row instead of closing the current editor for a row whose
           persisted editor cannot mount. *)
        (match block.Model.block_uuid with
         | Some target when target <> uuid -> editing_neighbor ~scope:target_scope target
         | _ -> None)
    | row -> row
  in
  let neighbor ~scope uuid =
    match editing_neighbor ~scope uuid with
    | Some (`Footer (owner, scope)) ->
        exit_edit ~select:false;
        select_footer ~scope owner;
        None
    | Some (`Block ({Model.block_uuid = Some target; _}, scope)) ->
        (match if up then N.edge (Property_navigation.owner ~scope ~container:target) ~up else None with
         | Some stop -> visit stop
         | None -> edit ~scope ~field:false target)
    | None when up ->
        (match Option.bind (N.page scope) (fun owner -> N.edge owner ~up) with
         | Some stop -> visit stop
         | None when S.is_page_scope scope -> title ()
         | None -> None)
    | _ -> None in
  let leave (owner : N.owner) =
    let scope = owner.scope in
    if N.page scope = Some owner then
      if up then (if S.is_page_scope scope then title () else None)
      else Option.bind (first_page_block scope) visit
    else match S.outliner_blocks_in_scope scope with
      | None -> None
      | Some _ when up -> edit ~scope ~field:false owner.container
      | Some _ -> neighbor ~scope owner.container in
  let adjacent owner matches =
    match N.adjacent owner ~horizontal ~up matches with
    | `Visit stop -> visit stop
    | `Owner_end ->
        enter_edit ~scope:owner.scope owner.container (-1);
        Some (Arrow_nav_block owner.container)
    | `Leave -> leave owner
    | `Stay -> None in
  match origin with
  | `Control (owner, id) -> adjacent owner (function N.Control c -> c.id = id | _ -> false)
  | `Page owner -> Option.bind (title_target ~horizontal owner) visit
  | `Block (scope, uuid) ->
      match N.field_owner scope with
      | Some owner ->
          adjacent owner (function N.Field f -> f.scope = scope && f.uuid = uuid | _ -> false)
      | None ->
          match if up then None else N.edge (Property_navigation.owner ~scope ~container:uuid) ~up with
          | Some stop -> visit stop
          | None -> neighbor ~scope uuid

let move_from_title ~horizontal owner model =
  let position = if horizontal then (fun _ -> 0) else boundary_position ~up:false model in
  move_to_neighbor ~horizontal ~up:false ~position (`Page owner)

let move_boundary ~horizontal ~up ~caret origin =
  let position buffer =
    if horizontal then (if up then String.length buffer else 0) else caret
  in
  move_to_neighbor ~horizontal ~up ~position origin

let arrow_nav ?model uuid up =
  (* A key can measure fresh wrap boundaries before publishing its model. *)
  let model = match model with Some _ -> model | None -> edit_model uuid in
  let position = match model with
    | Some model -> boundary_position ~up model
    | None -> fun _ -> 0
  in
  move_to_neighbor ~vertical_navigation:true ~horizontal:false ~up ~position
    (`Block (S.interaction_scope (), uuid))

let arrow_edge uuid up =
  ignore (move_boundary ~horizontal:true ~up ~caret:0 (`Block (S.interaction_scope (), uuid)))

(* A page owns its top-level rows. A zoomed block is the only top-level row
   and owns its children. A link shows rows that belong to its target. *)
let owned_rows owner blocks =
  match blocks with
  | [ ({ Model.block_uuid = Some uuid; _ } as root) ] when uuid = owner ->
      if root.block_link <> None then None
      else Some (root.block_children, fun rows -> [ { root with block_children = rows } ])
  | _ -> Some (blocks, Fun.id)

(* Publish to the same outline as the pressed footer. Navigation may still
   be loading the route for a pane that just gained focus. *)
let append_outline scope owner =
  let outline read publish =
    Option.map (fun (rows, _) ->
      rows, fun transform ->
        Option.iter (fun (rows, rebuild) ->
          Option.iter (fun rows -> publish (rebuild rows)) (transform rows))
          (Option.bind (read ()) (owned_rows owner)))
      (Option.bind (read ()) (owned_rows owner)) in
  match S.block_source scope with
  | Some ({source_kind = Outliner; publish_blocks = Some publish; _} as source) ->
      outline (fun () ->
        if Option.exists ((==) source) (S.block_source scope) then Some (source.source_blocks ())
        else None) publish
  | Some {source_kind = Journal_list; _} | None ->
      (* The main route is built in. Only panes register a source. *)
      let owns page = page.Model.page_uuid = Some owner in
      (match S.journals_in_scope scope with
       | Some _ ->
           let journals () = Option.value (S.journals_in_scope scope) ~default:[] in
           outline (fun () ->
             Option.map (fun page -> page.Model.page_blocks) (List.find_opt owns (journals ())))
             (fun blocks ->
               Runtime.send (Action.Journals_spliced (List.map (fun page ->
                 if owns page then { page with Model.page_blocks = blocks } else page)
                 (journals ()))))
       | None when S.is_page_scope scope ->
           let page () = Option.bind (Runtime.model ()).Model.route_page (fun page ->
             if owns page then Some page else None) in
           outline (fun () -> Option.map (fun page -> page.Model.page_blocks) (page ()))
             (fun blocks -> Option.iter (fun page ->
               let page = { page with Model.page_blocks = blocks } in
               Page_delta.mark_own_commit page;
               Runtime.send (Action.Page_loaded page)) (page ()))
       | None -> None)
  | _ -> None

(* The add-button's owner can be a page or a zoomed block in any scope. *)
let append_block ?for_page ?(scope = "main") ?(library = false) () =
  let owner =
    match for_page with
    | Some uuid -> Some (uuid, library)
    | None ->
        Option.bind (Runtime.model ()).Model.route_page (fun p ->
            Option.map (fun uuid -> (uuid, p.Model.page_is_library))
              p.Model.page_uuid)
  in
  match owner with
  | None -> ()
  | Some (puuid, library) ->
      let outline = append_outline scope puuid in
      match outline, S.editing () with
      | Some (blocks, _), Some e when e.scope = scope && live_buffer e.uuid = ""
          && (match List.rev blocks with
              | last :: _ -> Model.block_has_uuid e.uuid last
              | [] -> false) ->
          request_focus e.uuid 0
      | _ ->
          let new_uuid = Ui_services.env_random_uuid () in
          let stage st =
            S.add_block_entry_in_flight := false;
            { st with
              S.editing =
                Some (S.mk_editing ~uuid:new_uuid ~buffer:"" ~scope ~base:"" ())
            ; selection_scope = scope
            ; selected = S.String_set.empty
            ; selected_footer = None
            ; anchor = None
            ; action_bar = false
            }
          in
          (* Empty pages initialize editor state when their first row mounts. *)
          let restore = S.editing () in
          S.add_block_entry_in_flight := true;
          let recover =
            try
              flush_edit ();
              match outline with
              | Some (_, update) ->
                  let row = Model.empty_block ~uuid:new_uuid ~title:"" ~is_page:library in
                  Runtime.publish_together (fun () ->
                    S.set_silent stage;
                    update (fun blocks -> Some (blocks @ [row])));
                  Some (fun _current ->
                    update (fun blocks -> Model.delete_in_blocks blocks new_uuid);
                    restore)
              | None ->
                  if S.ready () then S.set stage else S.defer_init stage;
                  None
            with error ->
              S.add_block_entry_in_flight := false;
              raise error in
          with_focus_after ?recover ~restore new_uuid 0
            (Ops.apply_and_refresh
               [ Ops.insert_blocks ~bottom:true
                   [ Ops.block_map ~title:"" ~page:library new_uuid ]
                   puuid ~sibling:false
               ])

let open_selected_block ~at_end () =
  let uuids = selected_uuids () in
  match (if at_end then List.rev uuids else uuids) with
  | uuid :: _ ->
      (match (Runtime.model ()).Model.route_page with
       | Some page when page.page_uuid = Some uuid
                        && page.page_journal_day = None
                        && S.selection_scope () = "main" ->
           S.set (fun state -> {state with S.selected = S.String_set.empty;
             anchor = None; action_bar = false});
           Runtime.send Action.Title_edit_start;
           Runtime.flush ()
       | _ ->
           let selection_scope = S.selection_scope () in
           let host, owner = S.selected_owner_in_scope ~scope:selection_scope uuid in
           let edit_scope =
             if host = uuid then
               if S.selection_owner_scope owner = S.selection_owner_scope selection_scope
               then owner else selection_scope
             else Option.value
                 (S.embedded_occurrence_scope ~owner ~host uuid)
                 ~default:selection_scope
           in
           enter_edit ~scope:edit_scope uuid (if at_end then -1 else 0))
  | [] ->
      let scope = S.selection_scope () in
      match (S.value ()).selected_footer with
      | Some owner when empty_journal ~scope owner ->
          append_block ~for_page:owner ~scope ()
      | _ -> ()

(* ---------- quick add (components/quick_add.cljs) ---------- *)

let quick_add_page_title = "Quick add"

let fetch_qa_blocks repo puuid =
  let* w =
    Runtime.invoke3 "thread-api/get-page-blocks-tree" (Wire.String repo)
      (Wire.Uuid puuid) Wire.Nil
  in
  Js.Promise.resolve (Decode.blocks_of_wire w)

(* Blocks are loaded before the dialog opens. The view enters the last
   block only after the modal has mounted: opening a modal deliberately
   commits whichever editor was active before it. *)
let quick_add_open_dialog puuid blocks =
  Quick_add_state.set (fun _ ->
      { Quick_add_state.page_uuid = Some puuid; blocks });
  Dialogs_state.open_ "quick-add"

(* cljs show-quick-add: ensure an empty block exists on the "Quick add"
   page, then open the dialog *)
let load_quick_add repo =
  let* page =
    Runtime.invoke2 "thread-api/get-case-page" (Wire.String repo)
      (Wire.String quick_add_page_title)
  in
  match Option.bind (Decode.page_of_summary page) (fun p -> p.Model.page_uuid) with
  | None -> Js.Promise.resolve false
  | Some puuid when Runtime.repo () = repo ->
      let fetch_drafts () =
        let* blocks = fetch_qa_blocks repo puuid in
        Js.Promise.resolve (Quick_add_state.drafts blocks)
      in
      let* blocks = fetch_drafts () in
      let* blocks =
        match blocks with
        | _ :: _ -> Js.Promise.resolve blocks
        | [] when Runtime.repo () <> repo -> Js.Promise.resolve []
        | [] ->
            let uuid = Ui_services.env_random_uuid () in
            let* () = Ops.apply ~opts:(Ops.op_opts "insert-blocks")
              [Ops.insert_blocks [Ops.block_map ~title:"" uuid] puuid ~sibling:false] in
            fetch_drafts ()
      in
      if Runtime.repo () <> repo then Js.Promise.resolve false
      else begin
        quick_add_open_dialog puuid blocks;
        Js.Promise.resolve true
      end
  | Some _ -> Js.Promise.resolve false

let quick_add_busy = ref false

let open_quick_add () =
  match (Runtime.model ()).Model.repo, !Quick_add_state.try_lock_editor with
  | None, _ -> ()
  | Some repo, None -> ignore (load_quick_add repo)
  | Some repo, Some acquire ->
      (* Opening a second descriptor in this process and closing it would
         release all its POSIX locks on the file. Keep ownership through blur. *)
      if Option.is_none !Quick_add_state.on_close then
        Option.iter (fun release ->
          let close () =
            if not !quick_add_busy then
              Ops.after_saves repo (fun () ->
                Quick_add_state.on_close := None;
                release ()) in
          Quick_add_state.on_close := Some close;
          ignore (Js.Promise.resolve ()
            |> Js.Promise.then_ (fun () -> load_quick_add repo)
            |> Js.Promise.then_ (fun opened ->
              if not opened then close ();
              Js.Promise.resolve ())
            |> Js.Promise.catch (fun error ->
              close ();
              Ui_services.log_error ("Quick add failed to open", error);
              Js.Promise.resolve ())))
          (acquire ())

let selection_after_quick_add ~journal ~blocks (snapshot : S.selection_snapshot) =
  if S.String_set.is_empty snapshot.snapshot_selected then
    if snapshot.snapshot_footer = Some journal then None else Some snapshot
  else
    let rec collect moved (block : Model.block) =
      let moved = match block.block_uuid with
        | Some uuid -> S.String_set.add uuid moved
        | None -> moved in
      List.fold_left collect moved block.block_children
    in
    let moved = List.fold_left collect S.String_set.empty blocks in
    (* An embed or zoom can still display a moved note in the same scope. *)
    let still_present uuid =
      not (S.String_set.mem uuid moved)
      || Option.is_some (find_outliner_block ~scope:snapshot.snapshot_scope uuid)
    in
    let selected = S.String_set.filter still_present snapshot.snapshot_selected in
    if S.String_set.is_empty selected then None
    else
      let snapshot_anchor = match snapshot.snapshot_anchor with
        | Some uuid when not (S.String_set.mem uuid selected) -> S.String_set.choose_opt selected
        | anchor -> anchor in
      let snapshot_hosts =
        S.Hosts.filter (fun uuid _ -> S.String_set.mem uuid selected)
          snapshot.snapshot_hosts
      in
      let snapshot_anchor_owner =
        if snapshot_anchor = snapshot.snapshot_anchor then snapshot.snapshot_anchor_owner else None in
      Some {snapshot with snapshot_selected = selected; snapshot_hosts; snapshot_anchor; snapshot_anchor_owner}

(* Append the open drafts after the last journal block, regardless of its author. *)
let move_qa_blocks_to_today repo blocks uuids =
  let day = Dates.today_journal_day () in
  let* page_w =
    Runtime.invoke2 "thread-api/get-journal-page-by-day" (Wire.String repo)
      (Wire.Int day)
  in
  let* tuuid_opt =
    match Decode.page_of_summary page_w with
    | Some p -> (
        match p.Model.page_uuid with
        | Some tuuid -> Js.Promise.resolve (Some tuuid)
        | None -> Js.Promise.resolve None)
    | None -> Js.Promise.resolve None
  in
  match tuuid_opt with
  | None -> Js.Promise.resolve ()
  | Some tuuid ->
      let* today_blocks = fetch_qa_blocks repo tuuid in
      let last_uuid =
        match List.rev today_blocks with
        | b :: _ -> b.Model.block_uuid
        | [] -> None
      in
      let move_op =
        match last_uuid with
        | Some l -> Ops.move_blocks uuids l ~sibling:true
        | None -> Ops.move_blocks uuids tuuid ~sibling:false
      in
      let* () = Ops.apply_and_refresh [ move_op ] in
      if S.selection_scope () = "quick-add" then clear_selection ();
      Dialogs_state.update_return_selection (Named "quick-add")
        (selection_after_quick_add ~journal:tuuid ~blocks);
      Dialogs_state.close_named "quick-add";
      Quick_add_state.reset ();
      Toast.success
        (I18n.t "journal/add-blocks-to-today-success");
      Js.Promise.resolve ()

(* cljs quick-add-blocks!: save the live edit, then move everything *)
let quick_add_blocks_to_today () =
  match (Runtime.model ()).Model.repo with
  | Some repo when not !quick_add_busy ->
      quick_add_busy := true;
      let finish () =
        quick_add_busy := false;
        if not (Dialogs_state.is_open "quick-add") then
          Option.iter (fun close -> close ()) !Quick_add_state.on_close in
      let submit =
        after_pending_input (fun () ->
          let blocks = (Quick_add_state.value ()).Quick_add_state.blocks in
          match List.filter_map (fun b -> b.Model.block_uuid) blocks with
          | [] ->
              Dialogs_state.close_named "quick-add";
              Quick_add_state.reset ();
              Js.Promise.resolve ()
          | uuids -> move_qa_blocks_to_today repo blocks uuids)
      in
      ignore
        (submit
         |> Js.Promise.then_ (fun () ->
              finish ();
              Js.Promise.resolve ())
         |> Js.Promise.catch (fun error ->
              finish ();
              Ui_services.log_error ("Quick add failed", error);
              Toast.error (I18n.t "ui/save-changes-error");
              Js.Promise.resolve ()))
  | _ -> ()

let quick_add () =
  if Dialogs_state.ready () && Dialogs_state.is_open "quick-add" then
    quick_add_blocks_to_today ()
  else open_quick_add ()

(* Meta+Shift+. zoom: cljs keeps the zoomed block in edit mode across the
   redirect (state/set-editing-block-id! before redirect-to-page!) *)
let pending_zoom : (string * int * string option) option ref = ref None

let edit_after_navigation ?scope ?(caret = -1) uuid = pending_zoom := Some (uuid, caret, scope)

let zoom_container uuid = "zoom-" ^ uuid

let zoom_to uuid =
  (* cljs keeps the zoomed block in edit mode only when the zoom was
     invoked while that block was being edited (zoom-in!'s editing?
     branch); a plain bullet click never re-enters the editor *)
  pending_zoom :=
    (match S.editing () with
     | Some e when e.uuid = uuid -> Some (uuid, committed_caret e, None)
     | _ -> None);
  (* the zoomed block is the zoom container's root — it expands there
     while its page-level collapse stays *)
  S.expand_root ~scope:(zoom_container uuid) uuid;
  (* cljs zoom-in! routes to /page/<block-uuid> — the page route renders
     route-block for block entities *)
  Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ uuid))

let has_pending_zoom () = Option.is_some !pending_zoom

let consume_pending_zoom () =
  let z = !pending_zoom in
  pending_zoom := None;
  z

(* cljs editor/zoom-out!: editing on a block-zoom route navigates to the
   parent (block zoom or its page) while keeping the block in edit mode;
   editing on a plain page is a no-op; otherwise history.back *)
let zoom_out () =
  match S.editing () with
  | Some edit -> (
      match Runtime.route () with
      | Model.Block_zoom uuid -> (
          match Runtime.capture_reload_origin () with
          | None -> ()
          | Some origin ->
              ignore
                (let* p =
                   Runtime.invoke2 "thread-api/get-block-parent"
                     (Wire.String origin.Runtime.reload_repo) (Wire.Uuid uuid)
                 in
                 if Runtime.reload_origin_current origin then
                   (match Wire.map_get_uuid p "block/uuid" with
                    | Some pu ->
                        (* Publish the editor handoff only with its owned
                           navigation; unrelated routes must not consume it. *)
                        edit_after_navigation ~caret:(committed_caret edit) edit.uuid;
                        Ui_services.nav_set_hash
                          (Runtime.nav_hash ("#/page/" ^ pu))
                    | None -> ());
                 Js.Promise.resolve ()))
      | _ -> ())
  | None -> !Cmdk_state.nav_back_hook ()

(* -- /query (cljs db-based-query -> run-query-command!): move the
   current title into logseq.property/query, tag Query, clear title.
   /Advanced Query (advanced-query-steps): keep the title, create an
   empty query value block with display-type=code + code/lang=clojure. -- *)

(* -- upload asset (cljs handler/editor/assets.cljs
   db-based-save-assets!): write each file to pfs
   /<graph>/assets/<uuid>.<ext>, then insert-blocks an Asset-tagged
   block below the editing block. An empty target reuses its uuid and
   is replaced in place. -- *)
(* The picker lives behind the ls:editor-command event (Asset_dom
   listens) — dispatching it keeps the same trigger contract the slash
   command uses without an editor_actions -> asset_dom module edge. *)
let trigger_asset_upload () =
  Ui_services.dom_dispatch_json "ls:editor-command"
    (Json.Object [ "command", Json.String "upload" ])

type asset_upload =
  { upload_repo : string
  ; upload_route : Model.route
  ; upload_target : string
  ; upload_edit : S.editing option
  ; upload_sibling : bool
  ; upload_empty : bool
  ; upload_confirmed : bool
  ; upload_property : ((string list -> unit Js.Promise.t) * (bool -> unit)) option
  }

let active_asset_clauses =
  "[?b :block/tags ?t] [?t :db/ident :logseq.class/Asset] \
   (not [?b :logseq.property/deleted-at]) \
   (not-join [?b] [?b :block/page ?page] [?page :logseq.property/deleted-at])"

let track_asset_upload upload promise =
  match upload.upload_property with
  | None -> promise
  | Some (_, saving) ->
      saving true;
      Js.Promise.then_ (fun () ->
        saving false;
        Js.Promise.resolve ()) promise

let asset_checksum_query upload =
  let filter = if Option.is_some upload.upload_property then active_asset_clauses else "" in
  Wire.String ("[:find (pull ?b [:block/uuid :block/title]) . :in $ ?c \
                :where [?b :logseq.property.asset/checksum ?c] " ^ filter ^ "]")

let block_title_empty uuid =
  match S.find uuid with
  | Some b -> String.trim b.Model.block_title = ""
  | None -> false

let capture_asset_upload ?drop_target () =
  let model = Runtime.model () in
  let edit = S.editing () in
  (* cljs db-based-save-assets!: editing block wins; otherwise
     :last-edit-block (drop target) inserts as a sibling. Empty
     targets must set upload_empty so asset_of_file reuses the
     target UUID — otherwise the worker replaces the asset UUID
     while the file was written under a generated id. *)
  let target, sibling, empty =
    match edit with
    | Some {S.owner = S.Explicit_draft owner; _} ->
        (Some owner#asset_target, false, false)
    | Some e ->
        ( Some e.S.uuid
        , true
        , (not (S.is_draft e)) && String.trim e.S.buffer = "" )
    | None -> (
        match drop_target with
        | Some uuid -> (Some uuid, true, block_title_empty uuid)
        | None ->
            ( (match model.Model.route_page, model.Model.journals with
               | Some page, _ -> page.Model.page_uuid
               | None, page :: _ -> page.Model.page_uuid
               | None, [] -> None)
            , false
            , false ))
  in
  if Ui_services.env_publishing () then None else
  Option.bind model.Model.repo (fun repo -> Option.map (fun target ->
    {upload_repo = repo; upload_route = Runtime.route (); upload_target = target;
     upload_edit = edit; upload_sibling = sibling; upload_empty = empty;
     upload_confirmed = false; upload_property = None}) target)

let asset_upload_current upload =
  upload.upload_repo = Runtime.repo () && upload.upload_route = Runtime.route ()
  && not (Ui_services.env_publishing ())
  && (Option.is_some upload.upload_property || match upload.upload_edit, S.editing () with
     | None, None -> true
     | Some before, Some live when before.S.epoch == live.S.epoch ->
         (match live.S.owner with S.Persisted -> true | S.Explicit_draft owner -> owner#current)
     | Some _, None -> upload.upload_confirmed
     | _ -> false)

let check_asset_upload upload =
  if not (asset_upload_current upload) then failwith "Asset upload activation ended"

let insert_uploaded_assets upload save_ops blocks =
  if blocks = [] then Js.Promise.resolve () else
  let* () = Ops.apply_and_refresh ~opts:(Ops.op_opts "insert-blocks")
      (save_ops @ [Ops.insert_blocks ~bottom:(not upload.upload_sibling)
        ~replace_empty_target:upload.upload_empty blocks upload.upload_target
        ~sibling:upload.upload_sibling]) in
  if upload.upload_empty && asset_upload_current upload then Ops.resync_open_editor ()
  else Js.Promise.resolve ()

let rec with_asset_upload_save upload commit =
  if not (asset_upload_current upload) then Js.Promise.resolve () else
  let edit = S.editing () in
  let* save_ops = match edit with
    | Some e when not (S.is_draft e) && e.S.buffer <> e.S.base ->
        let* op = Ops.save_block_parsed e.S.uuid e.S.buffer in
        Js.Promise.resolve [op]
    | _ -> Js.Promise.resolve [] in
  if not (asset_upload_current upload) then Js.Promise.resolve ()
  else if S.editing () != edit then with_asset_upload_save upload commit
  else commit save_ops

(* A property upload saves new blocks under Asset and reuses existing UUIDs.
   It never consumes the active editor or replaces an empty outline block. *)
let commit_uploaded_assets upload blocks =
  match upload.upload_property with
  | Some (select, _) ->
      check_asset_upload upload;
      let fresh = List.filter (function Wire.Uuid _ -> false | _ -> true) blocks in
      let* () = match fresh with
        | [] -> Js.Promise.resolve ()
        | _ -> Ops.apply ~opts:(Ops.op_opts "insert-blocks")
            [Ops.insert_blocks ~bottom:true fresh upload.upload_target ~sibling:false] in
      check_asset_upload upload;
      select (List.map (function
        | Wire.Uuid uuid -> uuid
        | block -> Option.get (Wire.map_get_uuid block "block/uuid")) blocks)
  | None ->
      if blocks = [] then Js.Promise.resolve () else
      with_asset_upload_save upload (fun save_ops -> insert_uploaded_assets upload save_ops blocks)

let commit_prepared_asset_upload upload write =
  if Option.is_some upload.upload_property then
    let* blocks = write upload in
    commit_uploaded_assets upload blocks
  else
  with_asset_upload_save upload (fun save_ops ->
    (* The file is written before the worker can reject replacement. Only
       reuse the UUID of a known empty leaf in the current editor snapshot. *)
    let upload_empty = upload.upload_empty &&
      match S.find upload.upload_target with
      | Some b when b.block_children = [] && b.block_link = None
                    && not b.block_is_page && not (preserve_empty_title b) ->
          let title = match S.editing () with
            | Some e -> e.S.buffer
            | None -> b.block_title in
          String.trim title = ""
      | _ -> false in
    let upload = { upload with upload_empty } in
    let* blocks = write upload in
    insert_uploaded_assets upload save_ops blocks)

let file_ext name =
  match String.rindex_opt name '.' with
  | Some i when i + 1 < String.length name ->
      String.lowercase_ascii
        (String.sub name (i + 1) (String.length name - i - 1))
  | _ -> ""

let file_title name =
  match String.rindex_opt name '.' with
  | Some 0 | None -> name
  | Some i -> String.sub name 0 i

(* Persisted name for the hidden cover asset, independent of UI language. *)
let whiteboard_cover_title = "cover"

let asset_block_map ~uuid ~title ~ext ~size ~checksum =
  Wire.Map
    [ Ops.str "block/uuid" (Wire.Uuid uuid)
    ; Ops.str "block/title" (Wire.String title)
    ; Ops.str "logseq.property.asset/type" (Wire.String ext)
    ; Ops.str "logseq.property.asset/size" (Wire.Int size)
    ; Ops.str "logseq.property.asset/checksum" (Wire.String checksum)
    ; ( Wire.Keyword "block/tags"
      , Wire.Set [ Wire.Keyword "logseq.class/Asset" ] )
    ]

let u8_of_binary s =
  let u8 = Js.Typed_array.Uint8Array.fromLength (String.length s) in
  String.iteri
    (fun i c -> Js.Typed_array.Uint8Array.unsafe_set u8 i (Char.code c))
    s;
  u8

(* slash-created whiteboards (ADR 2026-12-04-webview-island-plugins.md):
   the scene file starts empty — both reference plugins treat an absent
   or empty scene as a blank board and autosave real content on the
   first edit. The asset block follows the same shape as uploaded
   assets, so deletion/backup/sync behave uniformly *)
let create_whiteboard_asset ext =
  match capture_asset_upload (), Platform.pfs_handle () with
  | Some upload, Some pfs ->
      let created = ref None in
      ignore
        ((commit_prepared_asset_upload upload (fun upload ->
           let uuid =
             match upload.upload_empty with
             | true -> upload.upload_target
             | false -> Ui_services.env_random_uuid ()
           in
           let cover_uuid = Ui_services.env_random_uuid () in
           let empty = u8_of_binary "" in
           let* checksum = Platform.sha256_hex empty in
           Hashtbl.replace Runtime.whiteboard_cover_hints uuid cover_uuid;
           created := Some (uuid, cover_uuid, checksum);
           let dir = Asset_store.asset_dir upload.upload_repo in
           let* () = Platform.pfs_ensure_dir pfs dir in
           (* write the empty scene/cover only for a freshly generated
              uuid — when the empty editing block is reused it may already
              be a saved whiteboard (slash typed inside it), and an empty
              write would erase the drawing. The plugins treat a missing
              scene as a blank board, so no file is needed either way *)
           let* () =
             if upload.upload_empty then Js.Promise.resolve ()
             else
               let* () = Platform.pfs_write_file pfs (dir ^ "/" ^ uuid ^ "." ^ ext) empty in
               Platform.pfs_write_file pfs (dir ^ "/" ^ cover_uuid ^ ".png") empty
           in
           (* the cover is a real asset block (child of the whiteboard, hidden
              in the tree) so the png syncs through the asset checksum
              machinery; logseq.property/cover links it for the preview *)
           Js.Promise.resolve
             [ asset_block_map ~uuid ~title:ext ~ext ~size:0 ~checksum ]))
         |> Js.Promise.then_ (fun () ->
                (* the empty editing block became the asset — an asset
                   block has no text to edit, and staying in edit mode
                   would hide the preview behind the textarea *)
                exit_edit ~select:false;
                (* the cover property goes in its own tx after the insert —
                   set-block-property materializes the property entity and
                   validates the asset ref; unknown attrs baked into an
                   insert-blocks tx are silently dropped *)
                (match !created with
                 | Some (uuid, cover_uuid, checksum) ->
                     (* nested block/children in insert-blocks input is not
                        supported by the worker — insert the cover as a
                        child of the whiteboard in its own op first, then
                        resolve its db/id and link it *)
                     ignore
                       ((let* () =
                           Ops.apply_and_refresh
                             ~opts:(Ops.op_opts "insert-blocks")
                             [ Ops.insert_blocks ~bottom:true
                                 [ asset_block_map ~uuid:cover_uuid ~title:whiteboard_cover_title
                                     ~ext:"png" ~size:0 ~checksum ]
                                 uuid ~sibling:false ]
                         in
                         let* w =
                           Runtime.invoke3 "thread-api/pull"
                             (Wire.String upload.upload_repo)
                             (Wire.String "[:db/id]")
                             (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid cover_uuid ])
                         in
                         match Wire.get w "db/id" with
                         | Some (Wire.Int eid) ->
                             Ops.apply_and_refresh
                               ~opts:(Ops.op_opts "set-block-property")
                               [ Ops.op "upsert-property"
                                   [ Wire.Keyword "logseq.property/cover"
                                   ; Wire.Map
                                       [ Wire.Keyword "logseq.property/type", Wire.Keyword "asset"
                                       ; Wire.Keyword "logseq.property/hide?", Wire.Bool true ]
                                   ; Wire.Map
                                       [ Wire.Keyword "property-name"
                                       , Wire.String "cover" ] ]
                               ; Ops.set_block_property uuid "logseq.property/cover"
                                   (Wire.Int eid) ]
                         | _ ->
                             Ui_services.log_error
                               ("Cover block missing after insert", Wire.String cover_uuid);
                             Js.Promise.resolve ())
                       |> Js.Promise.catch (fun error ->
                              Ui_services.log_error ("Cover property link failed", error);
                              Js.Promise.resolve ()))
                 | None -> ());
                Js.Promise.resolve ())
         |> Js.Promise.catch (fun error ->
                Ui_services.log_error ("Whiteboard creation failed", error);
                Js.Promise.resolve ()))
  | _ -> ()

let save_one_asset upload pfs ~first
    (f : Ui_services.file) =
  let repo = upload.upload_repo in
  let name = f.Ui_services.file_name in
  let ext = file_ext name in
  let size = int_of_float f.Ui_services.file_size in
  let uuid =
    match (first, upload.upload_empty) with
    | true, true -> upload.upload_target
    | _ -> Ui_services.env_random_uuid ()
  in
  check_asset_upload upload;
  if ext = "" then begin
    Toast.error (I18n.tf "asset/invalid-ext-error" [name]);
    Js.Promise.resolve None
  end else
  let* bin = Subs_state.promise_of_task (f.Ui_services.file_binary ()) in
  check_asset_upload upload;
  let u8 = u8_of_binary bin in
  let* checksum = Platform.sha256_hex u8 in
  check_asset_upload upload;
  let dir = Asset_store.asset_dir repo in
  let* () = Platform.pfs_ensure_dir pfs dir in
  check_asset_upload upload;
  let* () = Platform.pfs_write_file pfs (dir ^ "/" ^ uuid ^ "." ^ ext) u8 in
  Js.Promise.resolve (Some (asset_block_map ~uuid ~title:(file_title name) ~ext ~size ~checksum))

let upload_web_file_snapshots files =
  match capture_asset_upload (), Platform.pfs_handle () with
  | Some upload, Some pfs ->
      let rec collect acc = function
        | [] -> commit_uploaded_assets upload (List.rev acc)
        | file :: rest ->
            let* block = save_one_asset upload pfs ~first:(acc = []) file in
            collect (match block with Some block -> block :: acc | None -> acc) rest in
      ignore (collect [] files |> Js.Promise.catch (fun error ->
        Ui_services.log_error ("Asset upload failed", error);
        if asset_upload_current upload then
          Toast.error (I18n.t1 "ui/error-boundary-error" "asset-upload:failed");
        Js.Promise.resolve ()))
  | _ -> ()

let upload_file_snapshots = ref upload_web_file_snapshots
