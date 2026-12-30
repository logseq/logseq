(* Offscreen page/block PNG export: re-layout the retained store at the
   target's live width with virtualization disabled (every virtual-list
   viewport covers the full content extent), paint the whole tree into a
   fresh scene, rasterize the CPU renderer and crop the target rect.
   This uses fresh-layout export semantics — export dimensions, zero
   scroll, full content height — instead of cropping
   the window, which would clip scrolled-off content. *)

type env = {
  store : unit -> Lui_store.t;
  scale : unit -> float;
  images : Host_images.t;
  live_rect : int -> Lui_scene.rect option;
}

let find_main_content store =
  let found = ref 0 in
  Lui_store.iter_preorder store (fun id ->
      if !found = 0 then
        match Lui_store.string_prop store id "key" with
        | Some "main-content" -> found := id
        | _ -> (
            match Lui_store.string_prop store id "accessibility-identifier" with
            | Some "main-content-container" -> found := id
            | _ -> ()));
  if !found = 0 then None else Some !found

let node_has_class store id wanted =
  match Lui_store.string_prop store id "style-class" with
  | None -> false
  | Some classes -> List.mem wanted (String.split_on_char ' ' classes)

(* A portable plugin surface carries the deterministic accessibility
   identifier sbi-plugin-<plugin>/<surface>. The positional key with the
   same text is reload-only reconciliation metadata and never reaches the
   retained store, so it cannot be used to find the mounted surface.
   The canvas child is the exportable content: returning it deliberately
   excludes panel chrome and overlay controls from the image. *)
let find_plugin_surface_canvas store plugin surface_key =
  let wanted_identifier = "sbi-plugin-" ^ plugin ^ "/" ^ surface_key in
  let surface = ref 0 in
  Lui_store.iter_preorder store (fun id ->
      if !surface = 0 then
        match Lui_store.string_prop store id "accessibility-identifier" with
        | Some identifier when identifier = wanted_identifier -> surface := id
        | _ -> ());
  if !surface = 0 then None
  else begin
    let canvas = ref 0 in
    Lui_store.iter_preorder ~root:!surface store (fun id ->
        if !canvas = 0 && node_has_class store id "plugin-canvas" then canvas := id);
    if !canvas = 0 then None
    else begin
      (* Neither the independent PNG layout nor the SVG serializer has
         the live placement of a measured column inside this canvas. *)
      let measured = ref false in
      Lui_store.iter_preorder ~root:!canvas store (fun id ->
        if Option.is_some (Lui_query.data_attr store id "data-plugin-layout") then measured := true);
      if !measured then None else Some !canvas
    end
  end

let data_attr store id name =
  match Lui_store.string_prop store id "data-attrs" with
  | Some raw -> (
      match List.assoc_opt name (Lui_protocol.data_attrs_decode raw) with
      | Some v when v <> "" -> Some v
      | _ -> None)
  | None -> None

let int_data_attr store id name =
  match data_attr store id name with
  | Some v -> int_of_string_opt v
  | None -> None

let is_block_row_node store id = node_has_class store id "ls-block"

type target_scope = {
  target_nodes : (int, unit) Hashtbl.t;
  row_nodes : int list;
}

(* Projected native rows are siblings rather than descendants of their
   parent row, but they remain a preorder forest: once the next row at the
   root's depth or above appears, the root subtree has ended. Embeds use a
   different projection owner while retaining the same projection section
   and global visual depth, so the section is the boundary that keeps rows
   from another outliner out without stopping at embedded rows. *)
let projection_attr store id name =
  let rec climb current =
    match data_attr store current "data-projection-key" with
    | Some _ -> data_attr store current name
    | None -> (
        match Lui_store.parent store current with
        | Some parent -> climb parent
        | None -> None)
  in
  climb id

let projection_section store id = projection_attr store id "data-projection-section"
let projection_owner store id = projection_attr store id "data-projection-owner"

