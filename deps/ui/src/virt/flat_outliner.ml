open Lui_elements

module P = Outliner_projection
module S = Editor_state

type guide = { ancestor : P.ancestor; inset : int }

let bullet_guide_gap = 2.

let guide_key guide =
  P.scoped_key guide.ancestor.ancestor_scope
    (P.block_identity guide.ancestor.ancestor_block)

let guides ~library (row : P.block_row) =
  let _, reversed = List.fold_left (fun (inset, guides) ancestor ->
    let next = inset + Tree.children_indent in
    next, {ancestor; inset = next + Tree.guide_offset ~library ancestor.P.ancestor_block} :: guides)
    (0, []) (List.rev row.ancestors) in
  List.rev reversed

let threading_active_chain projection target =
  (* uuids on the path from the root to the editing block — the active
     thread. Rows scan once per projection/editing-target change; the cutoff
     below keeps repaint traffic bounded to actual chain changes. *)
  (* uuid-only match: editing is a single global state, but its scope is the
     surface the edit happens in (sidebar, main) while projection rows carry
     their own scope — requiring both to agree emptied the chain for any
     edit originating outside the main view *)
  match target with
  | None -> []
  | Some (editing_uuid, _) ->
      let rec scan = function
        | [] -> []
        | P.Block row :: rest ->
            (match row.block.Model.block_uuid with
             | Some uuid when uuid = editing_uuid ->
                 List.filter_map (fun a -> a.P.ancestor_block.Model.block_uuid) row.ancestors
                 @ [uuid]
             | _ -> scan rest)
        | _ :: rest -> scan rest
      in
      scan (P.rows projection)

let block_of_row = function
  | P.Block block -> block
  | _ -> invalid_arg "Projected row changed its semantic kind"

let section_of_row = function
  | P.Header section | P.Footer section -> section
  | _ -> invalid_arg "Projected section changed its semantic kind"

let section_page_title (page : Model.page) =
  match P.zoom_root page with
  | Some uuid ->
      (* The zoom heading displays the block's text. Query inputs still use
         the containing page, even when the zoom root is itself a link. *)
      (* Breadcrumb ancestors are root first. The closest page is the
         containing page when it belongs to a namespace. *)
      (match List.find_opt (fun (b : Model.block) -> b.block_is_page)
          (List.rev page.page_parents) with
       | Some parent -> Some parent.block_title
       | None -> List.find_map (fun (b : Model.block) ->
           if b.block_uuid = Some uuid then b.block_page_name else None)
           page.page_blocks)
  | _ -> Some page.page_title

let block_attrs row =
  let parent = match row.P.ancestors with
    | {P.ancestor_scope; ancestor_block} :: _ when ancestor_scope = row.scope ->
        ancestor_block.Model.block_uuid
    | _ -> None in
  [ "data-projection-owner", row.scope
  ; "data-projection-key", P.key (P.Block row)
  ; "data-projection-section", row.header_key
  ; "data-projection-depth", string_of_int row.depth
  ; "data-projection-parent", Option.value parent ~default:""
  ] @ (match row.page_uuid with
       | Some uuid -> ["data-pu", uuid]
       | None -> [])

(* The nested outliner paints from the selected ancestor's left edge
   across its entire subtree. Projected rows are siblings, so each
   descendant paints its slice of that same background. *)
let selection_inset row selection =
  List.fold_left (fun (offset, inset) ancestor ->
    let offset = offset - Tree.children_indent in
    let inset =
      match ancestor.P.ancestor_block.Model.block_uuid with
      | Some uuid when S.is_selected_in_view ~scope:ancestor.ancestor_scope uuid selection ->
          Some offset
      | _ -> inset in
    offset, inset)
    (Tree.children_indent * List.length row.P.ancestors, None)
    row.ancestors
  |> snd

type ref_count_request =
  { request_repo : string
  ; request_uuid : string
  ; request_callback : int option -> unit
  }

type ref_count_request_group =
  { mutable group_requests : ref_count_request list }

let ref_count_pending : (string, ref_count_request_group) Hashtbl.t = Hashtbl.create 4
let ref_count_flush_scheduled = ref false

let flush_ref_count_group repo requests =
  let cache = Views_db.Journal_refs.table repo in
  let seen = Hashtbl.create (List.length requests) in
  let unique_requests =
    List.filter
      (fun request ->
        if Hashtbl.mem seen request.request_uuid then false
        else (
          Hashtbl.add seen request.request_uuid ();
          true))
      requests
  in
  List.iter
    (fun chunk ->
      let uuids = List.map (fun request -> request.request_uuid) chunk in
      let batch_key = Views_wire.key_ref_counts uuids in
      let in_chunk = Hashtbl.create (List.length chunk) in
      List.iter (fun request -> Hashtbl.add in_chunk request.request_uuid ()) chunk;
      Views_db.snapshots ~repo [ batch_key ] ~f:(fun snapshot ->
        let counts = Hashtbl.create (List.length chunk) in
        (match Views_db.snapshot_value snapshot batch_key with
         | Some (Wire.Map pairs) ->
             List.iter
               (fun (key, value) ->
                 match key, value with
                 | Wire.Uuid uuid, Wire.Int count ->
                     Views_db.Journal_refs.remember cache uuid (Block_count count);
                     Hashtbl.replace counts uuid count
                 | _ -> ())
               pairs
         | _ -> ());
        List.iter
          (fun request ->
            if Hashtbl.mem in_chunk request.request_uuid then
              request.request_callback (Hashtbl.find_opt counts request.request_uuid))
          requests))
    (Views_wire.ref_count_batches unique_requests)

