open Lui_elements

module P = Outliner_projection
module S = Editor_state

type guide = { ancestor : P.ancestor; inset : int }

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

let section_page_title route (page : Model.page) =
  match route with
  | Model.Block_zoom uuid ->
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
                 | Wire.Uuid uuid, Wire.Int count -> Hashtbl.replace counts uuid count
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

let block_row ~state ~library ~threading ~active_chain ~source : t =
 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  let own signal = Signal.own_signal ctx.Lui_ui.ui_scope signal in
  let source = own (Signal.cutoff P.same_row source) in
  let initial = block_of_row (Signal.get source) in
  let block_source =
    own (Signal.cutoff ( == )
      (own (Signal.map (fun row -> (block_of_row row).block) source))) in
  let expanded = Signal.state ctx.Lui_ui.ui_scheduler false in
  let count = Signal.state ctx.ui_scheduler initial.block.Model.block_ref_count in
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
  let subscription = Runtime.on_sync
    ~watch:{Subs_state.w_all=false; w_tags=[];
      w_keys=(match initial.block.block_uuid with
        | Some uuid -> [Subs_state.watch_key_uuid "refs" uuid] | None -> [])}
    (fun _ -> load ()) in
  let reference_basis =
    own (Signal.cutoff ( = ) (own (Signal.map
      (fun (block : Model.block) -> block.block_db_id, block.block_ref_count)
      block_source))) in
  ignore (Signal.own ctx.ui_scope
    (Signal.subscribe ~emit_initial:false reference_basis (fun (_, refs) ->
      incr generation;
      if Runtime.signal_get count <> refs then Runtime.signal_set count refs;
      if refs = 0 then load ())));
  Signal.on_dispose ctx.ui_scope (fun () -> alive := false; Runtime.off_sync subscription);
  if initial.block.block_ref_count = 0 then load ();
  let extras : Tree.row_extras =
    { right_of_block = (fun block ->
        if block.Model.block_ref_count <= 0 then None else
        let uuid = Option.get block.block_uuid in
        let activate shift =
          if shift then Sidebar_state.open_block_references
              (Sidebar_state.ensure (Option.get !Runtime.model_source)) uuid
          else (Signal.set expanded (not (Runtime.signal_get expanded)); Runtime.flush ()) in
        Some (Ui_components.with_props
          [Ui_components.Prop.opacity 0.7; Ui_components.Prop.hover_opacity 1.]
          (button ~text:"" ~key:("reference-count-" ^ uuid) ~variant:`ghost ~size:`sm
            ~style_class:"block-refs-count"
            ~label:(I18n.t "block/open-block-references")
            ~tooltip:(I18n.t "block/open-block-references")
            ~width:20 ~height:20 ~padding_horizontal:4 ~padding_vertical:0
            ~on_press_detail:(fun detail -> activate (detail.Lui_protocol.modifiers land 2 <> 0))
            [text ~font_size:"14px" ~value:(string_of_int block.block_ref_count) []])))
    ; below_block = (fun block ->
        if block.Model.block_ref_count <= 0 then None else
        let uuid = Option.get block.block_uuid in
        Some (if_ ~test:(Signal.value expanded)
          (column ~margin_left:42 ~margin_vertical:8 ~padding_horizontal:16 ~padding_vertical:8
            ~border_width:1 ~border_color:"hsl(var(--border))" ~corner_radius:4
            [Views_view.view ~kind:Views_state.KLinkedRefs ~owner:(Wire.Uuid uuid)]))) } in
  let indent row = Tree.children_indent * List.length (block_of_row row).ancestors in
  let inherited_selection =
    own (Signal.cutoff ( = ) (own (Signal.map2
      (fun row selection -> selection_inset (block_of_row row) selection)
      source (S.selection_sig ())))) in
  let native_controls = Ui_services.env_native_block_controls () in
  let guide_props =
    [ Ui_components.Prop.position `absolute
    ; Ui_components.Prop.inset_top 0.
    ; Ui_components.Prop.inset_bottom 0. ]
  in
  let rail_props =
    Ui_components.Prop.inset_left 0. :: guide_props
    @ (if native_controls then Tree.native_collapse_rail_props
       else [Ui_components.Prop.z_index 1])
  in
  (* Native stacking compares siblings. Raise the guide because the rail
     overlaps the nested block's left edge. *)
  let guide_props =
    if native_controls then Ui_components.Prop.z_index 1 :: guide_props
    else guide_props
  in
  let rail_radius = if native_controls then Some 2 else None in
  let projected_row page_title =
    Tree.projected_block_row ~page_title ~extras ~scope:initial.scope ~library
      ~threading ~active_chain
      ~depth:(reactive (fun row -> (block_of_row row).depth) source)
      ~inherited_query:(reactive (fun row ->
        List.find_map (fun ancestor -> Tree.query_owner ancestor.P.ancestor_block)
          (block_of_row row).ancestors) source)
      ~source:(reactive (fun (block : Model.block) count ->
        if block.block_ref_count = count then block
        else {block with block_ref_count=count})
        block_source (Signal.value count)) in
  let route = (Signal.get state.Outline_viewport_state.model).Model.route in
  let projection = state.Outline_viewport_state.projection in
  let embed_page_title row projection =
    let row = block_of_row row in
    match P.row_for_key projection row.header_key with
    | Some (P.Header section) when row.scope <> section.scope ->
        section_page_title route section.page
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
      ~style_class:"page-blocks-inner"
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
          ~mount:(fun guide ->
            Ui_components.with_props guide_props
              (Ui_parts.float_prop Lui_protocol.InsetLeft
                ~value:(reactive (fun guide -> float_of_int (guide.inset - 2)) guide)
                (box ~key:(guide_key (Signal.get guide)) ~width:4
                  (* Keep the line outside the translucent hover and click rail. *)
                  [ Ui_components.with_props
                      [ Ui_components.Prop.position `absolute
                      ; Ui_components.Prop.inset_top 0.
                      ; Ui_components.Prop.inset_bottom 0. ]
                      (Ui_parts.float_prop Lui_protocol.InsetLeft
                        ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                          (* center the line on the bullet centerline: the box
                             starts at inset - 2, so the inner offset is
                             2 - width/2 — a fixed 1.5 was only right for 1px
                             lines and drifted as threading widened them *)
                          let width = if config.threading_enabled then
                              max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
                            else 1 in
                          2. -. float_of_int width /. 2.) threading)
                        (Ui_parts.int_prop Lui_protocol.WidthValue
                          ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                            if config.threading_enabled then
                              max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
                            else 1) threading)
                          (Ui_parts.string_prop Lui_protocol.BackgroundValue
                            ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) chain guide ->
                              let ancestor_uuid = guide.ancestor.ancestor_block.Model.block_uuid in
                              let active = config.threading_enabled
                                && (match ancestor_uuid with Some u -> List.mem u chain | None -> false) in
                              if active then
                                Option.value config.threading_color
                                  ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
                              else "var(--lx-gray-04-alpha, var(--ls-guideline-color))")
                              threading active_chain guide)
                            (box ~key:"guide-line" ~width:1
                              ~style_class:"block-children-indent-guide"
                              ~background:"var(--lx-gray-04-alpha, var(--ls-guideline-color))" []))))
                  ; Ui_components.with_props rail_props
                      (box ~key:"guide-rail" ~width:4 ?corner_radius:rail_radius
                        ~style_class:"block-children-left-border"
                        ~data_attrs:(reactive (fun guide ->
                          ("data-cid", guide.ancestor.ancestor_scope) ::
                          (match guide.ancestor.ancestor_block.Model.block_uuid with
                           | Some uuid -> ["data-blockid", uuid]
                           | None -> [])) guide)
                        []) ]))))
      ; (* threading elbow: the horizontal connector from the parent guide
           line into this row's bullet — the vertical half of the original
           plugin's rounded elbow coincides with the guide line itself in
           the flat projection. Row-local like the guides, reactive to the
           same threading inputs. *)
        (let depth = List.length initial.ancestors in
         if depth = 0 then spacer ~key:"elbow-none" []
         else
           Ui_components.with_props
             [ Ui_components.Prop.position `absolute
             ; Ui_components.Prop.inset_top 13. ]
             (Ui_parts.float_prop Lui_protocol.InsetLeft
               ~value:(reactive (fun row ->
                 let guides = guides ~library (block_of_row row) in
                 match List.rev guides with
                 | innermost :: _ -> float_of_int innermost.inset
                 | [] -> 0.) source)
               (Ui_parts.int_prop Lui_protocol.WidthValue
                 ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) row ->
                   if config.threading_enabled && List.length (block_of_row row).ancestors > 0
                   then Tree.children_indent - 2
                   else 0) threading source)
                 (Ui_parts.int_prop Lui_protocol.HeightValue
                   ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                     if config.threading_enabled then
                       max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
                     else 1) threading)
                   (Ui_parts.string_prop Lui_protocol.BackgroundValue
                     ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) chain row ->
                       (* the original lights a child's elbow when the child
                          itself is focus-within — the row's own membership in
                          the active chain, not its parent's: siblings of the
                          focused block share the parent but keep gray elbows *)
                       let own_uuid = (block_of_row row).block.Model.block_uuid in
                       let active = config.threading_enabled
                         && (match own_uuid with Some u -> List.mem u chain | None -> false) in
                       (* the original only DRAWS the elbow on the active path —
                          inactive rows show the bare vertical guide and no
                          horizontal connector at all *)
                       if active then
                         Option.value config.threading_color
                           ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
                       else "transparent")
                       threading active_chain source)
                     (box ~key:"threading-elbow" ~width:0 ~height:1
                       ~background:"var(--lx-gray-04-alpha, var(--ls-guideline-color))" []))))))
      ; (* rounded corner joint: the original draws the elbow as one element
           with border-bottom-left-radius. LUI borders are uniform, so the
           quarter arc is a full ring clipped by an overflow-hidden container:
           the ring's center sits at the container's top-right corner, leaving
           exactly the lower-left quarter — vertical in, horizontal out *)
        (let depth = List.length initial.ancestors in
         if depth = 0 then spacer ~key:"elbow-corner-none" []
         else
           let radius = 10. in
           let ring =
             box ~key:"threading-elbow-ring"
               ~width:(int_of_float (2. *. radius)) ~height:(int_of_float (2. *. radius))
               ~corner_radius:(int_of_float radius)
               ~border_width:1
               ~border_color:"var(--lx-gray-04-alpha, var(--ls-guideline-color))"
               []
           in
           let positioned_ring =
             Ui_components.with_props
               [ Ui_components.Prop.position `absolute
               ; Ui_components.Prop.inset_top (-. radius) ]
               ring
           in
           let width_ring =
             Ui_parts.int_prop Lui_protocol.BorderWidth
               ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                 if config.threading_enabled then
                   max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
                 else 0) threading)
               positioned_ring
           in
           let colored_ring =
             Ui_parts.string_prop Lui_protocol.BorderColorValue
               ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) chain row ->
                 let own_uuid = (block_of_row row).block.Model.block_uuid in
                 let active = config.threading_enabled
                   && (match own_uuid with Some u -> List.mem u chain | None -> false) in
                 if active then
                   Option.value config.threading_color
                     ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
                 else "transparent")
                 threading active_chain source)
               width_ring
           in
           let clip =
             Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
               (box ~key:"threading-elbow-corner"
                 ~width:(int_of_float radius) ~height:(int_of_float radius)
                 [ colored_ring ])
           in
           let sized =
             Ui_parts.int_prop Lui_protocol.HeightValue
               ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                 if config.threading_enabled then int_of_float radius else 0) threading)
               (Ui_parts.int_prop Lui_protocol.WidthValue
                 ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) row ->
                   if config.threading_enabled && List.length (block_of_row row).ancestors > 0
                   then int_of_float radius else 0) threading source)
                 clip)
           in
           let placed =
             Ui_parts.float_prop Lui_protocol.InsetLeft
               ~value:(reactive (fun row ->
                 let guides = guides ~library (block_of_row row) in
                 match List.rev guides with
                 | innermost :: _ -> float_of_int innermost.inset
                 | [] -> 0.) source)
               sized
           in
           let topped =
             Ui_parts.float_prop Lui_protocol.InsetTop
               ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                 if config.threading_enabled then
                   13. -. radius +. (Option.value config.threading_width ~default:1.) /. 2.
                 else 0.) threading)
               placed
           in
           Ui_components.with_props
             [ Ui_components.Prop.position `absolute ]
             topped)
      ; (* parent-child connector: child rows paint their ancestor guides only
           within their own row height — without this segment the line breaks
           between the parent bullet bottom and the first child row top *)
        (let depth = List.length initial.ancestors in
         let own_uuid = initial.block.Model.block_uuid in
         if_ ~test:(reactive (fun row collapse ->
             let row = block_of_row row in
             S.children_of row.block <> []
             && match row.block.block_uuid with
                | Some uuid ->
                    not (S.effective_collapsed_in_view ~scope:row.scope
                           uuid row.block.block_default_collapsed collapse)
                | None -> not row.block.block_default_collapsed)
             source (S.collapse_sig ()))
           (Ui_components.with_props
             [ Ui_components.Prop.position `absolute
             (* starts around the bullet centerline like the original —
                10px poked out above the ring, 16px started below it *)
             ; Ui_components.Prop.inset_top 13.
             ; Ui_components.Prop.inset_bottom 0. ]
             (Ui_parts.float_prop Lui_protocol.InsetLeft
               ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) row ->
                 (* where this row's children will paint their innermost guide:
                    one more indent level plus this block's own guide offset,
                    then the width-aware centering the guide lines use *)
                 let width = if config.threading_enabled then
                     max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
                   else 1 in
                 float_of_int (Tree.children_indent * (depth + 1) + Tree.guide_offset ~library (block_of_row row).block - 2)
                 +. 2. -. float_of_int width /. 2.) threading source)
               (Ui_parts.int_prop Lui_protocol.WidthValue
                 ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                   if config.threading_enabled then
                     max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
                   else 1) threading)
                 (Ui_parts.string_prop Lui_protocol.BackgroundValue
                   ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) chain ->
                     let active = config.threading_enabled
                       && (match own_uuid with Some u -> List.mem u chain | None -> false) in
                     if active then
                       Option.value config.threading_color
                         ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
                     else "var(--lx-gray-04-alpha, var(--ls-guideline-color))")
                     threading active_chain)
                   (box ~key:"parent-child-connector" ~width:1
                     ~background:"var(--lx-gray-04-alpha, var(--ls-guideline-color))" []))))))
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
  let mount source =
    let initial = Signal.get source in
    let content = match initial with
    | P.Block row ->
        let block = block_row ~state ~library ~threading ~active_chain ~source in
        let block = match block_minimum with
          | Some minimum -> Ui_parts.int_prop Lui_protocol.MinHeight ~value_signal:minimum block
          | None -> block in
        (match row.block.Model.block_uuid with
         | Some uuid when state.native_windowed && Properties_state.block_needs_area row.block
                          && not (Properties_state.block_area_primed uuid) ->
             Lui_elements.scoped (fun ctx ->
               let ready = Signal.state ctx.Lui_ui.ui_scheduler false in
               Outline_viewport_state.after_attachment ctx (fun () ->
                 if Properties_state.block_area_primed uuid then Runtime.signal_set ready true
                 else ignore (Js.Promise.then_ (fun () ->
                   if Ui_effect.alive ctx.Lui_ui.ui_scope then Runtime.signal_set ready true;
                   Js.Promise.resolve ()) (Properties_state.await_block_area uuid)));
               let pending = Logseq_el.own ctx (Signal.map not (Signal.value ready)) in
               column [
                 if_ ~test:pending
                   (spacer ~min_height:(int_of_float (Float.round (P.estimated_row_height initial))) []);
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
      (* Unmeasured rows price the window arithmetic: multi-line block
         content (quotes, code fences, tables) renders several times
         taller than a text row, so a flat estimate places the preload
         window far above where the visible rows actually are — the
         rows on screen stay inside gaps and the page shows blank
         sections. Pricing each row by its source line count keeps the
         gap geometry close to the measured truth. *)
      let estimate_height = function
        | P.Footer _ when Option.is_some section_minimum_height -> 200.
        | row -> P.estimated_row_height row in
      Lazy_children.main_rows ~mount ~active_key:active ~estimate_height ~estimate_block_height
        ~on_scroll_target:(Outline_viewport_state.register_scroll_target state)
        ~on_window_target:(Outline_viewport_state.register_window_target state)
        ~on_end:(fun () -> if Signal.get state.row_count > 0 then on_end ()) state.projection
  | None ->
      let windowed count = Virt_list.enabled ~virtualize:true count in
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
              ~estimate_size:(fun _ -> 32.) ~on_end (Lazy.force state.rows)
          else eager_rows)
        state.row_count
  in
  ignore (Lui_elements.mount ctx ~parent:root list);
  root)
