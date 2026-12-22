(* Melange host for the settings/sidebar merge scenarios in
   Shared_scenarios_sidebar — reuses the session Test_drive mounts, so
   run () must be invoked while that session is live. *)

open Test_check

let push_item key title : Sidebar_state.item =
  { Sidebar_state.key
  ; kind = "page"
  ; uuid = None
  ; title
  ; icon = None
  ; breadcrumb = []; breadcrumb_watch = ([], false)
  ; blocks = []
  ; linked_refs = []
  ; page_ref = Some title
  ; page = None
  ; props_collapsed = true
  ; collapsed = false
  }

let host () : (Model.t, Action.t) Shared_scenarios_sidebar.host =
  { base = Test_drive.shared_host ()
  ; storage_set = Ui_services.storage_set
  ; toggle_right_sidebar =
      (fun () ->
        Runtime.send Action.Toggle_right_sidebar;
        Runtime.flush ())
  ; push_right_item =
      (fun key title ->
        match Sidebar_state.current () with
        | Some st -> Sidebar_state.push_item st (push_item key title)
        | None -> check "sidebar state mounted" false)
  ; toggle_nav =
      (fun nav checked ->
        match Sidebar_state.current () with
        | Some st -> Sidebar_state.toggle_nav st nav checked
        | None -> check "sidebar state mounted" false)
  ; set_theme = (fun m -> Settings_view.use_mode m)
  ; set_language = (fun m -> Settings_view.set_language m)
  }

(* ---------- strip pane helpers ----------
   the tiling layout replaces legacy sidebar panels with strip panes:
   page/block/search items open as layout leaves keyed by payload, and
   each leaf instance owns its editor scope ("sidebar-pane-<leaf_id>") *)

let strip_leaf payload =
  match !Layout_state.st_ref with
  | Some lst ->
      let layout = Runtime.signal_get lst.Layout_state.layout in
      List.find_opt
        (fun (leaf : Layout_model.leaf) -> leaf.Layout_model.payload = payload)
        layout.Layout_model.strip
  | None -> None

let strip_leaf_id payload =
  Option.map (fun (leaf : Layout_model.leaf) -> leaf.Layout_model.leaf_id) (strip_leaf payload)

let close_all_strip () =
  match !Layout_state.st_ref with
  | Some lst ->
      let layout = Runtime.signal_get lst.Layout_state.layout in
      List.iter
        (fun (leaf : Layout_model.leaf) ->
          Layout_state.close_strip_leaf lst leaf.Layout_model.leaf_id)
        layout.Layout_model.strip
  | None -> ()

let pane_node leaf_id =
  Test_drive.first
    (Printf.sprintf "prop:accessibility-identifier=\"strip-pane-%d\"" leaf_id)

let pane_scope leaf_id = Printf.sprintf "sidebar-pane-%d" leaf_id

let cmdk_instance_ownership ~finish () =
  let module C = Cmdk_state in
  let module M = Drive.Model in
  let session = Test_drive.s () in
  let state = Option.get (Sidebar_state.current ()) in
  let main = Option.get !C.latest_t in
  let previous_view = C.get main and previous_services = !C.services_ref in
  let previous_items = Runtime.signal_get state.items in
  let model = Drive.Session.read_model session in
  let panel query = { (push_item ("search-" ^ query) query) with kind = "search" } in
  let first = panel "Instance action" and second = panel "Second query" in
  let rec find pred node =
    if pred node then Some node else
      List.find_map (find pred) (M.children session.Drive.Session.tree node.M.id) in
  let in_pane leaf_id pred =
    Option.get (Option.bind (pane_node leaf_id) (find pred)) in
  let input leaf_id = in_pane leaf_id (fun node -> Test_drive.has_tok node "cp__cmdk-search-input") in
  let cleanup () =
    close_all_strip ();
    Runtime.flush ();
    Sidebar_state.set_items state previous_items;
    C.services_ref := previous_services;
    C.set main previous_view;
    if (Drive.Session.read_model session).Model.left_sidebar_open <> model.Model.left_sidebar_open then
      Runtime.send Action.Toggle_left_sidebar;
    if (Drive.Session.read_model session).Model.right_sidebar_open <> model.Model.right_sidebar_open then
      Runtime.send Action.Toggle_right_sidebar in
  let run () =
    let catalog = Cmdk_host.services () in
    C.services_ref := Some {catalog with
      Cmdk_services.commands = (fun () ->
        [{Cmdk_services.id = "ui/toggle-left-sidebar"; label = "Instance action";
          i18n = false; sc = ""; dev = false}]);
      plugin_commands = (fun () -> [])};
    if not model.Model.right_sidebar_open then Runtime.send Action.Toggle_right_sidebar;
    Sidebar_state.push_item state first;
    Sidebar_state.push_item state second;
    Runtime.flush ();
    let first_payload = Layout_model.Search "Instance action"
    and second_payload = Layout_model.Search "Second query" in
    Test_drive.after 10 (fun () ->
      let first_leaf = Option.get (strip_leaf_id first_payload)
      and second_leaf = Option.get (strip_leaf_id second_payload) in
      Runtime.flush ();
      Drive.Session.text_changed session (input second_leaf).M.id "Different query";
      Runtime.flush ();
      check "sidebar query edits remain local and do not steal the modal owner"
        (M.string_prop (input first_leaf) "text" = Some "Instance action"
         && M.string_prop (input second_leaf) "text" = Some "Different query"
         && (match !C.latest_t with Some current -> current == main | None -> false));
      let action = in_pane first_leaf (fun node ->
        Test_drive.attr_val node "data-item-key" = Some "cmd-ui/toggle-left-sidebar") in
      let target = List.hd (M.children session.Drive.Session.tree action.M.id) in
      Drive.Session.press session target.M.id;
      Runtime.flush ();
      check "sidebar actions keep each sidebar query local"
        (M.string_prop (input first_leaf) "text" = Some "Instance action"
         && M.string_prop (input second_leaf) "text" = Some "Different query");
      cleanup ();
      finish ()) in
  try run () with exn -> cleanup (); raise exn