let flush_ref_count_requests () =
  ref_count_flush_scheduled := false;
  let pending = Hashtbl.fold (fun repo group acc -> (repo, List.rev group.group_requests) :: acc) ref_count_pending [] in
  Hashtbl.reset ref_count_pending;
  List.iter (fun (repo, requests) -> flush_ref_count_group repo requests) pending

let queue_ref_count_request request =
  let group =
    match Hashtbl.find_opt ref_count_pending request.request_repo with
    | Some group -> group
    | None ->
        let group = { group_requests = [] } in
        Hashtbl.add ref_count_pending request.request_repo group;
        group
  in
  group.group_requests <- request :: group.group_requests;
  if not !ref_count_flush_scheduled then (
    ref_count_flush_scheduled := true;
    ignore (Ui_services.timers_timeout flush_ref_count_requests 0))

(* Only the child on the active path joins the parent guide. Siblings
   keep their vertical guides and need no elbow or clipped ring. *)
let threading_elbow ~library ~threading ~active_chain ~source =
  let active (config : Plugin_protocol.bullet_threading_config) chain row =
    let row = block_of_row row in
    config.threading_enabled && row.ancestors <> []
    && Option.fold ~none:false ~some:(fun uuid -> List.mem uuid chain) row.block.Model.block_uuid in
  if_ ~test:(reactive active threading active_chain source)
    (Lui_elements.scoped (fun ctx ->
      let derive f signal = Signal.own_signal ctx.Lui_ui.ui_scope (Signal.map f signal) in
      let inset = derive (fun row ->
        match List.rev (guides ~library (block_of_row row)) with
        | guide :: _ -> float_of_int guide.inset
        | [] -> 0.) source in
      let width = derive (fun config ->
        Option.value config.Plugin_protocol.threading_width ~default:1.) threading in
      let stroke w = max 1 (int_of_float (Float.round w)) in
      let color = derive (fun config ->
        Option.value config.Plugin_protocol.threading_color
          ~default:"var(--ls-link-text-color, var(--rx-blue-09))") threading in
      let positioned child =
        Ui_components.with_props [Ui_components.Prop.position `absolute]
          (Ui_parts.float_prop Lui_protocol.InsetLeft ~value:(reactive Fun.id inset) child) in
      let line = positioned (Ui_components.with_props [Ui_components.Prop.inset_top 13.]
        (Ui_parts.int_prop Lui_protocol.HeightValue ~value:(reactive stroke width)
          (Ui_parts.string_prop Lui_protocol.BackgroundValue ~value:(reactive Fun.id color)
            (box ~key:"threading-elbow" ~width:(Tree.children_indent - 2) [])))) in
      (* Clip a full ring at its center to draw the lower left quarter. *)
      let radius = 10 in
      let ring = Ui_components.with_props [Ui_components.Prop.position `absolute;
          Ui_components.Prop.inset_top (-. float_of_int radius)]
        (Ui_parts.int_prop Lui_protocol.BorderWidth ~value:(reactive stroke width)
          (Ui_parts.string_prop Lui_protocol.BorderColorValue ~value:(reactive Fun.id color)
            (box ~key:"threading-elbow-ring" ~width:(2 * radius)
              ~height:(2 * radius) ~corner_radius:radius []))) in
      let corner = positioned (Ui_parts.float_prop Lui_protocol.InsetTop
        ~value:(reactive (fun w -> 13. -. float_of_int radius +. w /. 2.) width)
        (Ui_components.with_props [Ui_components.Prop.overflow `hidden]
          (box ~key:"threading-elbow-corner" ~width:radius ~height:radius [ring]))) in
      Logseq_el.fragment [line; corner]))

let media_box (block : Model.block) =
  match block.block_asset_type with
  | Some _ -> Asset_dom.preview_dimensions block
  | None -> Render_inline.media_preview_dimensions block.block_title

let row_height = function
  | P.Block row as item ->
      (match media_box row.block with
       | Some (_, height) -> Float.max P.estimated_block_height (float (height + 4))
       | None ->
           let estimate = P.estimated_row_height item in
           match Tree.block_heading_tag row.block with
           | Some tag when Render.heading_has_rule tag ->
               let margins = Render.heading_top_margin tag + 8 + Render.heading_rule_bottom_padding () in
               Float.max estimate (Render.heading_line_height_px tag +. float (margins + 4))
           | _ -> estimate)
  | item -> P.estimated_row_height item

let short_title title = String.length title <= 160

(* Only defer rows whose preview can paint their content. Rich rows need
   their actual height in the virtualizer before the next scroll event. *)
let can_preview_block ~measured = function
  | P.Block {block; depth; _} ->
      let no_panel, chip_chars =
        if not (Properties_state.block_needs_area block) then true, 0
        else if block.block_db_collapsable || block.block_has_reactions then false, 0
        else match block.block_uuid with
          | Some uuid ->
              (match Properties_state.primed_area ("block:" ^ uuid) with
               | Some d when d.below = [] && d.rows = [] && d.hidden = [] ->
                   true, (List.length d.left * 6) + (List.length d.right * 8)
               | _ -> false, 0)
          | None -> false, 0 in
      let tag_chars =
        List.fold_left (fun acc t -> acc + String.length t + 3) 0 block.block_tags in
      let width = Ui_services.dom_viewport_width () in
      let line_budget =
        if width >= 1200. then 104
        else if width >= 900. then 84
        else 64 in
      let max_unmeasured = max 32 (line_budget - (depth * 5) - tag_chars - chip_chars) in
      no_panel
      && not (block.block_is_query || Render.is_query_block block)
      && block.block_heading = None
      && (measured
          || (String.length block.block_title <= max_unmeasured
              && (not (String.contains block.block_title '\n')
                  || Option.is_some (Render_inline.plain_text ~allow_newlines:true block.block_title))))
      && media_box block = None
      && Render.title_outer_kind block = Some `inline
  | Header _ | Footer _ -> false

let can_preview_journal = can_preview_block ~measured:false
let can_preview_measured = can_preview_block ~measured:true

(* Page flings render simple titles at their natural width and height.
   Controls, property panels and media need their interactive row. *)
let can_preview_page = function
  | P.Block ({block; _} as row) as item ->
      block.block_asset_type = None && block.block_display_type = None
      && block.block_bg_color = None && block.block_hl_type = None
      && block.block_ls_type <> Some "annotation" && not block.block_is_comments_area
      && block.block_ref_count = 0 && block.block_order_list = None
      && not (Properties_state.block_needs_area block || Render.is_cards_block block)
      && not (S.can_fold_title block || Str_util.contains block.block_title "{{")
      && Render.heading_level block.block_title = None
      && selection_inset row (Signal.get (S.selection_sig ())) = None
      && Option.exists (fun uuid ->
        not (S.is_selected uuid || S.title_too_long uuid block)
        && S.title_for uuid block.block_title = block.block_title) block.block_uuid
      && can_preview_measured item
  | P.Header _ | P.Footer _ -> false

(* Keep the measured gap while painting inline titles without editor controls. *)
let outline_preview ~natural ~journals ~library item height =
  let contents = match item with
    | Outliner_projection.Header section ->
        [text ~font_size:"var(--ls-page-title-size, 32px)" ~font_weight:500
           ~margin_top:2 ~margin_left:2
           ~value:section.page.page_title []]
    | Block item ->
        let b = item.block in
        let uuid = Option.value b.block_uuid ~default:"" in
        let title = b.block_title in
        let query = journals && Platform.desktop && Render.is_query_block b in
        let placeholder =
          if query then
            Views_view.query_title_el ~block_uuid:uuid
              ~title:(if String.trim title = "" then None else Some (Render.content ~self:uuid title))
          else match media_box b with
          | Some (width, height) ->
              box ~width ~height ~corner_radius:4 ~background:Render_inline.image_backdrop []
          | None ->
              let short = short_title title in
              let plain =
                if (short || Platform.desktop) && b.block_heading = None then
                  Render_inline.plain_text ~allow_newlines:true title
                else None in
              match plain with
              | Some value ->
                  let label = text ~font_size:"1rem" ~line_height:"24px"
                      ~white_space:`pre_wrap ~overflow:`hidden ~value [] in
                  if natural then
                    Ui_components.with_props
                      Ui_components.Prop.[width 0; grow 1.; min_width 0; min_height 24] label
                  else label
              | None when (Platform.desktop || short || Str_util.contains title "[[")
                          && not b.block_is_query && Render.title_outer_kind b = Some `inline ->
                  let title = Render.content ?heading:(Model.heading_level b) ~self:uuid title in
                  if natural then column ~width:0 ~grow:1. ~min_width:0 ~min_height:24 ~main:`center [title] else
                    Ui_components.with_props [Ui_components.Prop.pointer_enabled false]
                      (row ~min_height:24 ~min_width:0 ~cross:`center ~flex_wrap:`wrap [title])
              | None ->
                  box ~margin_top:8 ~width:(min 420 (String.length title * 7))
                    ~height:12 ~corner_radius:4 ~background:"hsl(var(--secondary))" [] in
        let content =
          if natural then placeholder
          else if Ui_services.env_native_block_controls () then
            row ~width:0 ~grow:1. ~min_width:0 [box ~grow:1. ~min_width:0 [placeholder]]
          else box ~grow:1. ~min_width:0 [placeholder] in
        let needs_area = uuid <> "" && Properties_state.block_needs_area b in
        let primed =
          if not needs_area then None
          else Properties_state.primed_area ("block:" ^ uuid) in
        let line =
          if not needs_area then content
          else match primed with
          | Some d when d.left = [] && d.right = [] && d.task_time = None ->
              if b.Model.block_tags = [] || Comments.is_comments_area b then content
              else
                row ~grow:1. ~gap:4 ~cross:`start ~min_width:0
                  [ content
                  ; row ~shrink:0. ~min_height:24 ~gap:4 ~cross:`center
                      [ Tree.tags_el uuid b ] ]
          | _ ->
              Lui_elements.scoped (fun ctx ->
                Tree.positioned_line ctx ~scope:item.scope ~uuid ~key:item.row_key ~extras:[] b content)
        in
        let indent = Tree.children_indent * item.depth - 20 in
        let below =
          if not Platform.desktop || uuid = "" || S.effective_collapsed ~scope:item.scope b then []
          else if query then
            [column ~margin_left:indent ~min_width:0
              (Views_view.query_settings_on_page ~page_title:None ~block_uuid:uuid
               :: List.map (Ui_components.with_props [Ui_components.Prop.padding_left 42])
                    (Option.to_list (Views_view.query_preview uuid)))]
          else match primed with
          | Some d ->
              (if d.below = [] then []
               else
                 [column ~margin_left:(indent + 42) ~margin_right:4 ~min_width:0
                   [Properties_area.block_below_pills ~scope:item.scope ~uuid]])
              @ (if not journals || (d.rows = [] && d.hidden = []) then []
                 else
                   [column ~margin_left:indent
                     [Properties_area.block_area ~scope:item.scope ~uuid
                        ~guide:(Tree.property_guide ~library ~flat:true b)]])
          | None -> [] in
        let static_guide ~top inset =
          Ui_components.with_props
            [ Ui_components.Prop.position `absolute
            ; Ui_components.Prop.inset_top top
            ; Ui_components.Prop.inset_bottom 0.
            ; Ui_components.Prop.inset_left
                (float_of_int (inset - 22) +. Tree.guide_line_left ~width:1 2.) ]
            (box ~style_class:"block-children-indent-guide" ~width:1 ~inert:true
               ~background:"var(--lx-gray-04-alpha, var(--ls-guideline-color))" []) in
        let ancestor_guides =
          List.map (fun g -> static_guide ~top:0. g.inset) (guides ~library item) in
        let child_guide =
          if S.children_of b <> [] && not (S.effective_collapsed ~scope:item.scope b) then
            let inset =
              Tree.children_indent * List.length item.ancestors
              + Tree.children_indent + Tree.guide_offset ~library b in
            let offset = Tree.heading_control_offset (Tree.block_heading_lvl b) in
            let half_height = float_of_int (Tree.bullet_height ~library b) /. 2. in
            let top =
              14. +. half_height +. float_of_int (Option.value offset ~default:0)
              +. bullet_guide_gap in
            [static_guide ~top inset]
          else [] in
        ancestor_guides @ child_guide
        @ [row ~margin_left:indent ~margin_right:(if Platform.desktop then 4 else 0)
             ~gap:4 ~cross:`start ~margin_top:2 ~min_width:0
             [Tree.preview_marker ~library ~scope:item.scope uuid b; line]] @ below
    | Footer section when section.page.page_outline_pending ->
        List.map (fun width ->
          box ~margin_top:16 ~margin_left:20 ~width ~height:12 ~corner_radius:4
            ~background:"hsl(var(--secondary))" []) [240; 320; 180]
    | Footer _ -> [] in
  let attrs = ["aria-hidden", "true"; "data-outline-preview", ""] in
  let font_family =
    Settings_state.editor_font_family ~apple:false
      (Settings_state.current_editor_font ()).ftype in
  let props = [Ui_components.Prop.font_family font_family;
               (if natural then Ui_components.Prop.padding_bottom 2 else Ui_components.Prop.overflow `hidden)] in
  let props = match item with
    | Outliner_projection.Block {ancestors; block; _}
      when ancestors <> [] || S.children_of block <> [] ->
        Ui_components.Prop.position `relative :: props
    | _ -> props in
  Ui_components.with_props props
    (if natural then box ~data_attrs:attrs contents
     else box ~height:(int_of_float (Float.round height)) ~data_attrs:attrs contents)

let journal_preview ~library = outline_preview ~natural:false ~journals:false ~library

let reference_row ~zoom_root rows : Tree.row_setup = fun ctx block_source ->
  let own signal = Signal.own_signal ctx.Lui_ui.ui_scope signal in
  let initial = Signal.get block_source in
  let zoomed, expanded = match zoom_root with
    | Some (uuid, expanded) when initial.Model.block_uuid = Some uuid -> true, expanded
    | _ -> false, Signal.state ctx.Lui_ui.ui_scheduler false in
  let count = Signal.state ctx.ui_scheduler initial.Model.block_ref_count in
  let repo = Runtime.repo () in
  let alive = ref true and generation = ref 0 in
  let load () =
    let block = Signal.get block_source in
    match block.Model.block_uuid, block.block_db_id with
    | Some uuid, Some _ when !alive && Runtime.repo () = repo ->
        incr generation;
        let token = !generation in
        queue_ref_count_request
          { request_repo = repo
          ; request_uuid = uuid
          ; request_callback = (fun value ->
            if !alive && token = !generation && Runtime.repo () = repo then
              match value with
              | Some value ->
                  if Runtime.signal_get count <> value then
                    Runtime.signal_set count value
              | None -> ())
          }
    | _ -> () in
  Option.iter (fun uuid ->
    let loads = Option.value ~default:[] (Hashtbl.find_opt rows uuid) in
    Hashtbl.replace rows uuid (load :: loads);
    Signal.on_dispose ctx.ui_scope (fun () ->
      match List.filter (( != ) load) (Hashtbl.find rows uuid) with
      | [] -> Hashtbl.remove rows uuid
      | remaining -> Hashtbl.replace rows uuid remaining))
    initial.block_uuid;
  let reference_basis =
    own (Signal.cutoff ( = ) (own (Signal.map
      (fun (block : Model.block) -> block.block_db_id, block.block_ref_count)
      block_source))) in
  ignore (Signal.own ctx.ui_scope
    (Signal.subscribe ~emit_initial:false reference_basis (fun (_, refs) ->
      incr generation;
      if Runtime.signal_get count <> refs then Runtime.signal_set count refs;
      if refs = 0 then load ())));
  Signal.on_dispose ctx.ui_scope (fun () -> alive := false);
  if initial.block_ref_count = 0 then begin
    match Option.bind initial.block_uuid
            (Views_db.Journal_refs.find (Views_db.Journal_refs.table repo)) with
    | Some (Block_count n) -> Signal.set count n
    | _ -> load ()
  end;
  let extras : Tree.row_extras =
    { right_of_block = (fun block ->
        if block.Model.block_ref_count <= 0 then None else
        Some (Tree.reference_button ~uuid:(Option.get block.block_uuid)
          ~count:block.block_ref_count ~expanded ()))
    ; below_block = (fun block ->
        if block.Model.block_ref_count <= 0 then None else
        let uuid = Option.get block.block_uuid in
        let view = if zoomed then Views_view.route_view ~virtualize:false else Views_view.view in
        Some (Tree.reference_panel ~uuid ~expanded
          (view ~kind:Views_state.KLinkedRefs ~owner:(Wire.Uuid uuid)))) } in
  let source = own (Signal.map2 (fun (block : Model.block) count ->
    if block.block_ref_count = count then block else {block with block_ref_count=count})
    block_source (Signal.value count)) in
  source, extras

(* A sidebar can mount an entire page. Subscribe once per tree and route
   invalidations to the mounted occurrences of each block. *)
let reference_rows ?zoom_root owner : Tree.row_setup =
  (* A virtual row can remount while the same zoom view stays open. *)
  let zoom_state = Option.map (fun uuid ->
    uuid, Signal.state owner.Lui_ui.ui_scheduler
      (Settings_state.config_bool "ui/auto-expand-block-refs?" ~default:true)) zoom_root in
  let rows = Hashtbl.create 64 in
  let subscription = Runtime.on_sync ~watch:(Subs_state.watch_tags ["refs"])
    (function
      | [] -> Hashtbl.iter (fun _ loads -> List.iter (fun load -> load ()) loads) rows
      | affected -> List.iter (function
          | Wire.Array [Wire.Keyword "refs"; Wire.Uuid uuid] ->
              Option.iter (List.iter (fun load -> load ())) (Hashtbl.find_opt rows uuid)
          | _ -> ()) affected) in
  Signal.on_dispose owner.Lui_ui.ui_scope (fun () -> Runtime.off_sync subscription);
  reference_row ~zoom_root:zoom_state rows

(* A guide beside long-form prose is hidden: prose reads as paragraphs,
   not as an outline. The guide belongs to prose when its owner, any block
   above that owner, or the page is long-form. *)
let prose_guide projection (row : P.block_row) guide =
  let long_form a = a.P.ancestor_block.Model.block_long_form in
  let page_long_form = match P.row_for_key projection row.header_key with
    | Some (P.Header section) -> section.page.Model.page_long_form
    | _ -> false in
  let id = guide_key guide in
  let rec above = function
    | [] -> None
    | a :: rest -> if guide_key { ancestor = a; inset = 0 } = id then Some rest else above rest in
  page_long_form || long_form guide.ancestor
  || List.exists long_form (Option.value (above row.ancestors) ~default:row.ancestors)

let block_row ~setup ~state ~library ~threading ~active_chain ~source : t =
 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  let own signal = Signal.own_signal ctx.Lui_ui.ui_scope signal in
  let source = own (Signal.cutoff P.same_row source) in
  let initial = block_of_row (Signal.get source) in
  let block_source =
    own (Signal.cutoff ( == )
      (own (Signal.map (fun row -> (block_of_row row).block) source))) in
  let indent row = Tree.children_indent * List.length (block_of_row row).ancestors in
  let inherited_selection =
    own (Signal.cutoff ( = ) (own (Signal.map2
      (fun row selection -> selection_inset (block_of_row row) selection)
      source (S.selection_sig ())))) in
  let native_controls = Ui_services.env_native_block_controls () in
  let hovered_guide = state.Outline_viewport_state.hovered_guide in
  let segment ~connector guide = Lui_elements.scoped (fun ctx ->
    let initial_guide = Signal.get guide in
    let key = guide_key initial_guide in
    let target = Some (key, initial.row_key) in
    (* Collapsing can remove the hovered row before it receives PointerLeave. *)
    let clear () =
      if Signal.get_state hovered_guide = target then Signal.set hovered_guide None in
    Signal.on_dispose ctx.ui_scope clear;
    let toggle _ =
      let ancestor = (Signal.get guide).ancestor in
      Editor_actions.toggle_open_block_children ~flat:true ~scope:ancestor.ancestor_scope
        ~persist:true ancestor.ancestor_block in
    let width (config : Plugin_protocol.bullet_threading_config) =
      if config.threading_enabled then
        max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
      else 1 in
    let color (config : Plugin_protocol.bullet_threading_config) chain guide =
      let uuid = guide.ancestor.ancestor_block.Model.block_uuid in
      if config.threading_enabled && Option.exists (fun u -> List.mem u chain) uuid then
        Option.value config.threading_color ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
      else "var(--lx-gray-04-alpha, var(--ls-guideline-color))" in
    let highlight hovered =
      if Option.exists (fun (owner, _) -> owner = key) hovered then "var(--lx-gray-10, var(--ls-primary-text-color))"
      else "transparent" in
    (* Owned by this segment's scope, which can end before the row's. *)
    let own_here signal = Signal.own_signal ctx.Lui_ui.ui_scope signal in
    let prose = own_here (Signal.map2 (fun guide (row, projection) ->
        prose_guide projection (block_of_row row) guide)
      guide (own_here (Signal.map2 (fun row projection -> row, projection)
        source state.Outline_viewport_state.projection))) in
    let color config chain guide prose =
      if prose then "transparent" else color config chain guide in
    let absolute = Ui_components.Prop.position `absolute in
    let bottom = Ui_components.Prop.inset_bottom 0. in
    (* A parent's own guide starts just below its bullet. *)
    let line_top = Ui_components.Prop.inset_top (if connector then bullet_guide_gap else 0.) in
    let line =
      Ui_components.with_props [absolute; bottom; line_top]
        (Ui_parts.float_prop Lui_protocol.InsetLeft
          ~value:(reactive (fun config -> Tree.guide_line_left ~width:(width config) 2.) threading)
          (Ui_parts.int_prop Lui_protocol.WidthValue ~value:(reactive width threading)
            (box ~key:"guide-line" ~style_class:"block-children-indent-guide"
               ~background:(reactive color threading active_chain guide prose) []))) in
    let rail =
      Ui_components.with_props
        [absolute; bottom; Ui_components.Prop.inset_top 0.; Ui_components.Prop.inset_left 0.
        ; Ui_components.Prop.z_index 1; Ui_components.Prop.cursor `pointer
        ; Ui_components.Prop.pressed_opacity 1.]
        (Ui_parts.pressable ~on_press:toggle
          (box ~key:"guide-rail" ~width:4 ~corner_radius:0 ~opacity:0.7
            ~style_class:"block-children-left-border"
            ~on_pointer_enter:(fun () -> Runtime.signal_set hovered_guide target)
            ~on_pointer_leave:(fun () -> clear (); Runtime.flush ())
            ~background:(reactive highlight (Signal.value hovered_guide))
            ~data_attrs:["data-guide-owner", P.block_identity initial_guide.ancestor.ancestor_block]
            [])) in
    (* Native stacking compares siblings, so raise the guide itself. *)
    let props = if native_controls then [Ui_components.Prop.z_index 1] else [] in
    let offset block = Tree.web_heading_offset "margin-top" (Tree.block_heading_lvl block) in
    let element =
      Ui_components.with_props (absolute :: bottom :: props)
        (Ui_parts.float_prop Lui_protocol.InsetLeft
          ~value:(reactive (fun guide -> float_of_int (guide.inset - 2)) guide)
          (if connector then
             box ~key ~width:4 ~data_attrs:(reactive offset block_source) [line; rail]
           else box ~key ~width:4 [line; rail])) in
    if connector then
      Ui_parts.float_prop Lui_protocol.InsetTop
        ~value:(reactive (fun block ->
          let offset = Tree.heading_control_offset (Tree.block_heading_lvl block) in
          let half_height = float_of_int (Tree.bullet_height ~library block) /. 2. in
          14. +. half_height +. float_of_int (Option.value offset ~default:0)) block_source)
        element
    else Ui_components.with_props [Ui_components.Prop.inset_top 0.] element) in
  let connector row =
    let {P.scope; block; _} = block_of_row row in
    { ancestor = {P.ancestor_scope = scope; ancestor_block = block}
    ; inset = indent row + Tree.children_indent + Tree.guide_offset ~library block } in
  let projected_row page_title =
    Tree.projected_block_row ~page_title ~setup ~scope:initial.scope ~library
      ~threading ~active_chain
      ~depth:(reactive (fun row -> (block_of_row row).depth) source)
      ~inherited_query:(reactive (fun row ->
        List.find_map (fun ancestor -> Tree.query_owner ancestor.P.ancestor_block)
          (block_of_row row).ancestors) source)
      ~inherited_long_form:(reactive (fun row projection ->
        let row = block_of_row row in
        let page_long_form = match P.row_for_key projection row.header_key with
          | Some (P.Header section) -> section.page.Model.page_long_form
          | _ -> false in
        page_long_form
        || List.exists (fun ancestor -> ancestor.P.ancestor_block.Model.block_long_form)
             row.ancestors) source state.Outline_viewport_state.projection)
      ~source:block_source in
  let projection = state.Outline_viewport_state.projection in
  let embed_page_title row projection =
    let row = block_of_row row in
    match P.row_for_key projection row.header_key with
    | Some (P.Header section) when row.scope <> section.scope ->
        section_page_title section.page
    | _ -> None in
  let content =
    match embed_page_title (P.Block initial) (Signal.get projection) with
    | None -> projected_row None
    | Some _ ->
        (* The same source query can also be mounted directly in the sidebar. *)
        let page_title = own (Signal.cutoff ( = )
          (own (Signal.map2 embed_page_title source projection))) in
        reactive projected_row page_title in
  (Ui_parts.int_prop Lui_protocol.PaddingLeft ~value:(reactive indent source)
  (Ui_components.with_props [Ui_components.Prop.position `relative]
    (column ~key:(P.key (P.Block initial)) ~min_width:0 ~margin_left:(-20)
      ?style_class:(if native_controls then None else Some "page-blocks-inner")
      ~data_attrs:(reactive (fun row inset ->
        let attrs = block_attrs (block_of_row row) in
        if Option.is_some inset then ("data-selected-ancestor", "") :: attrs else attrs)
        source inherited_selection)
      [ if_ ~test:(reactive Option.is_some inherited_selection)
          (Ui_components.with_props
            [ Ui_components.Prop.position `absolute
            ; Ui_components.Prop.inset_top 0.
            ; Ui_components.Prop.inset_right 0.
            ; Ui_components.Prop.inset_bottom 0. ]
            (Ui_parts.float_prop Lui_protocol.InsetLeft
              ~value:(reactive (fun inset -> float_of_int (Option.value inset ~default:0))
                inherited_selection)
              (Ui_parts.hit_transparent
                (box ~key:"selection-background" ~background:"var(--ls-block-highlight-color)" []))))
      ; Outline_viewport_state.row_occurrence state ~key:(P.key (P.Block initial))
        (keyed ~source:(reactive (fun row -> guides ~library (block_of_row row)) source)
          ~key:guide_key ~cmp:String.compare
          ~mount:(segment ~connector:false))
      ; threading_elbow ~library ~threading ~active_chain ~source
      ; if_ ~test:(reactive (fun row collapse ->
          let row = block_of_row row in
          S.children_of row.block <> []
          && match row.block.block_uuid with
             | Some uuid ->
                 not (S.effective_collapsed_in_view ~scope:row.scope
                        uuid row.block.block_default_collapsed collapse)
             | None -> not row.block.block_default_collapsed)
          source (S.collapse_sig ()))
          (Lui_elements.scoped (fun ctx ->
             segment ~connector:true (Logseq_el.own ctx (Signal.map connector source))))
      ; content ]))))

let view ~state ~library ~header ~footer ?section_minimum_height ?single_block_min_height
    ?section_body_minimum_height
    ?(padding_horizontal = 0)
    ?(on_end = fun () -> ()) () : t =
 Lui_elements.custom (fun ctx parent ->
  if section_body_minimum_height <> None && section_minimum_height = None then
    invalid_arg "Section body measurements require a section measurement root";
  let body_measurements = match state.Outline_viewport_state.native, section_body_minimum_height with
    | None, Some minimum ->
        Some (Virt_list.section_spacings ~blocks_only:true ctx ~minimum ~rows:state.rows)
    | _ -> None in
  let measurements = match state.Outline_viewport_state.native, section_minimum_height with
    | None, Some minimum ->
        let root_id =
          "main-outline-journal-measure-"
          ^ string_of_int (Outline_viewport_state.fresh_presentation_id ())
        in
        Some (root_id, Virt_list.section_spacings ctx ~minimum ~rows:state.rows)
    | _ -> None in
  let root = Lui_elements.mount ctx ?parent (column ~key:"main-outline"
      ?accessibility_identifier:(Option.map fst measurements)
      ~min_width:0
      ~padding_horizontal
      ~style_class:"blocks-list-wrap" ~data_attrs:["data-level", "0"] []) in
  Outline_viewport_state.register_rows ctx state root;
  (* threading config and the active thread chain are view-level inputs:
     rows subscribe read-only, so their disposal never tears down the
     shared chain computation underneath a sibling still observing it *)
  let own signal = Signal.own_signal ctx.Lui_ui.ui_scope signal in
  (* ownership ties lifetime: wrapping a shared input signal in [own] would
     dispose it with this view — the cutoff/map2 computations are the fresh
     nodes this view owns, their inputs stay shared *)
  let threading =
    own (Signal.cutoff (fun (a : Plugin_protocol.bullet_threading_config) b ->
      a = b) (Plugin_host.bullet_threading_value ctx.Lui_ui.ui_scheduler)) in
  let raw_active_chain =
    own (Signal.map2 (fun projection editing ->
      let chain = threading_active_chain projection editing in
      (* write-through into the scheduler-shared cell: nested rendering
         paths observe that stable cell, not this view-local computation *)
      let chain_state = Tree.threading_chain_state ctx.Lui_ui.ui_scheduler in
      if Runtime.signal_get chain_state <> chain then Runtime.signal_set chain_state chain;
      chain)
      state.Outline_viewport_state.projection (S.editing_target_sig ())) in
  let active_chain =
    own (Signal.cutoff (fun a b -> a = b)
      (own (Signal.map2 (fun (config : Plugin_protocol.bullet_threading_config) chain ->
        if config.threading_enabled then chain else [])
        threading raw_active_chain))) in
  (* A page with just one block can enforce the minimum in layout.
     Measuring its expanded query and adjusting the footer on a later
     frame makes linked references jump twice. *)
  let block_minimum = match single_block_min_height, state.native with
    | Some height, None ->
        Some (own (Signal.cutoff Int.equal (own (Signal.map (function
          | [P.Header _; P.Block _; P.Footer _] -> height
          | _ -> 0) (Lazy.force state.rows)))))
    | _ -> None in
  let journals = Option.is_some section_minimum_height in
  let zoom_root = match (Signal.get state.projection).sections with
    | [section] -> P.zoom_root section.section.page
    | _ -> None in
  let setup = reference_rows ?zoom_root ctx in
  let mount ?measured source =
    let initial = Signal.get source in
    let content = match initial with
    | P.Block row ->
        let block = block_row ~setup ~state ~library ~threading ~active_chain ~source in
        let block = match block_minimum with
          | Some minimum -> Ui_parts.int_prop Lui_protocol.MinHeight ~value_signal:minimum block
          | None -> block in
        (match row.block.Model.block_uuid with
         (* The page marker and crop are already on the annotation. A plain
            journal preview would briefly replace them with just the date. *)
         | Some _ when state.native_windowed && row.block.block_ls_type = Some "annotation" ->
             block
         | Some uuid when journals && not (Properties_state.block_needs_area row.block) ->
             if not (Properties_state.block_area_fresh uuid) then
               Properties_state.prime_empty_block_areas [uuid];
             block
         | Some uuid when (journals || state.native_windowed) && Properties_state.block_needs_area row.block
                          && not (Properties_state.block_area_primed uuid) ->
             Lui_elements.scoped (fun ctx ->
               (* The preview and the interactive row share one property request,
                  including when a fling settles before the reply arrives. *)
               let area = Properties_area.block_data ctx uuid in
               let ready = Signal.state ctx.Lui_ui.ui_scheduler (Option.is_none area.a_initial_load) in
               Option.iter (fun load ->
                 ignore (Js.Promise.then_ (fun () ->
                   if Ui_effect.alive ctx.Lui_ui.ui_scope then Runtime.signal_set ready true;
                   Js.Promise.resolve ()) load)) area.a_initial_load;
               let pending = Logseq_el.own ctx (Signal.map not (Signal.value ready)) in
               column [
                 if_ ~test:pending
                   (journal_preview ~library initial
                      (match measured with Some height -> height | None -> row_height initial));
                 if_ ~test:(Signal.value ready) block ] )
         | _ -> block)
    | P.Header _ -> header ~source:(reactive section_of_row source)
    | P.Footer section ->
        footer ~source:(reactive section_of_row source)
          ~body_spacing:(Option.map (fun measured ->
            measured.Virt_list.spacing_for (P.key (P.Header section))) body_measurements)
          ~spacing:(Option.map
            (fun (_, section_measurements) ->
              section_measurements.Virt_list.spacing_for
                (P.key (P.Header section)))
            measurements) in
    match initial with
    | P.Block _ -> content
    | P.Header section | P.Footer section ->
        column ~key:(P.key initial) ~min_width:0
        ~data_attrs:[ "data-projection-key", P.key initial
                    ; "data-projection-section", P.key (P.Header section) ]
        [Outline_viewport_state.row_occurrence state ~key:(P.key initial) content] in
  (* Unmeasured rows price the window arithmetic: multi-line block
     content (quotes, code fences, tables) renders several times
     taller than a text row, so a flat estimate places the preload
     window far above where the visible rows actually are — the
     rows on screen stay inside gaps and the page shows blank
     sections. Pricing each row by its source line count keeps the
     gap geometry close to the measured truth. *)
  let estimate_height = function
    | P.Footer section when journals -> Outline_motion.journal_footer_height section
    | row -> row_height row in
  let journal_height item =
    let height = estimate_height item in
    match item with
    | P.Block {block=({block_uuid=Some uuid; _} as block); scope; _}
        when Properties_state.block_needs_area block
             && not (S.effective_collapsed ~scope block) ->
        let height =
          if Render.is_query_block block then
            match Views_view.query_table_height uuid with
            | Some table -> 32. +. float table
            | None -> height
          else height in
        (match Properties_state.primed_area ("block:" ^ uuid) with
         | Some area -> height +. float (Properties_state.block_properties_height area)
         | None -> height)
    | P.Block {block; _} when String.contains block.block_title '\n' && can_preview_journal item ->
        4. +. 24. *. float (List.length (String.split_on_char '\n' block.block_title))
    | _ -> height in
  let list = match state.Outline_viewport_state.native with
  | Some native ->
      (Lui_elements.custom (fun context parent ->
      let mounted_node = ref None in
      let node = Lui_elements.mount context ?parent (virtual_list ~key:"main-outline-list" ~viewport:native.source ~item_extent:32.
        ~scroll_target_signal:state.scroll_target ~track_visible_range:true
        ~scroll_token_signal:(Signal.value state.scroll_token)
        ~on_scroll_completed:(fun {token; outcome} ->
          let node = Lui_runtime.canonical_node context.Lui_ui.ui_application (Option.get !mounted_node) in
          let event = Lui_protocol.ScrollCompleted (node, token, outcome) in
          Issued_reveal.scroll_completed native.navigation event;
          Issued_reveal.scroll_completed native.editing event;
          Signal.set state.scroll_completed (Some (token, outcome)))
        ~on_visible_range:(function
          | Range {last; _}
            when Signal.get state.row_count > 0 && last >= Signal.get state.row_count - 1 -> on_end ()
          | _ -> ())
        [ virtual_rows ~source:(Lazy.force state.rows) ~key:P.key ~scroll_key:P.key
            ~cmp:String.compare ~mount () ]) in
      mounted_node := Some node;
      node))
  | None when state.native_windowed ->
      let active = Logseq_el.own ctx (Signal.cutoff ( = )
        (Logseq_el.own ctx (Signal.map (function "" -> None | key -> Some key)
          state.editing_target))) in
      let estimate_block_height = P.estimated_block_height in
      Lazy_children.main_rows ?can_preview_journal:(if journals then Some can_preview_journal else None)
        ?can_preview_measured:(if journals then Some can_preview_measured else None)
        ?can_preview_page:(if journals then None else Some can_preview_page)
        ~preview:(outline_preview ~natural:(not journals) ~journals ~library)
        ~mount:(fun ~measured -> mount ?measured) ~active_key:active
        ~estimate_height:(if journals then journal_height else estimate_height) ~estimate_block_height
        ~on_scroll_target:(Outline_viewport_state.register_scroll_target state)
        ~on_window_target:(Outline_viewport_state.register_window_target state)
        ~on_end:(fun () -> if Signal.get state.row_count > 0 then on_end ()) state.projection
  | None ->
      (* Journals append sections indefinitely. Start with the windowed
         renderer so crossing the page threshold never remounts the feed. *)
      let windowed count =
        if journals then Virt_list.enabled_min ~virtualize:true ~min:1 count
        else Virt_list.enabled ~virtualize:true count in
      let eager_rows : t = Lui_elements.scoped (fun rows_ctx ->
        Option.iter
          (fun (root_id, section_measurements) ->
            section_measurements.Virt_list.observe_eager rows_ctx ~root_id;
            Option.iter (fun measured -> measured.Virt_list.observe_eager rows_ctx ~root_id)
              body_measurements)
          measurements;
        (keyed ~source:(Lazy.force state.rows) ~key:P.key ~cmp:String.compare ~mount))
      in
      reactive ~equal:(fun a b -> windowed a = windowed b)
        (fun count ->
          if windowed count then
            Virt_list.rows_sig ~key:P.key ~cmp:String.compare ~mount
              ?preview:(if journals then
                Some ((journal_preview ~library, can_preview_journal), state.editing_target)
                else None)
              ?overscan:(if journals then Some 2 else None)
              ?on_projection_measure:
                (Option.map (fun (_, section_measurements) ->
                   fun key section kind height ->
                     section_measurements.Virt_list.on_row_measure key section kind height;
                     Option.iter (fun measured ->
                       measured.Virt_list.on_row_measure key section kind height) body_measurements)
                   measurements)
              ?on_projection_width:
                (Option.map (fun (_, section_measurements) ->
                   fun width ->
                     section_measurements.Virt_list.on_width_change width;
                     Option.iter (fun measured -> measured.Virt_list.on_width_change width) body_measurements)
                   measurements)
              ~estimate_size:(if journals then journal_height else estimate_height)
              ~on_end (Lazy.force state.rows)
          else eager_rows)
        state.row_count
  in
  ignore (Lui_elements.mount ctx ~parent:root list);
  root)