let scope_for_block_target store node_id : target_scope =
  let target_nodes = Hashtbl.create 128 in
  let rows = Hashtbl.create 32 in
  let add_subtree root =
    Lui_store.iter_preorder ~root store (fun id ->
        Hashtbl.replace target_nodes id ();
        if is_block_row_node store id then Hashtbl.replace rows id ())
  in
  add_subtree node_id;
  (match int_data_attr store node_id "data-level", projection_section store node_id with
   | Some root_level, Some root_section ->
       let after_target = ref false in
       let stopped = ref false in
       Lui_store.iter_preorder store (fun id ->
           if id = node_id then after_target := true
           else if !after_target && not !stopped then
             (* Rows inside the target subtree (embeds, reference panels)
                must not terminate the scan before projected sibling rows. *)
             if not (Hashtbl.mem target_nodes id) && is_block_row_node store id then
               match projection_section store id with
               | Some section when section = root_section -> (
                   match int_data_attr store id "data-level" with
                   | Some level when level > root_level -> add_subtree id
                   | Some _ -> stopped := true
                   | None -> ())
               | _ -> stopped := true)
   | _ -> ());
  let ordered = ref [] in
  Lui_store.iter_preorder store (fun id ->
      if Hashtbl.mem rows id then ordered := id :: !ordered);
  { target_nodes; row_nodes = List.rev !ordered }

let scoped_bottom scope ~exclude rect_of =
  let bottom = ref 0. in
  Hashtbl.iter
    (fun id () ->
      if id <> exclude then
        match rect_of id with
        | Some r ->
            let b = r.Lui_scene.y +. r.Lui_scene.h in
            if b > !bottom then bottom := b
        | None -> ())
    scope.target_nodes;
  !bottom

let find_block_node store uuid =
  let matches id =
    (match Lui_store.prop store id "block-id" with
     | Some (Lui_protocol.StringValue v) -> v = uuid
     | _ -> false)
    ||
    (match data_attr store id "data-blockid" with
     | Some v -> v = uuid
     | None -> false)
    ||
    (match Lui_store.string_prop store id "block-id" with
     | Some v -> v = uuid
     | None -> false)
  in
  let first = ref 0 in
  let preferred = ref 0 in
  Lui_store.iter_preorder store (fun id ->
      if !preferred = 0 && matches id then begin
        if !first = 0 then first := id;
        let embedded =
          match projection_owner store id with
          | Some owner -> String.starts_with ~prefix:"embed:" owner
          | None -> false
        in
        if not embedded then preferred := id
      end);
  let found = if !preferred <> 0 then !preferred else !first in
  if found = 0 then None else Some found

