(* Table editing outlives its virtualized row and uses the ordinary rich-text
   editor, save pipeline and input-method handling. Only Enter submits here. *)
open Lui_elements

module S = Editor_state
module A = Editor_actions
module P = Views_popup

let scope = "table-title"

(* Table edits deliberately outlive their row: a title save can make the row
   leave a filtered result set while the popup editor is still open. Freeze
   the measured anchor rect so host popup invalidation does not dismiss the
   editor with that row. *)
let anchor_source anchor =
  match Ui_services.dom_by_id anchor with
  | Some el when not (el.Ui_services.rect_pending ()) ->
      let x, y, width, height = el.Ui_services.rect () in
      if width > 0. || height > 0. then Rect { x; y; width; height }
      else Target anchor
  | _ -> Target anchor

type session = { uuid : string; popup_id : int; return_scope : string; return_cell : string option }
let active : session option ref = ref None

let owns session = match !active with
  | Some current -> current == session
  | None -> false

let retire session =
  if owns session then begin
    active := None;
    S.set (fun state -> if state.S.selection_scope = scope
      then {state with S.selection_scope = session.return_scope} else state);
    S.remove_block_source ~scope;
    P.close_entry session.popup_id;
    (* A refresh may have recycled the cell. Resolve its identity after
       dismissal and never move focus away from a new pointer target. *)
    Option.iter (fun id ->
      Ui_services.timers_later ~ms:0 (fun () ->
        match Ui_services.dom_active_element () with
        | Some el when el.tag () = "BODY" || el.id () = "edit-block-" ^ session.uuid ->
            Option.iter (fun cell -> cell.Ui_services.focus ()) (Ui_services.dom_by_id id)
        | _ -> ())) session.return_cell
  end

let rec close session =
  if owns session then
    if S.structure_pending () then
      S.enqueue_edit_action ~real:true (fun () -> close session)
    else match S.editing () with
      | Some e when e.S.uuid = session.uuid && e.S.scope = scope ->
          A.exit_edit ~select:false
      | _ -> retire session

let () = S.on_edit_exit (fun ~scope:_ uuid ->
  match !active with
  | Some session when session.uuid = uuid && (S.read ()).S.selection_scope = scope -> retire session
  | _ -> ())

let rec show ?caret ?on_enter ?inherited_return_cell ?inherited_return_scope ~anchor ~column_width (block : Model.block) =
  if Model.journal_entity block then () else
  let context = Runtime.repo (), Runtime.route () in
  let later () = S.enqueue_edit_action ~real:true (fun () ->
    if context = (Runtime.repo (), Runtime.route ()) && !active = None
       && S.editing () = None then
      show ?caret ?on_enter ?inherited_return_cell ?inherited_return_scope ~anchor ~column_width block) in
  if S.structure_pending () then
    S.enqueue_edit_action ~real:true (fun () ->
      if context = (Runtime.repo (), Runtime.route ()) then
        show ?caret ?on_enter ?inherited_return_cell ?inherited_return_scope ~anchor ~column_width block)
  else match !active, S.editing () with
  | Some session, _ when Some session.uuid = block.Model.block_uuid ->
      A.request_focus session.uuid
        (Option.value caret ~default:(String.length (A.live_buffer session.uuid)));
      Option.iter (fun f -> f ()) on_enter
  | Some session, _ -> close session; later ()
  | None, Some _ -> A.exit_edit ~select:false; later ()
  | None, None ->
      P.close_all ();
      let uuid = Option.get block.Model.block_uuid in
      let return_cell =
        match inherited_return_cell with
        | Some inherited -> inherited
        | None ->
            Option.bind (Ui_services.dom_active_element ()) (fun cell ->
              if cell.attr "data-table-keyboard-nav" = Some "true"
              then Some (cell.id ()) else None)
      in
      let return_scope =
        match inherited_return_scope with
        | Some inherited -> inherited
        | None -> (S.read ()).S.selection_scope
      in
      let session = { uuid; return_cell; popup_id = !(P.next_id) + 1; return_scope } in
      active := Some session;
      S.add_block_source ~scope ~kind:S.Field_editor (fun () -> [block]);
      let width = max 160 column_width - 18 in
      (* The reference card adds four-point padding, a one-point border and
         six trailing points around its column-width-minus-eighteen content. *)
      let card_padding = 4 in
      let card_inset = card_padding + 1 in
      ignore (P.push (Lui_elements.scoped (fun ctx ->
        Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> close session);
        (Ui_components.with_props [Ui_components.card_shadow;Ui_components.Prop.padding_right 10]
          (popover ~accessibility_identifier:"ls-table-block-editor"
            ~target:(Anchor { side = `below; source = anchor_source anchor;
              align = `center; offset = (-.float_of_int (32 + card_inset)); align_offset = 0. })
            ~width:(width + 16) ~max_width:(width + 16) ~padding:card_padding
            ~background:"hsl(var(--popover))"
            ~foreground:"hsl(var(--popover-foreground))" ~border_width:1
            ~border_color:"hsl(var(--border))" ~corner_radius:6
            ~on_dismiss:(fun _ -> close session)
            ~data_attrs:[ "data-keep-selection", ""
                         ; "data-overlay-modal", "true"
                         ; "data-dismiss-on-backdrop", "true"
                         ; "tabindex", "-1" ]
            [Ui_components.with_props [Ui_components.Prop.padding_right 4]
              (row ~width ~max_width:width ~padding_vertical:2
                ~min_width:0 ~style_class:"ls-table-block"
                [Editor_surface.mount ~left_gutter:card_padding uuid scope])])))));
      let reopen restore_caret on_enter =
        match Ui_services.dom_by_id anchor with
        | Some _ ->
            let current = Option.value (S.find uuid) ~default:block in
            show ~caret:restore_caret ~on_enter ~anchor ~column_width
              ~inherited_return_cell:session.return_cell
              ~inherited_return_scope:session.return_scope current
        | None -> ()
      in
      (* Native press activation can run before the originating mousedown
         reaches the document blur handler. Deferring edit activation lets
         that gesture finish first; otherwise the same opening click is
         treated as an outside click and immediately blur-commits the new
         table editor. *)
      ignore (Ui_services.timers_timeout (fun () ->
        if owns session then begin
          (* Table activation opens at the title end, matching master. Do
             not consume the ordinary block click point here: its glyph
             geometry belongs to the read row, not this overlay editor,
             and can leave the initial focus arm waiting forever. *)
          S.click_point := None;
          A.enter_edit ~scope ~submit_on_enter:true ~reopen uuid
            (Option.value caret ~default:(-1));
          Option.iter (fun f -> f ()) on_enter
        end) 0)
