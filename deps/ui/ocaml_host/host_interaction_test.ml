module U = Unicode_samples

open Lui_protocol

let check message condition = if not condition then failwith message

let () =
  let shortcut = Host_interaction.windows_window_shortcut in
  let ctrl = { Lui_window.Input.mods_none with ctrl = true } in
  let both = { ctrl with shift = true } in
  check "Ctrl+R restarts the renderer" (shortcut ctrl ~repeat:false "r" = Some `Restart);
  check "Ctrl+Shift+N opens a window" (shortcut both ~repeat:false "n" = Some `New_window);
  List.iter (fun (mods, key) ->
    check "Window shortcuts require exact modifiers and a fresh press"
      (shortcut mods ~repeat:true key = None
       && shortcut { mods with ctrl = false } ~repeat:false key = None
       && shortcut { mods with shift = not mods.shift } ~repeat:false key = None
       && shortcut { mods with alt = true } ~repeat:false key = None
       && shortcut { mods with meta = true } ~repeat:false key = None))
    [ctrl, "r"; both, "n"]

let () =
  let leaves = Host_interaction.code_block_leave_chord in
  let chord = { Lui_window.Input.mods_none with alt = true; shift = true } in
  check "Alt+Shift+K and Alt+Shift+J are the code block chords"
    (leaves (Lui_window.Input.Other 14) chord && leaves (Lui_window.Input.Other 13) chord);
  check "Other modifiers and keys keep their text input"
    (not (leaves (Lui_window.Input.Other 15) chord)
     && not (leaves (Lui_window.Input.Other 14) { chord with shift = false })
     && not (leaves (Lui_window.Input.Other 14) { chord with alt = false })
     && not (leaves (Lui_window.Input.Other 14) { chord with meta = true })
     && not (leaves (Lui_window.Input.Other 14) { chord with ctrl = true }))

let () =
  let allowed = Host_interaction.read_copy_allowed in
  check "A rendered block can supply Copy on the document" (allowed ~target:"text" ~focused:"");
  List.iter (fun kind ->
    check "The focused field owns Copy even during shared shortcut handling"
      (not (allowed ~target:"column" ~focused:kind)
       && not (allowed ~target:kind ~focused:"")))
    ["search-field"; "input"; "textarea"; "extension:logseq-editor"]

let () =
  let module Ime = Host_interaction.Editor_ime in
  let session = Ime.create () in
  let feed = Ime.feed session ~sink:12 in
  let current () = Ime.current session ~focused:12 in
  feed (`Editing ("hen hao", 7, 0));
  let preview = Option.get (current ()) in
  check "Block editor exposes Pinyin before the candidate is committed"
    (preview.marked_text = "hen hao" && preview.cursor = 7);
  check "Another input must not inherit the block's composition"
    (Ime.current session ~focused:13 = None);
  feed (`Commit "很好");
  check "IME commit clears the preview" (current () = None);
  List.iter (fun marked ->
    feed (`Editing (marked, 0, 0));
    let preview = Option.get (current ()) in
    check "Unicode preedit retains the marked text and starting cursor"
      (preview.marked_text = marked && preview.cursor = 0);
    feed (`Commit marked);
    check "Unicode commit clears the preview" (current () = None))
    [U.jamo; U.rare_nfd_emoji; (U.rtl_spaced ^ " " ^ U.devanagari ^ " " ^ U.un_flag)];
  feed (`Editing ("hen", 3, 0));
  feed (`Editing ("", 0, 0));
  check "Empty preedit clears marked text" (current () = None);
  feed (`Editing ("hao", 3, 0));
  feed (`Focus false);
  check "Losing focus cancels the preview" (current () = None)

let tracked_viewport store =
  let nodes = Host_interaction.geometry_nodes () in
  let apply ops =
    let batch = { generation=1; ops } in
    Lui_store.apply_batch store batch;
    Host_interaction.update_geometry_nodes nodes store batch in
  nodes.viewport, apply

let pointer_layout () =
  let store = Lui_store.create () in
  Lui_store.apply_op store (CreateNode (1, Column));
  let layout = Lui_layout.create () in
  let sync pointer =
    Lui_layout.sync ?ctx_anchor:(Host_interaction.context_anchor store 0 pointer)
      ~width:800. ~height:600. layout store
  in
  sync (10., 10.);
  let before = Lui_layout.stat_syncs layout in
  sync (20., 20.);
  check "Pointer motion without a context menu rebuilt layout"
    (Lui_layout.stat_syncs layout = before);
  Lui_store.apply_op store (CreateNode (2, ContextMenu));
  check "Context menu lost its pointer anchor"
    (Host_interaction.context_anchor store 2 (30., 40.) = Some (30., 40.));
  check "Other popup changed the context anchor"
    (Host_interaction.context_anchor store 1 (30., 40.) = None)