let render (env : env) ~(target : [ `Page | `Block of string | `Plugin_surface of string * string ]) ~transparent
    () : (string * int * int) option =
  let store = env.store () in
  let node_id =
    match target with
    | `Page -> find_main_content store
    | `Block uuid -> find_block_node store uuid
    | `Plugin_surface (plugin, surface_key) -> find_plugin_surface_canvas store plugin surface_key
  in
  match node_id with
  | None -> None
  | Some node_id -> (
      let block_scope =
        match target with
        | `Block _ -> Some (scope_for_block_target store node_id)
        | `Page | `Plugin_surface _ -> None
      in
      match env.live_rect node_id with
      | None -> None
      | Some live ->
        (* export resolution is logical px regardless of the window scale *)
        let scale = 1. in
        let logical_w = live.Lui_scene.w /. env.scale () in
        if logical_w < 1. then None
        else begin
          let width = logical_w in
          let height = 100000. in
          let engine = Lui_layout.create () in
          let scene_cell = ref None in
          let text_engine =
            Text_engine.create
              ~scene:(fun () -> Option.get !scene_cell)
              ~scale:(fun () -> scale)
              ~store:(fun () -> store)
          in
          let measure id text w _h =
            Some (Text_engine.measure_text ~width:w text_engine id text)
          in
          Lui_layout.sync ~scale ~measure
            ~vport:(fun _ -> Some (0., height))
            ~width ~height engine store;
          let rect_of id =
            match Lui_layout.rect engine id with
            | Some r -> r
            | None -> Lui_scene.rect 0. 0. 0. 0.
          in
          let target_r =
            match Lui_layout.rect engine node_id with
            | Some r -> r
            | None -> Lui_scene.rect 0. 0. 0. 0.
          in
          if target_r.Lui_scene.w < 1. || target_r.Lui_scene.h < 1. then None
          else begin
            (* The live cache may not have loaded retained offscreen
               images. Preload the target subtree in an export-scoped
               cache so their dimensions are available to layout. *)
            let export_images =
              let executor job =
                try Lui_resource.executor_domain job with
                | Failure _ ->
                    (* Domain exhaustion must not abort the export after some
                       images have already started. Fall back to the old
                       synchronous behavior for the remaining job. *)
                    job ()
              in
              Host_images.create ~executor ~visible:(fun _ -> true) ~defer_webp:true
                ~on_change:(fun _ -> ()) ()
            in
            Fun.protect ~finally:(fun () -> Host_images.dispose export_images) @@ fun () ->
            (* prefer freshly preloaded bitmaps, fall back to whatever the
               live page already decoded — offline exports keep images that
               are on screen but no longer fetchable *)
            let export_image_of id =
              match Host_images.image_of export_images id with
              | Some _ as hit -> hit
              | None -> Host_images.image_of env.images id
            in
            (match block_scope with
             | Some scope ->
                 Hashtbl.iter
                   (fun id () ->
                     if Lui_store.kind store id = "image" then
                       Host_images.sync_image_node export_images store id)
                   scope.target_nodes
             | None -> Host_images.sync_subtree export_images store node_id);
            let deadline = Unix.gettimeofday () +. 10. in
            while Host_images.loading_count export_images > 0
                  && Unix.gettimeofday () < deadline do
              Host_images.pump export_images;
              Unix.sleepf 0.01
            done;
            (* intrinsic bitmap sizes only exist after decoding — re-run
               layout so unsized images take their real dimensions instead
               of the alt-text placeholder box *)
            let image_measure id =
              Option.map
                (fun image ->
                  (float_of_int image.Lui_scene.iw, float_of_int image.Lui_scene.ih))
                (export_image_of id)
            in
            Lui_layout.sync ~scale ~measure ~image_measure
              ~vport:(fun _ -> Some (0., height))
              ~width ~height engine store;
            let target_r =
              match Lui_layout.rect engine node_id with
              | Some r -> r
              | None -> Lui_scene.rect 0. 0. 0. 0.
            in
            (* the container stretches to the export canvas; the real
               content height is the bottom of its deepest descendant —
               the exported scrollHeight equivalent *)
            let content_bottom = ref (target_r.Lui_scene.y +. target_r.Lui_scene.h) in
            (match block_scope with
             | Some scope ->
                 let inner_bottom =
                   scoped_bottom scope ~exclude:node_id
                     (fun id -> Lui_layout.rect engine id)
                 in
                 if inner_bottom > target_r.Lui_scene.y then
                   content_bottom := inner_bottom
             | None ->
                 let inner_bottom = ref 0. in
                 Lui_store.iter_preorder ~root:node_id store (fun id ->
                     if id <> node_id then
                       match Lui_layout.rect engine id with
                       | Some r ->
                           let b = r.Lui_scene.y +. r.Lui_scene.h in
                           if b > !inner_bottom then inner_bottom := b
                       | None -> ());
                 if !inner_bottom > target_r.Lui_scene.y
                    && !inner_bottom < !content_bottom
                 then content_bottom := !inner_bottom);
            let out_w = int_of_float (Float.ceil target_r.Lui_scene.w) in
            let out_h =
              int_of_float (Float.ceil (!content_bottom -. target_r.Lui_scene.y))
            in
            let clear =
              if transparent then Lui_scene.color 0 0 0 0
              else
                match Theme_vars.color_of "--ls-primary-background-color" with
                | Some c -> c
                | None -> Lui_scene.color 255 255 255 255
            in
            let scene =
              Lui_scene.create
                ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
                ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512)
            in
            scene.Lui_scene.text <- Text_engine.scene_text_params;
            scene_cell := Some scene;
            let target_entry_ops = ref (-1) in
            (* Paint exactly the target subtree. Ancestors must remain
               visible to the tree walk or it never reaches the target;
               every sibling/ancestor-only branch is hidden instead. This
               is stronger than merely hiding popup chrome: floating
               controls that overlap a plugin canvas are outside the
               target subtree and therefore cannot contaminate its image. *)
            let target_nodes =
              match block_scope with
              | Some scope -> scope.target_nodes
              | None ->
                  let nodes = Hashtbl.create 128 in
                  Lui_store.iter_preorder ~root:node_id store (fun id ->
                      Hashtbl.replace nodes id ());
                  nodes
            in
            let target_ancestors = Hashtbl.create 16 in
            let rec mark_ancestor id =
              if not (Hashtbl.mem target_ancestors id) then begin
                Hashtbl.replace target_ancestors id ();
                match Lui_store.parent store id with
                | Some parent -> mark_ancestor parent
                | None -> ()
              end
            in
            mark_ancestor node_id;
            (match block_scope with
             | Some scope -> List.iter mark_ancestor scope.row_nodes
             | None -> ());
            let rec hooks =
              Lui_paint.
                { color_of = Theme_vars.color_of
                ; layout =
                    (fun id ->
                      if id = node_id && !target_entry_ops < 0 then
                        target_entry_ops := List.length scene.Lui_scene.ops;
                      Lui_paint.placement_of_rect (rect_of id))
                ; state_of = (fun _ -> Lui_paint.state_neutral)
                ; hidden =
                    (fun id ->
                      (not (Hashtbl.mem target_nodes id))
                      && not (Hashtbl.mem target_ancestors id))
                ; scroll_of = (fun _ -> None)
                ; scrollbar_width = default_hooks.scrollbar_width
                ; mounted_children = (fun _ -> None)
                ; text_ops =
                    (fun id r fg s ->
                      Text_engine.text_ops text_engine id r fg s)
                ; text_flow = Text_engine.text_flow text_engine
                ; text_flow_ops = Text_engine.text_flow_ops text_engine
                ; image_of =
                    (fun id ->
                      if Lui_store.kind store id = "image" then
                        export_image_of id
                      else
                        Host_icons.image_of ~hooks store scale id (rect_of id))
                ; image_in =
                    (fun id r ->
                      if Lui_store.kind store id = "image" then
                        export_image_of id
                      else Host_icons.image_of ~hooks store scale id r)
                ; shadow_of =
                    (fun name ->
                      Lui_theme.shadow_of
                        ~resolve:(fun _mode s -> Theme_vars.color_of s)
                        !Theme_vars.mode name)
                }
            in
            (* the scene must cover the whole target rect in device
               px — ops outside the scene bounds are clipped by the
               rasterizer, so size it to the target's bottom edge *)
            let scene_w = int_of_float (Float.ceil (width *. scale)) in
            let scene_h =
              int_of_float
                (Float.ceil
                   (Float.min height (!content_bottom +. 2.)))
            in
            Lui_paint.paint hooks store scene
              ~width:scene_w ~height:scene_h ~scale ~clear;
            (* ops are in forward paint order here; everything before
               the target subtree's entry is ancestor/sibling chrome
               that an element snapshot never includes *)
            if !target_entry_ops > 0 then begin
              let rec drop n xs =
                if n <= 0 then xs
                else match xs with [] -> [] | _ :: tl -> drop (n - 1) tl
              in
              scene.ops <- drop !target_entry_ops scene.ops
            end;
            let image =
              match Host_images.export_image_resolver export_images with
              | None -> Lui_raster.render ~scene ()
              | Some resolve_image -> Lui_raster.render_with_images ~scene ~resolve_image
            in
            (* the scene is laid out with the target at its natural
               position; translate so the target origin lands at 0,0 and
               crop the target rect *)
            let stride = image.Lui_raster.Image.stride / 4 in
            let x0 = int_of_float (Float.floor target_r.Lui_scene.x) in
            let y0 = int_of_float (Float.floor target_r.Lui_scene.y) in
            let cropped = Bytes.create (out_w * out_h * 4) in
            let rgba = Lui_raster.Image.rgba image in
            for y = 0 to out_h - 1 do
              let sy = y0 + y in
              if sy >= 0 && sy < image.Lui_raster.Image.h then
                for x = 0 to out_w - 1 do
                  let sx = x0 + x in
                  if sx >= 0 && sx < image.Lui_raster.Image.w then begin
                    let si = (sy * stride + sx) * 4 in
                    let di = (y * out_w + x) * 4 in
                    Bytes.blit rgba si cropped di 4
                  end
                done
            done;
            let straight = Host_png.unpremultiply cropped in
            let encoded = Host_png.encode_compressed ~w:out_w ~h:out_h straight in
            Some (encoded, out_w, out_h)
          end
        end)
