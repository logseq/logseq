module S = Editor_state
module A = Editor_actions

let state = ref Block_drag.empty

let context () = Runtime.repo (), Runtime.route ()
let source () = Block_drag.source !state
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

let last_row_key = ref None

let retire next =
  last_row_key := None;
  if preview () <> None then Drag_drop.Preview.hide ();
  if source () <> None then A.end_block_drag ();
  state := next;
  publish ()

let reset () = retire Block_drag.empty
let cancel () = retire (Block_drag.cancel !state)

let arm ~source ~x ~y =
  reset ();
  state := Block_drag.arm ~context:(context ()) ~source ~x ~y

let begin_drag (source : S.drag_owner) =
  A.begin_block_drag ~scope:source.scope source.uuid

let activate source =
  reset ();
  state := Block_drag.activate ~context:(context ()) ~source;
  begin_drag source;
  publish ()

let label (source : S.drag_owner) =
  match S.find source.uuid with
  | Some block -> S.title_for source.uuid block.Model.block_title
  | None -> ""

let move ~x ~y ~target =
  let was_active = preview () <> None in
  state := Block_drag.move ~context:(context ()) ~x ~y ~target !state;
  (match preview () with
   | Some (source, _) ->
       if not was_active then begin_drag source;
       Drag_drop.Preview.show ~label:(label source) ~x ~y
   | None when was_active ->
       A.end_block_drag ();
       Drag_drop.Preview.hide ()
   | None -> ());
  publish ()

let drop ~alt target =
  last_row_key := None;
  let next, intent = Block_drag.release ~context:(context ()) ~target !state in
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

let structural_owner ~scope (block : Model.block) =
  Option.map (fun uuid -> S.drag_owner ~scope uuid) block.Model.block_uuid

(* Journal roots are concatenated for display, but a day boundary is still
   a structural boundary. Look up root siblings inside their owning day so
   the last block of the previous day is never treated as the preceding
   sibling of the first block of the next day. Embedded projections are not
   structural occurrences: their roots carry block_original, and their trees
   are stored in block_embed_children rather than in the host block's real
   children. Never let either projection shadow the original occurrence. *)
let structural_siblings_in_scope ~scope uuid =
  let structural blocks =
    List.filter (fun (block : Model.block) -> block.Model.block_original = None) blocks in
  (* Embedded copies are transparent containers: a copy is never a
     structural sibling, but its children are the shared structural
     children of the embedded target. Recurse through copies so a nested
     embed host inside an enclosing embed projection still resolves to
     its real position. *)
  let children_of (block : Model.block) =
    match block.Model.block_cover with
    | Some cover ->
        List.filter (fun (child : Model.block) -> child.Model.block_uuid <> Some cover)
          block.Model.block_children
    | None -> block.Model.block_children in
  let rec sibling_index index = function
    | [] -> None
    | block :: _ when Model.block_has_uuid uuid block -> Some index
    | _ :: rest -> sibling_index (index + 1) rest in
  let rec find_nested blocks =
    match blocks with
    | [] -> None
    | block :: rest -> (
        let children = children_of block in
        let candidates = structural children in
        match sibling_index 0 candidates with
        | Some index -> Some (candidates, index)
        | None -> (
            match find_nested children with
            | Some _ as found -> found
            | None -> find_nested rest)) in
  let find_in_page page =
    find_nested page.Model.page_blocks in
  let rec find_journal_root = function
    | [] -> None
    | page :: rest ->
        let roots = structural page.Model.page_blocks in
        (match sibling_index 0 roots with
         | Some index -> Some (roots, index)
         | None -> find_journal_root rest) in
  match S.journals_in_scope scope with
  | Some journals -> (
      (* A real journal root outranks every nested projection in preceding
         days, but its siblings remain scoped to its own day. *)
      match find_journal_root journals with
      | Some _ as found -> found
      | None -> List.find_map find_in_page journals)
  | None ->
      let roots = S.blocks_in_scope scope in
      let candidates = structural roots in
      (match sibling_index 0 candidates with
       | Some index -> Some (candidates, index)
       | None -> find_nested roots)

(* An embedded root is projected as the first row of its embedded scope.
   Its top edge represents the position before the embed host in the host
   outline. Retarget it only to structural host-outline blocks: after the
   preceding sibling when one exists in the same parent/page, or at the top
   of the host's parent/page when the host is its first child/root. *)
let retarget_embed_top ~source ~scope ~target owner zone =
  if zone <> Block_drag.Top then Some (owner, zone)
  else
    match S.find_in (S.blocks_in_scope scope) target with
    | Some { Model.block_original = Some (host, host_scope); _ } -> (
        match structural_siblings_in_scope ~scope:host_scope host with
        | Some (siblings, index) when index > 0 -> (
            match List.nth_opt siblings (index - 1) with
            | Some previous -> (
                match structural_owner ~scope:host_scope previous with
                | Some previous_owner when A.can_drop_dragged_block source previous_owner.S.uuid ->
                    Some (previous_owner, Block_drag.Sibling)
                | _ -> None)
            | None -> None)
        | Some _ ->
            let host_owner = S.drag_owner ~scope:host_scope host in
            if A.can_drop_dragged_block source host_owner.S.uuid then
              Some (host_owner, Block_drag.Top)
            else None
        | None -> None)
    | _ -> Some (owner, zone)

let visible_embed_retarget ~source ~scope ~target owner current =
  match retarget_embed_top ~source ~scope ~target owner Block_drag.Top with
  | Some expected when expected = current -> Some current
  | _ -> None

let target_at ~source:(source : S.drag_owner) ~hit ~row ~x ~y =
  match row.Ui_services.attr "data-blockid" with
  | Some target ->
      let scope = A.scope_of_el hit in
      let row_key = scope, target in
      let same_row = !last_row_key = Some row_key in
      let finish result pending =
        last_row_key := Some row_key;
        result, pending in
      if not (A.can_drop_dragged_block source.uuid target) then finish None false
      else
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
             while the pointer remains on the same row in the same view.
             Embedded rows project a different direct owner from their
             structural retarget, so recognize that deterministic retarget
             as the same visible preview too. *)
          let visible =
            if not same_row then None
            else
              match preview () with
              | Some (_, Some ((previous, _) as current)) when previous = owner -> Some current
              | Some (_, Some current) ->
                  visible_embed_retarget ~source:source.uuid ~scope ~target owner current
              | _ -> None in
          finish visible true
        else
          let left, top, width, height = row.Ui_services.rect () in
          let left = Option.fold ~none:left ~some:(fun el ->
            let content_left, _, _, _ = el.Ui_services.rect () in content_left) content in
          if width <= 0. || height <= 0. then finish None false
          else
            let first =
              match S.find_parent_in_scope ~scope target with
              | Some (_, index) -> index = 0
              | None -> false in
            let zone = Block_drag.zone ~first ~left ~top ~x ~y in
            finish (retarget_embed_top ~source:source.uuid ~scope ~target owner zone) false
  | _ ->
      last_row_key := None;
      None, false