let idle_editor_scan () =
  let store = Lui_store.create () in
  for id = 1 to 1000 do Lui_store.apply_op store (CreateNode (id, Column)) done;
  let cache = Host_interaction.editor_cache () in
  ignore (Host_interaction.editor_candidate cache store);
  let before = (Gc.quick_stat ()).Gc.minor_words in
  for _ = 1 to 100 do ignore (Host_interaction.editor_candidate cache store) done;
  let allocated = (Gc.quick_stat ()).Gc.minor_words -. before in
  check "Idle focus checks allocated full store walks" (allocated < 10000.);
  Lui_store.apply_op store (SetExtensionProp (1000, "block-id", StringValue "block"));
  check "A plain node with a block id must not claim editor focus"
    (Host_interaction.editor_candidate cache store = None);
  Lui_store.apply_op store (CreateExtension (1001, "logseq-editor", "test-editor"));
  Lui_store.apply_op store (SetExtensionProp (1001, "block-id", StringValue "block"));
  check "Newly mounted editor was not discovered"
    (Host_interaction.editor_candidate cache store = Some "block");
  Lui_store.apply_op store (DropNode 1001);
  check "Removed editor remained cached"
    (Host_interaction.editor_candidate cache store = None)

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, DropdownMenu);
      CreateNode (2, MenuTrigger); SetProp (2, TextValue, StringValue "Color");
      CreateNode (3, DropdownMenu);
      CreateNode (4, MenuItem); SetProp (4, TextValue, StringValue "Blue");
      SetProp (4, Selected, BoolValue true); SetProp (4, Enabled, BoolValue false);
      SetProp (4, InlineIconName, StringValue "circle");
      CreateNode (5, MenuItem); SetProp (5, Visible, BoolValue false);
      InsertChild (1, 2, 0); InsertChild (2, 3, 0);
      InsertChild (3, 4, 0); InsertChild (3, 5, 1) ];
  check "The native menu preserves submenu hierarchy, row state, and action id"
    (Host_interaction.native_menu_spec store 1 ~x:15. ~y:30. = Some
       (`Assoc ["standard", `Bool true; "cx", `Float 15.; "cy", `Float 30.;
         "items", `List [`Assoc ["t", `String "sub";
           "items", `List [`Assoc ["t", `String "item"; "tag", `Int 4;
             "checked", `Bool true; "label", `String "Blue";
             "enabled", `Bool false; "icon", `String "circle"]];
           "label", `String "Color"; "enabled", `Bool true]]]))

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, Popover);
      SetProp (1, DataAttrs, StringValue (data_attrs_encode ["data-app-menu", "true"]));
      CreateNode (2, MenuItem); SetProp (2, TextValue, StringValue "Action");
      InsertChild (1, 2, 0) ];
  check "An app menu in an anchored popover can use the native menu"
    (Option.is_some (Host_interaction.native_menu_spec store 1 ~x:0. ~y:0.));
  List.iter (Lui_store.apply_op store)
    [CreateNode (3, TextField); InsertChild (1, 3, 1)];
  check "A popup editor must keep its editable field"
    (Host_interaction.native_menu_spec store 1 ~x:0. ~y:0. = None)

let () =
  let store = Lui_store.create () in
  let apply = Lui_store.apply_op store in
  List.iter apply
    [ CreateNode (1, Column);
      CreateNode (2, Popover); InsertChild (1, 2, 0);
      SetProp (2, AnchorValue, StringValue "below");
      SetProp (2, AnchorOffset, FloatValue 0.);
      SetProp (2, AnchorAlignmentOffset, FloatValue (-4.));
      CreateNode (3, Button);
      SetProp (3, AccessibilityIdentifier, StringValue "sidebar-actions");
      CreateNode (4, Popover); InsertChild (1, 4, 1);
      SetProp (4, AnchorValue, StringValue "below");
      SetProp (4, AnchorTarget, StringValue "sidebar-actions");
      SetProp (4, AnchorAlignmentValue, StringValue "center");
      SetProp (4, AnchorOffset, FloatValue 0.);
      SetProp (4, AnchorAlignmentOffset, FloatValue 0.5);
      CreateNode (5, MenuItem);
      SetProp (5, AccessibilityIdentifier, StringValue "property-position");
      CreateNode (6, Popover); InsertChild (5, 6, 0);
      SetProp (6, AnchorValue, StringValue "right");
      SetProp (6, AnchorTarget, StringValue "property-position");
      SetProp (6, AnchorOffset, FloatValue (-4.));
      CreateNode (7, ContextMenu) ];
  let rect_of = function
    | 1 -> Some (Lui_scene.rect 32. 110. 160. 32.)
    | 3 -> Some (Lui_scene.rect 900. 75. 32. 32.)
    | 5 -> Some (Lui_scene.rect 275. 515. 240. 32.)
    | _ -> None in
  let position = Host_interaction.native_menu_position store ~rect_of ~window_scale:1.25 in
  let anchor x y w h side align offset align_offset =
    `At_anchor (`Assoc ["x", `Float x; "y", `Float y;
      "width", `Float w; "height", `Float h; "side", `String side; "align", `String align;
      "offset", `Float offset; "align_offset", `Float align_offset]) in
  check "A graph menu uses its already laid-out parent even before its own layout"
    (position 2 = anchor 40. 137.5 200. 40. "below" "start" 0. (-5.));
  check "Sidebar actions center on their named trigger at the current zoom"
    (position 4 = anchor 1125. 93.75 40. 40. "below" "center" 0. 0.625);
  check "A property submenu opens beside its row"
    (position 6 = anchor 343.75 643.75 300. 40. "right" "start" (-5.) 0.);
  let no_layout = Host_interaction.native_menu_position store
    ~rect_of:(fun _ -> None) ~window_scale:1.25 in
  check "A missing trigger is never sent to AppKit at the origin"
    (no_layout 4 = `Awaiting_anchor);
  apply (RemoveProp (4, AnchorTarget));
  apply (SetProp (4, AnchorRect, StringValue "900 75 32 32"));
  check "A sidebar menu with a frozen trigger needs no live layout"
    (no_layout 4 = position 4);
  check "Context menus still follow the pointer" (position 7 = `At_point)

let visible_caret () =
  let color = Lui_scene.color 20 30 40 255 in
  let rect = Lui_scene.rect 120. 80. 0. 24. in
  (match Host_interaction.caret_ops ~scale:2. ~color rect with
   | [Lui_scene.Fill fill] ->
     check "Caret geometry does not match the glyph position"
       (fill.frect.x = 120. && fill.frect.y = 80. && fill.frect.w = 4.
        && fill.frect.h = 24. && fill.fcolor = color)
   | _ -> failwith "Focused editor has no visible caret paint operation");
  check "Clipped caret was painted"
    (Host_interaction.caret_ops ~scale:2. ~color (Lui_scene.rect 0. 0. 0. 0.) = [])

let interaction_repaints () =
  let ui = Lui_window.Ui.create () in
  let store_cell = ref None in
  let hooks = { Lui_paint.default_hooks with
    color_of = Lui_window.Theme.color_of;
    layout = (fun _ -> Lui_paint.placement_of_rect (Lui_scene.rect 10. 10. 200. 40.));
    state_of = (fun id -> Lui_window.Ui.state_of ui (Option.get !store_cell) id) } in
  let host = Lui_host.create ~hooks
    ~renderer:{name="test"; render=(fun _ -> Bytes.empty)}
    ~width:800 ~height:600 ~scale:1. () in
  let store = Lui_host.store host in
  store_cell := Some store;
  ignore (Lui_host.apply_batch host {generation=1; ops=[CreateNode (1, TextField)]});
  Host_interaction.prepare_paint ui host;
  ignore (Lui_host.repaint host);
  let before = (Lui_host.scene host).Lui_scene.ops in
  Lui_window.Ui.frame_done ui;
  Lui_window.Ui.set_focused ~kbd:true ui store 1;
  Host_interaction.prepare_paint ui host;
  ignore (Lui_host.repaint host);
  check "Focused control replayed stale paint fragments"
    ((Lui_host.scene host).Lui_scene.ops <> before)

let inherited_hover_repaints () =
  let ui = Lui_window.Ui.create () and rects = Lui_window.Rects.create () in
  Hashtbl.add rects 1 (Lui_scene.rect 0. 0. 200. 28.);
  Hashtbl.add rects 2 (Lui_scene.rect 28. 6. 150. 16.);
  let store_cell = ref None in
  let hooks = { Lui_paint.default_hooks with
    color_of = Lui_window.Theme.color_of;
    layout = (fun id -> Lui_paint.placement_of_rect (Hashtbl.find rects id));
    state_of = (fun id -> Lui_window.Ui.state_of ui (Option.get !store_cell) id);
    text_ops = (fun _ r color _ -> Host_interaction.caret_ops ~scale:1. ~color r) } in
  let host = Lui_host.create ~hooks ~renderer:{name="test"; render=(fun _ -> Bytes.empty)}
      ~width:240 ~height:100 ~scale:1. () in
  let store = Lui_host.store host in
  store_cell := Some store;
  ignore (Lui_host.apply_batch host {generation=1; ops=[
    CreateNode (1,Row); CreateNode (2,Text); InsertChild (1,2,0);
    SetProp (1,ForegroundValue,StringValue "#59595b");
    SetProp (1,HoverForeground,StringValue "#1a1a1a");
    SetProp (2,TextValue,StringValue "Favorite")]});
  let move y =
    ignore (Lui_window.Ui.handle ui store rects (Lui_window.Input.Move (50.,y)));
    Host_interaction.prepare_paint ui host;
    ignore (Lui_host.repaint host);
    Lui_window.Ui.frame_done ui;
    (Lui_host.scene host).Lui_scene.ops in
  let idle = move 40. in
  let hovered = move 14. in
  check "The title inherits the row hover color" (hovered <> idle);
  check "Row padding keeps the title highlighted" (move 25. = hovered);
  check "Leaving through padding restores the title color" (move 40. = idle);
  check "Entering through padding highlights the title" (move 2. = hovered)

let image_visibility_geometry () =
  let open Lui_scene in
  let visible = Host_interaction.rect_approaches_viewport ~width:800. ~height:600. in
  check "Zero-size image inside the viewport cannot start loading" (visible (rect 10. 10. 0. 0.));
  check "Zero-size image in the preload band cannot start loading" (visible (rect 10. 1300. 0. 0.));
  check "Zero-size image beyond the preload band loaded early" (not (visible (rect 10. 1400. 0. 0.)));
  check "Zero-size image outside the horizontal viewport loaded early" (not (visible (rect 1200. 10. 0. 0.)))

let viewport_attributes () =
  check "Unrelated attributes emitted lazy-mount events"
    (not (Host_interaction.has_attribute {|{"data-testid":"block"}|} "data-lazy-mount"));
  check "Lazy mount marker was missed"
    (Host_interaction.has_attribute {|{"data-lazy-mount":"true"}|} "data-lazy-mount");
  List.iter (fun (payload,name,expected) ->
    check "Attribute substring scan changed its boundary semantics"
      (Host_interaction.has_attribute payload name = expected))
    ["","",true; "","x",false; "x","",true; "x","xx",false;
     "xmarker","marker",true; "markerx","marker",true;
     "mmmmarker","marker",true; "markers","markert",false]

let attribute_scan_allocation () =
  let payload = String.make 1000 'x' ^ "data-window-titlebar" in
  let before = Gc.allocated_bytes () in
  for _ = 1 to 100 do
    check "Header marker at the end was missed"
      (Host_interaction.has_attribute payload "data-window-titlebar");
    check "Missing header marker matched"
      (not (Host_interaction.has_attribute payload "missing-marker"))
  done;
  let allocated = Gc.allocated_bytes () -. before in
  Printf.printf "200 attribute scans allocated %.0f bytes\n%!" allocated;
  check (Printf.sprintf "Attribute scans allocate %.0f temporary bytes" allocated)
    (allocated < 4096.)

let viewport_cold_scan_allocation () =
  let store = Lui_store.create () in
  let viewport, apply = tracked_viewport store in
  for id = 1 to 6000 do
    apply [CreateNode (id, Column);
      SetExtensionProp (id, "attrs", StringValue {|{"data-testid":"row"}|})]
  done;
  apply [SetExtensionProp (10, "attrs", StringValue "data-virt-count")];
  ignore (Host_interaction.viewport_candidates viewport store);
  let before = Gc.allocated_bytes () in
  apply [CreateNode (6001, Column); InsertChild (12, 6001, 0)];
  let ids = Host_interaction.viewport_candidates viewport store in
  let allocated = Gc.allocated_bytes () -. before in
  check "An unrelated subtree edit lost the pagination marker"
    (ids = [10, Host_interaction.Pagination]);
  check (Printf.sprintf "An unrelated viewport edit allocated %.0f bytes" allocated)
    (allocated < 4096.)

let detached_scrollable_callback () =
  let store = Lui_store.create () in
  let nodes = Host_interaction.geometry_nodes () in
  let dropped = ref [] in
  let apply ops =
    let batch = { generation=1; ops } in
    Lui_store.apply_batch store batch;
    Host_interaction.update_geometry_nodes
      ~dropped_scrollable:(fun id -> dropped := id :: !dropped)
      nodes store batch
  in
  apply [CreateNode (1, Scroll); CreateNode (2, Column); InsertChild (1, 2, 0)];
  apply [DetachSubtree 1];
  check "Detached scrollable did not report its lifetime drop" (!dropped = [1]);
  apply [CreateNode (1, Scroll)];
  apply [DropNode 1];
  check "Dropped scrollable missed its lifetime drop" (!dropped = [1; 1])

let () =
  detached_scrollable_callback ();
  let store = Lui_store.create () in
  let nodes = Host_interaction.geometry_nodes () in
  let scan predicate = List.filter (predicate store) (Lui_store.preorder store)
    |> List.sort Int.compare in
  let apply ops =
    let batch = { generation=1; ops } in
    Lui_store.apply_batch store batch;
    Host_interaction.update_geometry_nodes nodes store batch;
    let matches ids predicate = Host_interaction.Node_ids.elements ids = scan predicate in
    check "Scroll geometry index disagrees with the store"
      (matches nodes.scrollables Lui_window.Ui.scrollable);
    check "Window drag index disagrees with the store"
      (matches nodes.drag_candidates (fun store id ->
        Host_interaction.titlebar_node store id || Host_interaction.window_control store id));
    check "Autofocus index disagrees with the store"
      (matches nodes.autofocus_fields (fun store id -> Lui_store.bool_prop store id "autofocus"))
  in
  apply [CreateNode (1, Scroll); CreateNode (2, Button); CreateNode (3, Popover);
    CreateNode (4, TextField); CreateExtension (5, "logseq-div", "test");
    SetProp (3, RoleValue, StringValue "menu"); SetProp (4, Autofocus, BoolValue true);
    SetExtensionProp (5, "overflow", StringValue "scroll");
    InsertChild (1, 2, 0); InsertChild (1, 3, 1); InsertChild (3, 4, 0); InsertChild (1, 5, 2)];
  apply [RemoveProp (3, RoleValue); RemoveExtensionProp (5, "overflow");
    SetExtensionProp (5, "press-enabled", BoolValue true); MoveChild (1, 5, 0)];
  apply [DetachSubtree 1; CreateNode (1, Column); CreateNode (2, Popover);
    SetProp (1, Overflow, StringValue "auto"); SetProp (2, RoleValue, StringValue "menu");
    InsertChild (1, 2, 0)];
  apply [CreateNode (1, Column); CreateNode (3, TextField);
    SetProp (3, Autofocus, BoolValue true); RemoveProp (3, Autofocus)]

let geometry_refresh () =
  let store = Lui_store.create () in
  for id = 1 to 100 do
    Lui_store.apply_op store (CreateNode (id, if id=1 then Scroll else Column));
    if id > 1 then Lui_store.apply_op store (InsertChild (id - 1, id, 0))
  done;
  let reads = ref 0 in
  let base id = incr reads; Lui_scene.rect 0. (float (id * 10)) 100. 100. in
  let rects = Lui_window.Rects.create () in
  Host_interaction.refresh_rects ~store ~base ~scroll_x:(fun _ -> 0.)
    ~scroll_y:(fun id -> if id=1 then 5. else 0.) rects;
  check "Hit geometry refresh walks every ancestor repeatedly" (!reads <= 100);
  let child = Lui_window.Rects.get rects 2 in
  check "Scroll shifted hit geometry incorrectly" (child.y = 15.);
  let last = Lui_window.Rects.get rects 100 in
  check "Hit geometry must retain full boxes for the shared clip walk" (last.h = 100.);
  check "Offscreen descendants escaped their scroll clip"
    (not (List.mem 20 (Lui_window.hit_path store rects ~x:50. ~y:200.)))

let geometry_refresh_allocation () =
  let store = Lui_store.create () in
  for id=1 to 1000 do
    Lui_store.apply_op store (CreateNode (id, Column));
    if id>1 then Lui_store.apply_op store (InsertChild (id-1,id,0))
  done;
  let rects = Lui_window.Rects.create () in
  let bounds = Lui_scene.rect 10. 20. 100. 40. in
  let refresh () = Host_interaction.refresh_rects ~store ~base:(fun _ -> bounds)
    ~scroll_x:(fun _ -> 0.) ~scroll_y:(fun _ -> 0.) rects in
  refresh ();
  let before = Gc.allocated_bytes () in
  refresh ();
  let allocated = Gc.allocated_bytes () -. before in
  check "Geometry refresh changed unscrolled bounds"
    (Lui_window.Rects.get rects 1000=bounds);
  Printf.printf "1000-node hit geometry refresh allocated %.0f bytes\n%!" allocated;
  check "Geometry refresh allocates intermediate transforms and rectangles per node"
    (allocated <= 200000.)

let nested_geometry_refresh () =
  let store = Lui_store.create () in
  Lui_store.apply_batch store {generation=1;ops=[CreateNode (1,Scroll);
    CreateNode (2,Scroll); CreateNode (3,Column); CreateNode (4,Column);
    InsertChild (1,2,0); InsertChild (2,3,0); InsertChild (1,4,1)]};
  let root_scroll = ref true in
  let rects = Lui_window.Rects.create () in
  let base = function
    | 1 -> Lui_scene.rect 0. 0. 300. 200.
    | 2 -> Lui_scene.rect 50. 50. 200. 150.
    | 3 -> Lui_scene.rect 70. 80. 400. 500.
    | _ -> Lui_scene.rect 500. 500. 10. 10. in
  let refresh () = Host_interaction.refresh_rects ~store ~base
    ~scroll_x:(fun id ->
      check "Leaf offsets must not be queried for a nonexistent child transform" (id=1 || id=2);
      if id=1 && !root_scroll then 10. else if id=2 then 5. else 0.)
    ~scroll_y:(fun id -> if id=1 && !root_scroll then 20. else if id=2 then 7. else 0.) rects in
  refresh ();
  check "A scroll container must inherit only its ancestors' offsets"
    (Lui_window.Rects.get rects 2=Lui_scene.rect 40. 30. 200. 150.);
  check "Nested offsets must preserve full descendant bounds"
    (Lui_window.Rects.get rects 3=Lui_scene.rect 55. 53. 400. 500.);
  check "Offscreen siblings must retain full bounds for the hit walk"
    (Lui_window.Rects.get rects 4=Lui_scene.rect 490. 480. 10. 10.);
  check "The shared hit walk must reject content outside a nested scroll clip"
    (not (List.mem 3 (Lui_window.hit_path store rects ~x:280. ~y:190.)));
  root_scroll := false;
  refresh ();
  check "A new scroll frame must replace the previous inherited transform"
    (Lui_window.Rects.get rects 3=Lui_scene.rect 65. 73. 400. 500.)

let incremental_geometry_refresh () =
  let store = Lui_store.create () in
  let apply ops = Lui_store.apply_batch store {generation=1; ops} in
  apply [CreateNode (1,Scroll); CreateNode (2,Scroll); CreateNode (3,Column);
    CreateNode (4,Column); CreateNode (5,Column); CreateNode (6,Column);
    CreateNode (7,Column); CreateNode (8,Column);
    InsertChild (1,2,0); InsertChild (2,3,0); InsertChild (3,4,0);
    InsertChild (2,5,1); InsertChild (5,6,0); InsertChild (1,7,1);
    InsertChild (7,8,0)];
  let scroll_x _ = 0. and scroll_y id = if id=1 then 11. else if id=2 then 19. else 0. in
  let shift = Host_interaction.scroll_shifts ~store:(fun () -> store)
    ~scroll_epoch:(fun () -> 0) ~scroll_x ~scroll_y in
  let moved = Hashtbl.create 4 and touched = Hashtbl.create 8 in
  let expect = Lui_window.Rects.create () and rects = Lui_window.Rects.create () in
  let position = ref 28. in
  let base = function
    | 4 | 9 -> Lui_window.Rects.zero
    | 7 -> Lui_scene.rect 0. !position 200. 200.
    | id -> Lui_scene.rect 0. (float (id * 10)) 200. 200. in
  let full output = Host_interaction.refresh_rects ~store ~base ~scroll_x ~scroll_y output in
  full rects;
  let ops = [RemoveChild (2,3); InsertChild (1,3,0); DropNode 5;
    CreateNode (9,Column); InsertChild (3,9,1)] in
  Host_interaction.note_rect_edits touched store {generation=1; ops};
  apply ops;
  position := 41.;
  Hashtbl.replace moved 7 ();
  let reads = ref [] in
  Host_interaction.refresh_changed_rects ~moved ~touched ~store
    ~base:(fun id -> reads := id :: !reads; base id) ~shift rects;
  full expect;
  check "Hit geometry deltas must cover moved, unboxed, created and disposed descendants"
    (Hashtbl.length rects = Hashtbl.length expect
     && Hashtbl.fold (fun id box matches -> matches && Hashtbl.find_opt expect id=Some box)
          rects true);
  check "Unchanged branches must retain their existing geometry"
    (List.sort Int.compare !reads = [3;4;7;9])

let overlay_glyphs () =
  let atlas = Lui_scene.Atlas.create ~bpp:1 ~w:16 ~h:16 in
  let scene = Lui_scene.create ~mask_atlas:atlas ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:16 ~h:16) in
  let glyph x =
    { Lui_scene.gid = Lui_scene.new_glyph_id ()
    ; gbox = { gx = x; gy = 0.; gw = 1.; gh = 1. }
    ; gu = 0; gv = 0; guw = 1; gvh = 1
    ; gcolor = Lui_scene.color 0 0 0 255; gwide = 0
    ; gcolored = false; gsubpixel = false; gthin = false }
  in
  scene.glyphs <- [glyph 3.; glyph 2.; glyph 1.];
  Host_interaction.seal_overlay scene;
  let rendered = Array.of_list scene.glyphs in
  check "Overlay glyphs shifted retained text indices"
    (rendered.(0).gbox.gx = 1. && rendered.(1).gbox.gx = 2. && rendered.(2).gbox.gx = 3.)

let unconstrained_measure () =
  let memo = Hashtbl.create 2 in
  Hashtbl.add memo (Host_interaction.measure_width infinity) (10., 20.);
  check "Unconstrained width never hits the text measurement cache"
    (Hashtbl.find_opt memo (Host_interaction.measure_width nan) = Some (10., 20.));
  check "A positive wrapping width was discarded" (Host_interaction.measure_width 50. = 50.)

let capture_frame () =
  let size ~y ~height ~lines =
    let viewport = Lui_scene.rect 0. 98. 1140. (float (height - 98) *. 2.) in
    Host_interaction.capture_frame ~minimum:220 ~usable_y:24 ~usable_height:900
      ~y ~height ~backing:2. ~viewport ~content_top:116.
      ~content_bottom:(116. +. float lines *. 48.) in
  check "Short captures keep their initial frame" (size ~y:300 ~height:220 ~lines:1 = (300,220));
  check "A wrapping draft grows downward from the anchored top"
    (size ~y:300 ~height:220 ~lines:6 = (300,260));
  check "Layout stabilizes after growth" (size ~y:300 ~height:260 ~lines:6 = (300,260));
  check "Large captures stop at 80 percent of the usable display"
    (size ~y:100 ~height:220 ~lines:80 = (100,720));
  check "The panel moves up only enough to stay within the active screen"
    (size ~y:800 ~height:220 ~lines:6 = (664,260));
  check "Deleting lines keeps the anchored top" (size ~y:204 ~height:720 ~lines:1 = (204,220))

let scroll_end () =
  let viewport = Lui_scene.rect 40. 100. 200. 300. in
  let x,y = Host_interaction.scroll_extent viewport ~right:340. ~bottom:900. in
  check "Bottom padding and leading space were omitted from scroll range"
    (x = 100. && y = 500.);
  let x,y = Host_interaction.scroll_extent viewport ~right:140. ~bottom:200. in
  check "Short content acquired a negative scroll range" (x = 0. && y = 0.)

let viewport_candidate_allocation () =
  let store = Lui_store.create () in
  let viewport, apply = tracked_viewport store in
  for id = 1 to 6000 do apply [CreateNode (id, Column)] done;
  apply [SetExtensionProp (10, "attrs", StringValue "data-lazy-mount");
    SetExtensionProp (20, "data-attrs", StringValue "data-virt-count");
    InsertChild (1, 10, 0); InsertChild (1, 20, 1)];
  let candidates () = Host_interaction.viewport_candidates viewport store in
  check "Viewport candidates must include lazy mounts and pagination markers"
    (candidates () = [10, Host_interaction.Lazy_row; 20, Host_interaction.Pagination]);
  apply [MoveChild (1, 20, 0)];
  check "Viewport marker order must follow sibling order"
    (candidates () = [20, Host_interaction.Pagination; 10, Host_interaction.Lazy_row]);
  let before = Gc.allocated_bytes () in
  for _ = 1 to 100 do ignore (candidates ()) done;
  let allocated = (Gc.allocated_bytes () -. before) /. 100. in
  check (Printf.sprintf "Scroll viewport checks allocate %.0f bytes/frame" allocated)
    (allocated < 8192.);
  apply [SetExtensionProp (30, "attrs", StringValue "data-lazy-mount");
    RemoveExtensionProp (10, "attrs"); DetachSubtree 1];
  check "Viewport markers must follow attributes and entire removed subtrees"
    (candidates () = [30, Host_interaction.Lazy_row])

let pointer_hit_allocations () =
  let store = Lui_store.create () in
  Lui_store.apply_op store (CreateNode (1, Column));
  let rects = Lui_window.Rects.create () in
  Hashtbl.add rects 1 (Lui_scene.rect 0. 0. 100. 40000.);
  for id = 2 to 2001 do
    Lui_store.apply_op store (CreateNode (id, Button));
    Lui_store.apply_op store (InsertChild (1, id, id - 2));
    Lui_store.apply_op store (SetProp (id, PointerEnabled, BoolValue true));
    Hashtbl.add rects id (Lui_scene.rect 0. (float (id - 2) *. 20.) 100. 20.)
  done;
  for id = 3001 to 3020 do
    let owner = id - 1019 in
    Lui_store.apply_op store (CreateNode (id, Tooltip));
    Lui_store.apply_op store (InsertChild (owner, id, 0));
    Lui_store.apply_op store (SetProp (id, AnchorValue, StringValue "above"))
  done;
  let cache = Host_interaction.hit_cache () in
  let ui = Lui_window.Ui.create () in
  let raw_motion () =
    ignore (Lui_window.Ui.handle ui store rects (Lui_window.Input.Move (10., 10.)));
    ignore (Lui_window.hit_path store rects ~x:10. ~y:10.)
  in
  raw_motion ();
  let raw_before = Gc.allocated_bytes () in
  for _ = 1 to 10 do raw_motion () done;
  Printf.printf "unindexed pointer motion allocated %.0f bytes/event\n%!"
    ((Gc.allocated_bytes () -. raw_before) /. 10.);
  let motion () =
    let spatial = Host_interaction.hit_index cache ~store ~rects ~epoch:0 in
    ignore (Lui_window.Ui.handle ~spatial ui store rects (Lui_window.Input.Move (10., 10.)));
    check "Indexed DOM hit differs from visible button"
      (Lui_window.hit_path ~spatial store rects ~x:10. ~y:10. = [2;1])
  in
  motion ();
  let before = Gc.allocated_bytes () in
  for _ = 1 to 100 do motion () done;
  let bytes = (Gc.allocated_bytes () -. before) /. 100. in
  Printf.printf "pointer motion allocated %.0f bytes/event\n%!" bytes;
  check "Pointer hit testing exceeds 16 KiB per event" (bytes < 16384.);
  let spatial = Host_interaction.hit_index cache ~store ~rects ~epoch:0 in
  Lui_store.apply_op store (SetProp (1, WidthValue, IntValue 100));
  let reindex_before = Gc.allocated_bytes () in
  ignore (Lui_window.Ui.handle ~spatial ui store rects (Lui_window.Input.Move (10., 10.)));
  let reindexed = Gc.allocated_bytes () -. reindex_before in
  Printf.printf "tooltip reindex pointer motion allocated %.0f bytes\n%!" reindexed;
  check "Tooltip reindexing exceeds 16 KiB in one pointer event" (reindexed < 16384.)

let pointer_hit_invalidation () =
  let store = Lui_store.create () in
  Lui_store.apply_batch store {generation=1;ops=[CreateNode (1, Button);
    SetProp (1, PointerEnabled, BoolValue true)]};
  let rects = Lui_window.Rects.create () in
  Hashtbl.add rects 1 (Lui_scene.rect 0. 0. 20. 20.);
  let cache = Host_interaction.hit_cache () in
  let hit epoch = Lui_window.hit_path
    ~spatial:(Host_interaction.hit_index cache ~store ~rects ~epoch)
    store rects ~x:10. ~y:10. in
  check "Initial hit missing" (hit 0 = [1]);
  Hashtbl.replace rects 1 (Lui_scene.rect 50. 50. 20. 20.);
  check "Moved geometry reused a stale index" (hit 1 = []);
  Hashtbl.replace rects 1 (Lui_scene.rect 0. 0. 20. 20.);
  Lui_store.apply_op store (SetProp (1, Visible, BoolValue false));
  check "Store visibility reused a stale index" (hit 2 = []);
  let replacement = Lui_store.create () in
  Lui_store.apply_batch replacement {generation=1;ops=[CreateNode (1, Button);
    SetProp (1, PointerEnabled, BoolValue true)]};
  let spatial = Host_interaction.hit_index cache ~store:replacement ~rects ~epoch:2 in
  check "A replacement store reused a foreign index"
    (Lui_window.hit_path ~spatial replacement rects ~x:10. ~y:10. = [1])

let stationary_pointer_hit () =
  let store = Lui_store.create () in
  Lui_store.apply_batch store {generation=1; ops=[
    CreateNode (1, Column); CreateNode (2, Scroll); CreateNode (3, Box);
    CreateNode (4, Button); CreateNode (5, Popover); CreateNode (6, Button);
    CreateNode (7, Button); InsertChild (1,2,0); InsertChild (2,3,0);
    InsertChild (3,4,0); InsertChild (2,5,1); InsertChild (5,6,0);
    InsertChild (1,7,1); SetProp (3, DisplayValue, StringValue "contents");
    SetProp (7, ZIndex, IntValue 1)]};
  let rects = Lui_window.Rects.create () in
  List.iter (fun (id, x, y, w, h) ->
    Hashtbl.add rects id (Lui_scene.rect x y w h))
    [1,0.,0.,220.,140.; 2,0.,0.,80.,50.; 4,69.6,5.,33.8,30.;
     5,110.,5.,50.,35.; 6,115.,8.,30.,24.; 7,74.,15.,20.,30.];
  for id = 8 to 105 do
    Lui_store.apply_op store (CreateNode (id, Button));
    Lui_store.apply_op store (InsertChild (2, id, id - 6));
    Hashtbl.add rects id (Lui_scene.rect 0. (float id *. 40.) 70. 25.)
  done;
  List.iter (fun (x, y) ->
    let spatial = Host_interaction.point_hit_index ~store ~rects ~x ~y in
    let expected = Lui_window.hit_path store rects ~x ~y in
    check "Stationary pointer culling differs from the shared hit walk"
      (Lui_window.hit_path ~spatial store rects ~x ~y = expected))
    [69.8,8.; 70.,8.; 76.,16.; 80.,8.; 120.,10.; 150.,15.; 200.,100.; 10.,350.]

let () =
  let failures = ref [] in
  List.iter (fun (name, test) ->
    try test (); Printf.printf "%s: OK\n%!" name
    with Failure message -> failures := message :: !failures;
      Printf.eprintf "%s: FAIL: %s\n%!" name message)
    [ "pointer layout", pointer_layout; "idle focus", idle_editor_scan;
      "editor caret", visible_caret;
      "inherited hover paint", inherited_hover_repaints;
      "interaction paint", interaction_repaints; "image visibility", image_visibility_geometry;
      "viewport markers", viewport_attributes;
      "attribute allocation", attribute_scan_allocation;
      "cold viewport allocation", viewport_cold_scan_allocation;
      "hit geometry", geometry_refresh;
      "geometry allocation", geometry_refresh_allocation;
      "nested hit geometry", nested_geometry_refresh;
      "incremental hit geometry", incremental_geometry_refresh;
      "overlay text", overlay_glyphs;
      "unconstrained measure", unconstrained_measure; "scroll end", scroll_end; "capture frame", capture_frame ];
  List.iter (fun test ->
    try test () with Failure message -> failures := message :: !failures;
      Printf.eprintf "pointer hit: FAIL: %s\n%!" message)
    [pointer_hit_allocations; pointer_hit_invalidation; stationary_pointer_hit];
  if !failures <> [] then exit 1

let () = viewport_candidate_allocation (); print_endline "viewport allocation: OK"

let () =
  let store = Lui_store.create () in
  let viewport, apply = tracked_viewport store in
  apply [CreateNode (1, Column); CreateNode (2, Column);
    SetExtensionProp (1,"attrs",StringValue "data-lazy-mount");
    SetExtensionProp (2,"data-attrs",StringValue "data-virt-count") ];
  let lazy_fired = Hashtbl.create 2 and virt_end_fired = Hashtbl.create 2 in
  let emitted = ref [] and bottom = ref 300. and y = ref 0. in
  let check_events expected =
    emitted := [];
    Host_interaction.viewport_events viewport ~store ~height:600.
      ~rect_of:(fun id -> if id=1 then Lui_scene.rect 0. 2000. 100. 100.
        else Lui_scene.rect 0. !y 100. !bottom)
      ~lazy_fired ~virt_end_fired ~emit:(fun name id -> emitted := (name,id)::!emitted);
    check "Pagination must fire independently from lazy-mount markers"
      (List.rev !emitted = expected) in
  check_events ["virt-end",2];
  check_events [];
  bottom := 800.; check_events ["virt-end",2];
  y := -600.; check_events [];
  bottom := 1000.; check_events ["virt-end",2];
  y := 0.; bottom := 2000.; check_events [];
  y := -1500.; check_events ["virt-end",2];
  Hashtbl.replace lazy_fired 1 ();
  apply [DropNode 2; RemoveExtensionProp (1,"attrs")];
  check_events [];
  check "Removed viewport markers must not retain per-node state"
    (Hashtbl.length lazy_fired=0 && Hashtbl.length virt_end_fired=0);
  print_endline "viewport pagination: OK"

let () =
  let store = Lui_store.create () in
  let viewport, apply = tracked_viewport store in
  apply [CreateNode (1, Column);
    SetExtensionProp (1,"attrs",StringValue "data-lazy-mount") ];
  let lazy_fired = Hashtbl.create 1 and virt_end_fired = Hashtbl.create 1 in
  let y = ref 100. and emitted = ref [] in
  let step expected =
    emitted := [];
    Host_interaction.viewport_events viewport ~store ~height:600.
      ~rect_of:(fun _ -> Lui_scene.rect 0. !y 100. 40.)
      ~lazy_fired ~virt_end_fired ~emit:(fun name id -> emitted := (name,id)::!emitted);
    check "Lazy viewport window must enter, leave, and reenter without duplicate events"
      (List.rev !emitted = expected) in
  step ["lazy-mount",1]; step [];
  y := 2000.; step ["lazy-unmount",1]; step [];
  y := 100.; step ["lazy-mount",1];
  print_endline "bounded lazy viewport: OK"

let () =
  let store = Lui_store.create () in
  let viewport, apply = tracked_viewport store in
  apply [CreateNode (1, Column);
    SetExtensionProp (1,"attrs",StringValue "data-lazy-mount");
    SetExtensionProp (1,"height",StringValue "auto")];
  let lazy_fired = Hashtbl.create 1 and virt_end_fired = Hashtbl.create 1 in
  let pinned = ref true and emitted = ref [] in
  let step expected =
    emitted := [];
    Host_interaction.viewport_events viewport ~store ~height:600.
      ~pinned:(fun _ -> !pinned)
      ~rect_of:(fun _ -> Lui_scene.rect 0. 2000. 100. 40.)
      ~lazy_fired ~virt_end_fired ~emit:(fun name id -> emitted := (name,id)::!emitted);
    check "Warmup viewport disposal must respect mounted and pinned state"
      (List.rev !emitted=expected) in
  step [];
  pinned := false;
  step ["lazy-unmount",1];
  apply [SetExtensionProp (1,"height",StringValue "40.")];
  step [];
  print_endline "warmup viewport disposal: OK"

let () =
  let store = Lui_store.create () in
  let viewport, apply = tracked_viewport store in
  apply [CreateNode (1, Column);
    SetExtensionProp (1,"attrs",StringValue "data-lazy-mount") ];
  let lazy_fired = Hashtbl.create 1 and virt_end_fired = Hashtbl.create 1 in
  Hashtbl.add lazy_fired 1 ();
  let emitted = ref [] in
  Host_interaction.viewport_events ~pinned:(fun id -> id=1) viewport ~store ~height:600.
    ~rect_of:(fun _ -> Lui_scene.rect 0. 2000. 100. 40.)
    ~lazy_fired ~virt_end_fired ~emit:(fun name id -> emitted := (name,id)::!emitted);
  check "Focused editor ancestors must stay mounted outside the viewport"
    (!emitted=[] && Hashtbl.mem lazy_fired 1)

let () =
  let store = Lui_store.create () in
  Lui_store.apply_batch store {generation=1;ops=[CreateNode (1, Column); CreateNode (2, Column);
    CreateNode (3, Column); CreateNode (4, Column); CreateNode (5, Column);
    SetExtensionProp (1,"events",StringValue "lazy-mount click");
    SetExtensionProp (2,"attrs",StringValue "data-lazy-mount");
    SetExtensionProp (3,"attrs",StringValue "data-lazy-mount");
    SetExtensionProp (4,"events",StringValue "click");
    SetExtensionProp (5,"attrs",StringValue "data-lazy-mount");
    InsertChild (1,2,0); InsertChild (1,3,1); InsertChild (2,4,0); InsertChild (4,5,0) ]};
  check "Nested child gates must not be batched into an unrelated row container"
    (Host_interaction.lazy_mount_groups store [2;5;3] = [1,[2;3];5,[5]]);
  check "No viewport work must produce no batches" (Host_interaction.lazy_mount_groups store []=[])

let () =
  let open Lui_window.Input in
  let open Host_interaction in
  check "Pointer motion is driven by regular repaint invalidation"
    (presentation_activity (Move (10., 20.)) = Untracked);
  List.iter (fun input ->
    check "Mouse buttons record input latency without extending retained-frame presentation"
      (presentation_activity input = Latency_only))
    [ Button_down (10., 20., Left, 1, mods_none)
    ; Button_up (10., 20., Left, mods_none) ];
  List.iter (fun input ->
    check "Typing and scrolling continue to sample presentation cadence"
      (presentation_activity input = Retained_frames))
    [ Key_down (Return, mods_none, false); Text_input "x"; Wheel (0., 1.) ]

let () =
  let state = Host_interaction.presentation () and ready = ref true in
  let presented = ref [] in
  let submit (scene : Lui_scene.t) = presented := scene.ops :: !presented in
  let renderer = {Lui_host.name="controlled-presentation";
    render=(fun scene -> ignore (Host_interaction.present state ~ready:!ready ~submit scene); Bytes.empty)} in
  let hooks = {Lui_paint.default_hooks with color_of=Lui_window.Theme.color_of;
    layout=(fun _ -> Lui_paint.placement_of_rect (Lui_scene.rect 0. 0. 100. 40.))} in
  let host = Lui_host.create ~hooks ~renderer ~width:200 ~height:100 ~scale:1. () in
  ignore (Lui_host.apply_batch host {generation=1;ops=[CreateNode (1,Box);
    SetProp (1,BackgroundValue,StringValue "#ff0000")]});
  ignore (Lui_host.repaint host);
  ready := false;
  ignore (Lui_host.apply_batch host {generation=2;ops=[SetProp (1,BackgroundValue,StringValue "#0000ff")]});
  ignore (Lui_host.repaint host);
  check "A busy renderer must not count a skipped scene as presented" (List.length !presented=1);
  check "A dirty scene skipped by the GPU must retry on the next loop without new input"
    (Host_interaction.presentation_due state);
  ignore (Lui_host.apply_batch host {generation=3;ops=[SetProp (1,BackgroundValue,StringValue "#00ff00")]});
  ignore (Lui_host.repaint host);
  ready := true;
  ignore (renderer.render (Lui_host.scene host));
  check "The retry must present the latest coalesced scene"
    (List.length !presented=2 && List.hd !presented=(Lui_host.scene host).Lui_scene.ops);
  check "The submitted scene must contain the final visual update"
    (List.exists (function Lui_scene.Fill fill -> fill.fcolor=Lui_scene.color 0 255 0 255 | _ -> false)
      (List.hd !presented));
  check "A successful retry must stop immediate resubmission"
    (not (Host_interaction.presentation_due state));
  check "An unchanged idle scene must not keep GPU working resources alive"
    (not (Host_interaction.presentation_due state));
  check "A long idle interval must not resubmit an unchanged scene"
    (not (Host_interaction.presentation_due state));
  print_endline "native pending presentation: OK"

let () =
  let exercise mode ~visible ~backing ~expected =
    let renders=ref 0 in
    let renderer={Lui_host.name="replay-policy";
      render=(fun _ -> incr renders;Bytes.empty)} in
    let hooks={Lui_paint.default_hooks with color_of=Lui_window.Theme.color_of;
      layout=(fun _ -> Lui_paint.placement_of_rect (Lui_scene.rect 0. 0. 100. 40.))} in
    let host=Lui_host.create ~hooks ~renderer ~width:200 ~height:100 ~scale:1. () in
    let replay=Host_interaction.memory_replay_mode ~enabled:(mode<>Some "off")
      (if mode=Some "off" then None else mode) in
    let frame visible =
      if Host_interaction.should_paint ~replay ~visible ~backing ~dirty:(Lui_host.wants_repaint host)
      then ignore (Lui_host.repaint host) in
    ignore (Lui_host.apply_batch host {generation=1;ops=[CreateNode (1,Box);
      SetProp (1,BackgroundValue,StringValue "#ff0000")]});
    for _=1 to 20 do frame visible done;
    check (Printf.sprintf "Repaint policy visible=%b backing=%b rendered %d frames, expected %d"
      visible backing !renders expected) (!renders=expected);
    ignore (Lui_host.apply_batch host {generation=2;ops=[
      SetProp (1,BackgroundValue,StringValue "#0000ff")]});
    frame (not backing);
    check "Replay policy lost a changed scene" (!renders=expected+1);
    check "Replay policy painted stale pixels"
      (List.exists (function Lui_scene.Fill fill ->
        fill.fcolor=Lui_scene.color 0 0 255 255 | _ -> false)
        (Lui_host.scene host).Lui_scene.ops) in
  exercise None ~visible:false ~backing:false ~expected:20;
  exercise (Some "continuous") ~visible:false ~backing:false ~expected:20;
  exercise (Some "changes") ~visible:false ~backing:false ~expected:1;
  exercise (Some "off") ~visible:false ~backing:false ~expected:0;
  exercise (Some "off") ~visible:true ~backing:false ~expected:1;
  exercise (Some "off") ~visible:false ~backing:true ~expected:1;
  check "An occluded backing store cannot refresh its diagnostic overlay"
    (Host_interaction.can_render ~replay:Replay_off ~visible:false ~backing:true);
  check "An occluded onscreen renderer became eligible for presentation"
    (not (Host_interaction.can_render ~replay:Replay_off ~visible:false ~backing:false));
  List.iter (fun (enabled,mode) ->
    let rejected=try ignore (Host_interaction.memory_replay_mode ~enabled (Some mode));false
      with Invalid_argument _ -> true in
    check "Invalid replay configuration was silently accepted" rejected)
    [true,"unknown";false,"changes"];
  print_endline "native replay painting policy: OK"

let () =
  let cache = Host_interaction.overlay_cache () in
  let scene = Lui_scene.create
    ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:32 ~h:32)
    ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:32 ~h:32) in
  let glyph =
    { Lui_scene.gid = Lui_scene.new_glyph_id ()
    ; gbox = { gx = 1.; gy = 2.; gw = 3.; gh = 4. }
    ; gu = 0; gv = 0; guw = 3; gvh = 4
    ; gcolor = Lui_scene.color 0 0 0 255; gwide = 0; gcolored = false
    ; gsubpixel = false; gthin = false }
  in
  let with_gx glyph gx = { glyph with Lui_scene.gbox = { glyph.Lui_scene.gbox with gx } } in
  let draws = ref 0 in
  let draw () =
    incr draws;
    let base = List.length scene.glyphs in
    scene.glyphs <- with_gx glyph 99. :: scene.glyphs;
    [Lui_scene.Glyphs {gstart=base;gend=base+1;gpaint=Lui_scene.Solid;
      gcolor=glyph.gcolor;gcolor2=glyph.gcolor;ggradient=(0.,0.,0.,0.);gwide2=0;gopacity=1.}] in
  let frame key body =
    scene.glyphs <- body;
    let ops = Host_interaction.overlay_cached cache ~key scene draw in
    check "Cached overlay must preserve the body's glyphs"
      (List.length scene.glyphs=List.length body+1 && (List.hd scene.glyphs).gbox.gx=99.);
    ops in
  let first = frame 1 [glyph] in
  for _=1 to 100 do
    check "Cached overlay changed glyph indices" (frame 1 [with_gx glyph 5.]=first)
  done;
  check "Pointer repaint must not reshape unchanged metrics on every frame" (!draws=1);
  ignore (frame 2 [glyph]);
  check "A new metrics sample must refresh the overlay" (!draws=2);
  ignore (frame 2 [glyph;glyph]);
  check "Changed body glyph count must relocate cached glyph indices without reshaping" (!draws=2);
  (match frame 2 [glyph;glyph] with
   | [Lui_scene.Glyphs range] -> check "Relocated overlay points at the wrong glyphs"
       (range.gstart=2 && range.gend=3)
   | _ -> failwith "Overlay lost its text operation");
  let prior = List.hd scene.glyphs in
  ignore (frame 3 [glyph;glyph]);
  check "Unchanged glyph geometry lost its identity after an updated sample"
    (List.hd scene.glyphs == prior);
  ignore (frame 3 []);
  (match frame 3 [] with
   | [Lui_scene.Glyphs range] -> check "Overlay cannot relocate to an empty body"
       (range.gstart=0 && range.gend=1)
   | _ -> failwith "Empty body lost overlay text");
  print_endline "native metrics overlay reuse: OK"


let () =
  let glyph =
    { Lui_scene.gid = Lui_scene.new_glyph_id ()
    ; gbox = { gx = 1.; gy = 2.; gw = 3.; gh = 4. }
    ; gu = 0; gv = 0; guw = 3; gvh = 4
    ; gcolor = Lui_scene.color 0 0 0 255; gwide = 0; gcolored = false
    ; gsubpixel = false; gthin = false }
  in
  let with_gx glyph gx = { glyph with Lui_scene.gbox = { glyph.Lui_scene.gbox with gx } } in
  let exercise body budget =
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:32 ~h:32)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:32 ~h:32) in
    let cache = Host_interaction.overlay_cache () in
    let stable = List.init 999 (fun index -> with_gx glyph (float index)) in
    let variants = Array.init 2 (fun index ->
      (with_gx glyph (float (1000+index)) :: stable) @ body) in
    let frame sample =
      scene.glyphs <- body;
      ignore (Host_interaction.overlay_cached cache ~key:sample scene (fun () ->
        scene.glyphs <- variants.(sample mod 2); [])) in
    frame 0;
    let before = Gc.allocated_bytes () in
    for sample=1 to 100 do frame sample done;
    let allocated = (Gc.allocated_bytes () -. before) /. 100. in
    Printf.printf "native sampled overlay body=%d allocated %.0f bytes/frame\n%!"
      (List.length body) allocated;
    check "A metrics sample copied unchanged overlay glyph lists repeatedly"
      (allocated <= budget);
    check "Sampled overlay lost its body or reordered glyphs"
      (scene.glyphs = variants.(0));
    let replacement = [with_gx glyph (-5.); glyph] in
    scene.glyphs <- replacement;
    ignore (Host_interaction.overlay_cached cache ~key:100 scene (fun () ->
      failwith "A changed body reshaped an unchanged overlay"));
    check "Overlay reused stale body glyphs"
      (List.length scene.glyphs=1002 && List.nth scene.glyphs 1000 == List.hd replacement) in
  exercise [] 4096.;
  exercise [glyph] 32768.;
  let scene = Lui_scene.create
    ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:32 ~h:32)
    ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:32 ~h:32) in
  scene.glyphs <- [glyph];
  let rejected = try
    ignore (Host_interaction.overlay_cached (Host_interaction.overlay_cache ())
      ~key:0 scene (fun () -> scene.glyphs <- []; [])); false
    with Invalid_argument _ -> true in
  check "An overlay draw discarded the scene body without failing" rejected;
  print_endline "native sampled overlay allocation: OK"

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [CreateNode (1,Popover); CreateNode (2,DropdownMenu); CreateNode (3,MenuItem);
     CreateNode (4,Text); InsertChild (1,2,0); InsertChild (2,3,0);
     InsertChild (1,4,1)];
  let parent = Lui_scene.rect 0. 0. 100. 40.
  and menu = Lui_scene.rect 0. 40. 100. 80. in
  let rect_of = function 1 -> parent | 2 -> menu | _ -> Lui_scene.rect 0. 0. 0. 0. in
  let clip = Host_interaction.clip_to_scroll_ancestors ~store ~rect_of in
  check "In-flow content remains clipped by its popover"
    (Lui_scene.rect_empty (clip 4 menu));
  check "A promoted menu escapes its ancestor popover's clip" (clip 2 menu = menu);
  check "A promoted menu's own clip still applies to its items"
    (clip 3 (Lui_scene.rect 0. 0. 100. 120.) = menu);
  print_endline "native promoted popup clipping: OK"

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store) [CreateNode (1,Column);
    CreateNode (2,Text); CreateNode (3,Column); CreateNode (4,Text);
    CreateNode (5,Text); CreateNode (6,Column);
    InsertChild (1,2,0); InsertChild (1,3,1); InsertChild (3,4,0)];
  let negative = Lui_scene.rect (-10.) (-5.) 4. 10.
  and positive = Lui_scene.rect 20. 10. 30. 5.
  and empty = Lui_scene.rect 0.5 1. 0. 0.
  and outside = Lui_scene.rect 9999. 9999. 9999. 9999. in
  let rect_of = function 2 -> negative | 3 -> positive | 4 -> empty | _ -> outside in
  check "Content bounds include the root or an unrelated tree"
    (Host_interaction.content_bounds ~store ~rect_of 1 = (-10.,-5.,50.,15.));
  let l,t,r,b = Host_interaction.content_bounds ~store ~rect_of 6 in
  check "An empty content region changed its sentinel bounds"
    (l=Float.max_float && t=Float.max_float && r = -.Float.max_float && b = -.Float.max_float);
  let bounds () =
    Host_interaction.content_bounds ~store
      ~rect_of:(fun id -> if id=4 then outside else rect_of id) 1 in
  Lui_store.apply_op store (SetProp (3,Overflow,StringValue "hidden"));
  check "A clipped descendant contributes its own box to scroll bounds"
    (bounds () = (-10.,-5.,50.,15.));
  Lui_store.apply_op store (SetProp (3,DisplayValue,StringValue "contents"));
  check "Display contents passes descendant bounds through its own overflow"
    (bounds () = (-10.,-5.,19998.,19998.));
  Lui_store.apply_op store (SetProp (3,Visible,BoolValue false));
  check "A hidden branch contributes no scroll bounds"
    (bounds () = (-10.,-5.,-6.,5.));
  let large = Lui_store.create () in
  Lui_store.apply_op large (CreateNode (1,Column));
  for id=2 to 1001 do
    Lui_store.apply_op large (CreateNode (id,Text));
    Lui_store.apply_op large (InsertChild (1,id,id-2))
  done;
  let rect_of _ = positive in
  ignore (Host_interaction.content_bounds ~store:large ~rect_of 1);
  let before = Gc.allocated_bytes () in
  for _=1 to 50 do ignore (Host_interaction.content_bounds ~store:large ~rect_of 1) done;
  let bounds_allocated = (Gc.allocated_bytes () -. before) /. 50. in
  let epoch = ref 0 in
  let offsets = Hashtbl.create 4 in
  let scroll_x id = match Hashtbl.find_opt offsets id with Some (x,_) -> x | None -> 0.
  and scroll_y id = match Hashtbl.find_opt offsets id with Some (_,y) -> y | None -> 0. in
  let shift = Host_interaction.scroll_shifts ~store:(fun () -> large)
    ~scroll_epoch:(fun () -> !epoch) ~scroll_x ~scroll_y in
  let before = Gc.allocated_bytes () in
  for id=2 to 1001 do ignore (shift id) done;
  let cold_allocated = Gc.allocated_bytes () -. before in
  let before = Gc.allocated_bytes () in
  for _=1 to 10 do for id=2 to 1001 do ignore (shift id) done done;
  let cached_allocated = (Gc.allocated_bytes () -. before) /. 10_000. in
  Hashtbl.add offsets 1 (10.,20.); incr epoch;
  check "Scroll cache ignores a changed scroll epoch" (shift 2 = (10.,20.));
  check "A node's own scroll offset shifts its border box" (shift 1 = (0.,0.));
  Hashtbl.add offsets 2 (3.,4.); incr epoch;
  List.iter (Lui_store.apply_op large) [CreateNode (1002,Text); InsertChild (2,1002,0)];
  check "Nested scroll offsets do not accumulate" (shift 1002 = (13.,24.));
  List.iter (Lui_store.apply_op large) [CreateNode (2000,Column); MoveChild (2000,1002,0)];
  check "A reparented node retains the prior ancestor offsets" (shift 1002 = (0.,0.));
  Lui_store.apply_op large (CreateNode (3000,Column));
  for id=3001 to 3064 do
    Lui_store.apply_op large (CreateNode (id,Column));
    Lui_store.apply_op large (InsertChild (id-1,id,0))
  done;
  Hashtbl.add offsets 3000 (2.,3.);
  Hashtbl.add offsets 3032 (-5.,7.);
  Hashtbl.add offsets 3064 (900.,900.); incr epoch;
  check "A deep scroll chain loses or includes the wrong offsets" (shift 3064 = (-3.,10.));
  check "An intermediate scroll viewport includes its own offset" (shift 3032 = (2.,3.));
  Printf.printf "Content bounds allocated %.0f bytes/read; cold scroll %.0f bytes/1000 nodes; cached scroll %.3f bytes/read\n%!"
    bounds_allocated cold_allocated cached_allocated;
  let failures = List.filter_map (fun (message,passed) -> if passed then None else Some message)
    ["Content bounds exceed 2 KiB per read", bounds_allocated <= 2048.;
     "Cold zero-scroll traversal exceeds 64 KiB", cold_allocated <= 65_536.;
     "Cached scroll reads exceed one byte per read", cached_allocated <= 1.] in
  check (String.concat "; " failures) (failures=[])


let () =
  let failures = ref [] in
  let expect message value = if not value then failures := message :: !failures in
  let ui = Lui_window.Ui.create () in
  let host = Lui_host.create ~layout:(module Lui_layout)
      ~hooks:Lui_paint.default_hooks
      ~renderer:{name="motion-test";render=(fun _ -> Bytes.empty)}
      ~width:800 ~height:600 ~scale:1. () in
  let store = Lui_host.store host in
  let apply ops = ignore (Lui_host.apply_batch host {generation=1;ops}) in
  let step ?(reduced_motion=false) now =
    Host_interaction.advance_frame ui host ~now ~reduced_motion;
    Host_interaction.prepare_paint ui host;
    ignore (Lui_host.repaint host);
    Lui_window.Ui.frame_done ui in
  let value () = Option.get (Lui_store.float_prop store 1 "value") in
  let width () = (Option.get (Lui_host.layout_rect host 2)).Lui_scene.w in
  apply [CreateNode (1,Split);CreateNode (2,Column);CreateNode (3,Column);
    SetProp (1,Gap,IntValue 3);SetProp (1,ResizeDuration,IntValue 300);
    SetProp (1,ResizeEasing,StringValue "standard");
    SetProp (1,ProgressValue,FloatValue 0.0001);
    InsertChild (1,2,0);InsertChild (1,3,1)];
  step 0.;
  let closed_width = width () in
  (* Begin input after a long quiet interval, as the blocking app loop does. *)
  Host_interaction.advance_frame ui host ~now:600. ~reduced_motion:false;
  apply [SetProp (1,ProgressValue,FloatValue 0.25)];
  step 600.;
  expect "Opening a sidebar jumps to its target on the input frame" (Float.abs (value () -. 0.0001) < 1.e-9);
  step 600.15;
  let halfway = value () and halfway_width = width () in
  expect "The app frame path does not advance sidebar interpolation"
    (halfway>0.0001 && halfway<0.25 && halfway_width>closed_width);
  apply [SetProp (1,ProgressValue,FloatValue 0.0001)];
  expect "Reversing a sidebar jumps away from displayed geometry" (value ()=halfway);
  step 600.46;
  expect "Closing a sidebar fails to settle exactly" (value ()=0.0001 && width ()=closed_width);
  expect "A completed sidebar transition keeps scheduling frames" (not (Lui_host.wants_repaint host));
  apply [SetProp (1,ProgressValue,FloatValue 0.75)];
  step 600.77;
  Host_interaction.advance_frame ui host ~now:601. ~reduced_motion:false;
  apply [SetProp (1,ProgressValue,FloatValue 1.)];
  step 601.15;
  expect "A trailing pane does not animate toward its collapsed endpoint" (value ()>0.75 && value ()<1.);
  step 601.31;
  expect "A trailing pane does not reach its collapsed endpoint" (value ()=1.);
  (* Pointer resize mirrors the direct value before the application echoes it. *)
  Lui_store.apply_op store (SetProp (1,ProgressValue,FloatValue 0.6));
  apply [SetProp (1,ProgressValue,FloatValue 0.6)];
  step 601.32;
  expect "Direct split drag creates eased catch-up" (value ()=0.6 && not (Lui_host.wants_repaint host));
  Host_interaction.advance_frame ui host ~now:602. ~reduced_motion:true;
  apply [SetProp (1,ProgressValue,FloatValue 0.2)];
  step ~reduced_motion:true 602.;
  expect "The application ignores the reduced-motion preference" (value ()=0.2);
  Host_interaction.advance_frame ui host ~now:603. ~reduced_motion:false;
  apply [SetProp (1,ProgressValue,FloatValue 0.8)];
  step 603.1;
  step ~reduced_motion:true 603.11;
  expect "Enabling reduced motion leaves an active transition" (value ()=0.8 && not (Lui_host.wants_repaint host));
  apply [SetProp (1,ProgressValue,FloatValue 0.1);DropNode 1];
  step ~reduced_motion:true 604.;
  expect "Removing a split leaves scheduled motion" (not (Lui_host.wants_repaint host));
  List.iter prerr_endline (List.rev !failures);
  check "Native frame-clock regression" (!failures=[]);
  print_endline "native sidebar animation frame clock: OK"


let () =
  let ui=Lui_window.Ui.create () in
  let host=Lui_host.create ~layout:(module Lui_layout) ~hooks:Lui_paint.default_hooks
    ~renderer:{name="split-input-test";render=(fun _ -> Bytes.empty)}
    ~width:800 ~height:600 ~scale:1. () in
  let store=Lui_host.store host and rects=Lui_window.Rects.create () in
  let apply ops=ignore (Lui_host.apply_batch host {generation=1;ops}) in
  let step now =
    Host_interaction.advance_frame ui host ~now ~reduced_motion:false;
    Host_interaction.prepare_paint ui host;
    ignore (Lui_host.repaint host);
    List.iter (fun id -> Hashtbl.replace rects id (Option.get (Lui_host.layout_rect host id))) [1;2;3];
    Lui_window.Ui.frame_done ui in
  apply [CreateNode (1,Split);CreateNode (2,Column);CreateNode (3,Column);
    SetProp (1,Gap,IntValue 3);SetProp (1,ResizeDuration,IntValue 300);
    SetProp (1,ResizeEasing,StringValue "standard");SetProp (1,ProgressValue,FloatValue 0.25);
    InsertChild (1,2,0);InsertChild (1,3,1)];
  step 0.;
  apply [SetProp (1,ProgressValue,FloatValue 0.5)];
  step 0.1;
  let before=Option.get (Lui_store.float_prop store 1 "value") in
  let first=Option.get (Lui_host.layout_rect host 2) in
  let x=first.Lui_scene.x+.first.w+.1.5 in
  ignore (Lui_window.Ui.handle ui store rects
    (Lui_window.Input.Button_down (x,100.,Lui_window.Input.Left,1,Lui_window.Input.mods_none)));
  let actions=Lui_window.Ui.handle ui store rects (Lui_window.Input.Move (x+.40.,100.)) in
  let fraction=List.find_map (function
    | Lui_window.Dispatch (ValueChanged (1,value)) -> Some value
    | _ -> None) actions in
  check "Native split dragging emits no application resize feedback" (Option.is_some fraction);
  let fraction=Option.get fraction in
  check "Native split dragging does not mirror pointer geometry immediately"
    (Float.abs (fraction-.before-.40./.797.)<1.e-6
      && Lui_store.float_prop store 1 "value"=Some fraction);
  apply [SetProp (1,ProgressValue,FloatValue fraction)];
  step 0.11;
  check "An interrupted sidebar animation continues fighting the pointer"
    (Lui_store.float_prop store 1 "value"=Some fraction && not (Lui_host.wants_repaint host));
  print_endline "native split drag interrupts sidebar motion: OK"


let () =
  let store=Lui_store.create () and rects=Lui_window.Rects.create () in
  List.iter (Lui_store.apply_op store)
    [CreateNode (1,Split);CreateNode (2,Column);CreateNode (3,Column);
     CreateNode (4,Button);CreateNode (5,TextField);SetProp (1,ProgressValue,FloatValue 0.25);
     InsertChild (1,2,0);InsertChild (1,3,1);InsertChild (2,4,0);InsertChild (3,5,0)];
  List.iter (fun (id,r) -> Hashtbl.add rects id r)
    [1,Lui_scene.rect 0. 0. 800. 600.;2,Lui_scene.rect 0. 0. 200. 600.;
     3,Lui_scene.rect 203. 0. 597. 600.;4,Lui_scene.rect 40. 40. 40. 24.;
     5,Lui_scene.rect 240. 40. 160. 24.];
  let ui=Lui_window.Ui.create () in
  let input ev=ignore (Lui_window.Ui.handle ui store rects ev) in
  let cursor id=Host_interaction.pointer_cursor ui store rects id in
  let failures=ref [] in
  let expect message value=if not value then failures:=message::!failures in
  input (Lui_window.Input.Move (201.,50.));
  expect "A split divider has no horizontal resize cursor" (cursor 1="col-resize");
  input (Lui_window.Input.Move (100.,50.));
  expect "A pane inherits a resize cursor outside the divider" (cursor 2="default");
  expect "A native button should retain the arrow cursor" (cursor 4="default");
  expect "A split ancestor hides a text cursor" (cursor 5="text");
  input (Lui_window.Input.Button_down (201.,50.,Lui_window.Input.Left,1,Lui_window.Input.mods_none));
  input (Lui_window.Input.Move (300.,50.));
  expect "Captured resize loses its cursor outside the divider" (cursor 5="col-resize");
  input (Lui_window.Input.Button_up (300.,50.,Lui_window.Input.Left,Lui_window.Input.mods_none));
  expect "Released resize retains its captured cursor" (cursor 5="text");
  List.iter (Lui_store.apply_op store)
    [CreateNode (6,Popover);CreateNode (7,Box);InsertChild (2,6,1);InsertChild (6,7,0)];
  input (Lui_window.Input.Move (201.,50.));
  expect "Popup content inherits a divider cursor from a background split" (cursor 7="default");
  Lui_store.apply_op store (SetProp (5,Cursor,StringValue "pointer"));
  expect "An explicit pointer should use the native hand" (cursor 5="pointer");
  List.iter prerr_endline (List.rev !failures);
  check "Native split cursor regression" (!failures=[]);
  print_endline "native split resize cursor: OK"


let () =
  let store=Lui_store.create () and rects=Lui_window.Rects.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1,Column); CreateNode (2,Link); CreateNode (3,Text);
      CreateNode (4,Row); CreateNode (5,Box); CreateNode (6,Box);
      CreateNode (7,Link); CreateNode (8,Box); CreateNode (9,Box);
      CreateNode (10,Link); CreateNode (11,Box);
      CreateNode (12,Link); CreateNode (13,Text);
      SetProp (12,StyleClass,StringValue "external-link");
      SetProp (2,StyleClass,StringValue "page-ref");
      SetProp (4,StyleClass,StringValue "bullet-container cursor");
      SetProp (5,StyleClass,StringValue "bullet-container");
      SetProp (6,StyleClass,StringValue "ls-page-title content title");
      SetProp (7,StyleClass,StringValue "tag");
      SetProp (8,StyleClass,StringValue "page-title");
      SetProp (9,StyleClass,StringValue "journal-title");
      SetProp (10,StyleClass,StringValue "block-ref");
      InsertChild (1,2,0); InsertChild (2,3,0); InsertChild (1,4,1);
      InsertChild (1,5,2); InsertChild (1,6,3); InsertChild (1,7,4);
      InsertChild (1,8,5); InsertChild (1,9,6); InsertChild (1,10,7);
      InsertChild (1,11,8); InsertChild (1,12,9); InsertChild (12,13,0) ];
  let ui=Lui_window.Ui.create () in
  let cursor ?(shift=false) id=Host_interaction.pointer_cursor ~shift ui store rects id in
  let failures=ref [] in
  let expect message value=if not value then failures:=message::!failures in
  List.iter (fun (id,name) ->
    expect (name ^ " lost its Shift sidebar cursor") (cursor ~shift:true id="e-resize");
    expect (name ^ " keeps its Shift cursor after release") (cursor id<>"e-resize"))
    [2,"page-ref";4,"bullet";6,"main page title";7,"tag";8,"page title";
     9,"journal title";10,"block ref";12,"external link";13,"external link label"];
  expect "Clickable bullets should show the hand cursor" (cursor 4="pointer");
  expect "Link labels should inherit the hand cursor" (cursor 3="pointer");
  expect "Block refs should show the hand cursor" (cursor 10="pointer");
  expect "A link child does not inherit the Shift cursor target" (cursor ~shift:true 3="e-resize");
  expect "A bullet without its interactive cursor class became a Shift target" (cursor ~shift:true 5<>"e-resize");
  expect "An unrelated node became a Shift cursor target" (cursor ~shift:true 11<>"e-resize");
  List.iter prerr_endline (List.rev !failures);
  check "Native Shift sidebar cursor regression" (!failures=[]);
  print_endline "native Shift sidebar cursor: OK"


let () =
  let host=Lui_host.create ~layout:(module Lui_layout) ~hooks:Lui_paint.default_hooks
    ~renderer:{name="nested-resize-test";render=(fun _ -> Bytes.empty)}
    ~width:1000 ~height:600 ~scale:1. () in
  let store=Lui_host.store host in
  let apply ops=ignore (Lui_host.apply_batch host {generation=1;ops}) in
  apply [CreateNode (1,Split);CreateNode (2,Split);CreateNode (3,Column);
    CreateNode (4,Column);CreateNode (5,Column);
    SetProp (1,ProgressValue,FloatValue 0.7);SetProp (2,ProgressValue,FloatValue 0.3);
    SetProp (1,ResizeDuration,IntValue 300);SetProp (2,ResizeDuration,IntValue 300);
    InsertChild (1,2,0);InsertChild (1,3,1);InsertChild (2,4,0);InsertChild (2,5,1)];
  Lui_host.tick host ~now:0.; ignore (Lui_host.repaint host);
  let width ()=(Option.get (Lui_host.layout_rect host 4)).Lui_scene.w in
  let original=width () in
  List.iteri (fun index right ->
    (* The direct pointer path mirrors the outer value before dispatch. *)
    Lui_store.apply_op store (SetProp (1,ProgressValue,FloatValue right));
    ignore (Host_interaction.apply_event_batch host (ValueChanged (1,right))
      {generation=1;ops=[SetProp (1,ProgressValue,FloatValue right);
        SetProp (2,ProgressValue,FloatValue (0.21 /. right))]});
    Lui_host.tick host ~now:(float (index+1) *. 0.01);
    ignore (Lui_host.repaint host);
    check "Right sidebar dragging animates the left sidebar compensation"
      (Float.abs (width () -. original) <= 1.);
    check "Direct dependent resize leaves an animation fighting the pointer"
      (not (Lui_host.wants_repaint host))) [0.55;0.8;0.65];
  print_endline "native independent sidebar resize: OK"

let () =
  let open Lui_window.Input in
  let target ?(mods = mods_none) key =
    Option.map (Host_interaction.navigation_offset ~offset:800. ~cap:2000.
      ~height:800. ~scale:2.) (Host_interaction.navigation_step key mods) in
  List.iter (fun (key, expected) ->
    check "Navigation uses the focused pane's bounds and scale" (target key = Some expected);
    check "Modified navigation stays with shortcuts" (target ~mods:{mods_none with meta=true} key = None))
    [Home, 0.; End, 2000.; Page_up, 100.; Page_down, 1500.; Arrow_up, 720.; Arrow_down, 880.];
  check "Clamp the final page" (Host_interaction.navigation_offset ~offset:1900. ~cap:2000.
    ~height:800. ~scale:2. (`Page 1.) = 2000.);
  check "Horizontal navigation stays with the widget" (target Arrow_left = None);
  print_endline "native keyboard navigation: OK"

let () =
  let first ?(menu_open=false) ?(overlay_open=false) ?(selection_bar_chrome=false)
      ?(selection_active=false) ?(initial_selection_available=false) ?(focused_in_main=false) () =
    Host_interaction.outliner_vertical_key_first ~menu_open ~overlay_open
      ~selection_bar_chrome ~selection_active ~initial_selection_available ~focused_in_main in
  check "An active outliner selection keeps vertical arrows before native navigation"
    (first ~selection_active:true ());
  check "An initial outliner selection in the main surface owns vertical arrows"
    (first ~initial_selection_available:true ~focused_in_main:true ());
  check "A focused outside pane keeps its scrolling when no selection is active"
    (not (first ~initial_selection_available:true ~focused_in_main:false ()));
  check "The document keeps scrolling when no outliner target exists"
    (not (first ~focused_in_main:true ()));
  check "Open menus keep vertical arrow navigation"
    (not (first ~menu_open:true ~selection_active:true ~initial_selection_available:true
       ~focused_in_main:true ()));
  check "Ordinary overlays keep vertical arrow navigation"
    (not (first ~overlay_open:true ~selection_active:true ~initial_selection_available:true
       ~focused_in_main:true ()));
  check "Selection chrome keeps outliner arrows over its overlay"
    (first ~overlay_open:true ~selection_bar_chrome:true ~selection_active:true ());
  print_endline "native outliner vertical key ownership: OK"

let () =
  let store = Lui_store.create () in
  Lui_store.apply_batch store {generation=1;ops=[
    CreateNode (1,Scroll); CreateNode (2,Column); CreateNode (3,Scroll);
    CreateNode (4,Scroll); InsertChild (2,3,0); InsertChild (2,4,1)]};
  let pane ?(overlay=0) ?modal ?(scrollable=fun id -> id=3 || id=4) focused_pane =
    Host_interaction.navigation_pane store ~overlay ~modal ~focused_pane ~main:(fun () -> 1) ~scrollable in
  check "Document navigation falls back to main only without a focused pane"
    (pane 0 = 1 && pane 4 = 4);
  check "A focused dialog pane wins over the first scroller"
    (pane ~overlay:2 ~modal:2 4 = 4);
  check "A modal never pages the background"
    (pane ~overlay:2 ~modal:2 1 = 3 && pane ~overlay:2 ~modal:2 ~scrollable:(fun _ -> false) 1 = 0);
  check "Nonmodal popups keep ownership" (pane ~overlay:2 1 = 0);
  print_endline "native navigation scope: OK"

let () =
  let store = Lui_store.create () in
  let nodes = Host_interaction.geometry_nodes () in
  let apply ops =
    let batch = { generation=1; ops } in
    Lui_store.apply_batch store batch;
    Host_interaction.update_geometry_nodes nodes store batch in
  let measure width =
    Host_interaction.frame_changes nodes ~store ~scale:2.
      ~rect_of:(function
        | 1 -> Lui_scene.rect 80. 30. 2000. 1600.
        | 2 -> Lui_scene.rect 88. 70. width 1000.
        | _ -> failwith "Unexpected frame observer") in
  apply [CreateNode (1, Column); CreateNode (2, Column); InsertChild (1,2,0);
         SetProp (2, FrameEnabled, BoolValue true)];
  check "Gallery receives its logical pane dimensions"
    (measure 1880. = [FrameChanged (2,4.,20.,940.,500.)]);
  check "Stable layout never dispatches a repeated frame" (measure 1880. = []);
  check "Resizing the pane reflows the grid"
    (measure 900. = [FrameChanged (2,4.,20.,450.,500.)]);
  apply [DetachSubtree 1];
  check "Detached views release frame observers" (measure 400. = [])

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, MenuItem);
      SetProp (1, AccessibilityIdentifier, StringValue "property-submenu-trigger-7");
      CreateNode (2, MenuItem); CreateNode (3, Text); InsertChild (1,3,0) ];
  let paint ?(hovered=0) ~keyboard id = Host_interaction.property_menu_paint_state store ~keyboard ~hovered id in
  let focused = {Lui_paint.state_neutral with focused=true; focus_within=true} in
  let keyboard = {focused with focus_visible=true} in
  check "Pointer dismissal leaves no highlight on the property submenu trigger"
    (paint ~keyboard:false 1 {focused with hovered=true} = Lui_paint.state_neutral);
  check "Returning the pointer still highlights the trigger"
    (paint ~keyboard:false ~hovered:1 1 focused).hovered;
  check "The trigger label is inside the hover area"
    (paint ~keyboard:false ~hovered:3 1 focused).hovered;
  check "Moving over another row clears the restored keyboard highlight"
    (paint ~keyboard:false ~hovered:2 1 keyboard = Lui_paint.state_neutral);
  check "Keyboard navigation retains the trigger highlight"
    (paint ~keyboard:true 1 keyboard = keyboard);
  check "Other menu items keep their normal focus treatment"
    (paint ~keyboard:false 2 focused = focused)

let () =
  let store = Lui_store.create () and ui = Lui_window.Ui.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, MenuTrigger); CreateNode (2, DropdownMenu);
      CreateNode (3, MenuTrigger); SetProp (3, TextValue, StringValue "Align");
      CreateNode (4, DropdownMenu); CreateNode (5, MenuItem);
      CreateNode (6, MenuItem); SetProp (6, TextValue, StringValue "Copy");
      SetProp (6, PressEnabled, BoolValue true);
      InsertChild (1,2,0); InsertChild (2,3,0); InsertChild (3,4,0);
      InsertChild (4,5,0); InsertChild (2,6,1) ];
  let hover = Host_interaction.hover_submenu ui store in
  let menu () = Lui_window.Ui.open_menu ui in
  hover [1];
  check "Hover cannot open the root menu" (menu () = 0);
  ignore (Lui_window.Ui.open_accessible_menu ui store 1);
  hover [3;2;1];
  check "Hover opens Align without a click" (menu () = 4);
  hover [5;4;3;2;1];
  check "Moving into Align keeps the child open" (menu () = 4);
  hover [6;2;1];
  check "The sibling row restores the parent" (menu () = 2);
  Lui_store.apply_op store (SetProp (3, Enabled, BoolValue false));
  hover [3;2;1];
  check "Disabled triggers stay closed" (menu () = 2);
  Lui_store.apply_op store (SetProp (3, Enabled, BoolValue true));
  let rects = Lui_window.Rects.create () in
  List.iter (fun (id, r) -> Hashtbl.add rects id r)
    [ 1, Lui_scene.rect 0. 0. 160. 24.; 2, Lui_scene.rect 0. 24. 160. 48.;
      3, Lui_scene.rect 0. 24. 160. 24.; 4, Lui_scene.rect 160. 24. 120. 24.;
      5, Lui_scene.rect 160. 24. 120. 24.; 6, Lui_scene.rect 0. 48. 160. 24. ];
  let open Lui_window in
  Ui.set_content_rect ui (Rects.get rects);
  let pointer x y input =
    let path = hit_path store rects ~x ~y in
    ignore (Host_interaction.handle_menu_pointer ui store path input (fun () ->
        Ui.handle ui store rects input));
    ignore (Ui.store_changed ui store) in
  pointer 60. 36. (Move (60., 36.));
  check "Move onto Align reveals the submenu" (menu () = 4);
  pointer 60. 36. (Button_down (60., 36., Left, 1, Input.mods_none));
  pointer 60. 36. (Button_up (60., 36., Left, Input.mods_none));
  check "Clicking the hovered trigger keeps Align open" (menu () = 4);
  pointer 60. 60. (Move (60., 60.));
  let actions = Ui.handle ui store rects (Input.Key_down (Return, Input.mods_none, false)) in
  check "Enter after moving directly to Copy activates Copy"
    (List.exists (function Dispatch (Press 6) -> true | _ -> false) actions)

