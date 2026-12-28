(* Melange host for the settings/sidebar merge scenarios in
   Shared_scenarios_sidebar. *)

open Test_check

let host () : (Model.t, Action.t) Shared_scenarios_sidebar.host =
  { base = Test_drive.shared_host ()
  ; storage_set = Ui_services.storage_set
  ; toggle_nav =
      (fun nav checked ->
        match Sidebar_state.current () with
        | Some st -> Sidebar_state.toggle_nav st nav checked
        | None -> check "sidebar state mounted" false)
  ; set_theme = (fun m -> Settings_view.use_mode m)
  ; set_language = (fun m -> Settings_view.set_language m)
  }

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
  ignore (Fake_worker.install Test_drive.worker_handler);
  ignore (Test_drive.mount ());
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
  class_navigation ~finish

let () =
  Installed_plugins.install ();
  Plugin_test.run run
