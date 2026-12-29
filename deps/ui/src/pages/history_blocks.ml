(* Production block-container rendering for the inline Time Machine. This
   module is separate from History_view so the block tree can depend on the
   page menu/history entry without creating a module cycle. *)

open Lui_elements

module S = Editor_state
module U = I18n
module Sem = Ui_theme.Semantic

type flat_row =
  { row_depth : int
  ; row_key : string
  ; row_block : Model.block
  ; row_area_data : Properties_state.area_data option
  }

let history_block_key (block : Model.block) =
  match block.Model.block_uuid with
  | Some uuid -> uuid
  | None -> "db-" ^ string_of_int (Option.value block.Model.block_db_id ~default:(-1))

let child_marker =
  Model.empty_block ~uuid:"history-child-marker" ~title:"" ~is_page:false

(* Flat rows need child metadata only for the production bullet/caret. Keep
   one inert marker instead of the whole subtree so row identity comparisons
   stay shallow and cheap. *)
let shallow_render_block (block : Model.block) children =
  let base =
    { block with Model.block_children = []; block_embed_children = [] }
  in
  match children, block.Model.block_link with
  | [], _ -> base
  | _ :: _, None -> { base with Model.block_children = [ child_marker ] }
  | _ :: _, Some _ -> { base with Model.block_embed_children = [ child_marker ] }

let canonical_flat_row cache depth key block area_data =
  let candidate =
    { row_depth = depth; row_key = key; row_block = block; row_area_data = area_data }
  in
  match Hashtbl.find_opt cache key with
  | Some previous
    when previous.row_depth = depth
         && previous.row_block = block
         && previous.row_area_data = area_data -> previous
  | _ ->
      Hashtbl.replace cache key candidate;
      candidate

let collapsed_in_history (block : Model.block) collapse =
  match block.Model.block_uuid with
  | Some uuid ->
      S.effective_collapsed_in_view ~scope:"history" uuid
        block.Model.block_default_collapsed collapse
  | None -> block.Model.block_default_collapsed

let flatten_history_rows cache area_data blocks collapse =
  let rows = ref [] in
  let rec walk depth items =
    List.iter
      (fun item ->
        let children = S.children_of item in
        let rendered = shallow_render_block item children in
        let key = history_block_key item in
        let row_area_data =
          match item.Model.block_uuid with
          | Some uuid ->
              History_view.Uuid_map.find_opt
                (History_selection.source_uuid uuid) area_data
          | None -> None
        in
        rows := canonical_flat_row cache depth key rendered row_area_data :: !rows;
        if children <> [] && not (collapsed_in_history item collapse) then
          walk (depth + 1) children)
      items
  in
  walk 0 blocks;
  let flattened = List.rev !rows in
  History_selection.set_rows
    (List.filter_map (fun row -> row.row_block.Model.block_uuid) flattened);
  flattened

let toggle_history_collapse (block : Model.block) () =
  match block.Model.block_uuid with
  | Some uuid when S.can_fold_block block ->
      let collapsed = not (S.effective_collapsed ~scope:"history" block) in
      S.set_collapsed ~scope:"history" uuid collapsed;
      Runtime.flush ()
  | _ -> ()

let history_flat_row (item : flat_row) : t =
  Lui_elements.scoped (fun ctx ->
    let scheduler = ctx.Lui_ui.ui_scheduler in
    let block_source = Signal.constant scheduler item.row_block in
    let depth_signal = Signal.constant scheduler item.row_depth in
    let on_toggle = toggle_history_collapse item.row_block in
    let static_area_data = item.row_area_data in
    Ui_components.with_props
      [ Ui_components.Prop.position `relative
      ; Ui_components.Prop.padding_left (item.row_depth * Tree.children_indent) ]
      (column ~key:("tm-projection-" ^ item.row_key) ~min_width:0 ~margin_left:(-20)
         ~style_class:"page-blocks-inner"
         [ Tree.block_row_sig ~scope:"history" ~editable:false ~virtualize:true
             ~depth:item.row_depth ~depth_signal ~flat:true ~on_toggle
             ?static_area_data ~include_live_data:false block_source ]))

let inline_status (session : History_view.session) =
  Lui_elements.scoped (fun ctx ->
    let status_of blocks detail =
      match detail with
      | History_view.Detail_empty -> U.t "ui/loading", false
      | History_view.Detail_loading _ -> U.t "ui/loading", false
      | History_view.Detail_error -> U.t "page.history/load-error", true
      | History_view.Detail_ready (_, _) when blocks = [] -> U.t "page.history/empty-version", false
      | History_view.Detail_ready (_, _) -> "", false
    in
    let status_signal =
      Signal.own_signal ctx.Lui_ui.ui_scope
        (Signal.map2
           (fun blocks detail -> status_of blocks detail)
           (Signal.value session.History_view.detail_blocks)
           (Signal.value session.History_view.detail))
    in
    text ~key:"tm-inline-status" ~font_size:"0.875rem" ~padding_horizontal:8
      ~foreground:(reactive (fun (_, destructive) -> if destructive then Sem.danger_text else Sem.text_muted) status_signal)
      ~data_attrs:(reactive
        (fun (label, _) ->
          [ "style", if label = "" then "display:none" else "display:block" ])
        status_signal)
      ~value:(reactive (fun (label, _) -> label) status_signal)
      [])

let inline_content (session : History_view.session) =
  Lui_elements.scoped (fun ctx ->
    let row_cache = Hashtbl.create 256 in
    let blocks_with_rev =
      Signal.own_signal ctx.Lui_ui.ui_scope
        (Signal.map2
           (fun blocks rev -> blocks, rev)
           (Signal.value session.History_view.detail_blocks)
           (Signal.value session.History_view.detail_revision))
    in
    let rows =
      Signal.own_signal ctx.Lui_ui.ui_scope
        (Signal.map2
           (fun (blocks, _rev) collapse ->
             if blocks = [] then Hashtbl.reset row_cache;
             flatten_history_rows row_cache session.History_view.detail_area_data blocks collapse)
           blocks_with_rev
           (S.collapse_sig ()))
    in
    column ~key:"time-machine-page-content" ~gap:4 ~min_width:0
      ~accessibility_identifier:"time-machine-page-content"
      [ inline_status session
      ; column ~key:"tm-blocks" ~gap:0 ~padding_vertical:8 ~min_width:0
          ~data_attrs:[ "data-history-selection", "true" ]
          [ Virt_list.list ~key_of:(fun row -> row.row_key)
              ~scroll_parent_id:"main-content-container" ~overscan:8
              ~estimate_size:(fun _ -> 32.)
              ~data_sig:(fun dctx ->
                Some
                  (Signal.map Array.of_list rows
                   |> Signal.own_signal dctx.Lui_ui.ui_scope))
              ~same_item:(fun a b -> a == b)
              ~render:history_flat_row
              (Array.of_list (Signal.get rows)) ]
      ; box ~key:"tm-bottom-space" ~height:104 [] ])