let () =
  (* A promoted popup escapes the scroll clip of every ancestor outside
     itself, while ordinary content inside the popup stays clipped by the
     popup surface when that surface scrolls. *)
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, Scroll); CreateNode (2, Popover); CreateNode (3, Column);
      CreateNode (4, DropdownMenu); CreateNode (5, MenuItem); CreateNode (6, MenuItem);
      CreateNode (7, Column);
      InsertChild (1,2,0); InsertChild (2,3,0); InsertChild (3,4,0);
      InsertChild (4,5,0); InsertChild (2,6,1); InsertChild (1,7,1) ];
  let rect_of = function
    | 1 -> Lui_scene.rect 0. 0. 800. 600.
    | 2 -> Lui_scene.rect 10. 10. 100. 34.
    | 4 -> Lui_scene.rect 120. 100. 80. 15.
    | _ -> Lui_scene.rect 0. 0. 0. 0. in
  let clip id frame = Host_interaction.clip_to_scroll_ancestors ~store ~rect_of id frame in
  let item_frame = Lui_scene.rect 120. 100. 80. 20. in
  check "A nested promoted popup escapes the collapsed parent popover clip"
    (clip 4 item_frame = item_frame);
  check "Menu items inside the nested popup escape the parent popover clip"
    ((clip 5 item_frame).h > 0.);
  check "Ordinary rows inside the popover stay clipped by its scroll frame"
    ((clip 6 item_frame).h = 0.);
  check "Ordinary content outside any popup keeps its ancestor scroll clip"
    ((clip 7 (Lui_scene.rect 0. 590. 40. 40.)).h = 10.);
  Lui_store.apply_op store (SetProp (4, Overflow, StringValue "scroll"));
  let clipped_by_own_popup = clip 5 item_frame in
  check "Items inside a scrollable popup are still clipped by the popup surface"
    (clipped_by_own_popup.h = 15. && clipped_by_own_popup.x = 120.)
