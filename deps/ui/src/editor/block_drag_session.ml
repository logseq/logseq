module S = Editor_state
module A = Editor_actions

let state = ref Block_drag.empty

let context scope = A.block_drag_context ~scope
let source () = Block_drag.source !state

let current_context () =
  match source () with
  | Some (owner : S.drag_owner) -> context owner.S.scope
  | None -> context "main"

let preview () = Block_drag.preview !state

let ready () =
  S.ready () && not (Ui_services.env_publishing ())
  && Option.fold ~none:false ~some:(fun (source : S.drag_owner) -> S.find source.uuid <> None)
       (source ())

let publish () =
  if S.ready () then begin
    let next = Option.map (fun (source, target) -> { S.source; target }) (preview ()) in
    if next <> S.drag () then S.set_drag next
  end

let retire next =
  if preview () <> None then Drag_drop.Preview.hide ();
  if source () <> None then A.end_block_drag ();
  state := next;
  publish ()

let reset () = retire Block_drag.empty
let cancel () = retire (Block_drag.cancel !state)

let arm ~(source : S.drag_owner) ~x ~y =
  reset ();
  state := Block_drag.arm ~context:(context source.S.scope) ~source ~x ~y

let begin_drag (source : S.drag_owner) =
  A.begin_block_drag ~scope:source.scope source.uuid

let activate (source : S.drag_owner) =
  reset ();
  state := Block_drag.activate ~context:(context source.S.scope) ~source;
  begin_drag source;
  publish ()

let label (source : S.drag_owner) =
  match S.find source.uuid with
  | Some block -> S.title_for source.uuid block.Model.block_title
  | None -> ""

let move ~x ~y ~target =
  let was_active = preview () <> None in
  state := Block_drag.move ~context:(current_context ()) ~x ~y ~target !state;
  (match preview () with
   | Some (source, _) ->
       if not was_active then begin_drag source;
       Drag_drop.Preview.show ~max_width:320 ~x ~y (label source)
   | None when was_active ->
       A.end_block_drag ();
       Drag_drop.Preview.hide ()
   | None -> ());
  publish ()

let drop ~alt target =
  let next, intent = Block_drag.release ~context:(current_context ()) ~target !state in
  if preview () <> None then Drag_drop.Preview.hide ();
  state := next;
  publish ();
  Fun.protect ~finally:A.end_block_drag (fun () ->
    Option.iter (fun ((source : S.drag_owner), (target : S.drag_owner), zone) ->
      A.drop_dragged_block ~alt ~scope:target.scope source.uuid target.uuid
        (Block_drag.zone_name zone)) intent)

let consume_click () =
  let next, suppress = Block_drag.consume_click !state in
  retire next;
  suppress

(* Each journal day has its own first root. An enclosing embed owns its
   displayed root's real children, but other embeds have separate scopes. *)
let first_embed_host ~scope host =
  let rec first_in = function
    | [] -> false
    | first :: _ as blocks ->
        Model.block_has_uuid host first
        || List.exists (fun (block : Model.block) ->
          (block.block_link = None || block.block_original <> None)
          && first_in (S.children_of block)) blocks in
  match S.journals_in_scope scope with
  | Some days -> List.exists (fun page -> first_in page.Model.page_blocks) days
  | None -> first_in (S.blocks_in_scope scope)

let target_at ~source:(source : S.drag_owner) ~hit ~row ~x ~y =
  match row.Ui_services.attr "data-blockid" with
  | Some target when A.can_drop_dragged_block source.uuid target ->
      let scope = A.scope_of_el hit in
      let owner = S.drag_owner ~scope target in
      let content = row.Ui_services.query_all ".block-content"
        |> List.find_opt (fun content -> content.Ui_services.attr "data-blockid" = Some target) in
      (* Reading a native rectangle consumes its measurement. Start both
         measurements before consuming either so they can settle together. *)
      let row_pending = row.Ui_services.rect_pending () in
      let content_pending =
        Option.fold ~none:false ~some:(fun el -> el.Ui_services.rect_pending ()) content in
      if row_pending || content_pending then
        (* A fresh measurement does not invalidate the visible drop zone
           while the pointer remains on the same row in the same view. *)
        let visible = match preview () with
          | Some (_, Some ((previous, _) as zone)) when previous = owner -> Some zone
          | _ -> None in
        visible, true
      else
        let row_left, top, width, height = row.Ui_services.rect () in
        let content_left = Option.fold ~none:row_left ~some:(fun el ->
          let left, _, _, _ = el.Ui_services.rect () in left) content in
        if width <= 0. || height <= 0. then None, false
        else
          (* The displayed root owns the preview, but only its host knows
             where the embed sits among the surrounding siblings. *)
          let host, host_scope = S.original_owner_in_scope ~scope target in
          let first, nesting_start =
            if host_scope <> scope then
              first_embed_host ~scope:host_scope host, row_left +. 50.
            else
              let first = match S.find_parent_in_scope ~scope target with
                | Some (_, 0) -> true
                | _ -> false in
              first, content_left +. 30. in
          let zone = Block_drag.zone ~first ~nesting_start ~top ~x ~y in
          Some (owner, zone), false
  | _ -> None, false
