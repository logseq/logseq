(* Pointer-driven block-range selection (cljs components/block/selection.cljs).

   A primary pointerdown on a block records the selection anchor; while the
   pointer stays down, moving across rows replaces the selected range with
   anchor..hovered, and rows scrolled into the virtualized window extend the
   selection to the boundary block; pointerup ends the gesture. A gesture
   that selected more than the anchor suppresses the follow-up click so the
   release doesn't open the origin block's editor. *)

module S = Editor_state

let closest sel t =
  match t with Some el -> el.Ui_services.closest sel | None -> None

(* Pointer selection and sidebar navigation must agree on the same title,
   even when the Journals route contains several pages. *)
let shift_page_title_uuid (ev : Ui_services.ev) =
  if not ev.shift then None
  else
    match closest ".ls-page-title[data-page-uuid]" ev.target with
    | Some title ->
        (match title.Ui_services.attr "data-page-uuid" with
         | Some uuid when uuid <> "" -> Some uuid
         | _ -> None)
    | None -> None

type origin = Title | Margin | Row

(* Keep per-pixel feedback independent of the editor state. Rows only
   need to update when the range gains or loses a block. *)
module Marquee = State_cell.Make (struct
  type t = (float * float * int * int) option
  let name = "block selection marquee"
end)

let marquee =
  let open Lui_elements in
  scoped (fun ctx ->
    Marquee.mount ctx None;
    let bounds = Marquee.signal () in
    let accent = "var(--ls-link-text-color)" in
    let rect =
      box ~key:"block-marquee" ~accessibility_identifier:"block-selection-marquee"
        ~inert:true ~border_width:1 ~border_color:accent ~corner_radius:2
        [ Ui_components.with_props
            [Ui_components.Prop.position `absolute; Ui_components.Prop.inset 0.]
            (box ~background:accent ~opacity:0.1 [] |> Ui_parts.hit_transparent) ]
    in
    let rect = Ui_parts.int_prop Lui_protocol.WidthValue
           ~value:(reactive (function Some (_, _, w, _) -> w | None -> 0) bounds) rect
    in
    let rect = Ui_parts.int_prop Lui_protocol.HeightValue
           ~value:(reactive (function Some (_, _, _, h) -> h | None -> 0) bounds) rect
    in
    let rect = Ui_parts.float_prop Lui_protocol.Opacity
           ~value:(reactive (function Some _ -> 0.8 | None -> 0.) bounds) rect
    in
    Ui_components.with_props
      [ Ui_components.Prop.position `fixed; Ui_components.Prop.z_index 10000
      ; Ui_components.Prop.pointer_enabled false ]
      (Ui_parts.float_prop Lui_protocol.InsetLeft
         ~value:(reactive (function Some (x, _, _, _) -> x | None -> 0.) bounds)
         (Ui_parts.float_prop Lui_protocol.InsetTop
            ~value:(reactive (function Some (_, y, _, _) -> y | None -> 0.) bounds) rect)))

let press = ref None
let gesture_context = ref None

(* Once a drag crosses rows it stays a block gesture, even on returning
   to the anchor. A text drag also consumes the release click. *)
let dragged = ref false
let drag_head = ref None
let suppress_click = ref false

let reset_gesture () =
  if Marquee.ready () && Marquee.value () <> None then Marquee.set (Fun.const None);
  press := None;
  dragged := false;
  drag_head := None;
  gesture_context := None

(* Panes stay mounted across navigation. Pressing one also moves the route
   to it, which must not end the gesture. *)
let context scope anchor =
  Runtime.repo (), (if S.is_pane_scope scope then None else Some (Runtime.route ())), scope, anchor

let is_down () =
  if
    Option.is_some !gesture_context
    && !gesture_context <> Some (context (S.selection_scope ()) (S.anchor ()))
  then reset_gesture ();
  Option.is_some !gesture_context

let listeners_installed = State_cell.Once.make ()

let install_listeners () =
  State_cell.Once.run listeners_installed (fun () ->
      let cancel _ =
        reset_gesture ();
        suppress_click := false
      in
      Ui_services.dom_on_document_event ~capture:true "pointercancel" cancel;
      Ui_services.dom_on_document_event ~capture:true "keydown" (fun ev ->
        if ev.Ui_services.key = Some "Escape" && !press <> None then cancel ev);
      Ui_services.dom_on_window_event "blur" cancel)

let consume_suppress () =
  let v = !suppress_click in
  suppress_click := false;
  v

let set_anchor owner uuid =
  (* Signal.update stages the value until flush; a deferred anchor read in
     the IO callback must see it, so take the flushing path *)
  S.set_with_anchor_owner owner (fun st -> { st with S.anchor = Some uuid })

(* cljs block-content mousedown modifiers run block-selection ops
   instead of arming the range drag or starting an edit; returns true
   when a modifier handled the press (the follow-up click must be
   suppressed so the row never opens its editor) *)
(* enter_edit clears the press anchor; Shift-range from an open editor
   must fall back to the editing block when it shares this outliner. *)
let shift_range_anchor uuid head_owner =
  let distinct_occurrence anchor =
    match head_owner with
    | Some owner ->
        owner <> S.range_anchor_owner ~scope:(S.selection_scope ()) anchor
    | None -> false
  in
  match S.anchor () with
  | Some anchor when anchor <> uuid || distinct_occurrence anchor -> Some anchor
  | _ -> (
      match S.editing () with
      | Some e
        when (e.S.uuid <> uuid || distinct_occurrence e.uuid)
             && S.selection_owner_scope e.S.scope
                = S.selection_owner_scope (S.selection_scope ()) ->
          Some e.S.uuid
      | _ -> None)

let select_range ~append range (st : S.t) =
  let selected, selected_hosts =
    if append then st.selected, st.selected_hosts else S.String_set.empty, S.Hosts.empty in
  let selected, selected_hosts = List.fold_left S.add_selection_row (selected, selected_hosts) range in
  let selected_hosts = match st.anchor with
    | Some anchor when S.String_set.mem anchor selected ->
        let host, scope = S.range_anchor_owner ~scope:st.selection_scope anchor in
        if host = anchor then selected_hosts else S.Hosts.add anchor (host, scope) selected_hosts
    | _ -> selected_hosts in
  {st with selected; selected_hosts}

let modifier_select ?head_scope ?head_owner ev uuid =
  let shift = ev.Ui_services.shift in
  let meta = ev.Ui_services.meta || ev.Ui_services.ctrl in
  if not (shift || meta) then false
  else (
    (* Resolve the intended selection before exit_edit so finish_exit
       preserves anchor/range (and selection_scope) instead of racing
       an empty post-exit write. *)
    let shift_anchor = if shift then shift_range_anchor uuid head_owner else None in
    (if shift then
       let range = match shift_anchor with
         | Some anchor -> Editor_actions.selection_range ?head_scope ?head_owner anchor uuid
         | None -> [] in
       if range <> [] then
         let origin = Option.map (S.range_anchor_owner ~scope:(S.selection_scope ()))
             (if meta then S.anchor () else shift_anchor) in
         S.set_with_anchor_owner origin (fun st ->
           { (select_range ~append:meta range st) with selected_footer = None;
             anchor = (if meta then st.anchor else shift_anchor); action_bar = true })
       else (
         S.set (fun st -> { st with S.selected_footer = None });
         if not meta then set_anchor head_owner uuid)
     else
       S.set_with_anchor_owner head_owner (fun st ->
         let selected =
           if S.String_set.mem uuid st.S.selected then S.String_set.remove uuid st.selected
           else S.String_set.add uuid st.selected in
         let selection_scope =
           if S.String_set.is_empty st.selected then Option.value head_scope ~default:st.selection_scope
           else if S.String_set.cardinal selected > 1 then S.selection_owner_scope st.selection_scope
           else st.selection_scope in
         {st with S.selected; selection_scope; selected_footer = None;
           anchor = (if S.String_set.is_empty selected then None else Some uuid);
           action_bar = not (S.String_set.is_empty selected)}));
    (* cljs block-content-on-pointer-down saves the other editing block,
       then highlight-selection-area! exits edit into the range. Staying
       in edit lets a later enter/clear wipe the selection. *)
    (match S.editing () with
     | Some _ -> Editor_actions.exit_edit ~select:false
     | None -> ());
    suppress_click := true;
    ev.Ui_services.prevent_default ();
    true)

let page_area = "#main-content-container,.ls-pane-scroll"

(* Use the same hit test as the outliner at this height. The horizontal
   center is inside the centered column even with either sidebar open. *)
let margin_row ev =
  match closest page_area ev.Ui_services.target with
  | None -> None
  | Some scroll ->
      let hit = Ui_services.dom_element_at (Ui_services.dom_center_x scroll) ev.y in
      if closest page_area hit = None
         || closest ".ls-page-title" hit <> None then None
      else closest ".ls-block" hit

(* The outer edges of the page hold its scrollbar and the sidebar resize
   handles, so a near miss there must not start a block range. *)
let page_edge_width = 16.

let on_page_edge ev =
  let outside x =
    closest page_area (Ui_services.dom_element_at x ev.Ui_services.y) = None in
  outside (ev.x -. page_edge_width) || outside (ev.x +. page_edge_width)

let arm ev origin (block_el : Ui_services.el) =
  match block_el.Ui_services.attr "data-blockid" with
  | Some uuid ->
      let scope = Editor_actions.scope_of_el block_el in
      (* The row attribute names the clicked embed host. A UUID-only model
         lookup can resolve another occurrence first, so only the containing
         owner scope comes from that lookup. *)
      let owner = match block_el.attr "data-originalblockid" with
        | Some host ->
            let _, owner_scope = S.original_owner_in_scope ~scope uuid in
            host, owner_scope
        | None -> uuid, scope in
      S.set (fun st ->
          if st.S.selection_scope = scope
             || ((ev.Ui_services.shift || ev.Ui_services.meta || ev.Ui_services.ctrl)
                 && S.selection_owner_scope st.selection_scope = S.selection_owner_scope scope)
          then st
          else
            {
              st with
              S.selection_scope = scope;
              selected = S.String_set.empty;
              anchor = None;
              action_bar = false;
            });
      (* the row's control band (collapse arrow, bullet) runs its
         own shift-click behaviors — the selection modifiers only
         apply to the content area *)
      let previous = S.read () in
      if modifier_select ~head_scope:scope ~head_owner:owner ev uuid then (
        (* Several selected embeds can share an outline, but each structural
           operation must act on the host that was actually clicked. *)
        S.set (fun st ->
          let hosts = match previous.anchor with
            | Some anchor when S.String_set.mem anchor st.selected
                               && not (S.Hosts.mem anchor st.selected_hosts) ->
                S.Hosts.add anchor (S.original_owner_in_scope ~scope:previous.selection_scope anchor)
                  st.selected_hosts
            | _ -> st.selected_hosts in
          let hosts =
            if not (S.String_set.mem uuid st.selected) || (ev.shift && S.Hosts.mem uuid hosts) then hosts
            else S.Hosts.add uuid owner hosts in
          {st with S.selected_hosts = hosts});
        (* Preventing the press leaves focus on the control that revealed the rows. *)
        if S.selection_active ()
           && closest ".block-control,.block-refs-count" (Ui_services.dom_active_element ()) <> None
        then Ui_services.dom_focus_body ())
      else (
        if origin <> Row && S.selection_active () then Editor_actions.clear_selection ();
        S.set_with_anchor_owner (Some owner) (fun st ->
          let selected_hosts =
            if S.String_set.mem uuid st.selected then S.Hosts.add uuid owner st.selected_hosts
            else st.selected_hosts in
          {st with anchor = Some uuid; selected_hosts});
        gesture_context := Some (context scope (Some uuid)))
  | None -> ()

let pointerdown ev =
  install_listeners ();
  reset_gesture ();
  suppress_click := false;
  if
    ev.Ui_services.buttons = 1
    (* The native host already routed this press to a scrollbar or split. *)
    && ev.detail "hostDrag" = None
    (* Title Shift-click is navigation. Do not consume its click as a range. *)
    && Option.is_none (shift_page_title_uuid ev)
    (* a press inside the editing surface is a text-selection gesture,
       not a block-range one *)
    && closest
         ".block-editor,.block-control-wrap,.ui-fenced-code-editor,button:not([data-field-editor-scope]),input,textarea,select,a,[contenteditable],[data-keep-selection],.ls-table-resize-handle,.image-resize,.video-embed-resize-handle"
         ev.Ui_services.target
       = None
  then
    match closest ".ls-block" ev.target with
    | Some block ->
        let origin = if closest ".block-title-wrap,.block-body,[data-field-editor-scope]" ev.target <> None
          then Title else Row in
        press := Some (origin, ev.x, ev.y);
        arm ev origin block
    | None when not (ev.shift || ev.meta || ev.ctrl || ev.alt)
                && closest page_area ev.target <> None
                && not (on_page_edge ev) ->
        press := Some (Margin, ev.x, ev.y);
        Option.iter (arm ev Margin) (margin_row ev)
    | None -> ()

let moved ev =
  match !press with
  | Some (_, x, y) -> abs_float (ev.Ui_services.x -. x) >= 3. || abs_float (ev.y -. y) >= 3.
  | None -> false

let set_drag_range ~append range =
  S.set_with_anchor_owner (S.selection_state ()).anchor_owner (fun st ->
    { (select_range ~append range st) with action_bar = false })

let pointermove ev =
  if ev.Ui_services.buttons land 1 = 0 then reset_gesture ()
  else if moved ev || !dragged then (
    let margin = match !press with Some (Margin, _, _) -> true | _ -> false in
    let row = match closest ".ls-block" ev.target with
      | Some _ as hit -> hit
      | None -> margin_row ev in
    (* The initial press can also be above or below the outline. *)
    if margin && Option.is_none !gesture_context then Option.iter (arm ev Margin) row;
    if is_down () then begin
      match S.anchor (), row with
      | Some anchor, Some block_el
        when S.selection_owner_scope (Editor_actions.scope_of_el block_el)
             = S.selection_owner_scope (S.selection_scope ()) -> (
          match block_el.Ui_services.attr "data-blockid" with
          | Some uuid when margin || uuid <> anchor || !dragged ->
              let head = uuid, (Runtime.model ()).Model.context_revision in
              if !drag_head <> Some head then begin
                let range = Editor_actions.selection_range
                    ~head_scope:(Editor_actions.scope_of_el block_el) anchor uuid in
                if range <> [] then (
                  drag_head := Some head;
                  dragged := true;
                  Ui_services.dom_clear_text_selection ();
                  set_drag_range ~append:false range)
              end
          | _ -> ())
      | _ -> ()
    end;
    (* The rectangle promises a selection, so it waits for the first block. *)
    match !press with
    | Some (Margin, x, y) when !dragged && S.selection_active () ->
        let span a b = max 3 (Float.to_int (Float.round (abs_float (a -. b)))) in
        Marquee.set (fun _ -> Some (min x ev.x, min y ev.y, span x ev.x, span y ev.y))
    | _ -> ())

let pointerup ev =
  if is_down () then (
    if !dragged then (
      suppress_click := true;
      Ui_services.dom_clear_text_selection ();
      if S.selection_active () then Editor_actions.show_action_bar ())
    else match !press with
      | Some (Title, _, _) when moved ev && Option.is_some (Ui_services.dom_text_selection ()) ->
          suppress_click := true
      | _ -> ());
  reset_gesture ()

(* virtual-scroll row appeared/disappeared during a block drag. Browser
   scrollbars send a press without moves, so a press alone must not select.
   Extend the range from the anchor to the boundary block (cljs
   highlight-selection-area! driven by virtuoso items-rendered). The
   cljs append path conjoins — scroll-driven extension only ever grows
   the selection, so a late/stale boundary can't regress it *)
let extend_to uuid =
  match if is_down () && !dragged then S.anchor () else None with
  | Some anchor ->
      let range = Editor_actions.selection_range anchor uuid in
      if range <> [] then (
        drag_head := None;
        set_drag_range ~append:true range)
  | None -> ()