(* fixture uuids for the block occurrence tree *)
let inst_parent_u = "bb000000-0000-4000-8000-000000000101"
let inst_target_u = "bb000000-0000-4000-8000-000000000102"
let inst_before_u = "bb000000-0000-4000-8000-000000000103"
let inst_child_u = "bb000000-0000-4000-8000-000000000104"

let flat_ent uuid parent order title =
  let kw s = Wire.Keyword s in
  Wire.Map
    [ kw "block/uuid", Wire.Uuid uuid
    ; kw "db/id", Wire.Int 9
    ; kw "block/title", Wire.String title
    ; kw "block/parent-uuid", Wire.Uuid parent
    ; kw "block/order", Wire.String order
    ]

let block_instance_ownership ~finish () =
  let module E = Editor_state in
  let module A = Editor_actions in
  let module M = Drive.Model in
  let session = Test_drive.s () in
  let state = Option.get (Sidebar_state.current ()) in
  let previous_items = Runtime.signal_get state.items and previous_editor = E.read () in
  let previous_reader = !Runtime.read_model in
  let was_open = (Drive.Session.read_model session).Model.right_sidebar_open in
  (* instance-target appears in two strip panes: nested inside
     instance-parent's tree (after instance-before) and as the root of
     its own block pane — each pane instance owns its rendered
     occurrence independently *)
  Hashtbl.replace Test_drive.blocks_fixture_children inst_parent_u
    [ flat_ent inst_before_u inst_parent_u "a0" "before"
    ; flat_ent inst_target_u inst_parent_u "a1" "target"
    ; flat_ent inst_child_u inst_target_u "a0" "child" ];
  Hashtbl.replace Test_drive.blocks_fixture_children inst_target_u
    [ flat_ent inst_child_u inst_target_u "a0" "child" ];
  let block_panel key uuid title =
    { (push_item key title) with Sidebar_state.kind = "block"; uuid = Some uuid } in
  let parent_panel = block_panel "instance-parent-pane" inst_parent_u "parent"
  and target_panel = block_panel "instance-target-pane" inst_target_u "target" in
  let rec scope_of node =
    let attrs = match M.string_prop node "data-attrs" with
      | Some encoded -> Lui_protocol.data_attrs_decode encoded | None -> [] in
    match List.assoc_opt "data-cid" attrs with
    | Some _ as scope -> scope
    | None -> List.find_map scope_of (M.children session.Drive.Session.tree node.M.id)
  in
  let scope_in_pane leaf_id =
    Option.get (Option.bind (pane_node leaf_id) scope_of)
  in
  let cleanup () =
    Hashtbl.remove Test_drive.blocks_fixture_children inst_parent_u;
    Hashtbl.remove Test_drive.blocks_fixture_children inst_target_u;
    close_all_strip ();
    Runtime.flush ();
    Runtime.read_model := previous_reader;
    Sidebar_state.set_items state previous_items;
    E.set (fun _ -> previous_editor);
    if (Drive.Session.read_model session).Model.right_sidebar_open <> was_open then
      Runtime.send Action.Toggle_right_sidebar
  in
  (try
    if not was_open then Runtime.send Action.Toggle_right_sidebar;
    Runtime.read_model := (fun () -> {(previous_reader ()) with Model.repo = Some "logseq_db_test"});
    E.set (fun editor -> {editor with E.editing = None});
    let crafted = { parent_panel with Sidebar_state.blocks =
      [block ~children:[block inst_before_u "before"; block inst_target_u "target"] inst_parent_u "parent"] } in
    check "sidebar page refreshes for a changed descendant"
      (Sidebar_state.item_hits
        [Subs_state.watch_key_uuid "entity" inst_target_u] crafted);
    Sidebar_state.push_item state parent_panel;
    Sidebar_state.push_item state target_panel;
    Runtime.flush ();
    Test_drive.after 12 (fun () ->
      let parent_leaf = Option.get (strip_leaf_id (Layout_model.Block inst_parent_u))
      and target_leaf = Option.get (strip_leaf_id (Layout_model.Block inst_target_u)) in
      let page_scope = scope_in_pane parent_leaf and root_scope = scope_in_pane target_leaf in
      check "sidebar repeated instances have distinct rendered owners" (page_scope <> root_scope);
      let check_order () =
        List.iter (fun (scope, parent, index, previous) ->
          let found = Option.map (fun (parent, index) ->
            Option.bind parent (fun block -> block.Model.block_uuid), index)
              (E.find_parent_in_scope ~scope inst_target_u) in
          check "sidebar occurrence resolves its own parent and index" (found = Some (parent, index));
          A.select_single_in ~scope inst_target_u;
          check "sidebar occurrence keeps its own previous sibling"
            (Option.bind (E.prev_sibling inst_target_u) (fun block -> block.Model.block_uuid) = previous))
          [page_scope, Some inst_parent_u, 1, Some inst_before_u;
           root_scope, None, 0, None]
      in
      check_order ();
      (* closing the nested occurrence's pane retires its ownership but
         leaves the root occurrence untouched — strip reordering is not
         implemented yet, so the reorder-preserves-identity section of
         the legacy test is deferred to the strip-reorder follow-up *)
      (match !Layout_state.st_ref with
       | Some lst -> Layout_state.close_strip_leaf lst parent_leaf
       | None -> check "layout state mounted" false);
      Runtime.flush ();
      Test_drive.after 6 (fun () ->
        check "closing a sidebar occurrence retires its source and selection"
          (E.outliner_blocks_in_scope page_scope = None
           && E.selection_scope () <> page_scope);
        check "the surviving occurrence keeps its ownership"
          (E.outliner_blocks_in_scope root_scope <> None);
        cleanup ();
        finish ()))
  with exn -> cleanup (); raise exn)

let class_navigation ~finish =
  let module M = Drive.Model in
  let session = Test_drive.s () in
  let st = Option.get (Sidebar_state.current ()) in
  let was_open = (Drive.Session.read_model session).Model.left_sidebar_open in
  let checked = Runtime.signal_get st.nav_checked in
  let hash = Ui_services.nav_hash () in
  let toggle () = Runtime.send Action.Toggle_left_sidebar; Runtime.flush () in
  if not was_open then toggle ();
  Runtime.signal_set st.nav_checked [ "tag/assets"; "tag/tasks" ];
  Sidebar_state.load_nav_tag_uuids (Runtime.repo ()) st;
  let rec check_links = function
    | [] ->
        Ui_services.nav_set_hash hash;
        ignore (Runtime.take_nav_mark ());
        Runtime.signal_set st.nav_checked checked;
        if not was_open then toggle ();
        finish ()
    | (nav, title, uuid) :: rest ->
        let target =
          List.find_map (fun node ->
            if Test_drive.has_tok node "tag-view-nav" && Test_drive.has_tok node nav then
              List.find_opt
                (fun child ->
                  Hashtbl.find_opt child.M.props "press-enabled"
                  = Some (Lui_protocol.BoolValue true))
                (M.children session.Drive.Session.tree node.M.id)
            else None)
            (M.all_nodes session.Drive.Session.tree)
        in
        Option.iter (Test_drive.click_node) target;
        Test_drive.after 10 (fun () ->
          check ("Sidebar opens the " ^ title ^ " class UUID")
            (Option.is_some target
             && Ui_services.nav_hash () = Runtime.nav_hash ("#/page/" ^ uuid));
          check_links rest)
  in
  Test_drive.after 10 (fun () -> check_links Test_drive.sidebar_classes)

let run ~finish =
  (* The recording host tests preferences and remounts without a bundler.
     Supply a loaded dictionary instead of relying on a swallowed loader error. *)
  let previous_dictionary=Hashtbl.find_opt I18n.locale_tbls "fr" in
  Hashtbl.replace I18n.locale_tbls "fr"
    (Some (I18n.tbl_of_text "sidebar-locale-fixture" "{:nav/journals \"Fixture journals\"}"));
  Fun.protect ~finally:(fun () ->
    match previous_dictionary with
    | Some value -> Hashtbl.replace I18n.locale_tbls "fr" value
    | None -> Hashtbl.remove I18n.locale_tbls "fr")
    (fun () -> Shared_scenarios_sidebar.all (host ()));
  let was_open = (Runtime.model ()).Model.left_sidebar_open in
  let toggle () = Runtime.send Action.Toggle_left_sidebar; Runtime.flush () in
  if not was_open then toggle ();
  let st = Option.get (Sidebar_state.current ()) in
  Sidebar_state.toggle_menu st "nav-edit";
  Runtime.flush ();
  toggle ();
  check "closing a dock dismisses its owned menu"
    (Runtime.signal_get st.open_menu = "");
  toggle ();
  check "reopening a dock does not resurrect its old menu"
    (Runtime.signal_get st.open_menu = "");
  if not was_open then toggle ();
  (* strip panel reordering (pointer + keyboard) is not implemented in
     the tiling layout yet — the legacy pointer_reorder suite returns
     with the strip-reorder follow-up *)
  block_instance_ownership ~finish:(fun () ->
    cmdk_instance_ownership ~finish:(fun () ->
      class_navigation ~finish:finish) ()) ()
