module U = Unicode_samples

(* Run the same shared views against the web and native recording hosts. *)
open Test_check
module M = Drive.Model
module S = Drive.Session
module P = Lui_protocol

let nodes s = M.all_nodes s.S.tree
let class_has n cls =
  List.mem cls
    (String.split_on_char ' '
       (Option.value (M.string_prop n "style-class") ~default:""))

let button_properties n =
  List.fold_left
    (fun props p ->
      match Hashtbl.find_opt n.M.props (Lui_wire_schema.property_name p) with
      | Some v -> P.Property_map.add p v props
      | None -> props)
    P.Property_map.empty [ P.TextValue; P.AccessibilityLabel ]

let button_label node =
  match M.string_prop node "accessibility-label" with
  | Some _ as label -> label
  | None -> M.string_prop node "text"

let localization () =
  let previous_language = Platform.local_storage_get "preferred-language" in
  let previous_dictionary = Hashtbl.find_opt I18n.locale_tbls "zh-CN" in
  let previous_flush = !Runtime.app_flush in
  let previous_settings = !Settings_state.st in
  let previous_cmdk_services = !Cmdk_state.services_ref in
  Settings_state.st:=None;
  Fun.protect ~finally:(fun () ->
    (match previous_language with
     | Some language -> Platform.local_storage_set "preferred-language" language
     | None -> Platform.local_storage_remove "preferred-language");
    (match previous_dictionary with
     | Some dictionary -> Hashtbl.replace I18n.locale_tbls "zh-CN" dictionary
     | None -> Hashtbl.remove I18n.locale_tbls "zh-CN");
    Runtime.app_flush:=previous_flush;
    Cmdk_state.services_ref:=previous_cmdk_services;
    Settings_state.st:=previous_settings) (fun () ->
    let group_labels = Cmdk_state.[
      G_create,"create","Translated Create";
      G_current_page,"current-page","Translated Current page";
      G_nodes,"nodes","Translated Nodes";
      G_recently_updated,"recently-updated","Translated Recently updated";
      G_commands,"commands","Translated Commands";
      G_files,"files","Translated Files";
      G_filters,"filters","Translated Filters";
      G_codes,"codes","Translated Code";
      G_themes,"themes","Translated Themes"] in
    let dictionary=Hashtbl.create 16 in
    List.iter (fun (_,key,value) -> Hashtbl.add dictionary ("cmdk.group/" ^ key) value)
      group_labels;
    List.iter (fun (key,value) -> Hashtbl.add dictionary key value)
      ["nav/settings","Translated Settings";
       "settings/general","Translated General";
       "settings/editor","Translated Editor";
       "settings/keymap","Translated Keymap";
       "settings/advanced","Translated Advanced";
       "settings/features","Translated Features";
       "settings.general/current-version","Translated Version";
       "view.table/group-page-name","Translated Page name";
       "view.filter/custom-date","Translated Custom date";
       "header/more","Translated More";
       "nav/skip-to-main-content","Translated Skip";
       "settings.sync-server/url","Translated Sync server";
       "page/not-found-title","Translated Not Found";
       "library/add-existing-pages","Translated Add Pages";
       "library/add-pages","Translated Move";
       "view.table/select-column","Translated Select column";
       "view/all","Translated All";
       "cmdk/current-page-badge","Translated Current Page badge"];
    Hashtbl.replace I18n.locale_tbls "zh-CN" (Some dictionary);
    Platform.local_storage_set "preferred-language" "\"zh-CN\"";
    check "Library keeps the localized action when count-specific forms are unavailable"
      (List.map I18n.library_move_label [0;1;2]
       = ["Translated Move";"Translated Move (1)";"Translated Move (2)"]);
    Hashtbl.add dictionary "library/move-many" "Move translated {1}";
    eqs "Library uses the localized count form when available" "Move translated 2"
      (I18n.library_move_label 2);
    check "Locale fixture loads after application modules initialize"
      (I18n.t "settings/general"="Translated General");
    let view_ent title =
      Option.get (Views_wire.decode_view_ent (Wire.Map
        [Wire.kw "block/uuid",Wire.Uuid "locale-view";
         Wire.kw "db/id",Wire.Int 42;
         Wire.kw "block/title",Wire.String title;
         Wire.kw "logseq.property.view/feature-type",Wire.kw "all-pages"])) in
    check "Default table view titles created in another locale render localized"
      (Views_state.display_title (view_ent "All")="Translated All"
       && Views_state.display_title (view_ent "Tous")="Translated All"
       && Views_state.display_title (view_ent {js|全部|js})="Translated All");
    check "Renamed table views keep their exact custom title"
      (Views_state.display_title (view_ent "Project All")="Project All");
    List.iter (fun (operator,label) ->
      eqs "Numeric comparison labels remain mathematical symbols in every locale" label (I18n.operator_text operator))
      ["number-gt",">";"number-lt","<";"number-gte",">=";"number-lte","<="];
    check "Unknown filter operators fail instead of displaying a different operation"
      (try ignore (I18n.operator_text "unknown-operator");false with Invalid_argument _ -> true);
    let services = {(Cmdk_host.services ()) with
      i18n=I18n.t;repo=(fun () -> None);commands=(fun () -> []);
      route_is_page=(fun () -> true);route_page_uuid=(fun () -> Some "locale-page")} in
    Cmdk_state.services_ref:=Some services;
    let result_groups=Cmdk_state.group_order Cmdk_state.initial_view "fixture" [] 0 in
    List.iter (fun (group:Cmdk_state.group) ->
      let _,_,expected=List.find (fun (gid,_,_) -> gid=group.gid) group_labels in
      eqs "Search result groups use the initialized dictionary" expected group.gtitle)
      result_groups;
    let columns=ref [] in
    let session=S.mount ~registry:(Views_drive.registry ())
      ~profile:Logseq_el.web_profile ~initial:Model.initial
      ~reducer:(fun model () -> model)
      ~view:(fun context model _ ->
        Settings_state.ensure context;
        let search_state=Cmdk_state.make ~register:false context.Lui_ui.ui_scheduler services in
        columns:=Views_table.build_columns
          (Views_state.make ~sched:context.Lui_ui.ui_scheduler
             ~kind:Views_state.KAllPages ~feature:"locale-columns" ~owner:Wire.Nil) [];
        Lui_elements.column
          (Page_menu.global_items ()
           @ List.mapi (fun i item -> Settings_navigation.nav_item ~clear:ignore ~key:("locale-nav-"^string_of_int i) item)
               (Settings_page.nav_items ())
           @ [Settings_page.general_pane context;
              Chrome.dots_button; Chrome.skip_to_main; Chrome.not_found_page;
              Settings_url_view.sync_body model;
              Page.library_add_pages_button "locale-library";Cmdk_view.badge_el services "locale-badge"]
           @ List.map (fun (gid,key,_) -> Lui_elements.column ~key:("locale-group-" ^ key)
              [Cmdk_view.group_header services search_state
               {Cmdk_state.gid;gtitle=Cmdk_view.gid_label services gid;gitems=[];
                gtotal=0;glimit=5;gexpanded=false;gfilter_active=false}]) group_labels)) () in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
      let texts=List.filter_map (fun n -> M.string_prop n "text") (nodes session) in
      List.iter (fun value -> check ("Late locale reaches " ^ value) (List.mem value texts))
        ["Translated Settings";"Translated General";"Translated Editor";
         "Translated Keymap";"Translated Advanced";"Translated Features";
         "Translated Version";"Translated Skip";"Translated Not Found";
         "Translated Sync server";"Translated Add Pages"];
      List.iter (fun (_,_,value) -> check ("Localized search heading: " ^ value)
          (List.mem value texts)) group_labels;
      check "Search current-page badge resolves its own late locale entry"
        (List.mem "Translated Current Page badge" texts);
      check "Late locale reaches the retained More recipe"
        (List.exists (fun n -> M.string_prop n "accessibility-label"=Some "Translated More") (nodes session)));
    check "Built-in view columns resolve the initialized locale"
      (List.exists (fun (column:Views_state.column) -> column.c_name="Translated Page name") !columns);
    check "Selection column resolves the initialized locale"
      (List.exists (fun (column:Views_state.column) -> column.c_name="Translated Select column") !columns);
    check "Timestamp choices resolve the initialized locale"
      (List.exists (fun (_,label) -> label="Translated Custom date") (I18n.timestamp_options ())))

let show_brackets_rendering ~registry ~profile =
  let previous_model = !Runtime.read_model
  and previous_model_source = !Runtime.model_source in
  let repo = "show-brackets-rendering-fixture" in
  let uuid = "00000000-0000-0000-0000-000000000001" in
  let nested_uuid = "00000000-0000-0000-0000-000000000002" in
  let config enabled =
    Wire.Map [Wire.kw "ui/show-brackets?", Wire.Bool enabled]
  in
  let current = ref {Model.initial with repo=Some repo; graph_config=Wire.Map []} in
  Runtime.read_model := (fun () -> !current);
  Render_inline.prime_ref_metas ["Show Brackets Target", uuid];
  Render_inline.prime_pull_meta ~name:"Show Brackets Nested Block"
    ~uuid:nested_uuid
    ~entity:(Wire.Map
      [Wire.kw "block/uuid", Wire.Uuid nested_uuid;
       Wire.kw "block/title", Wire.String
         "Baseline journal: review [[Show Brackets Target]]"]);
  let session = S.mount ~registry ~profile ~initial:!current
    ~reducer:(fun model action ->
      let updated = Update.update model action in
      current := updated;
      updated)
    ~view:(fun _ model_source _ ->
      Runtime.model_source := Some model_source;
      Lui_elements.row
        (Render_inline.parse ~self:"show-brackets-page"
           ("[[Show Brackets Target]] [[" ^ uuid ^ "]] [[" ^ nested_uuid ^ "]] "
            ^ "[Atlas alias]([[Show Brackets Target]]) "
            ^ "[UUID alias]([[" ^ uuid ^ "]]) "
            ^ "[Website](https://example.com)"))) () in
  let bracket_count () =
    List.fold_left (fun count node ->
      match M.string_prop node "text" with
      | Some "[[" | Some "]]" -> count + 1
      | _ -> count) 0 (nodes session)
  in
  let reference_link_ids () =
    nodes session
    |> List.filter (fun node ->
      node.M.kind = "link" && M.string_prop node "url" = Some "#")
    |> List.map (fun node -> node.M.id)
    |> List.sort Int.compare
  in
  let data_attr node key =
    match M.string_prop node "data-attrs" with
    | Some attrs -> List.assoc_opt key (P.data_attrs_decode attrs)
    | None -> None
  in
  let rec text_content node =
    match M.string_prop node "text" with
    | Some text -> text
    | None ->
        String.concat ""
          (List.map text_content (M.children session.S.tree node.M.id))
  in
  let alias_link label =
    List.find_opt (fun node ->
      node.M.kind = "link" && text_content node = label)
      (nodes session)
  in
  let is_page_alias label =
    match alias_link label with
    | Some node ->
        class_has node "page-ref"
        && M.string_prop node "url" = Some "#"
        && data_attr node "data-ref" = Some "show brackets target"
        && data_attr node "data-uuid" = Some uuid
    | None -> false
  in
  let check_brackets expected label =
    let actual = bracket_count () in
    check (Printf.sprintf "%s (expected %d, got %d)" label expected actual)
      (actual = expected)
  in
  Fun.protect
    ~finally:(fun () ->
      ignore (Lui_app.dispose session.S.app);
      Runtime.read_model := previous_model;
      Runtime.model_source := previous_model_source)
    (fun () ->
      let link_ids = reference_link_ids () in
      check "Reference and alias links are mounted" (List.length link_ids = 6);
      check_brackets 12 "Show brackets defaults to visible for page aliases";
      check "Name-target alias renders as an internal page reference"
        (is_page_alias "Atlas alias");
      check "UUID-target alias renders as an internal page reference"
        (is_page_alias "UUID alias");
      check "External Markdown URLs remain external links"
        (List.exists (fun node ->
           node.M.kind = "link" && class_has node "external-link"
           && M.string_prop node "url" = Some "https://example.com")
           (nodes session));
      let publish enabled =
        ignore (Lui_app.send session.S.app
          (Action.Graph_config_loaded (repo, config enabled)));
        S.flush session
      in
      publish false;
      check_brackets 0 "Show brackets off hides delimiters in resolved block titles";
      check "Show brackets off preserves page alias labels"
        (is_page_alias "Atlas alias" && is_page_alias "UUID alias");
      check "Show brackets off retains reference link identities"
        (reference_link_ids () = link_ids);
      publish true;
      check_brackets 12 "Show brackets on restores page-alias delimiters";
      check "Show brackets on preserves page alias labels"
        (is_page_alias "Atlas alias" && is_page_alias "UUID alias");
      check "Show brackets on retains reference link identities"
        (reference_link_ids () = link_ids);
      ignore (Lui_app.send session.S.app
        (Action.Graph_config_loaded
          (repo, Wire.Map [Wire.kw "ui/show-brackets?", Wire.String "false"])));
      S.flush session;
      check_brackets 12 "Show brackets ignores a non-boolean graph setting")

let index_progress_visibility ~registry ~profile =
  let repo = "index-progress" in
  let session = S.mount ~registry ~profile
      ~initial:{ Model.initial with repo = Some repo }
      ~reducer:Update.update
      ~view:(fun _ model _ -> Index_progress.view model) () in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app))
    (fun () ->
      let progress target status percent =
        ignore (Lui_app.send session.S.app (Action.Search_index_progress
          { Model.ip_repo = target; ip_status = status; ip_stage = "search-index";
            ip_progress = percent; ip_build_id = Some "build" }));
        S.flush session in
      let visible () = List.exists (fun n -> n.M.kind = "progress") (nodes session) in
      progress "other" "running" 20;
      check "Indexing in another graph leaves the toolbar clear" (not (visible ()));
      progress repo "running" 42;
      check "The toolbar shows the worker percentage while indexing"
        (visible () && List.exists (fun n -> M.string_prop n "text" =
          Some (I18n.tf "search/index-progress" ["42"])) (nodes session));
      progress repo "completed" 100;
      progress repo "idle" 0;
      check "Index completion stays visible through the idle event" (visible ());
      ignore (Lui_app.send session.S.app (Action.Search_index_hide (repo, "build")));
      S.flush session;
      check "The completed index indicator clears" (not (visible ())))

let task_history_visibility ~registry ~profile =
  let previous = !Runtime.model_source in
  let repo = "task-history-visibility" in
  let change : Properties_state.status_change =
    { id = 1; title = "Doing"; created_at = 1000.; choice = None } in
  let task = { Properties_state.empty_area_data with task_time = Some (65, [change]) } in
  let session = S.mount ~registry ~profile
      ~initial:{ Model.initial with repo = Some repo; graph_config = Wire.Map [] }
      ~reducer:Update.update
      ~view:(fun _ model _ ->
        Runtime.model_source := Some model;
        Lui_elements.row (Properties_area.task_time_button task)) () in
  Fun.protect ~finally:(fun () ->
      ignore (Lui_app.dispose session.S.app);
      Runtime.model_source := previous)
    (fun () ->
       let visible () = List.exists (fun node -> M.string_prop node "text" = Some "1m")
           (nodes session) in
       let show enabled =
         let config = Wire.Map [Wire.kw "ui/show-task-history?", Wire.Bool enabled] in
         ignore (Lui_app.send session.S.app (Action.Graph_config_loaded (repo, config)));
         S.flush session in
       check "task history is hidden by default" (not (visible ()));
       show true;
       check "showing task history reveals the elapsed time on a mounted task" (visible ());
       let button = List.find (fun node -> M.string_prop node "text" = Some "1m") (nodes session) in
       let anchor = Option.get (M.string_prop button "accessibility-identifier") in
       let pending = ref None in
       Properties_popup.toggle_value anchor (fun ~key:_ ~generation -> pending := Some generation);
       show false;
       check "Removing a status history trigger retires its pending overlay measurement"
         (Option.exists (fun generation -> generation <> !Properties_state.overlay_generation) !pending);
       check "hiding task history removes the elapsed time from a mounted task" (not (visible ())))

let task_history_refetch_on_enable ~registry ~profile ~finish =
  let open Promise_ext in
  let previous_model_source = !Runtime.model_source
  and previous_read_model = !Runtime.read_model
  and previous_worker = !Runtime.worker
  and previous_flush = !Runtime.app_flush in
  let repo = "task-history-refetch" in
  let block_uuid = "00000000-0000-4000-9000-000000007a5c" in
  let requested_history = ref [] in
  let current_model = ref { Model.initial with repo = Some repo; graph_config = Wire.Map [] } in
  Runtime.read_model := (fun () -> !current_model);
  Runtime.worker := Some {
    Worker_client.invoke_fn = (fun name args -> Js.Promise.resolve (match name, args with
      | "thread-api/get-block-property-areas", [_; Wire.Array entries] ->
          let target_history =
            List.find_map (function
              | Wire.Map entry
                when List.assoc_opt (Wire.String "id") entry = Some (Wire.Uuid block_uuid) ->
                  Some (match List.assoc_opt (Wire.String "opts") entry with
                    | Some opts -> Wire.get opts "include-task-spent-time?" = Some (Wire.Bool true)
                    | None -> false)
              | _ -> None) entries
          in
          (match target_history with
           | Some include_history ->
               requested_history := !requested_history @ [include_history];
               let area_fields =
                 [ Wire.kw "block.temp/positioned-properties", Wire.Map []
                 ; Wire.kw "block.temp/display-properties", Wire.Map [] ]
                 @ (if include_history then
                      [ Wire.kw "block.temp/task-spent-time",
                        Wire.Array
                          [ Wire.Array
                              [ Wire.Map
                                  [ Wire.kw "db/id", Wire.Int 1
                                  ; Wire.kw "logseq.property.history/ref-value-title", Wire.String "Doing"
                                  ; Wire.kw "block/created-at", Wire.Int 1000 ] ]
                          ; Wire.Int 65 ] ]
                    else [])
               in
               Wire.Map
                 [ Wire.kw "properties", Wire.Map []
                 ; Wire.kw "areas", Wire.Map [ Wire.Uuid block_uuid, Wire.Map area_fields ] ]
           | None -> Wire.Nil)
      | _ -> Wire.Nil));
    on_message = (fun _ _ -> ());
    dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  let mounted_area = ref None in
  let session = S.mount ~registry ~profile
      ~initial:!current_model
      ~reducer:(fun m a ->
        let m' = Update.update m a in
        current_model := m';
        m')
      ~view:(fun _ model _ ->
        Runtime.model_source := Some model;
        Lui_elements.scoped (fun context ->
          let area = Properties_state.block_data context block_uuid in
          mounted_area := Some area;
          Lui_elements.row [])) () in
  Runtime.app_flush := (fun () -> S.flush session);
  let has_task_time () =
    match !mounted_area with
    | Some area -> Option.is_some (Runtime.signal_get area.Properties_state.a_state).task_time
    | None -> false
  in
  let restore () =
    ignore (Lui_app.dispose session.S.app);
    Runtime.model_source := previous_model_source;
    Runtime.read_model := previous_read_model;
    Runtime.worker := previous_worker;
    Runtime.app_flush := previous_flush;
    finish ()
  in
  let wait_ms ms =
    Js.Promise.make (fun ~resolve ~reject:_ ->
      ignore (Js.Global.setTimeout ~f:(fun () ->
        let value = () in
        resolve value [@u]) ms))
  in
  let rec wait_until remaining predicate =
    if predicate () || remaining = 0 then Js.Promise.resolve ()
    else
      let* () = wait_ms 10 in
      wait_until (remaining - 1) predicate
  in
  let initial_load =
    match !mounted_area with
    | Some { Properties_state.a_initial_load = Some load; _ } -> load
    | _ -> failwith "mounted block area did not start its initial fetch"
  in
  (* The initial load exposes its own promise. The refetch does not, so
     poll for its observable completion instead of guessing timer lengths. *)
  ignore (
    let* () = initial_load in
    S.flush session;
    check "initial mounted block fetch omits task history when setting is off"
      (!requested_history = [false] && not (has_task_time ()));
    ignore (Lui_app.send session.S.app
      (Action.Graph_config_loaded
         (repo, Wire.Map [Wire.kw "ui/show-task-history?", Wire.Bool true])));
    S.flush session;
    let* () = wait_until 100 (fun () ->
      !requested_history = [false; true] && has_task_time ()) in
    S.flush session;
    check "enabling task history refetches mounted block areas with task spent time"
      (!requested_history = [false; true] && has_task_time ());
    restore ();
    Js.Promise.resolve ())

let cross_window_routing_config_refresh ~finish =
  let previous_read_model = !Runtime.read_model
  and previous_worker = !Runtime.worker
  and previous_send = !Runtime.app_send
  and previous_published = !Sdk_config.published_config in
  let repo = "cross-window-routing-config" in
  let file_content = ref "{:default-home {:page \"Inbox\"}}" in
  let current_model = ref {
    Model.initial with
    repo = Some repo;
    graph_config = Wire.Map [Wire.kw "default-home", Wire.Map [Wire.kw "page", Wire.String "Inbox"]];
  } in
  let file_reads = ref 0 in
  Sdk_config.published_config := None;
  Runtime.read_model := (fun () -> !current_model);
  Runtime.app_send := (fun a -> current_model := Update.update !current_model a; true);
  Runtime.worker := Some {
    Worker_client.invoke_fn = (fun name args -> Js.Promise.resolve (match name, args with
      | "thread-api/get-file-content", [Wire.String r; Wire.String "logseq/config.edn"] when r = repo ->
          incr file_reads;
          Wire.String !file_content
      | _ -> Wire.Nil));
    on_message = (fun _ _ -> ());
    dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  let restore () =
    Runtime.read_model := previous_read_model;
    Runtime.worker := previous_worker;
    Runtime.app_send := previous_send;
    Sdk_config.published_config := previous_published;
    finish ()
  in
  ignore (Js.Promise.then_ (fun target_before ->
    check "go_to_journals_target uses cached default-home config when clean"
      (target_before = "#/all-journals");
    file_content := "{}";
    Subs_state.mark_graph_config_dirty ();
    let reads_before = !file_reads in
    Js.Promise.then_ (fun target_after ->
      check "go_to_journals_target rereads config.edn after cross-window config change"
        (!file_reads = reads_before + 1 && target_after = "#/");
      restore ();
      Js.Promise.resolve ())
      (Router.go_to_journals_target ()))
    (Router.go_to_journals_target ()))

let settings_config ~registry ~profile ~finish =
  let previous_settings = !Settings_state.st and previous_model = !Runtime.read_model
  and previous_worker = !Runtime.worker and previous_flush = !Runtime.app_flush
  and previous_send = !Runtime.app_send and previous_published = !Sdk_config.published_config in
  let rec next = function
  | [] ->
    Settings_state.st:=previous_settings;Runtime.read_model:=previous_model;
    Runtime.worker:=previous_worker;Runtime.app_flush:=previous_flush;
    Runtime.app_send:=previous_send;Sdk_config.published_config:=previous_published;
    finish ()
  | owner::rest ->
      Settings_state.st:=None;
      Sdk_config.published_config:=None;
      let config checked = Wire.Map [Wire.kw "ui/show-brackets?",Wire.Bool checked;
        Wire.kw "start-of-week",Wire.Int 2;Wire.kw "custom-fixture",Wire.String "retained"] in
      let journal_reads = ref 0 in
      let files=Hashtbl.create 2 in
      List.iter (fun repo -> Hashtbl.add files repo (config false))
        ["settings-config-fixture";"second-settings-fixture"];
      let current=ref {Model.initial with repo=Some "settings-config-fixture";
        graph_config=config false} in
      Runtime.read_model:=(fun () -> !current);
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun name args ->
        match name,args with
        | "thread-api/get-file-content",[Wire.String repo;Wire.String "logseq/config.edn"] ->
            Js.Promise.resolve (Wire.String (Edn.to_string (Hashtbl.find files repo)))
        | "thread-api/pull",[Wire.String repo;Wire.String _;_] ->
            incr journal_reads;
            ignore (Hashtbl.find files repo);
            Js.Promise.resolve Wire.Nil
        | "thread-api/transact",Wire.String repo::Wire.Array [file]::_ ->
            (match Wire.get file "file/content" with
             | Some (Wire.String content) -> Hashtbl.replace files repo (Edn.parse content)
             | _ -> failwith "Settings fixture requires config file content");
            Js.Promise.resolve Wire.Nil
        | _ -> failwith ("Unexpected Settings config request: " ^ name));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      let session=S.mount ~registry ~profile ~initial:!current
        ~reducer:(fun model action ->
          let updated=Update.update model action in current:=updated;updated)
        ~view:(fun ctx ms _ ->
          Settings_state.ensure ctx;
          Settings_state.bind_journal_format ctx ms;
          match owner with
          | "appearance" -> Settings_page.appearance_body ms
          | "page" -> Settings_page.view ms
          | _ -> Settings_page.modal_body ms) () in
      Runtime.app_flush:=(fun () -> S.flush session);
      let complete=ref (fun () -> ()) in
      let saved=Js.Promise.make (fun ~resolve ~reject:_ ->
        complete:=(fun () -> resolve true [@u])) in
      Runtime.app_send:=(fun action ->
        let changed=Lui_app.send session.S.app action in
        (match action with
         | Action.Graph_config_loaded ("second-settings-fixture",_) -> !complete ()
         | _ -> ());
        changed);
      let switch_for label =
        let rec descendant node =
          if node.M.kind="switch" then Some node else
            List.find_map descendant (M.children session.S.tree node.M.id) in
        let rec containing node = match descendant node with
          | Some control -> control
          | None -> containing (Hashtbl.find session.S.tree.M.nodes (Option.get node.M.parent)) in
        containing (List.find (fun node -> M.string_prop node "text"
          =Some (I18n.t label)) (nodes session)) in
      if owner <> "appearance" then begin
        Settings_state.set_tab "developer";
        Settings_state.set (fun state -> {state with date_format = "yyyy-MM-dd"});
        S.flush session;
        let developer () = (switch_for "settings.advanced/developer-mode").M.id in
        let mounted = developer () and reads = !journal_reads in
        ignore (Lui_app.send session.S.app (Action.Repos_loaded ["settings-config-fixture"]));
        S.flush session;
        check (owner ^ " keeps the selected date format across same-graph updates")
          ((Settings_state.value ()).date_format = "yyyy-MM-dd");
        check (owner ^ " keeps developer controls mounted on same-graph data updates")
          (developer () = mounted);
        check (owner ^ " avoids reloading journal settings on same-graph data updates")
          (!journal_reads = reads);
        Settings_state.set_tab "editor";
        S.flush session
      end;
      let switch () = switch_for "settings.editor/show-brackets" in
      if owner <> "appearance" then
        check (owner ^ " shows the task history switch disabled by default")
          (Hashtbl.find_opt (switch_for "settings.editor/show-task-history").M.props "checked"
           = Some (P.BoolValue false));
      check (owner ^ " reads persisted config before Settings has loaded")
        (Hashtbl.find_opt (switch ()).M.props "checked"=Some (P.BoolValue false));
      let publish repo cfg =
        Hashtbl.replace files repo cfg;
        ignore (Lui_app.send session.S.app (Action.Graph_config_loaded (repo,cfg)));
        S.flush session in
      if owner <> "appearance" then begin
        publish "settings-config-fixture"
          (Wire.Map [Wire.kw "ui/show-task-history?", Wire.Bool true]);
        check (owner ^ " reflects the graph setting when task history is enabled")
          (Hashtbl.find_opt (switch_for "settings.editor/show-task-history").M.props "checked"
           = Some (P.BoolValue true))
      end;
      publish "settings-config-fixture" (config true);
      check (owner ^ " follows a live graph configuration edit")
        (Hashtbl.find_opt (switch ()).M.props "checked"=Some (P.BoolValue true));
      publish "settings-config-fixture" (config false);
      check (owner ^ " follows a second live graph configuration edit")
        (Hashtbl.find_opt (switch ()).M.props "checked"=Some (P.BoolValue false));
      ignore (Lui_app.send session.S.app (Action.Boot_graph_ready ("second-settings-fixture",config false)));
      S.flush session;
      check (owner ^ " follows the newly opened graph configuration")
        (Hashtbl.find_opt (switch ()).M.props "checked"=Some (P.BoolValue false));
      S.toggle session (switch ()).M.id true;
      ignore (Js.Promise.then_ (fun _ ->
        check (owner ^ " preserves other graph preferences when toggled")
          (Hashtbl.find files "second-settings-fixture"=config true
           && Hashtbl.find files "settings-config-fixture"=config false
           && Wire.get (!current).Model.graph_config "ui/show-brackets?"=Some (Wire.Bool true)
           && Wire.get (!current).Model.graph_config "start-of-week"=Some (Wire.Int 2)
           && Wire.get (!current).Model.graph_config "custom-fixture"=Some (Wire.String "retained")
           && Wire.get (!current).Model.graph_config "ui/auto-expand-block-refs?"=Some (Wire.Bool true));
        ignore (Lui_app.dispose session.S.app);
        next rest;Js.Promise.resolve ()) saved)
  in
  next ["appearance";"page";"dialog"]

let flashcards_config ~registry ~profile =
  let previous_settings = !Settings_state.st and previous_model = !Runtime.read_model
  and previous_worker = !Runtime.worker and previous_flush = !Runtime.app_flush
  and previous_due = !Workspace_badges.Due_count.st and previous_popup = !Popups_state.active in
  Fun.protect ~finally:(fun () ->
    Settings_state.st:=previous_settings;Runtime.read_model:=previous_model;
    Runtime.worker:=previous_worker;Runtime.app_flush:=previous_flush;
    Workspace_badges.Due_count.st:=previous_due;Popups_state.active:=previous_popup) (fun () ->
    Settings_state.st:=None;Workspace_badges.Due_count.st:=None;
    let config enabled = Wire.Map [Wire.kw "feature/enable-flashcards?",Wire.Bool enabled] in
    let current=ref {Model.initial with repo=Some "flashcards-fixture";graph_config=config false}
    and popup=ref None in
    Runtime.read_model:=(fun () -> !current);
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun _ _ ->
      Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let session=S.mount ~registry ~profile ~initial:!current
      ~reducer:(fun model action ->
        let updated=Update.update model action in current:=updated;updated)
      ~view:(fun ctx ms _ ->
        let state value=Signal.state ctx.Lui_ui.ui_scheduler value in
        let sidebar : Sidebar_state.t =
          {favorites=state [];home_page=state None;favorite_drop=state None;recents=state [];nav_checked=state ["flashcards";"all-pages"];
           nav_tag_uuids=state [];open_menu=state "";groups_collapsed=state [];
           left_width=state 246.;viewport_w=state 1280.} in
        popup:=Some (Popups_state.make ctx.Lui_ui.ui_scheduler);
        Left_sidebar_view.nav_group ms sidebar) () in
    Runtime.app_flush:=(fun () -> S.flush session);
    let has_nav ()=List.exists (fun node -> class_has node "flashcards-nav") (nodes session) in
    let expect label enabled =
      check (label ^ " gates the sidebar entry") (has_nav ()=enabled);
      List.iter (fun multi ->
        let popup=Option.get !popup in
        Popups_state.open_cm ~scope:"main" popup ~ax:10. ~atop:10. ~abot:10. ~block_id:"flashcard-block" ~multi;
        let entries=(Option.get (Popups_state.get popup).cm).entries in
        check (label ^ (if multi then " gates the multi-block menu" else " gates the single-block menu"))
          (List.exists (function Popups_state.Ci_item (_,_,"make-flashcard") -> true | _ -> false) entries=enabled);
        Popups_state.close_cm popup) [false;true]
    in
    expect "Cold graph preferences before Settings mounts" false;
    List.iter (fun enabled ->
      ignore (Lui_app.send session.S.app (Action.Graph_config_loaded ("flashcards-fixture",config enabled)));
      S.flush session;
      expect "Live feature edits" enabled) [true;false;true];
    Runtime.signal_set (Workspace_badges.Due_count.state ()) 3;S.flush session;
    check "The retained flashcard entry updates its due-count badge"
      (List.exists (fun node -> M.string_prop node "text"=Some "3") (nodes session));
    Runtime.signal_set (Workspace_badges.Due_count.state ()) 0;S.flush session;
    check "A zero due count removes its badge"
      (not (List.exists (fun node -> M.string_prop node "text"=Some "3") (nodes session)));
    ignore (Lui_app.send session.S.app (Action.Boot_graph_ready ("second-flashcards-fixture",config false)));
    S.flush session;expect "Switching graphs" false;
    ignore (Lui_app.send session.S.app (Action.Graph_config_loaded ("flashcards-fixture",config true)));
    S.flush session;expect "A late configuration from the previous graph" false;
    check "Feature visibility does not mount Settings" (not (Settings_state.ready ()));
    check "Feature visibility retains unrelated navigation"
      (List.exists (fun node -> class_has node "all-pages-nav") (nodes session));
    check "The Pages navigation link stays in the current application tab"
      (List.exists (fun node -> node.M.kind="link"
        && Option.fold ~none:false ~some:(fun url -> String.starts_with ~prefix:"#/all-pages" url)
             (M.string_prop node "url")
        && M.string_prop node "target"=Some "_self") (nodes session));
    ignore (Lui_app.dispose session.S.app))

let reference_group_spacing ~registry ~profile =
  let session = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun model () -> model)
      ~view:(fun context _ _ ->
        let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:Views_state.KLinkedRefs ~feature:"linked-references" ~owner:Wire.Nil in
        let state = Views_state.get inst in
        let grouped = Views_table.ref_grouped_lines inst state
            Views_wire.[{gv=Wire.Nil;grows=[]};{gv=Wire.Nil;grows=[]}] in
        let partitions = Views_table.ref_grouped_list_lines inst state
            Views_wire.[{glv=Wire.Nil;glparts=[]};{glv=Wire.Nil;glparts=[]}] in
        Lui_elements.column (grouped @ partitions)) () in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
    let headers = List.filter (fun node -> class_has node "ls-foldable-header") (nodes session) in
    let margins = List.map (fun node -> Hashtbl.find_opt node.M.props "margin-top") headers in
    check "Reference groups retain the first header position and add Master's inter-group spacing"
      (margins=List.map (fun value -> Some (P.IntValue value)) [0;4;0;4]))

let reference_group_disclosure ~registry ~profile =
  let module V = Views_state in
  let session = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun model () -> model)
      ~view:(fun context _ _ ->
        let inst = V.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:V.KLinkedRefs ~feature:"linked-references" ~owner:Wire.Nil in
        let inst = {inst with V.virtualize = false} in
        let state = V.get inst in
        let crumb ?(is_page = false) uuid title =
          Wire.Map ([Wire.kw "block/uuid", Wire.Uuid uuid; Wire.kw "block/title", Wire.String title]
            @ if is_page then [Wire.kw "block/name", Wire.String title] else []) in
        Hashtbl.replace state.blocks "first"
          (Wire.Map [Wire.kw "block.temp/reference-breadcrumb",
            Wire.Array [crumb ~is_page:true "owning-page" "Owning page";
                        crumb "parent" "Parent block"]]);
        let group key =
          let header = Views_table.ref_header inst ~key ~first:false
            ~title:(Lui_elements.text ~value:key []) in
          header :: Views_table.ref_group_body inst key (V.get inst) (fun () ->
            [Views_table.reference_group_breadcrumb state key;
             Lui_elements.text ~accessibility_identifier:("body-" ^ key) ~value:key []]) in
        Lui_elements.column (group "first" @ group "second")) () in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
    let body key = List.find_opt (fun node ->
      M.string_prop node "accessibility-identifier" = Some ("body-" ^ key)) (nodes session) in
    let has_crumb uuid = List.exists (fun n -> M.string_prop n "url" = Some ("#/page/" ^ uuid))
      (nodes session) in
    check "Reference breadcrumbs exclude the owning page already shown by the group"
      (has_crumb "parent" && not (has_crumb "owning-page"));
    let second = (Option.get (body "second")).M.id in
    let trigger = List.find (fun node -> class_has node "ls-foldable-title-control") (nodes session) in
    S.press session trigger.M.id;
    check "Folding a reference group retains the other group's mounted body"
      (body "first" = None && Option.map (fun node -> node.M.id) (body "second") = Some second);
    S.press session trigger.M.id;
    check "Reopening renders the parent breadcrumb with the group body" (has_crumb "parent");
    check "The retained reference header can reopen its group"
      (Option.is_some (body "first") && Option.map (fun node -> node.M.id) (body "second") = Some second))

let grouped_table_selection ~registry ~profile =
  let module V = Views_state in
  let instance = ref None in
  let session = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun model () -> model)
      ~view:(fun context _ _ ->
        let inst = V.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:V.KAllPages ~feature:"all-pages" ~owner:Wire.Nil in
        instance := Some inst;
        V.set inst { (V.empty_vstate ()) with
          V.loading = false;
          columns = [Views_table.builtin_column "select" "" "select" ()];
          selected = V.Sset.of_list ["a"; "c"; "stale"];
          data = Views_wire.VGrouped
            [ { gv = Wire.Nil; grows = ["b"; "a"] }
            ; { gv = Wire.Nil; grows = ["c"; "b"] } ] };
        Lui_elements.column
          [ Views_table.grouped_table ~group_key:"g0" inst ~rows:["b"; "a"]
          ; Views_table.grouped_table ~group_key:"g1" inst ~rows:["c"; "b"] ]) () in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app))
    (fun () ->
      let inst = Option.get !instance in
      List.iter (fun (data,items_count,expected) ->
        let state={(V.get inst) with V.data;items_count} in
        check "View totals count unique grouped entities while preserving full result counts"
          (Views_head.count_of state=expected))
        [(V.get inst).V.data,0,3;
         Views_wire.VGroupedList [{glv=Wire.Nil;glparts=["first",["a";"b"];"second",["b";"c"]]}],0,3;
         (V.get inst).V.data,7,7;
         Views_wire.VFlat {rows=["a";"b"];count=9;previews=Hashtbl.create 0;qprops=[]},0,9;
         Views_wire.VEmpty,0,0;
         Views_wire.VEmpty,7,7];
      let headers = List.filter
          (fun node -> M.string_prop node "accessibility-identifier" =
            Some "header-checkbox") (nodes session) in
      let header = List.hd headers in
      check "A partially selected group is not checked as a fully selected group"
        (Hashtbl.find_opt header.M.props "checked" <> Some (P.BoolValue true));
      S.dispatch session (P.ToggleChangedDetail (header.M.id, true, 0));
      check "Selecting a group preserves the other group's selected rows"
        (V.Sset.equal (V.get inst).V.selected
           (V.Sset.of_list ["a"; "b"; "c"; "stale"]));
      S.dispatch session (P.ToggleChangedDetail (header.M.id, false, 0));
      check "Clearing a group preserves selection outside that group"
        (V.Sset.equal (V.get inst).V.selected
           (V.Sset.of_list ["c"; "stale"]));
      V.update inst (fun state -> { state with
        V.selected = V.Sset.of_list ["a"; "b"; "c"; "stale"] });
      check "Bulk actions use current row order once, without stale selections"
        (Views_table.selected_uuids inst = ["b"; "a"; "c"]))

let table_range_selection () =
  let module V = Views_state in
  let initial = { (V.empty_vstate ()) with
    V.selected = V.Sset.of_list ["a"; "outside"]; table_anchor = Some "a" } in
  let select state rows uuid checked shift =
    V.table_select_row state ~rows ~uuid ~checked ~shift in
  let ranged = select initial ["c"; "b"; "a"] "c" true true in
  check "A range follows the current order and preserves outside selection"
    (V.Sset.equal ranged.V.selected (V.Sset.of_list ["a"; "b"; "c"; "outside"]));
  let missing = select initial ["b"; "c"] "c" true true in
  check "A filtered-out anchor does not select unrelated rows"
    (V.Sset.equal missing.V.selected (V.Sset.of_list ["a"; "c"; "outside"]));
  let cleared = select initial ["a"; "b"; "c"] "a" false false in
  let next = select cleared ["a"; "b"; "c"] "c" true true in
  check "Deselecting the anchor ends the previous range"
    (cleared.V.table_anchor = None &&
      V.Sset.equal next.V.selected (V.Sset.of_list ["c"; "outside"]));
  let all = V.table_select_all_rows initial true in
  let excluded = select all ["a"; "b"] "b" false false in
  let group = V.table_set_rows excluded ~rows:["a"] ~checked:false in
  check "Select-all includes later rows while row and group exclusions stay local"
    (V.table_row_selected all "later" &&
      not (V.table_row_selected group "a") &&
      not (V.table_row_selected group "b") && V.table_row_selected group "later");
  let pending = { group with V.table_action_pending = Some group.V.table_selection_epoch } in
  let cleared = V.table_clear_selection pending in
  check "Clearing selection retires pending full-data actions and all-row membership"
    (not (V.table_row_selected cleared "later") && cleared.V.table_action_pending = None &&
      cleared.V.table_selection_epoch > pending.V.table_selection_epoch)

let table_resize_transaction () =
  let module V = Views_state in
  let initial = { (V.empty_vstate ()) with
    V.view_uuid = "table-a"; sized = V.Smap.singleton "title" 180 } in
  let start = V.start_table_resize initial ~owner:7 ~column:"title" ~x:50. ~width:180
    ~prefix:(V.Smap.singleton "name" 240) in
  let move = V.move_table_resize start ~owner:7 ~x:82.6 in
  check "Resize preview leaves the persisted-width map unchanged"
    (move.V.sized = initial.V.sized &&
      Option.map (fun r -> r.V.resize_preview) move.V.table_resize = Some 213);
  let cancel = V.finish_table_resize move ~owner:7 ~commit:false in
  check "Cancelling a drag rolls back without changing committed widths"
    (cancel.V.table_resize = None && cancel.V.sized = initial.V.sized);
  let release = V.finish_table_resize move ~owner:7 ~commit:true in
  check "Release commits the rounded preview once"
    (release.V.table_resize = None && V.Smap.find "title" release.V.sized = 213 &&
      not (V.Smap.mem "name" release.V.sized) &&
      V.Smap.find "name" release.V.table_flex_widths = 240 &&
      V.finish_table_resize release ~owner:7 ~commit:true = release);
  let persisted = Option.get (Views_wire.decode_view_ent (Wire.Map
    [Wire.kw "block/uuid", Wire.Uuid release.view_uuid;
     Wire.kw "logseq.property.table/sized-columns", Wire.Map [Wire.kw "title", Wire.Int 213]])) in
  let acknowledged = V.apply_view_entity release persisted in
  check "Acknowledging a saved width keeps the next column's fit current"
    (V.table_fit_current ~started:release acknowledged);
  check "A changed width, an active drag or another view invalidates an outstanding fit"
    (not (V.table_fit_current ~started:initial acknowledged)
     && not (V.table_fit_current ~started:initial move)
     && not (V.table_fit_current ~started:initial { initial with view_uuid = "table-b" }));
  let low = V.move_table_resize start ~owner:7 ~x:(-1000.) in
  let high = V.move_table_resize start ~owner:7 ~x:1000. in
  check "Resize previews clamp to the table's supported width range"
    (Option.map (fun r -> r.V.resize_preview) low.V.table_resize = Some 40 &&
      Option.map (fun r -> r.V.resize_preview) high.V.table_resize = Some 500);
  check "A disposed older header cannot finish another header's drag"
    (V.finish_table_resize move ~owner:8 ~commit:false = move);
  let switched = { move with V.view_uuid = "table-b" } in
  let stale = V.finish_table_resize switched ~owner:7 ~commit:true in
  check "A previous view's drag never commits into the current view"
    (stale.V.table_resize = None && stale.V.sized = initial.V.sized)

let settings_date_format ~registry ~profile ~finish =
  let previous_settings = !Settings_state.st and previous_model = !Runtime.read_model
  and previous_worker = !Runtime.worker in
  let rec next = function
    | [] ->
        Settings_state.st := previous_settings;
        Runtime.read_model := previous_model;
        Runtime.worker := previous_worker;
        finish ()
    | (failed, transition) :: rest ->
        Settings_state.st := None;
        let current = ref { Model.initial with repo = Some "format-save-fixture" } in
        Runtime.read_model := (fun () -> !current);
        let acknowledge = ref (fun () -> ()) in
        let requested = ref (fun () -> ()) in
        let dispatched = Js.Promise.make (fun ~resolve ~reject:_ ->
          requested := (fun () -> let value = () in resolve value [@u])) in
        Runtime.worker := Some {
          Worker_client.invoke_fn = (fun name _ ->
            match name with
            | "thread-api/apply-outliner-ops" ->
                Js.Promise.make (fun ~resolve ~reject ->
                  acknowledge := (fun () ->
                    if failed then reject (Failure "format persistence failed") [@u]
                    else resolve Wire.Nil [@u]);
                  !requested ())
            (* post-op refresh reloads journals when route_page is unset *)
            | "thread-api/get-latest-journals" -> Js.Promise.resolve (Wire.Array [])
            | _ -> failwith ("Unexpected date format request: " ^ name));
          on_message = (fun _ _ -> ());
          dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        let session = S.mount ~registry ~profile ~initial:!current
          ~reducer:(fun model () -> model)
          ~view:(fun context _ _ ->
            Settings_state.ensure context;
            Lui_elements.column []) () in
        Settings_state.set (fun state ->
          { state with journal_uuid = Some "journal-format-fixture" });
        let original = (Settings_state.value ()).date_format in
        let saved = Settings_state.set_date_format "yyyy-MM-dd" in
        check "Journal format remains persisted value while its save is pending"
          ((Settings_state.value ()).date_format = original);
        let stale = transition = `Navigate in
        (match transition with
         | `None -> ()
         | `Refresh ->
             current := Update.update !current (Action.Journals_loaded [])
         | `Navigate ->
             Settings_state.deactivate ();
             current := Update.update !current (Action.Navigate_to Model.Home);
             Settings_state.set (fun _ ->
               { Settings_state.initial with date_format = "dd-MM-yyyy" }));
        ignore (Js.Promise.then_ (fun () ->
          !acknowledge ();
          Js.Promise.resolve ()) dispatched);
        let settled = Js.Promise.then_ (fun _ -> Js.Promise.resolve ()) saved
          |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()) in
        ignore (Js.Promise.then_ (fun () ->
          eqs "Only acknowledged saves in the originating graph update its format"
            (if stale then "dd-MM-yyyy" else if failed then original else "yyyy-MM-dd")
            (Settings_state.value ()).date_format;
          ignore (Lui_app.dispose session.S.app);
          next rest;
          Js.Promise.resolve ()) settled)
  in
  next [false, `None; true, `None; false, `Refresh; false, `Navigate]

let configured_continuations finish =
  let open Promise_ext in
  let previous_model = !Runtime.read_model and previous_worker = !Runtime.worker in
  let previous_flush = !Runtime.app_flush and previous_popup = !Popups_state.active in
  let previous_editor_cell = !Editor_state.st in
  Editor_state.st := Some (Signal.state (Signal.scheduler ()) (Editor_state.read ()));
  let previous_input_seq = !Editor_state.edit_input_seq in
  let previous_pending = !Outliner_ops.pending_save in
  let previous_timer = !Outliner_ops.save_timer in
  let previous_history = !Editor_state.history_input_before in
  Outliner_ops.pending_save := None;
  Runtime.app_flush := (fun () -> ());
  let uuid = "configured-continuation-fixture" in
  let rec next = function
    | [] ->
        Runtime.read_model := previous_model;
        Runtime.worker := previous_worker;
        Runtime.app_flush := previous_flush;
        Popups_state.active := previous_popup;
        Editor_state.st := previous_editor_cell;
        Editor_state.edit_input_seq := previous_input_seq;
        Outliner_ops.pending_save := previous_pending;
        Outliner_ops.save_timer := previous_timer;
        Editor_state.history_input_before := previous_history;
        finish ()
    | transition :: rest ->
        let model = ref {Model.initial with repo = Some "configured-continuation"} in
        Runtime.read_model := (fun () -> !model);
        let editor = Editor_state.mk_editing ~uuid ~scope:"main"
            ~buffer:"seed" ~base:"seed" ~caret:4 () in
        Editor_state.set (fun state -> {state with editing = Some editor});
        let popup = Popups_state.make (Signal.scheduler ()) in
        let ac : Popups_state.ac =
          {kind = Slash; anchor = None; previous_results = None;
           flip = None; flipx = None; query = ""; tpos = 0; tlen = 0;
           items = []; chosen = 0; auuid = uuid; editor = Some editor; title_editor = None; replaced_source = None} in
        let release = ref (fun () -> ()) in
        let requested = ref (fun () -> ()) in
        let dispatched = Js.Promise.make (fun ~resolve ~reject:_ ->
          requested := (fun () -> let value = () in resolve value [@u])) in
        Runtime.worker := Some {
          Worker_client.invoke_fn = (fun name _ ->
            if name <> "thread-api/pull" then
              failwith ("Unexpected configured continuation request: " ^ name);
            Js.Promise.make (fun ~resolve ~reject:_ ->
              release := (fun () -> resolve (Wire.Map []) [@u]);
              !requested ()));
          on_message = (fun _ _ -> ());
          dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
        let steps = Option.get (Popups_state.configured_program (Edn.parse
          "[[:editor/set-property-on-block-property :user/ref :user/flag true] \
            [:editor/input \"continued\" {:last-pattern :skip-check}]]")) in
        let pending = Popups_state.run_configured popup ac
            ~unsupported:(fun () -> failwith "Supported configured continuation rejected") steps in
        ignore (Js.Promise.then_ (fun () ->
          (match transition with
           | `Unchanged -> ()
           | `Input ->
               Editor_actions.update_model uuid (fun _ ->
                 Edit_model.select (Edit_model.create ~units:editor.model.units "new input")
                   ~anchor:9 ~focus:9);
               Editor_state.note_input ()
           | `Epoch -> Editor_state.set (fun state -> {state with editing = Some
               (Editor_state.mk_editing ~uuid ~scope:"main" ~buffer:"new session"
                  ~base:"new session" ~caret:11 ())})
           | `Scope -> Editor_state.set (fun state ->
               {state with editing = Some {editor with scope = "right"}})
           | `Caret -> Editor_actions.set_caret uuid 2
           | `Popup -> incr popup.session
           | `Repo -> model := {!model with repo = Some "another-graph"}
           | `Route -> model := Update.update !model (Action.Navigate_to Model.All_pages));
          let before = Option.get (Editor_state.editing ()) in
          !release ();
          let* () = pending in
          let after = Option.get (Editor_state.editing ()) in
          check "Configured continuations only edit their unchanged originating checkpoint"
            (if transition = `Unchanged then after.buffer = "seedcontinued"
             else after.buffer = before.buffer && after.model.caret = before.model.caret
               && after.epoch == before.epoch && after.scope = before.scope);
          Outliner_ops.cancel_pending_save ();
          Ui_services.timers_clear_timeout !Outliner_ops.save_timer;
          next rest;
          Js.Promise.resolve ()) dispatched)
  in
  next [`Unchanged; `Input; `Epoch; `Scope; `Caret; `Popup; `Repo; `Route]

let configured_popup_ownership () =
  let previous_model = !Runtime.read_model and previous_editor = !Editor_state.st in
  let previous_popup = !Editor_commands.active and previous_signal = !Editor_commands.popup_vs in
  let previous_open = !Runtime.editor_popup_open and previous_flush = !Runtime.app_flush in
  let previous_seq = !Editor_state.edit_input_seq and previous_history = !Editor_state.history_input_before in
  let previous_pending = !Outliner_ops.pending_save and previous_timer = !Outliner_ops.save_timer in
  Editor_state.st := Some (Signal.state (Signal.scheduler ()) (Editor_state.read ()));
  Editor_commands.popup_vs := None;
  Runtime.app_flush := (fun () -> ());
  Outliner_ops.pending_save := None;
  Fun.protect ~finally:(fun () ->
    Ui_services.timers_clear_timeout !Outliner_ops.save_timer;
    Runtime.read_model := previous_model; Editor_state.st := previous_editor;
    Editor_commands.active := previous_popup; Editor_commands.popup_vs := previous_signal;
    Runtime.editor_popup_open := previous_open; Runtime.app_flush := previous_flush;
    Editor_state.edit_input_seq := previous_seq; Editor_state.history_input_before := previous_history;
    Outliner_ops.pending_save := previous_pending; Outliner_ops.save_timer := previous_timer)
    (fun () -> List.iter (fun image -> List.iter (fun transition ->
      let uuid = "configured-popup-owner" in
      let model = ref {Model.initial with repo = Some "configured-popup"} in
      Runtime.read_model := (fun () -> !model);
      let editor = Editor_state.mk_editing ~uuid ~scope:"main"
          ~buffer:"/link" ~base:"/link" ~caret:5 () in
      Editor_state.set (fun state -> {state with editing = Some editor});
      let popup_session = ref 0 in
      let checkpoint : Popups_state.configured_checkpoint =
        {configured_uuid=uuid; configured_caret=5; configured_editor=editor;
         configured_repo="configured-popup"; configured_route=Runtime.route ();
         configured_input_seq= !Editor_state.edit_input_seq;
         configured_popup_session=popup_session; configured_popup_generation=0;
         configured_lease=(fun () -> true)} in
      let open_popup () =
        if image then begin
          Editor_commands.open_link_form ~configured:checkpoint false uuid 0;
          Editor_commands.update_p (fun popup -> {popup with kind=Link_form
            {image=false;url="https://example.com";label="Example"}})
        end else Editor_commands.open_cal ~configured:checkpoint (Cal_insert "") uuid 0 in
      open_popup ();
      let popup = Option.get !Editor_commands.active in
      (match transition with
       | `Unchanged -> ()
       | `Epoch -> Editor_state.set (fun state -> {state with editing = Some
           (Editor_state.mk_editing ~uuid ~scope:"main" ~buffer:"/link" ~base:"/link" ~caret:5 ())})
       | `Scope -> Editor_state.set (fun state -> {state with editing=Some {editor with scope="right"}})
       | `Input -> Editor_state.note_input ()
       | `Source -> Editor_actions.update_model uuid (fun value -> Edit_model.set_source value "newer text")
       | `Caret -> Editor_actions.set_caret uuid 2
       | `Popup -> open_popup ()
       | `Autocomplete -> incr popup_session
       | `Repo -> model := {!model with repo=Some "another-graph"}
       | `Route -> model := Update.update !model (Action.Navigate_to Model.All_pages));
      let before = Option.get (Editor_state.editing ()) in
      if image then Editor_commands.submit_link popup else Editor_commands.commit_cal popup;
      let after = Option.get (Editor_state.editing ()) in
      check "Configured popup completion only mutates its owning editor checkpoint"
        (if transition = `Unchanged then after.buffer <> before.buffer
         else after.buffer=before.buffer && after.epoch == before.epoch
           && after.scope=before.scope && after.model.caret=before.model.caret);
      Ui_services.timers_clear_timeout !Outliner_ops.save_timer;
      Outliner_ops.pending_save := None;
      Editor_commands.active := None;
      Runtime.editor_popup_open := false)
      [`Unchanged; `Epoch; `Scope; `Input; `Source; `Caret; `Popup; `Autocomplete; `Repo; `Route]) [false;true])

let hidden_property_scope () =
  let previous = !Properties_state.show_empty in
  Fun.protect ~finally:(fun () -> Properties_state.show_empty := previous) (fun () ->
    Properties_state.show_empty := Properties_state.empty_show_empty;
    Properties_state.toggle_hidden ();
    check "Global hidden-property command applies to every block"
      (Properties_state.show_empty_enabled "block-a"
       && Properties_state.show_empty_enabled "block-b");
    Properties_state.toggle_hidden ();
    check "A second global hidden-property command hides the rows again"
      (not (Properties_state.show_empty_enabled "block-a"));
    Properties_state.toggle_hidden ~selected:["block-a"] ();
    check "A selection-scoped hidden-property command applies only to that block"
      (Properties_state.show_empty_enabled "block-a"
       && not (Properties_state.show_empty_enabled "block-b"));
    Properties_state.toggle_hidden ~selected:["block-a"] ();
    check "Repeating a selection-scoped command hides the same block again"
      (not (Properties_state.show_empty_enabled "block-a"));
    Properties_state.toggle_hidden ~editing:"block-b" ();
    check "An editing hidden-property command captures the editing block"
      (Properties_state.show_empty_enabled "block-b"
       && not (Properties_state.show_empty_enabled "block-a")))

let page_disclosure ~registry ~profile =
  let previous_flush = !Runtime.app_flush in
  let previous_hidden = !Properties_state.show_empty in
  let previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt in
  Fun.protect ~finally:(fun () ->
    Editor_state.st := previous_editor; Editor_state.field_sigs_opt := previous_fields;
    Properties_state.show_empty := previous_hidden;
    Runtime.app_flush := previous_flush) (fun () ->
    Properties_state.show_empty := Properties_state.empty_show_empty;
    List.iter (fun is_tag ->
      Editor_state.st := None; Editor_state.field_sigs_opt := None;
      let uuid = if is_tag then "disclosure-tag" else "disclosure-journal" in
      let page = {(Test_check.page []) with Model.page_uuid=Some uuid;
        page_is_tag=is_tag; page_tags=["Topic"; "Hidden"];
        page_tag_idents=["user.class/Topic"; "user.class/Hidden"];
        page_tag_db_ids=[101; 102]; page_hidden_tag_ids=[102];
        page_tag_uuids=["topic"; "hidden"]} in
      let session = S.mount ~registry ~profile ~initial:Model.initial
        ~reducer:(fun model () -> model)
        ~view:(fun context _ _ ->
          ignore (Properties_state.area_state context
            ~key:(Properties_area.page_key uuid) ~fetch:(fun _ -> Js.Promise.resolve ()));
          Page.page_title_el Model.initial page) () in
      Runtime.app_flush := (fun () -> S.flush session);
      let arrow () = List.find (fun node -> class_has node "rotating-arrow") (nodes session) in
      let title_row () = List.find (fun node -> class_has node "is-page-title-row") (nodes session) in
      let control () = List.find (fun node -> M.string_prop node "accessibility-identifier"=Some ("control-" ^ uuid)) (nodes session) in
      let visible () = Hashtbl.find_opt (arrow ()).M.props "opacity"=Some (P.FloatValue 1.) in
      let tags_visible () =
        let tags = List.find (fun node -> class_has node "block-tags") (nodes session) in
        let shows tag = List.exists (fun n -> M.string_prop n "text"=Some tag) (nodes session) in
        Hashtbl.find_opt tags.M.props "opacity" <> Some (P.FloatValue 0.)
        && shows "Topic" && not (shows "Hidden") in
      check "Page tags respect Hide from node before title hover" (tags_visible ());
      check "Page disclosure is hidden before title hover" (not (visible ()));
      S.dispatch session (P.PointerEnter (title_row ()).M.id);
      check "Only collapsable page titles reveal their disclosure" (visible ()=is_tag);
      if not is_tag then begin
        let area = Hashtbl.find Properties_state.areas (Properties_area.page_key uuid) in
        Runtime.signal_set area.Properties_state.a_state
          {Properties_state.empty_area_data with hidden=[Wire.Nil]};
        S.flush session;
        check "Live property data reveals disclosure without a DOM attribute read" (visible ());
        Runtime.signal_set area.Properties_state.a_state Properties_state.empty_area_data;
        S.flush session;
        check "Removing the last property hides disclosure while still hovered" (not (visible ()))
      end;
      if is_tag then begin
        let press () =
          S.press session (control ()).M.id;
          S.flush session in
        check "Class titles start collapsed" (class_has (arrow ()) "collapsed");
        press ();
        check "Page disclosure updates its direction after expanding"
          (class_has (arrow ()) "not-collapsed");
        check "Expanding a page title reveals its property area"
          (List.exists (fun node -> class_has node "ls-page-properties") (nodes session));
        press ();
        check "Repeated page disclosure presses collapse the title again"
          (class_has (arrow ()) "collapsed");
        check "Collapsing a page title removes its property area"
          (not (List.exists (fun node -> class_has node "ls-page-properties") (nodes session)))
      end;
      S.dispatch session (P.PointerLeave (title_row ()).M.id);
      check "Assigned page tags stay visible after leaving the title" (tags_visible ());
      check "Page disclosure hides when the pointer leaves" (not (visible ()));
      ignore (Lui_app.dispose session.S.app);
      Hashtbl.remove Properties_state.areas (Properties_area.page_key uuid)) [false;true])

let tag_hover ~registry ~profile =
  let previous_flush = !Runtime.app_flush in
  let exercise ident dbid removable =
    let session = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun model () -> model)
      ~view:(fun _ _ _ -> Tree.tag_chip ~key:"chip" ~owner_uuid:"owner"
        ~tag:"Project" ~tuuid:"tag-id" ~ident ~dbid) () in
    Fun.protect ~finally:(fun () ->
      Runtime.app_flush := previous_flush;
      ignore (Lui_app.dispose session.S.app)) (fun () ->
      Runtime.app_flush := (fun () -> S.flush session);
      let find cls = List.find (fun n -> class_has n cls) (nodes session) in
      let has cls = List.exists (fun n -> class_has n cls) (nodes session) in
      let chip = (find "block-tag").M.id and link = (find "tag").M.id in
      let resting () = has "hash-symbol" && not (has "tag-x") in
      check "Tag starts with a hash and no hidden remove button" (resting ());
      S.dispatch session (P.PointerEnter chip);
      if removable then begin
        check "Hover swaps only the tag prefix and retains the link"
          (not (has "hash-symbol") && (find "tag").M.id = link
           && button_label (find "tag-x") = Some (I18n.t1 "block/remove-named-tag" "Project"));
        S.dispatch session (P.PointerLeave chip);
        check "Leaving the chip restores the hash and keeps the link"
          (resting () && (find "tag").M.id = link)
      end else
        check "Private and unresolved tags keep their hash on hover" (resting ()))
  in
  exercise "user.class/Project" 42 true;
  exercise "logseq.class/Journal" 43 false;
  exercise "" 0 false

let reference_disclosure ~registry ~profile =
  let previous_flush = !Runtime.app_flush and previous_worker = !Runtime.worker in
  let previous_settings = !Settings_state.st in
  let previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt in
  let writes = ref 0 in
  let scope = "reference-disclosure" in
  let child_id = "reference-default-child" and leaf_id = "reference-default-leaf" in
  let default block = {block with Model.block_default_collapsed = true} in
  let child = default (Test_check.block child_id "Reference child"
    ~children:[Test_check.block leaf_id "Reference leaf"]) in
  let empty = default (Test_check.block "reference-empty" "Empty reference") in
  let root = Test_check.block "reference-root" "Reference root" ~children:[child;empty] in
  let blank = Test_check.block "reference-blank" "" in
  let child = {child with Model.block_children = child.Model.block_children @ [blank]} in
  let journal = {(Test_check.block "reference-journal" "Dec 24th, 2026") with
    Model.block_is_page = true; block_tag_idents = ["logseq.class/Journal"]} in
  let root = {root with Model.block_children = [child;empty;journal]; block_tags = ["Reference tag"]} in
  Fun.protect ~finally:(fun () ->
    Editor_state.st := previous_editor; Editor_state.field_sigs_opt := previous_fields;
    Settings_state.st := previous_settings;
    Runtime.worker := previous_worker; Runtime.app_flush := previous_flush) (fun () ->
    Editor_state.st := None; Editor_state.field_sigs_opt := None;
    Settings_state.st := None;
    Runtime.worker := Some {Worker_client.invoke_fn=(fun name _ ->
      if name = "thread-api/apply-outliner-ops" then incr writes;
      Js.Promise.resolve Wire.Nil);
      on_message=(fun _ _ -> ());
      dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let session = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun model () -> model)
      ~view:(fun _ _ _ -> Tree.block_row_static
        ~collapse_scope:scope ~persist_collapse:false root) () in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
      Runtime.app_flush := (fun () -> S.flush session);
      check "Static reference rows mount without registering an editable ref scope"
        (Option.is_none (Editor_state.block_source "ref"));
      let editable uuid =
        List.exists (fun node ->
          M.string_prop node "accessibility-identifier"=Some ("ls-block-" ^ uuid)
          && List.assoc_opt "data-editable" (P.data_attrs_decode
            (Option.value (M.string_prop node "data-attrs") ~default:""))=Some "true")
          (nodes session) in
      check "Linked-reference roots and children advertise editability"
        (editable "reference-root" && editable child_id);
      check "Journal page rows do not advertise editability"
        (not (editable "reference-journal"));
      let content_columns = List.filter (fun node ->
        class_has node "block-content-or-editor-inner") (nodes session) in
      check "A single reference tag mounts one interactive chip"
        (List.length (List.filter (fun node -> class_has node "block-tag") (nodes session)) = 1);
      check "Reference content fills its row so Tags align at the right edge"
        (List.exists (fun node -> class_has node "block-tags") (nodes session)
         && content_columns <> [] && List.for_all (fun node ->
          node.M.kind = "column"
          && Hashtbl.find_opt node.M.props "grow" = Some (P.FloatValue 1.)
          && Hashtbl.find_opt node.M.props "min-width" = Some (P.IntValue 0)
          && Hashtbl.find_opt node.M.props "padding-right" = Some (P.IntValue 4)) content_columns);
      check "Linked-reference editing resolves its root and child in the occurrence scope"
        (Editor_state.find_in (Editor_state.blocks_in_scope scope) child_id<>None);
      Editor_state.set_collapsed ~scope:"other-reference" child_id false;
      S.flush session;
      let leaf_visible () = List.exists (fun node ->
        M.string_prop node "accessibility-identifier"=Some ("ls-block-" ^ leaf_id))
        (nodes session) in
      let press uuid =
        let control = List.find (fun node -> M.string_prop node "accessibility-identifier"
          = Some ("control-" ^ uuid)) (nodes session) in
        S.press session control.M.id; S.flush session in
      check "A default-collapsed reference child initially hides its descendants" (not (leaf_visible ()));
      List.iter (fun expanded ->
        press child_id;
        check "Repeated reference caret presses expand and collapse the same child"
          (leaf_visible ()=expanded
           && Editor_state.effective_collapsed ~scope child=not expanded);
        check "Reference disclosure leaves another projection's override unchanged"
          (not (Editor_state.effective_collapsed ~scope:"other-reference" child)))
        [true;false;true;false];
      press "reference-empty";
      check "An empty reference child cannot create a collapse override"
        (not (Editor_state.is_collapsed_in ~scope "reference-empty")
         && not (leaf_visible ()));
      check "Reference disclosure never writes a graph collapse property" (!writes=0);
      let edit uuid title =
        Editor_state.set (fun state -> {state with Editor_state.editing=Some
          (Editor_state.mk_editing ~uuid ~scope ~buffer:title ~base:title ())});
        S.flush session;
        List.filter (fun n -> M.string_prop n "accessibility-identifier"
          =Some ("editor-edit-block-" ^ uuid)) (nodes session) in
      check "A linked-reference child mounts its editor in place"
        (List.length (edit child_id "Reference child")=1);
      check "Editing the linked root replaces the child editor instead of duplicating it"
        (List.length (edit "reference-root" "Reference root")=1
         && not (List.exists (fun n -> M.string_prop n "accessibility-identifier"
           =Some ("editor-edit-block-" ^ child_id)) (nodes session)))))

let preview_reference_disclosure ~registry ~profile =
  let previous_flush = !Runtime.app_flush and previous_worker = !Runtime.worker in
  let previous_settings = !Settings_state.st in
  let previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt in
  let root_id = "preview-reference-root" and child_id = "preview-reference-child" in
  let root = Test_check.block root_id "Preview root"
    ~children:[Test_check.block child_id "Preview child"] in
  Fun.protect ~finally:(fun () ->
    Editor_state.st := previous_editor; Editor_state.field_sigs_opt := previous_fields;
    Settings_state.st := previous_settings;
    Runtime.worker := previous_worker; Runtime.app_flush := previous_flush) (fun () ->
    Editor_state.st := None; Editor_state.field_sigs_opt := None;
    Settings_state.st := None;
    Runtime.worker := Some {Worker_client.invoke_fn=(fun _ _ -> Js.Promise.resolve Wire.Nil);
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let session = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun model () -> model)
      ~view:(fun _ _ _ -> Lui_elements.scoped (fun context ->
        let extras = Popups_view.preview_row_extras context [root_id,0;child_id,1]
          ~render_references:(fun uuid -> Lui_elements.text
            ~value:("references for " ^ uuid) []) in
        (Tree.block_row ~scope:"preview-reference-count-test" ~editable:false ~extras root))) () in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
      Runtime.app_flush := (fun () -> S.flush session);
      let counter uuid = List.find_opt (fun node ->
        M.string_prop node "accessibility-identifier"=Some ("preview-reference-count-" ^ uuid))
        (nodes session) in
      let references_visible () = List.exists (fun node ->
        M.string_prop node "text"=Some ("references for " ^ child_id)) (nodes session) in
      check "A nested preview block exposes its positive count without a zero-count root badge"
        (Option.is_some (counter child_id) && Option.is_none (counter root_id)
         && not (references_visible ()));
      let child_counter = Option.get (counter child_id) in
      check "Preview reference counts expose the action's accessible label"
        (M.string_prop child_counter "accessibility-label" =
           Some (I18n.t "block/open-block-references"));
      List.iter (fun expected ->
        S.press session child_counter.M.id;
        S.flush session;
        check "Preview count presses expand and re-collapse the referenced block's inline references"
          (references_visible () = expected)) [true; false]))

let keymap_recording_workflow ~registry ~profile ~finish =
  let previous_flush = !Runtime.app_flush in
  let previous_send = !Runtime.app_send in
  let errors = ref 0 in
  Runtime.app_send := (function
    | Action.Toast_push { Model.toast_kind = "error"; _ } -> incr errors; true
    | _ -> false);
  let previous = Ui_services.storage_get "ls-shortcuts" in
  Ui_services.storage_remove "ls-shortcuts";
  Keymap_data.reload_shortcuts ();
  let id = "ui/toggle-left-sidebar" in
  let row = List.find (fun (r : Keymap_data.row) ->
    Keymap_data.command_id r.title = id)
    (Keymap_data.unique_rows (Keymap_data.current_items ())) in
  let view ctx _ _ =
    let st = Signal.state ctx.Lui_ui.ui_scheduler (Settings_shortcuts.initial_keymap ()) in
    let editing = Signal.state ctx.ui_scheduler (Some (id, "recorder-fixture")) in
    Settings_shortcuts.keymap_row st editing ~key:"recorder-fixture" ~anchor:"recorder-fixture" row in
  let session = S.mount ~registry ~profile ~initial:Model.initial
    ~reducer:(fun m () -> m) ~view () in
  Runtime.app_flush := (fun () -> S.flush session);
  let key key =
    Keyboard_capture.dispatch
      { Ui_services.x = 0.; y = 0.; shift = false; meta = false; ctrl = false;
        alt = false; composing = false; key = Some key; key_char = None;
        buttons = 0; button = 0; repeat = false; movement_x = 0.; movement_y = 0.;
        default_prevented = false; target = None; touches = [];
        detail = (fun _ -> None); detail_json = (fun _ -> None);
        clipboard_get = (fun _ -> "");
        clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot);
        clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
        files = []; has_files = false; prevent_default = (fun () -> ());
        stop_propagation = (fun () -> ()); stop_immediate = (fun () -> ()) };
    S.flush session in
  let later f = ignore (Ui_services.timers_timeout f 450) in
  let original = Keymap_data.bindings id in
  key "F8";
  later (fun () ->
    check "shortcut recording auto-saves without an explicit Save action"
      (Keymap_data.bindings id = original @ ["f8"]);
    key "g";
    key "Escape";
    check "Escape cancels pending shortcut input without closing its recorder"
      (Keyboard_capture.active ());
    later (fun () ->
      check "cancelled shortcut input cannot commit after its debounce"
        (Keymap_data.bindings id = original @ ["f8"]);
      key "Backspace";
      check "idle Backspace removes the last committed shortcut"
        (Keymap_data.bindings id = original);
      let storage : Js.Json.t = Stub_dom.get_field Stub_dom.global "localStorage" in
      let set_item : string -> string -> unit = Stub_dom.get_field storage "setItem" in
      Stub_dom.set_field storage "setItem" (fun name value ->
        if name = "ls-shortcuts" then failwith "shortcut storage fixture"
        else set_item name value);
      key "F9";
      later (fun () ->
        Stub_dom.set_field storage "setItem" set_item;
        check "a rejected shortcut write preserves the saved bindings"
          (Keymap_data.bindings id = original);
        eqi "a rejected shortcut write reports its failure once" 1 !errors;
        key "Escape";
        ignore (Lui_app.dispose session.S.app);
        check "recorder disposal releases its exclusive keyboard ownership"
          (not (Keyboard_capture.active ()));
        (match previous with
         | Some value -> Ui_services.storage_set "ls-shortcuts" value
         | None -> Ui_services.storage_remove "ls-shortcuts");
        Keymap_data.reload_shortcuts ();
        Runtime.app_send := previous_send;
        Runtime.app_flush := previous_flush;
        finish ())))

let preview_sections ~registry ~profile ~rows =
  let uuid = "preview-containing-page" in
  let key = Properties_area.page_key uuid in
  let previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
  and previous_settings = !Settings_state.st and previous_popup = !Popups_state.active in
  Fun.protect ~finally:(fun () ->
    Editor_state.st:=previous_editor; Editor_state.field_sigs_opt:=previous_fields;
    Settings_state.st:=previous_settings; Popups_state.active:=previous_popup;
    Hashtbl.remove Properties_state.primed key) (fun () ->
    let value_uuid = "00000000-0000-4000-8000-000000000036" in
    let text_row = Wire.(Map [kw "property-id", kw "fixture/text";
      kw "property", Map [kw "block/title", String "Text"; kw "logseq.property/type", kw "default"];
      kw "value", Map [kw "block/uuid", Uuid value_uuid; kw "block/title", String "Note"]]) in
    Properties_state.prime_area key {Properties_state.empty_area_data with rows=text_row::rows};
    let page = {(Test_check.page []) with Model.page_title="Containing page"; page_uuid=Some uuid} in
    List.iter (fun (page,block_preview) ->
      let root_uuid = if block_preview then Some "preview-spacing-root" else Some uuid in
      let captured = ref None in
      Editor_state.st:=None; Editor_state.field_sigs_opt:=None; Settings_state.st:=None;
      let session = S.mount ~registry ~profile ~initial:Model.initial
        ~reducer:(fun model () -> model) ~view:(fun _ _ _ -> Lui_elements.scoped (fun context ->
          let st = Popups_state.make context.Lui_ui.ui_scheduler in
          let pv = {Popups_state.pv_rect=(10.,10.,80.,20.);pv_content={pc_title="Containing page";
              pc_page=Some page;pc_root_uuid=root_uuid;pc_ref_counts=None;
              pc_blocks=[Test_check.block "preview-spacing-root" "Preview parent"
                ~children:[Test_check.block "preview-spacing-child" "Preview child"]]}} in
          captured := Some st;
          Popups_state.set_pv st (Some pv);
          Lui_elements.column [Properties_area.page_area ~scope:"main" page;
                               Popups_view.pv_popover st pv])) () in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
        let sections=List.find (fun n -> class_has n "page") (nodes session) in
        let title=List.find (fun n -> M.string_prop n "accessibility-identifier"
          =Some "page title") (nodes session) in
        let prop n key value = Hashtbl.find_opt n.M.props key=Some (P.IntValue value) in
        let anchors = List.filter_map (fun n -> M.string_prop n "accessibility-identifier")
            (nodes session) |> List.filter (fun id -> String.starts_with ~prefix:"property-node-" id
              && String.ends_with ~suffix:"fixture/bottom-node" id) in
        if page.page_is_tag || page.page_is_property then
          check "Collapsed class and property pages show properties only in the preview"
            (List.length anchors = 1 && Property_navigation.page "preview" <> None
             && Property_navigation.page "main" = None)
        else if block_preview then
          check "Block previews omit containing page properties" (List.length anchors = 1)
        else begin
          check "Page and preview have distinct picker anchors"
            (match anchors with [a;b] -> a <> b | _ -> false);
          let st = Option.get !captured in
          let submit scope =
            let owner = Option.get (Property_navigation.page scope) in
            match Property_navigation.stops owner with
            | Property_navigation.Field {scope;uuid} :: _ when uuid = value_uuid ->
                Editor_state.notify_edit_exit ~scope uuid
            | _ -> check "Text property field is registered" false in
          submit "preview";
          check "Submitting preview text keeps the card open" ((Popups_state.get st).pv <> None);
          submit "main";
          check "Submitting the same text outside the preview closes it" ((Popups_state.get st).pv = None)
        end;
        check "Page and block previews retain Master's section gap and page-inner bottom margin"
          (prop sections "gap" 32 && prop sections "margin-bottom" 64);
        check "Preview titles reserve space for actions and breadcrumbs retain their margins"
          (prop title "margin-top" (if block_preview then 8 else 16)
           && prop title "margin-bottom" (if block_preview then 8 else 0));
        check "Page preview titles retain Master's ls-block vertical padding, unlike breadcrumbs"
          (prop title "padding-vertical" (if block_preview then 0 else 2))))
      [page,true; page,false; {page with page_is_tag=true},false;
       {page with page_is_property=true},false])

let preview_block_editing ~registry ~profile ~finish =
  let previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
  and previous_settings = !Settings_state.st and previous_popup = !Popups_state.active
  and previous_model = !Runtime.read_model and previous_page = !Runtime.current_page
  and previous_flush = !Runtime.app_flush
  and previous_click = !Editor_state.click_point
  and previous_down = !Editor_keys.last_block_mousedown
  and previous_sources = !Editor_state.extra_sources in
  let rec settle n =
    if n = 0 then Js.Promise.resolve ()
    else Js.Promise.then_ (fun () -> settle (n - 1)) (Js.Promise.resolve ())
  in
  let uuid = "preview-edit-root" in
  let page = {(Test_check.page []) with Model.page_title="Preview page";
    page_uuid=Some "preview-edit-page"} in
  let block = Test_check.block uuid "Preview body" in
  let captured = ref None in
  let data_attr node key =
    match M.string_prop node "data-attrs" with
    | Some attrs -> List.assoc_opt key (P.data_attrs_decode attrs)
    | None -> None
  in
  let escape_event =
    { Ui_services.x = 0.; y = 0.; shift = false; meta = false; ctrl = false;
      alt = false; composing = false; key = Some "Escape"; key_char = None;
      buttons = 0; button = 0; repeat = false; movement_x = 0.; movement_y = 0.;
      default_prevented = false; target = None; touches = []; detail = (fun _ -> None);
      detail_json = (fun _ -> None); clipboard_get = (fun _ -> "");
      clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot);
      clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
      files = []; has_files = false; prevent_default = (fun () -> ());
      stop_propagation = (fun () -> ()); stop_immediate = (fun () -> ()) }
  in
  Runtime.read_model := (fun () ->
    {Model.initial with repo=Some "preview-edit-fixture"});
  Runtime.current_page := None;
  Editor_state.st := None; Editor_state.field_sigs_opt := None; Settings_state.st := None;
  let session = S.mount ~registry ~profile ~initial:Model.initial
    ~reducer:(fun model () -> model)
    ~view:(fun _ _ _ -> Lui_elements.scoped (fun context ->
      let st = Popups_state.make context.Lui_ui.ui_scheduler in
      let pv = {Popups_state.pv_rect=(10.,10.,80.,20.);
        pv_content={pc_title="Preview page";pc_page=Some page;
          pc_root_uuid=page.Model.page_uuid;pc_ref_counts=None;
          pc_blocks=[block]}} in
      captured := Some st;
      Popups_state.set_pv st (Some pv);
      (Popups_view.pv_popover st pv))) () in
  Runtime.app_flush := (fun () -> S.flush session);
  let disposed = ref false in
  let cleanup () =
    Editor_state.set (fun st -> {st with Editor_state.editing=None});
    Editor_actions.cancel_pending_focus ();
    Editor_actions.clear_pending_blur ();
    if not !disposed then begin
      ignore (Lui_app.dispose session.S.app);
      disposed := true
    end;
    Editor_state.st := previous_editor; Editor_state.field_sigs_opt := previous_fields;
    Settings_state.st := previous_settings; Popups_state.active := previous_popup;
    Runtime.read_model := previous_model; Runtime.current_page := previous_page;
    Runtime.app_flush := previous_flush;
    Editor_state.click_point := previous_click;
    Editor_keys.last_block_mousedown := previous_down;
    Editor_state.extra_sources := previous_sources;
    finish ()
  in
  (try
    let row = List.find (fun n ->
      M.string_prop n "accessibility-identifier"=Some ("ls-block-" ^ uuid))
      (nodes session) in
    let content = List.find (fun n ->
      M.string_prop n "accessibility-identifier"=Some ("block-content-" ^ uuid))
      (nodes session) in
    let inner = List.find (fun n -> class_has n "page-blocks-inner") (nodes session) in
    check "Page-reference preview blocks advertise themselves as editable"
      (data_attr row "data-editable"=Some "true");
    check "Page-reference preview blocks live in a preview edit container"
      (data_attr inner "data-cid"=Some "preview");
    check "Page-reference preview content carries the preview edit scope"
      (data_attr content "data-edit-scope"=Some "preview");
    check "Preview blocks are registered so the editor can find them"
      (Editor_state.find uuid<>None
       && Option.is_some (Editor_state.block_source "preview"));
    (match !captured with
     | Some st ->
         Editor_state.notify_edit_exit ~scope:"preview" uuid;
         check "Leaving a preview block editor keeps the hover preview open"
           ((Popups_state.get st).Popups_state.pv<>None);
         check "A non-Escape preview edit exit does not arm the Escape guard"
           (not (Popups_state.consume_preview_edit_exit ()));
         let preview_before_close = (Popups_state.get st).Popups_state.pv in
         Popups_view.handle_keydown st escape_event;
         check "The next Escape closes the preview after an unguarded edit exit"
           ((Popups_state.get st).Popups_state.pv=None);
         Popups_state.set_pv st preview_before_close;
         Editor_actions.with_escape_edit_exit (fun () ->
           Editor_state.notify_edit_exit ~scope:"preview" uuid);
         Popups_view.handle_keydown st escape_event;
         check "A synchronous Escape edit exit keeps the preview open for that key"
           ((Popups_state.get st).Popups_state.pv<>None);
         Popups_view.handle_keydown st escape_event;
         check "The following Escape closes the preview after the guard is consumed"
           ((Popups_state.get st).Popups_state.pv=None);
         Popups_state.set_pv st preview_before_close;
         Popups_state.suppress_preview_edit_exit uuid;
         Editor_actions.with_escape_edit_exit (fun () ->
           Editor_state.notify_edit_exit ~scope:"preview" uuid);
         Popups_view.handle_keydown st escape_event;
         check "A popup-first synchronous Escape edit exit leaves no stale guard"
           ((Popups_state.get st).Popups_state.pv=None)
     | None -> check "Preview popup state is captured" false);
    let host = Web_dom.create_element "div"
    and target = Web_dom.create_element "div" in
    Web_dom.el_set_class host "ls-block";
    Web_dom.el_set_attr host "id" ("ls-block-" ^ uuid);
    Web_dom.el_set_attr host "data-cid" "preview";
    Web_dom.el_set_attr host "data-blockid" uuid;
    Option.iter (Web_dom.el_set_attr host "data-editable") (data_attr row "data-editable");
    Web_dom.el_set_class target "block-content";
    Web_dom.el_set_attr target "data-blockid" uuid;
    Option.iter (Web_dom.el_set_attr target "data-edit-scope") (data_attr content "data-edit-scope");
    Web_dom.el_append_child host target;
    Editor_state.set (fun st -> {st with Editor_state.editing=None});
    let ev = Ui_dom_web.ev_of (Stub_dom.make_event ~target "click") in
    Editor_keys.on_mousedown ev;
    Editor_keys.on_click ev;
    ignore (Js.Promise.then_ (fun () ->
      check "Clicking a preview block opens its editor inside the preview"
        (match Editor_state.editing () with
         | Some e -> e.uuid=uuid && e.scope="preview" && e.buffer="Preview body"
         | None -> false);
      let ref_row = Test_check.block uuid "Preview body" in
      let ref_published = ref [ref_row] in
      let drop_ref =
        Editor_state.register_block_source
          ~scope:"linked-refs:preview-edit-root" ~kind:Editor_state.Outliner
          ~focused_root:uuid
          ~publish_blocks:(fun next -> ref_published := next)
          (fun () -> !ref_published)
      in
      let ref_before = !ref_published in
      Editor_state.override_title uuid "Preview saved";
      check "Linked-reference snapshot rows keep their mount identity after a title commit"
        (!ref_published == ref_before);
      drop_ref ();
      Editor_state.clear_overrides ();
      check "Committed preview titles stay on the hover tree after override drop"
        (match Editor_state.find uuid with
         | Some b -> b.Model.block_title = "Preview saved"
         | None -> false);
      Editor_state.set (fun st -> {st with Editor_state.editing=None});
      if not !disposed then begin
        ignore (Lui_app.dispose session.S.app);
        disposed := true
      end;
      Editor_state.extra_sources := previous_sources;
      let cursor = Wire.Map [
        Wire.kw "block-uuid", Wire.Uuid uuid;
        Wire.kw "scope", Wire.String "preview";
        Wire.kw "caret", Wire.Int 0] in
      ignore (Js.Promise.then_ (fun () ->
        check "Undo after closing the preview does not reopen a preview-scope editor"
          (match Editor_state.editing () with
           | Some e -> e.scope <> "preview"
           | None -> true);
        cleanup ();
        Js.Promise.resolve ())
        (Editor_actions.restore_history (Wire.Map [
          Wire.kw "undo?", Wire.Bool true;
          Wire.kw "editor-cursors", Wire.List [cursor];
          Wire.kw "block-content", Wire.String "Preview body"])));
      Js.Promise.resolve ()) (settle 20))
  with ex -> cleanup (); raise ex)

let zoom_breadcrumb_links ~registry ~profile =
  let page =
    { (Test_check.page [ Test_check.block "b-beta-1" "beta-1" ]) with
      Model.page_uuid = Some "b-beta-1"
    ; page_title = "beta-1"
    ; page_parents =
        [ Test_check.block "p-zoom-bc" "zoom-bc"
        ; Test_check.block "b-beta" "beta"
        ]
    }
  in
  let session = S.mount ~registry ~profile ~initial:Model.initial
    ~reducer:(fun model () -> model)
    ~view:(fun _ _ _ -> Lui_elements.scoped (fun _ ->
      (Lui_elements.column (Page.zoom_breadcrumbs page)))) () in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
    let all = nodes session in
    let links = List.filter (fun n -> n.M.kind = "link") all in
    let seps = List.filter (fun n -> n.M.kind = "text" && M.string_prop n "text" = Some "/") all in
    let buttons = List.filter (fun n -> n.M.kind = "button") all in
    check "Zoom breadcrumb renders semantic links instead of ghost buttons"
      (List.length links = 2 && buttons = []);
    check "Zoom breadcrumb renders '/' separator between ancestor links"
      (List.length seps = 1);
    check "Zoom breadcrumb links carry in-app page hash URLs"
      (List.map (fun n -> M.string_prop n "url") links
       = [ Some "#/page/p-zoom-bc"; Some "#/page/b-beta" ]));
  let long_label = String.concat " " (List.init 20 (fun _ -> "Long ancestor label")) in
  let narrow = S.mount ~registry ~profile ~initial:Model.initial
    ~reducer:(fun model () -> model)
    ~view:(fun _ _ _ -> Lui_elements.column ~width:560
      (Page.breadcrumb_row ["root",long_label,"#/page/root";
        "parent",long_label,"#/page/parent";"child",long_label,"#/page/child"])) () in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose narrow.S.app)) (fun () ->
    let all = nodes narrow in
    let links = List.filter (fun n -> n.M.kind="link") all in
    let segments = List.filter (fun n -> class_has n "breadcrumb__segment") all in
    let labels = List.filter (fun n -> class_has n "breadcrumb__label") all in
    check "Narrow breadcrumbs allow every semantic link to shrink as a block formatting context"
      (List.length links=3 && List.length segments=3
       && List.for_all (fun n -> Hashtbl.find_opt n.M.props "min-width"=Some (P.IntValue 0)) links
       && List.for_all (fun n -> Hashtbl.find_opt n.M.props "min-width"=Some (P.IntValue 0)
         && Hashtbl.find_opt n.M.props "shrink"=Some (P.FloatValue 1.)) segments);
    check "Narrow breadcrumb labels own a single clipped ellipsis line instead of overlapping"
      (List.length labels=3 && List.for_all (fun n ->
        M.string_prop n "white-space"=Some "nowrap"
        && M.string_prop n "overflow"=Some "hidden"
        && M.string_prop n "text-overflow"=Some "ellipsis"
        && Hashtbl.find_opt n.M.props "line-clamp"=Some (P.IntValue 1)
        && Hashtbl.find_opt n.M.props "min-width"=Some (P.IntValue 0)) labels);
    check "Narrow breadcrumb clipping remains on the row, not a wrapping text prop"
      (List.exists (fun n -> class_has n "block-parents"
        && M.string_prop n "overflow"=Some "hidden"
        && not (Hashtbl.mem n.M.props "white-space")) all);
    check "Empty breadcrumbs do not mount an ellipsis row" (Page.breadcrumb_row []=[]))

let property_area_wire_sharing () =
  let ident = "fixture/property-area-shared-definition" in
  let definition title ty =
    Wire.Map
      [ Wire.kw "db/ident", Wire.kw ident
      ; Wire.kw "block/title", Wire.String title
      ; Wire.kw "block/uuid", Wire.Uuid "00000000-0000-4000-8000-000000000040"
      ; Wire.kw "logseq.property/type", Wire.kw ty ]
  in
  let batch uuid definition value =
    Wire.Map
      [ Wire.kw "properties", Wire.Map [ Wire.kw ident, definition ]
      ; Wire.kw "areas", Wire.Map
          [ Wire.Uuid uuid, Wire.Map
              [ Wire.kw "block.temp/positioned-properties", Wire.Map
                  [ Wire.kw "block-left", Wire.Array [ Wire.kw ident ] ]
              ; Wire.kw "block.temp/display-properties", Wire.Map
                  [ Wire.kw "full-properties", Wire.Array
                      [ Wire.Map
                          [ Wire.kw "property-id", Wire.kw ident
                          ; Wire.kw "property", Wire.kw ident
                          ; Wire.kw "value", value ] ] ] ] ] ]
  in
  let unpack uuid property value =
    let wire = batch uuid property (Wire.String value) in
    match Properties_data.unpack_property_areas wire with
    | [ _, area ] ->
        let data = Properties_state.area_data_of_block_wire area in
        let row = List.hd data.rows in
        check "Sharing definitions preserves each block's value"
          (Properties_data.row_value row = Wire.String value);
        check "Positioned and display rows share their property"
          (Properties_data.row_prop (List.hd data.left) == Properties_data.row_prop row);
        Properties_data.row_prop row
    | _ -> invalid_arg "Expected one unpacked property area"
  in
  let first = definition "Original" "default" and second = definition "Original" "default" in
  let a = unpack "00000000-0000-4000-8000-000000000041" first "first" in
  let b = unpack "00000000-0000-4000-8000-000000000042" second "second" in
  check "Equal definitions are shared across independent property batches"
    (first != second && a == b);
  let changed = definition "Renamed" "number" in
  let c = unpack "00000000-0000-4000-8000-000000000043" changed "third" in
  check "Updated property metadata supersedes the old definition" (c = changed && c != a)

let () = property_area_wire_sharing ()

let export_request_contract () =
  let graph = "logseq_db_demo" in
  let page_uuid = "00000000-0000-4000-8000-000000000101" in
  let block_a = "00000000-0000-4000-8000-000000000102" in
  let block_b = "00000000-0000-4000-8000-000000000103" in
  let base =
    { Export_state.page_uuid = Some page_uuid
    ; page_db_id = Some 42
    ; block_uuids = []
    ; has_top_level = false
    ; fmt = Export_state.Text
    ; content = None
    ; copied = false
    ; indent_style = "spaces"
    ; remove_options = [ "page-ref"; "tag" ]
    ; newline_after_block = true
    ; open_blocks_only = true
    ; level_lte = Some 2
    ; png = None
    ; png_url = None
    ; png_transparent = false
    ; png_ready = false
    ; png_bytes = None
    ; pdf_bytes = None
    ; pdf_status = Export_state.Pdf_idle
    ; pdf_preview_url = None }
  in
  let rec canonical_wire wire =
    let sort_key value = Edn.to_string value in
    let sorted values =
      values
      |> List.map (fun value -> (sort_key value, value))
      |> List.sort (fun (a, _) (b, _) -> String.compare a b)
      |> List.map snd
    in
    match wire with
    | Wire.Map entries ->
        let entries =
          List.map (fun (key, value) -> (key, canonical_wire value)) entries
        in
        Wire.Map
          (List.sort
             (fun (a, _) (b, _) -> String.compare (sort_key a) (sort_key b))
             entries)
    | Wire.Array values -> Wire.Array (List.map canonical_wire values)
    | Wire.List values -> Wire.List (List.map canonical_wire values)
    | Wire.Set values -> Wire.Set (sorted (List.map canonical_wire values))
    | Wire.Tagged (tag, value) -> Wire.Tagged (tag, canonical_wire value)
    | value -> value
  in
  let same_wire actual expected = canonical_wire actual = canonical_wire expected in
  let rec same_args actual expected =
    match actual, expected with
    | [], [] -> true
    | a :: actual_rest, e :: expected_rest ->
        same_wire a e && same_args actual_rest expected_rest
    | _ -> false
  in
  let config = Export_state.Request.content_config_wire "yyyy-MM-dd" in
  check "Page export content config keeps the shared worker contract"
    (same_wire config
       (Wire.Map
          [ (Wire.kw "export-bullet-indentation", Wire.String "\t")
          ; (Wire.kw "date-formatter", Wire.String "yyyy-MM-dd")
          ; (Wire.kw "encode-highlight-as-mark?", Wire.Bool true)
          ; (Wire.kw "export-default-property-values-as-blocks?", Wire.Bool true) ]));
  let options =
    Wire.Map
      [ ( Wire.kw "remove-options"
        , Wire.Set [ Wire.Keyword "page-ref"; Wire.Keyword "tag" ] )
      ; (Wire.kw "indent-style", Wire.String "spaces")
      ; ( Wire.kw "other-options"
        , Wire.Map
            [ (Wire.kw "newline-after-block", Wire.Bool true)
            ; (Wire.kw "open-blocks-only", Wire.Bool true)
            ; (Wire.kw "keep-only-level<=N", Wire.Int 2) ] ) ]
  in
  check "Page markdown export keeps graph, target, format, options and config"
    (same_args
       (Export_state.Request.blocks_args graph base "markdown" config)
       [ Wire.String graph
       ; Wire.List [ Wire.Uuid page_uuid ]
       ; Wire.Keyword "markdown"
       ; options
       ; config ]);
  let uuid_ref uuid = Wire.List [ Wire.Keyword "block/uuid"; Wire.Uuid uuid ] in
  let expect_edn label st expected_options =
    check label
      (same_args (Export_state.Request.edn_args graph st)
         [ Wire.String graph; expected_options ])
  in
  expect_edn "Page EDN export targets the page lookup ref" base
    (Wire.Map
       [ (Wire.kw "export-type", Wire.Keyword "page")
       ; (Wire.kw "page-id", uuid_ref page_uuid) ]);
  expect_edn "Single-block EDN export targets the block lookup ref"
    { base with Export_state.block_uuids = [ block_a ] }
    (Wire.Map
       [ (Wire.kw "export-type", Wire.Keyword "block")
       ; (Wire.kw "block-id", uuid_ref block_a) ]);
  expect_edn "Multiple-root EDN export targets every selected node"
    { base with Export_state.block_uuids = [ block_a; block_b ] }
    (Wire.Map
       [ (Wire.kw "export-type", Wire.Keyword "selected-nodes")
       ; (Wire.kw "node-ids", Wire.List [ uuid_ref block_a; uuid_ref block_b ]) ]);
  let serialized = ref false in
  let error_result =
    Export_state.Request.edn_content
      ~serialize:(fun _ -> serialized := true; "serialized")
      (Wire.Map
         [ (Wire.kw "export-edn-error", Wire.String "Missing :block-id") ])
  in
  check "Resolved EDN export errors are not serialized as content"
    (error_result = Error "Missing :block-id" && not !serialized);
  check "Transport failures cannot be saved as EDN"
    (Result.is_error (Export_state.Request.edn_content ~serialize:Edn.to_string
       (Wire.Tagged ("js/Error", Wire.Map []))));
  let valid =
    Wire.Map [ (Wire.kw "export-body", Wire.String "{:x 1}") ]
  in
  check "Valid EDN export responses use the host serializer"
    (Export_state.Request.edn_content ~serialize:(fun _ -> "host-serialized") valid
     = Ok "host-serialized")

let bottom_pills_rows () =
  let row uuid ident title ty value = Wire.Map [
    Wire.kw "property-id", Wire.kw ident;
    Wire.kw "property", Wire.Map [Wire.kw "block/title", Wire.String title;
      Wire.kw "block/uuid", Wire.Uuid uuid;
      Wire.kw "logseq.property/type", Wire.kw ty];
    Wire.kw "value", value] in
  [row "00000000-0000-4000-8000-000000000031" "fixture/bottom-node" "Bottom Node" "node"
     (Wire.Map [Wire.kw "block/title", Wire.String (String.concat " "
         (List.init 16 (fun _ -> "Long node property value")));
       Wire.kw "block/uuid", Wire.Uuid "00000000-0000-4000-8000-000000000033"]);
   row "00000000-0000-4000-8000-000000000032" "fixture/bottom-number" "Bottom Number" "number" (Wire.Int 42);
   row "00000000-0000-4000-8000-000000000035" "fixture/bottom-checkbox" "Bottom Checkbox" "checkbox" (Wire.Bool true)]

let journal_preview_keeps_properties ~registry ~profile =
  let uuid = "00000000-0000-4000-8000-000000000038" in
  let block = { (Test_check.block uuid "Scroll target") with block_tag_ids = [1] } in
  let row = Outliner_projection.Block
    { block; scope = "main"; row_key = uuid; header_key = "header";
      page_uuid = None; depth = 0; ancestors = [] } in
  let key = Properties_area.block_key uuid in
  let values = bottom_pills_rows () in
  Properties_state.prime_area key { Properties_state.empty_area_data with
    left = [List.nth values 1]; right = [List.nth values 2] };
  let session = S.mount ~registry ~profile ~initial:Model.initial ~reducer:(fun model () -> model)
    ~view:(fun _ _ _ -> Flat_outliner.journal_preview ~library:false row 28.) () in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose session.S.app);
    Hashtbl.remove Properties_state.primed key) (fun () ->
    let rendered = nodes session in
    List.iter (fun cls ->
      check ("Fast journal scroll keeps " ^ cls)
        (List.exists (fun node -> class_has node cls) rendered))
      ["bullet"; "block-left"; "block-right"])

let journal_preview_content ~registry ~profile =
  let scope = "preview-content" in
  let target = "00000000-0000-4000-8000-000000000044" in
  let before = Test_check.block "preview-before" ("Read [[" ^ target ^ "]]") in
  let blank = Test_check.block "preview-blank" "" in
  let after = Test_check.block "preview-after" "" in
  let remove = Editor_state.register_block_source ~scope ~kind:Editor_state.Outliner
      (fun () -> [before; blank; after]) in
  let preview block =
    let row = Outliner_projection.Block
      {block; scope; row_key=Option.get block.Model.block_uuid; header_key="header";
       page_uuid=None; depth=0; ancestors=[]} in
    Flat_outliner.journal_preview ~library:false row 28. in
  let read = !Runtime.read_model and source = !Runtime.model_source in
  let initial = {Model.initial with repo=Some scope} in
  Fun.protect ~finally:(fun () ->
    remove ();
    Runtime.read_model := read;
    Runtime.model_source := source;
    Hashtbl.remove Render_inline.pull_caches scope) (fun () ->
    let cache = Render_inline.repo_cache scope in
    Hashtbl.replace cache.c_uuid_meta target (Render_inline.plain_ref_meta "Journal preview" true false);
    let session = S.mount ~registry ~profile ~initial ~reducer:(fun model () -> model)
      ~view:(fun _ model _ ->
        Runtime.read_model := (fun () -> Signal.get model);
        Runtime.model_source := Some model;
        Lui_elements.column [preview before; preview blank; preview after]) () in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
      let rendered = nodes session in
      let count cls = List.length (List.filter (fun node -> class_has node cls) rendered) in
      check "Motion previews keep the empty gutter but hide only the interior dot"
        (count "bullet-container" = 3 && count "bullet" = 2);
      check "Page references render before the interactive journal row mounts"
        (List.exists (fun node -> M.string_prop node "text" = Some "Journal preview") rendered)))

let bottom_pills_fixture ?source ?(overlays = false) profile initial_rows =
  let rows = ref None in
  let source = Option.value source ~default:(ref initial_rows) in
  let uuid = "00000000-0000-4000-8000-000000000030" in
  let session = S.mount ~profile ~initial:Model.initial ~reducer:(fun model () -> model)
    ~view:(fun context _ _ ->
      let state = Properties_state.area_state context ~key:(Properties_area.block_key uuid)
        ~fetch:(fun publish -> publish {Properties_state.empty_area_data with below= !source};
          Js.Promise.resolve ()) in
      rows := Some state;
      Lui_elements.column
        ([Tree.block_row_sig (Signal.constant context.Lui_ui.ui_scheduler
          (Test_check.block uuid "Bottom properties owner"))]
         @ if overlays then [Properties_view.overlays] else [])) () in
  Runtime.signal_set (Option.get !rows) {Properties_state.empty_area_data with below=initial_rows};
  S.flush session;
  session, Option.get !rows

let mounted_property_value_refresh ~profile =
  let value_uuid = "00000000-0000-4000-8000-000000000033" in
  let rows title =
    let value = Wire.Map [Wire.kw "block/uuid", Wire.Uuid value_uuid;
                          Wire.kw "block/title", Wire.String title] in
    [Properties_data.row_with_value (List.hd (bottom_pills_rows ())) value]
  in
  let source = ref (rows "Prior value") in
  let owner = "00000000-0000-4000-8000-000000000030" in
  let states = ref [] in
  let fetches = ref 0 in
  let session = S.mount ~profile ~initial:Model.initial ~reducer:(fun model () -> model)
    ~view:(fun context _ _ ->
      let subscribe key =
        Properties_state.area_state context ~key ~fetch:(fun publish ->
          incr fetches;
          publish {Properties_state.empty_area_data with rows= !source};
          Js.Promise.resolve ())
      in
      states := List.map subscribe [Properties_area.block_key owner; Properties_area.page_key owner;
        "tag-dialog:x:" ^ owner];
      Lui_elements.column []) () in
  let titles () =
    List.map (fun state ->
      let area = Runtime.signal_get state in
      List.map (fun row -> Properties_data.ref_title (Properties_data.row_value row))
        area.Properties_state.rows) !states
  in
  let window : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
  let previous_timeout : Js.Json.t = Stub_dom.get_field window "setTimeout" in
  let timers = Queue.create () in
  Fun.protect ~finally:(fun () ->
    Stub_dom.set_field window "setTimeout" previous_timeout;
    ignore (Lui_app.dispose session.S.app)) (fun () ->
    Stub_dom.set_field window "setTimeout" (fun callback _ ->
      Queue.add callback timers; Queue.length timers);
    let drain_timers () =
      while not (Queue.is_empty timers) do Queue.take timers () done
    in
    check "Mounted property areas show the prior value" (titles () = [["Prior value"]; ["Prior value"]; ["Prior value"]]);
    let lookup target =
      let initial = !fetches in
      Properties_state.refresh_affected [Wire.Array [Wire.kw "page-lookup"; target]];
      drain_timers ();
      !fetches - initial in
    Properties_state.refresh_affected [Wire.Array [Wire.kw "attr"; Wire.kw "block/order"]];
    check "An isolated block/order attribute key does not queue a property refresh" (Queue.is_empty timers);
    drain_timers ();
    check "Unrelated UUID lookups preserve mounted property areas"
      (lookup (Wire.Uuid "00000000-0000-4000-8000-000000000034") = 0);
    let batch keys =
      let initial = !fetches in
      Properties_state.refresh_affected keys;
      drain_timers ();
      !fetches - initial in
    let key name uuid = Wire.Array [Wire.kw name; Wire.Uuid uuid] in
    check "Owner-specific changes do not match displayed values"
      (batch [key "display-properties" value_uuid; key "bidirectional" value_uuid] = 0);
    check "A mixed update refreshes each matching area once"
      (batch [key "entity" value_uuid; key "children" value_uuid; key "bidirectional" owner] = 3);
    check "An unknown change still refreshes all mounted areas" (batch [] = 3);
    check "Owner UUID changes refresh each property area" (lookup (Wire.Uuid owner) = 3);
    check "Displayed UUID changes refresh each property area" (lookup (Wire.Uuid value_uuid) = 3);
    check "Page renames can change references by name" (lookup (Wire.String "page") = 3);
    let child = "00000000-0000-4000-8000-000000000035" in
    let inserted ?(extra=[]) parent =
      let initial = !fetches in
      Properties_state.refresh_affected
        (Wire.Array [Wire.kw "page-lookup"; Wire.Uuid child] ::
         Wire.Array [Wire.kw "entity"; Wire.Uuid child] ::
         Wire.Array [Wire.kw "children"; Wire.Uuid parent] :: extra);
      drain_timers ();
      !fetches - initial in
    check "A new child of the page itself does not affect its properties" (inserted owner = 0);
    check "The first child of a displayed text value refreshes its outline" (inserted value_uuid = 3);
    check "The same paste refreshes once per area with a page membership change"
      (inserted ~extra:[Wire.Array [Wire.kw "page-membership"]] value_uuid = 3);
    List.iter (fun title ->
      source := rows title;
      let changed uuid = [Wire.Array [Wire.kw "entity"; Wire.Uuid uuid]] in
      Properties_state.refresh_affected (changed value_uuid);
      Properties_state.refresh_affected (changed "00000000-0000-4000-8000-000000000034");
      drain_timers ();
      check "Mounted property areas refresh when a displayed value block changes"
        (titles () = [[title]; [title]; [title]]))
      ("Committed value" :: unicode_texts))

let bottom_pills ~profile =
  let previous_flush = !Runtime.app_flush in
  let previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
  and previous_settings = !Settings_state.st in
  Editor_state.st:=None; Editor_state.field_sigs_opt:=None; Settings_state.st:=None;
  let icon_property = Wire.Map
    [ Wire.kw "property-id", Wire.kw "logseq.property/icon"
    ; Wire.kw "property", Wire.Map [Wire.kw "block/title", Wire.String "Icon"]
    ; Wire.kw "value", Wire.Map [Wire.kw "type", Wire.kw "emoji"; Wire.kw "id", Wire.String "smile"]
    ] in
  let session, rows = bottom_pills_fixture profile (bottom_pills_rows () @ [icon_property]) in
  Runtime.app_flush := (fun () -> S.flush session);
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose session.S.app); Runtime.app_flush := previous_flush;
    Editor_state.st:=previous_editor; Editor_state.field_sigs_opt:=previous_fields;
    Settings_state.st:=previous_settings;
    Hashtbl.remove Properties_state.areas (Properties_area.block_key "00000000-0000-4000-8000-000000000030")) (fun () ->
    let find cls = List.find (fun n -> class_has n cls) (nodes session) in
    let control () = find "bottom-property-expand-btn" in
    check "Icon properties are omitted from bottom pills"
      (not (List.exists (fun n -> class_has n "property-k" && button_label n = Some "Icon") (nodes session)));
    let check_prop node name value = Hashtbl.find_opt node.M.props name=Some value in
    check "Collapsed bottom properties use intrinsic fitting and retain a single 32px row"
      (List.exists (fun n -> n.M.kind="view-that-fits") (nodes session)
       && check_prop (find "bottom-properties-row") "max-height" (P.IntValue 32)
       && button_label (control ())=Some (I18n.t "property/expand-bottom-pills"));
    let ids = List.filter_map (fun n -> M.string_prop n "accessibility-identifier") (nodes session) in
    check "Every pill requests a visible keyboard focus ring"
      (List.for_all (fun node ->
          let attrs = P.data_attrs_decode (Option.get (M.string_prop node "data-attrs")) in
          List.assoc_opt "data-bottom-row-nav" attrs = Some "true"
          && M.string_prop node "focus-shadow" = Some "inset 0 0 0 1px var(--ls-link-text-color)")
         (List.filter (fun node -> class_has node "bottom-property-pill") (nodes session)));
    check "Adaptive pill candidates have distinct property and value-picker targets"
      (List.length ids=List.length (List.sort_uniq String.compare ids));
    check "Long bottom node values truncate inside their own content instead of covering the key"
      (List.exists (fun n -> M.string_prop n "text-overflow"=Some "ellipsis"
        && M.string_prop n "white-space"=Some "nowrap") (nodes session)
       && check_prop (find "bottom-property-content") "overflow" (P.StringValue "hidden"));
    S.press session (control ()).M.id;
    check "Expand reveals all pills with auto height and a translated Collapse control"
      (button_label (control ())=Some (I18n.t "property/collapse-bottom-pills")
       && not (List.exists (fun n -> n.M.kind="view-that-fits") (nodes session))
       && List.length (List.filter (fun n -> class_has n "bottom-property-pill") (nodes session))=3
       && List.for_all (fun n -> not (class_has n "bottom-property-pill")
          || (not (Hashtbl.mem n.M.props "height") && check_prop n "corner-radius" (P.IntValue 8))) (nodes session));
    let rec focus_ring_reaches_pill node =
      let clips = match M.string_prop node "overflow" with
        | Some ("hidden" | "clip" | "scroll" | "auto") -> true
        | _ -> false
      in
      if class_has node "bottom-property-pill" then clips
      else not clips &&
        (match node.M.parent with
         | Some id -> focus_ring_reaches_pill (Hashtbl.find session.S.tree.M.nodes id)
         | None -> false)
    in
    check "The enclosing bottom pill is the first overflow clip around its checkbox"
      (List.exists (fun n -> n.M.kind="checkbox" && focus_ring_reaches_pill n) (nodes session));
    check "Expanded pill keys and numeric values keep the compact 20px line box"
      (List.for_all (fun n -> not (class_has n "property-k" || class_has n "pv-scalar")
        || check_prop n "height" (P.IntValue 20)) (nodes session));
    check "Bottom pill text keeps Master's regular weight and no trailing empty-picker gap"
      (List.for_all (fun n -> not (class_has n "property-k" || class_has n "pv-scalar")
        || check_prop n "font-weight" (P.IntValue 400)) (nodes session)
       && not (List.exists (fun n -> n.M.kind="button"
         && M.string_prop n "accessibility-label"=Some (I18n.t "property/select-property-placeholder")) (nodes session)));
    let numeric_refresh = List.map (fun row ->
      if Properties_data.row_type row = "number"
      then Properties_data.row_with_value row (Wire.Int 88) else row)
      (bottom_pills_rows ()) in
    Runtime.signal_set rows {Properties_state.empty_area_data with below=numeric_refresh};
    Render_inline.invalidate_pull_caches ();
    Editor_state.bump_invalidation ();
    S.flush session;
    check "Numeric value refresh and block-content remount retain expanded bottom pills"
      (button_label (control ())=Some (I18n.t "property/collapse-bottom-pills")
       && check_prop (find "bottom-properties-row") "max-height" (P.IntValue 384)
       && List.exists (fun n -> button_label n=Some "88") (nodes session));
    let updated = List.map (fun row -> Properties_data.row_with_value row Wire.Nil) (bottom_pills_rows ()) in
    Runtime.signal_set rows {Properties_state.empty_area_data with below=updated}; S.flush session;
    check "Property refresh preserves expansion and handles missing values"
      (button_label (control ())=Some (I18n.t "property/collapse-bottom-pills"));
    S.press session (control ()).M.id;
    check "Collapse restores the single-line layout after a property refresh"
      (check_prop (find "bottom-properties-row") "max-height" (P.IntValue 32)
       && button_label (control ())=Some (I18n.t "property/expand-bottom-pills"));
    Runtime.signal_set rows Properties_state.empty_area_data; S.flush session;
    check "Empty bottom properties mount no fit probes or expansion controls"
      (not (List.exists (fun n -> class_has n "bottom-properties-row" || n.M.kind="view-that-fits") (nodes session))))

let bottom_pills_commit ~profile ~finish =
  let previous_flush = !Runtime.app_flush and previous_worker = !Runtime.worker
  and previous_model = !Runtime.read_model and previous_send = !Runtime.app_send
  and previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
  and previous_settings = !Settings_state.st and previous_overlays = !Properties_state.view_overlays_state
  and previous_close = !Properties_value.close_editor and previous_active = !Properties_value.active_editor
  and previous_refresh = Runtime.hooks.refresh_after_ops in
  Editor_state.st:=None; Editor_state.field_sigs_opt:=None; Settings_state.st:=None;
  Properties_state.view_overlays_state:=None; Properties_value.close_editor:=(fun () -> ());
  Properties_value.active_editor:=None;
  Runtime.read_model:=(fun () -> {Model.initial with repo=Some "bottom-commit-fixture"});
  Runtime.hooks.refresh_after_ops<-(fun () -> Ui_task.resolve ());
  let source = ref (List.map (fun row ->
    if Properties_data.row_type row = "number"
    then Properties_data.row_with_value row (Wire.Float 1.2345678901234567)
    else row) (bottom_pills_rows ())) in
  let operations = ref [] and navigated = ref false in
  ignore (Fake_worker.install (fun name args ->
    if name="thread-api/apply-outliner-ops" then begin
      let ops=Wire.elems (List.nth args 1) in
      operations:= !operations @ ops;
      List.iter (function
        | Wire.Array [Wire.Keyword "set-block-property";Wire.Array [_;_;value]] ->
            source:=List.map (fun row -> if Properties_data.row_type row="number"
              then Properties_data.row_with_value row value else row) !source
        | Wire.Array [Wire.Keyword "remove-block-property";_] ->
            source:=List.map (fun row -> if Properties_data.row_type row="number"
              then Properties_data.row_with_value row Wire.Nil else row) !source
        | _ -> ()) ops;
      Render_inline.invalidate_pull_caches (); Editor_state.bump_invalidation ();
      Wire.Map [Wire.kw "result",Wire.Nil]
    end else Wire.Nil));
  Runtime.app_send:=(fun action -> (match action with Action.Navigate_to _ -> navigated:=true | _ -> ());true);
  let session,_ = bottom_pills_fixture ~source ~overlays:true profile !source in
  Runtime.app_flush:=(fun () -> S.flush session);
  let find cls = List.find (fun n -> class_has n cls) (nodes session) in
  let expanded () = button_label (find "bottom-property-expand-btn")=Some (I18n.t "property/collapse-bottom-pills") in
  let numeric () = find "pv-scalar" in
  let field () = List.find (fun n -> n.M.kind="text-field") (nodes session) in
  check "Collapsed Node values use typed single-line ellipsis truncation"
    (List.exists (fun n -> Hashtbl.find_opt n.M.props "line-clamp"=Some (P.IntValue 1)
      && M.string_prop n "text-overflow"=Some "ellipsis") (nodes session));
  let commit value = S.press session (numeric ()).M.id;
    S.text_changed session (field ()).M.id value; S.submit session (field ()).M.id in
  let done_ () =
    Properties_state.close_all_view_overlays (); ignore (Lui_app.dispose session.S.app);
    Hashtbl.remove Properties_state.areas (Properties_area.block_key "00000000-0000-4000-8000-000000000030");
    Runtime.app_flush:=previous_flush;Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
    Runtime.app_send:=previous_send;Editor_state.st:=previous_editor;Editor_state.field_sigs_opt:=previous_fields;
    Settings_state.st:=previous_settings;Properties_state.view_overlays_state:=previous_overlays;
    Properties_value.close_editor:=previous_close;Properties_value.active_editor:=previous_active;
    Runtime.hooks.refresh_after_ops<-previous_refresh;finish () in
  S.press session (find "bottom-property-expand-btn").M.id;
  S.press session (numeric ()).M.id;
  S.submit session (field ()).M.id;
  check "Closing an untouched number never rewrites its display precision" (!operations = []);
  commit "89";
  ignore (Js.Global.setTimeout ~f:(fun () ->
    S.flush session;
    check "Numeric Submit dispatches and refreshes the saved value without Escape or collapse"
      (expanded () && button_label (numeric ())=Some "89"
       && match !operations with
       | [Wire.Array [Wire.Keyword "set-block-property";Wire.Array [_;_;Wire.Float value]]] -> value=89.
       | _ -> false);
    commit "not-a-number";
    check "Rejected numeric text preserves expansion and performs no write" (expanded () && List.length !operations=1);
    commit "";
    ignore (Js.Global.setTimeout ~f:(fun () ->
      S.flush session;
      check "Empty numeric Submit removes the value without collapsing"
        (expanded () && button_label (numeric ())=Some (I18n.t "ui/empty") && List.length !operations=2);
      let chip = List.find (fun n -> class_has n "bottom-property-node-value") (nodes session) in
      let target = Stub_dom.make_element (if chip.M.kind="link" then "a" else "button") in
      let set_attr : string -> string -> unit = Stub_dom.get_field target "setAttribute" in
      set_attr "class" (Option.value (M.string_prop chip "style-class") ~default:"");
      let text_target=Stub_dom.make_element "span" in
      let append : Js.Json.t -> unit = Stub_dom.get_field target "appendChild" in
      append text_target;
      let click=Ui_dom_web.ev_of (Stub_dom.make_event ~target:text_target "click") in
      check "Bottom Node's rendered text child cannot hit the delegated reference-navigation selector"
        (chip.M.kind="button" && M.string_prop chip "accessibility-label"<>None
         && Sidebar_state.click_target "a.page-ref, a.tag" click=None);
      check "Expand matches Master's medium text and four-pixel icon gap"
        (Hashtbl.find_opt (find "bottom-property-expand-btn").M.props "font-weight"=Some (P.IntValue 500)
         && Hashtbl.find_opt (find "bottom-property-expand-btn").M.props "gap"=Some (P.IntValue 4));
      let anchor = List.find (fun n -> Option.fold ~none:false ~some:(fun id -> Str_util.contains id "property-node-")
        (M.string_prop n "accessibility-identifier")) (nodes session) in
      let id=Option.get (M.string_prop anchor "accessibility-identifier") in
      let document= !(Stub_dom.document_ref) in
      let lookup : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
      let element=Stub_dom.make_element "div" in
      let set : string -> string -> unit = Stub_dom.get_field element "setAttribute" in
      set "id" id;
      Stub_dom.set_field document "getElementById" (fun key -> if key=id then element else lookup key);
      S.press session chip.M.id;
      Stub_dom.set_field document "getElementById" lookup;
      ignore (Js.Global.setTimeout ~f:(fun () ->
        S.flush session;
        check "Bottom Node text opens its Set value picker instead of navigating"
          (not !navigated && Properties_state.view_overlay_open ()
           && List.exists (fun n -> M.string_prop n "placeholder"=Some (I18n.t1 "property/set-placeholder" "Bottom Node")) (nodes session));
        done_ ()) 0)) 0)) 0)

let many_text_property_rendering ~registry ~profile =
  let open Wire in
  let url = "https://example.com/issue" in
  let value = Map [kw "block/uuid", Uuid "00000000-0000-4000-8000-000000000036";
                   kw "block/title", String url] in
  let placeholder =
    Map [kw "block/uuid", Uuid "00000000-0000-4000-8000-000000000037";
         kw "db/ident", kw "logseq.property/empty-placeholder"] in
  let row = Map [kw "property-id", kw "fixture/issue-url";
                 kw "property", Map [kw "block/title", String "Issue URL";
                   kw "logseq.property/type", kw "url";
                   kw "db/cardinality", kw "db.cardinality/many"];
                 kw "value", Set [value; placeholder; Nil]] in
  let session = S.mount ~registry ~profile ~initial:Model.initial ~reducer:(fun model () -> model)
    ~view:(fun _ _ _ ->
      let block_uuid = "00000000-0000-4000-8000-000000000030" in
      let ctx : Properties_value.ctx =
        { owner_key="issue-url"; block_uuid; block_id=None
        ; navigation_owner=Property_navigation.owner ~scope:"main" ~container:block_uuid
        ; refresh=ignore; is_page=false; class_schema=false } in
      Properties_value.view ~panel_indent:true ~hover:None ctx row) () in
  let rendered = nodes session in
  check "Many-valued URL properties render actual links"
    (List.exists (fun n -> n.M.kind = "link" && M.string_prop n "url" = Some url) rendered);
  check "Many-valued text properties only render bullet rows for actual values"
    (List.length (List.filter (fun n -> class_has n "property-block-container") rendered) = 1);
  ignore (Lui_app.dispose session.S.app)

let property_panel_navigation ~registry ~profile =
  let open Wire in
  let uuid n = Printf.sprintf "00000000-0000-4000-8000-%012d" n in
  let value n order extra = Map ([
      kw "block/uuid", Uuid (uuid n); kw "block/order", String order;
      kw "block/title", String (Printf.sprintf "Item %d" n)] @ extra) in
  let row ?(many=false) ty v =
    Map [kw "property-id", kw ("fixture/" ^ ty);
         kw "property", Map [kw "block/title", String ty;
           kw "logseq.property/type", kw ty;
           kw "db/cardinality", kw (if many then "db.cardinality/many" else "db.cardinality/one")];
         kw "value", v] in
  let placeholder = Map [kw "block/uuid", Uuid (uuid 99);
                         kw "db/ident", kw "logseq.property/empty-placeholder"] in
  let text_row = row ~many:true "default" (Set [
      value 3 "b" []; placeholder; value 1 "a" [kw "block/children", Array [value 2 "a" []]]]) in
  let image = "https://example.org/thumbnail.png" in
  let rows = [text_row; row "checkbox" (Bool true); row "number" (Int 0);
              row "class" (value 4 "c" [kw "block/tags", Set [kw "logseq.class/Tag"]]);
              row ~many:true "asset" (Set [
                value 5 "d" [kw "logseq.property.asset/type", String "png";
                  kw "logseq.property.asset/external-url", String image];
                value 6 "e" [kw "logseq.property.asset/type", String "mp4"]])] in
  let block_uuid = uuid 0 in
  let ctx : Properties_value.ctx = {
    owner_key="panel-test"; block_uuid; block_id=None;
    navigation_owner=Property_navigation.owner ~scope:"main" ~container:block_uuid;
    refresh=ignore; is_page=false; class_schema=false } in
  let session = S.mount ~registry ~profile ~initial:Model.initial ~reducer:(fun model () -> model)
    ~view:(fun _ _ _ ->
      Properties_area.panel_view ctx ~owner_is_tag:false ~owner_title:"" ~can_toggle:false
        {Properties_state.empty_area_data with rows; hidden=[row "date" Nil]}) () in
  let rendered = nodes session in
  let matching cls = List.filter (fun n -> class_has n cls) rendered in
  let open Property_navigation in
  let stops = stops ctx.navigation_owner in
  check "Panel navigation follows visible sorted roots and children, omitting placeholders and hidden rows"
    (match stops with
     | [Field a; Field b; Field c; Control {edit=false;_}; Control {edit=true;_};
        Control {edit=false;_}; Control {edit=false;_}] ->
         a.uuid = uuid 1 && b.uuid = uuid 2 && c.uuid = uuid 3
         && field_owner b.scope = Some ctx.navigation_owner
         && a.scope = b.scope && b.scope = c.scope
         && (match Editor_state.outliner_blocks_in_scope a.scope with
             | Some [first; last] ->
                 first.Model.block_uuid = Some a.uuid
                 && List.map (fun child -> child.Model.block_uuid) first.block_children = [Some b.uuid]
                 && last.Model.block_uuid = Some c.uuid
             | _ -> false)
     | _ -> false);
  let attrs node = P.data_attrs_decode (Option.value (M.string_prop node "data-attrs") ~default:"") in
  let values = matching "block-content" in
  check "Each text value has a scoped editable title without a duplicate tooltip"
    (List.length values = 3 && List.for_all (fun node ->
       List.mem_assoc "data-edit-scope" (attrs node)
       && not (List.mem_assoc "data-tooltip" (attrs node))) values);
  let outline = List.hd (matching "property-block-container") in
  let fold = List.hd (matching "block-control") in
  let int node key = match Hashtbl.find node.M.props key with P.IntValue n -> n | _ -> assert false in
  check "Text folds fit between columns and leave the bullet aligned with other panel values"
    (let width = int fold "min-width" in
     int outline "margin-left" + width = 0 && int (List.hd (matching "property-panel-row")) "gap" >= width);
  let number = List.find (fun n -> button_label n = Some "0") (matching "pv-scalar") in
  check "Panel numbers use full-size value typography"
    (M.string_prop number "font-size" = Some "1rem" && M.string_prop number "line-height" = Some "1.5rem");
  check "Property children have the normal outline guide and draggable bullets"
    (List.length (matching "block-children-indent-guide") = 1
     && List.for_all (fun id ->
          List.exists (fun n -> List.assoc_opt "data-blockid" (attrs n) = Some (uuid id)
            && List.assoc_opt "draggable" (attrs n) = Some "true")
            (matching "bullet-container")) [1;2;3]);
  check "Hover shading belongs to the checkbox, class and asset values only"
    (List.length (List.filter (fun n -> M.string_prop n "hover-background" <> None)
      (matching "property-value-panel-inner")) = 3
     && List.for_all (fun n -> M.string_prop n "hover-background" = None)
          (matching "property-value-panel"));
  check "Class values retain their tag prefix"
    (List.exists (fun n -> M.string_prop n "text" = Some "#Item 4") rendered);
  check "Image properties render a thumbnail in the value container"
    (List.exists (fun n -> n.M.kind = "image" && M.string_prop n "url" = Some image) rendered);
  check "Video values mount a labelled trigger without starting a player"
    (List.exists (fun n -> n.M.kind = "button" && M.string_prop n "text" = Some "Item 6") rendered
     && not (List.exists (fun n -> n.M.kind = "video") rendered));
  ignore (Lui_app.dispose session.S.app);
  check "Unmounting the panel removes its keyboard targets"
    (Property_navigation.stops ctx.navigation_owner = [] &&
     List.for_all (function Field f -> field_owner f.scope = None | _ -> true) stops)

let button_style_overrides ~registry ~profile =
  let view _ _ _ =
    let open Lui_elements in
    column [
      Ui_components.button ~text:"Custom" ~variant:`ghost ~size:`lg
        ~border_color:"red" ~style:(Slot_style.make ~hover_background:"transparent"
          ~focus_shadow:"none" ~pressed_opacity:0.2 ()) [];
      Ui_components.button ~text:"Plain" ~variant:`ghost ~size:`sm [];
      Ui_components.button ~text:"Outline" ~variant:`outline [];
      Ui_components.button ~text:"Border" ~variant:`ghost ~border_width:2 [] ] in
  let session = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun model () -> model) ~view () in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose session.S.app)) (fun () ->
    let button label = List.find (fun n -> M.string_prop n "text" = Some label) (nodes session) in
    let custom = button "Custom" and plain = button "Plain" in
    check "large button keeps its local color, typography and hover overrides"
      (M.string_prop custom "font-size" = Some "1rem"
       && M.string_prop custom "hover-background" = Some "transparent"
       && M.string_prop custom "border-color" = Some "red"
       && Hashtbl.find_opt custom.M.props "pressed-opacity" = Some (P.FloatValue 0.2));
    check "small ghost button retains its own defaults after a custom button"
      (M.string_prop plain "font-size" = Some "0.8125rem"
       && M.string_prop plain "pressed-background" = Some Ui_components.control_pressed
       && M.string_prop (button "Outline") "hover-background" = Some "var(--lx-gray-03, hsl(var(--muted)))"
       && M.string_prop plain "hover-background" = Some "hsl(var(--secondary) / 0.7)"
       && Hashtbl.find_opt plain.M.props "pressed-opacity" = Some (P.FloatValue 0.8)
       && Hashtbl.find_opt plain.M.props "border-width" = Some (P.IntValue 0)
       && M.string_prop plain "border-color" = None);
    List.iter (fun label ->
      check (label ^ " receives the theme border color")
        (M.string_prop (button label) "border-color" = Some "hsl(var(--border))"))
      ["Outline"; "Border"])

let cmdk_editor_restore_target () =
  eqi "a caret after trimmed leading text keeps its logical character position"
    1 (Outliner_ops.caret_after_title_trim "missing-block" "  abcde" 3);
  eqi "a caret inside trimmed leading whitespace clamps to the start"
    0 (Outliner_ops.caret_after_title_trim "missing-block" "  abcde" 2);
  eqi "a caret after trailing whitespace clamps to the trimmed end"
    5 (Outliner_ops.caret_after_title_trim "missing-block" "abcde  " 7);
  eqi "an all-whitespace title restores its caret at the empty start"
    0 (Outliner_ops.caret_after_title_trim "missing-block" "   " 2);
  eqi "the UTF-16 caret after an emoji follows heading conversion"
    3 (Outliner_ops.caret_after_title_trim "missing-block" ("  ## " ^ U.han_grin ^ "x") 8);
  eqi "a caret inside the converted heading prefix clamps to the start"
    0 (Outliner_ops.caret_after_title_trim "missing-block" "## Heading" 1);
  eqi "a blank first line remains part of the reopened heading"
    3 (Outliner_ops.caret_after_title_trim "missing-block" "# \nHello" 5);
  let editing =
    Editor_state.mk_editing ~caret:3 ~submit_on_enter:true
      ~uuid:"missing-block" ~buffer:"  abcde" ~scope:"main"
      ~base:"  abcde" ()
  in
  let target = Cmdk_host_core.editing_target_of editing in
  check "editor capture preserves Enter-submit semantics for property cells"
    target.Cmdk_services.target_submit_on_enter;
  eqi "editor capture stores the post-trim caret" 1
    target.Cmdk_services.target_caret;
  let reopened = ref None in
  let services = Cmdk_host.services () in
  services.Cmdk_services.restore_editing
    { Cmdk_services.target_uuid = "transient-table-block"
    ; target_scope = "table-title"
    ; target_caret = 4
    ; target_submit_on_enter = true
    ; target_reopen = Some (fun caret -> reopened := Some caret)
    };
  check "a transient editor session uses its captured reopen continuation"
    (!reopened = Some 4);
  let overlay_reopened = ref None in
  Editor_actions.restore_editing_session
    { editing with
      Editor_state.reopen = Some (fun caret -> overlay_reopened := Some caret) };
  check "overlay editor restoration reuses the post-trim caret and reopen continuation"
    (!overlay_reopened = Some 1)

let run_views ~registry ~profile ~finish =
  export_request_contract ();
  cmdk_editor_restore_target ();
  button_style_overrides ~registry ~profile;
  hidden_property_scope ();
  let finish () = bottom_pills_commit ~profile ~finish in
  bottom_pills ~profile;
  journal_preview_keeps_properties ~registry ~profile;
  journal_preview_content ~registry ~profile;
  let with_outline test =
    let editor = !Editor_state.st and fields = !Editor_state.field_sigs_opt
    and settings = !Settings_state.st in
    Fun.protect ~finally:(fun () ->
      Editor_state.st := editor; Editor_state.field_sigs_opt := fields;
      Settings_state.st := settings) (fun () ->
      Editor_state.st := None; Editor_state.field_sigs_opt := None; Settings_state.st := None;
      test ~registry ~profile)
  in
  with_outline many_text_property_rendering;
  with_outline property_panel_navigation;
  preview_sections ~registry ~profile ~rows:(bottom_pills_rows ());
  zoom_breadcrumb_links ~registry ~profile;
  page_disclosure ~registry ~profile;
  tag_hover ~registry ~profile;
  reference_disclosure ~registry ~profile;
  preview_reference_disclosure ~registry ~profile;
  show_brackets_rendering ~registry ~profile;
  index_progress_visibility ~registry ~profile;
  task_history_visibility ~registry ~profile;
  let finish () =
    cross_window_routing_config_refresh ~finish:(fun () ->
    preview_block_editing ~registry ~profile ~finish:(fun () ->
    keymap_recording_workflow ~registry ~profile
      ~finish:(fun () -> configured_continuations finish))) in
  configured_popup_ownership ();
  table_resize_transaction ();
  table_range_selection ();
  grouped_table_selection ~registry ~profile;
  let uuid = "00000000-0000-0000-0000-000000000091" in
  let asset_view = Views_state.make ~sched:(Signal.scheduler ())
      ~kind:(Views_state.KTagPage uuid) ~feature:"class-objects" ~owner:(Wire.Uuid uuid) in
  let list = Views_state.apply_view_entity (Views_state.empty_vstate ())
      (Option.get (Views_wire.decode_view_ent (Wire.Map [
        Wire.kw "block/uuid", Wire.Uuid uuid;
        Wire.kw "logseq.property.view/type", Wire.kw "logseq.property.view/type.list"]))) in
  let group display state = Views_state.effective_group_by
      (Views_state.configure_display_type asset_view display state) in
  check "List default grouping never leaks into a tag table or gallery"
    (Views_state.effective_group_by list = Some "block/page"
     && group "table" list = None && group "gallery" list = None
     && group "table" {list with group_by=Some "block/page"} = Some "block/page");
  let empty_refs = {list with Views_state.items_count=208; data=Views_wire.VGrouped []} in
  check "A reference total without visible rows does not mount an empty section"
    (not (Views_view.reference_section_visible empty_refs)
     && not (Views_view.reference_section_visible
          {empty_refs with data=Views_wire.VFlat {rows=[]; count=208;
            previews=Hashtbl.create 0; qprops=[]}}));
  check "Real class mentions and controls for clearing a filter remain visible"
    (Views_view.reference_section_visible
      {empty_refs with data=Views_wire.VGrouped [{gv=Wire.Nil; grows=[uuid]}]}
     && Views_view.reference_section_visible {empty_refs with input="no matches"});
  check "Gallery fits four default cards on the Asset page and reflows at the gutter"
    (List.map (fun width -> Views_wire.gallery_columns ~width ~card_width:220)
       [120;455;456;927;928;940] = [1;1;2;3;4;4]);
  check "A compact gallery uses the configured card width"
    (Views_wire.gallery_columns ~width:940 ~card_width:160 = 5);
  let fit w h = Views_wire.gallery_image_dimensions ~width:220 ~height:286
      ~natural_width:(Some w) ~natural_height:(Some h) in
  check "Gallery fits landscape and portrait images without upscaling tiny assets"
    (fit 800 600 = (220,165) && fit 400 800 = (143,286) && fit 32 32 = (32,32));
  let file title ext = Views_wire.asset_file_label ~title ~uuid:"id" ~ext in
  List.iter (fun title ->
    eqs "Unicode video filename" (title ^ ".mp4") (file title "mp4");
    eqs "Unicode video extension" (title ^ ".MP4") (file (title ^ ".MP4") "mp4");
    eqs "Unicode document title" title (file title "pdf")) unicode_texts;
  check "File cells preserve the human title and avoid duplicate extensions"
    (file "Screen Recording" "mp4" = "Screen Recording.mp4"
     && file "clip.MP4" "mp4" = "clip.MP4"
     && file "My paper" "pdf" = "My paper"
     && file "" "zip" = "id.zip");
  reference_group_spacing ~registry ~profile;
  reference_group_disclosure ~registry ~profile;
  settings_config ~registry ~profile ~finish:(fun () ->
  settings_date_format ~registry ~profile ~finish:(fun () ->
  flashcards_config ~registry ~profile;
  let previous_flush = !Runtime.app_flush in
  let previous_preset = Ui_services.storage_get "ls-icon-color-preset" in
  let previous_used = Ui_services.storage_get "ls-icons-used" in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let mount view =
    let s = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:(fun m () -> m) ~view:(fun _ctx ms _send -> view ms) () in
    Runtime.app_flush := (fun () -> S.flush s);
    s
  in
  let previous_popup = !Popups_state.active in
  Fun.protect
    ~finally:(fun () -> Popups_state.active := previous_popup)
    (fun () ->
      let popup_state = ref None in
      let autocomplete = mount (fun _ -> Lui_elements.scoped (fun context ->
        let st = Popups_state.make context.Lui_ui.ui_scheduler in
        popup_state := Some st;
        (Popups_view.ac_popover st))) in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose autocomplete.S.app))
        (fun () ->
          let st = Option.get !popup_state in
          Popups_state.set_ac st (Some
            { Popups_state.kind = Popups_state.Slash
            ; anchor = Some { left = 100.; top = 900.; line_top = 890. }; previous_results = None
            ; flip = None; flipx = None; query = "/"; tpos = 0; tlen = 1
            ; items = [ Popups_state.mk_item ~key:"upload" ~label:"Upload"
                          (Popups_state.Noop) ]
            ; chosen = 0; auuid = ""; editor = None; title_editor = None; replaced_source = None });
          S.flush autocomplete;
          let popup = List.find (fun node -> node.M.kind = "popover")
            (nodes autocomplete) in
          check "Offscreen autocomplete clamps popover available height"
            (Hashtbl.find_opt popup.M.props "available-height"
             = Some (P.FloatValue 0.))));
  let () =
    let token = Ui_services.storage_get "id-token"
    and server = Ui_services.storage_get "sync-server-url" in
    Ui_services.storage_remove "id-token";
    let set key = function Some value -> Ui_services.storage_set key value | None -> Ui_services.storage_remove key in
    let check_sync server =
      set "sync-server-url" server;
      let expected = Rtc_flows.rtc_group () in
      let graph = mount New_graph.body in
      check "Signed-out Create graph follows Master's RTC group eligibility"
        (List.exists (fun n -> M.string_prop n "accessibility-identifier" = Some "rtc-sync")
          (nodes graph) = expected);
      if expected then begin
        let sync = List.find (fun n -> M.string_prop n "accessibility-identifier" = Some "rtc-sync")
          (nodes graph) in
        S.dispatch graph (P.ToggleChanged (sync.M.id,true));
        check "Signed-out eligible Create graph retains the Sync encryption option"
          (List.exists (fun n -> M.string_prop n "accessibility-identifier" = Some "rtc-graph-e2ee")
            (nodes graph))
      end;
      ignore (Lui_app.dispose graph.S.app)
    in
    Fun.protect ~finally:(fun () -> set "id-token" token;set "sync-server-url" server) (fun () ->
      check_sync (Some "https://sync.example.test");
      check_sync None)
  in
  let () =
    let warning : Model.toast =
      {toast_id=810;toast_text="Reserved characters:\n/ (forward slash)";
       toast_kind="warning";toast_key=Some Toast.reserved_graph_name_key;
       toast_code=None;toast_duration=Some 0} in
    let toast = mount (fun _ -> Toasts_view.toast_item warning) in
    let description = List.find (fun n -> n.M.kind="column"
      && Hashtbl.find_opt n.M.props "margin-top"=Some (P.IntValue 8)) (nodes toast) in
    check "Reserved graph warning keeps Master's paragraph margins and available description width"
      (Hashtbl.find_opt description.M.props "margin-bottom" = Some (P.IntValue 4)
       && Hashtbl.find_opt description.M.props "gap" = Some (P.IntValue 8)
       && not (List.exists (fun n -> Hashtbl.find_opt n.M.props "padding-right" = Some (P.IntValue 24)) (nodes toast)));
    ignore (Lui_app.dispose toast.S.app)
  in
  let () =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model in
    let writes = ref [] in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "query-page-grouping-fixture"});
    ignore (Fake_worker.install (fun name args ->
      if name="thread-api/apply-outliner-ops" then
        writes := Option.value (List.nth_opt args 1) ~default:Wire.Nil :: !writes;
      Wire.Nil));
    Fun.protect ~finally:(fun () -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model) (fun () ->
      let uuid = "00000000-0000-0000-0000-000000000081" in
      let test kind display group data should_group =
        writes:=[];
        let inst = Views_state.make ~sched:(Signal.scheduler ()) ~kind ~feature:"query-result" ~owner:(Wire.Uuid uuid) in
        let previous = {(Views_state.empty_vstate ()) with
          view_uuid=uuid; group_by=group; data} in
        let next = Views_state.configure_display_type inst display previous in
        Views_state.persist_display_type ~current:(fun () -> true) ~previous next ignore;
        let group_op = Outliner_ops.op "set-block-property"
          [Wire.Uuid uuid;Wire.Keyword "logseq.property.view/group-by-property";Wire.Keyword "block/page"] in
        let grouped = List.exists (function Wire.Array ops -> List.mem group_op ops | _ -> false) !writes in
        check "Query List selection atomically persists page grouping without overriding explicit groups"
          (grouped=should_group && List.length !writes=1);
        check "Query page grouping remains available when returning to Table or Gallery"
          (next.group_by = (if should_group then Some "block/page" else group))
      in
      test (Views_state.KQuery {block_uuid=uuid}) "list" None (Views_wire.VFlat {rows=["a";"b";"c"];count=3;previews=Hashtbl.create 0;qprops=[]}) true;
      test (Views_state.KQuery {block_uuid=uuid}) "list" None Views_wire.VEmpty true;
      test (Views_state.KQuery {block_uuid=uuid}) "list" (Some "fixture/custom-group") Views_wire.VEmpty false;
      test (Views_state.KQuery {block_uuid=uuid}) "table" None Views_wire.VEmpty false;
      test Views_state.KAllPages "list" None Views_wire.VEmpty false)
  in
  let login = mount Login_view.body in
  let login_links () = List.filter (fun node -> class_has node "ls-auth-link") (nodes login) in
  check "Login links use the same accent-first color as Master anchors"
    (List.length (login_links ()) = 2 && List.for_all (fun node ->
       M.string_prop node "foreground" = Some "var(--lx-accent-11, var(--ls-link-text-color))")
       (login_links ()));
  let footer = List.find (fun node -> class_has node "ls-auth-foot") (nodes login) in
  check "Login footer retains the paragraph margins and padding"
    (Hashtbl.find_opt footer.M.props "margin-vertical" = Some (P.IntValue 8)
     && Hashtbl.find_opt footer.M.props "padding-top" = Some (P.IntValue 16));
  let _, login_width, _ = Dialogs_view.dialog_spec "login" in
  check "Login width includes padding and both border pixels at desktop and mobile sizes"
    (login_width 1600. = 490. && login_width 400. = 330.);
  let signup = List.find (fun node -> button_label node = Some (I18n.t "account/sign-up"))
    (login_links ()) in
  S.press login signup.M.id;
  check "The Login signup link still switches panels"
    (List.exists (fun node -> M.string_prop node "accessibility-identifier" = Some "auth-username")
       (nodes login));
  ignore (Lui_app.dispose login.S.app);
  let contribution = mount (fun _ -> Plugins_view.contribution) in
  check "Marketplace contribution props are accepted by their component kinds"
    (List.for_all (fun node ->
       let props = List.fold_left (fun props property ->
         match Hashtbl.find_opt node.M.props (Lui_wire_schema.property_name property) with
         | Some value -> P.Property_map.add property value props
         | None -> props) P.Property_map.empty Lui_wire_schema.all_properties in
       let kind = Lui_wire.kind_of_name node.M.kind in
       P.node_properties_supported kind props
       && P.Property_map.for_all (fun property value ->
         P.property_supported kind property
         && P.property_value_supported_for_kind kind property value) props)
       (nodes contribution));
  ignore (Lui_app.dispose contribution.S.app);
  let counts = [ (1,"Page"),2; (2,"tags"),2; (3,"Ref A"),1; (4,"Ref B"),1;
                 (5,"Zebra"),1; (6,"Alpha"),1 ] in
  check "Reference filter preserves the worker frequency order including tied pages"
    (Views_head.reference_filter_options ~query:"" ~selected:[] counts = counts);
  check "Selected reference chips do not reorder the remaining pages"
    (Views_head.reference_filter_options ~query:"" ~selected:[5,"Zebra"] counts
      = List.filter (fun ((_, title), _) -> title <> "Zebra") counts);
  check "Reference search retains descending frequencies"
    (Views_head.reference_filter_options ~query:"a" ~selected:[] counts
      = List.stable_sort (fun (_, a) (_, b) -> compare b a)
        (Fuzzy.fuzzy_search ~extract:(fun ((_, title), _) -> title) ~limit:100 counts "a"));
  check "Empty reference filters have no options"
    (Views_head.reference_filter_options ~query:"" ~selected:[] [] = []);
  let many = List.init 110 (fun i -> (i, Printf.sprintf "Page %03d" i), 1) in
  let first = fst (List.hd (Fuzzy.fuzzy_search ~extract:(fun ((_, title), _) -> title) ~limit:100 many "Page")) in
  check "Reference search limits before removing selected chips like Master"
    (List.length (Views_head.reference_filter_options ~query:"Page"
      ~selected:[first] many) = 99);
  check "Malformed reference counts are rejected"
    (try ignore (Views_wire.decode_ref_counts_resource
      (Wire.Map [Wire.kw "ref-pages-count", Wire.Array [Wire.Array [Wire.Int 1; Wire.String "Page"; Wire.Int (-1)]]]));
      false with Invalid_argument _ -> true);
  let list_packages = !Package_host.list_hook in
  Fun.protect ~finally:(fun () -> Package_host.list_hook := list_packages) (fun () ->
    let scans = ref 0 in
    Package_host.list_hook := (fun () -> incr scans; []);
    let installed = mount (fun _ -> Lui_elements.scoped (fun ctx ->
      let search_st = Signal.state ctx.Lui_ui.ui_scheduler "" in
      let cat_st = Signal.state ctx.ui_scheduler "plugins" in
      Plugins_view.installed_panel ~key:"installed" ~search_st ~cat_st)) in
    let input = List.find (fun n -> n.M.kind = "search-field") (nodes installed) in
    List.iter (S.text_changed installed input.M.id) ["b"; "br"; "browser"; ""];
    check "Installed search reuses the package scan for both counts and cards" (!scans = 1);
    ignore (Lui_app.dispose installed.S.app));
  let description = "Anki Sync keeps your Logseq flashcards synchronized with Anki across all of your decks and notes." in
  let card = mount (fun _ -> Lui_elements.scoped (fun context ->
    let search = Signal.state context.Lui_ui.ui_scheduler "" in
    (Plugins_view.market_card ~stat:None ~search_st:search
      (Js.Json.object_ (Js.Dict.fromList
        ["id", Js.Json.string "anki"; "repo", Js.Json.string "owner/anki";
         "title", Js.Json.string "Anki Sync"; "description", Js.Json.string description]))))) in
  let paragraph = List.find (fun node -> M.string_prop node "text" = Some description) (nodes card) in
  check "Marketplace descriptions clamp an unpadded paragraph inside the card's spacing box"
    (Hashtbl.find_opt paragraph.M.props "line-clamp" = Some (P.IntValue 2)
      && not (Hashtbl.mem paragraph.M.props "height")
      && not (Hashtbl.mem paragraph.M.props "padding-vertical")
      && M.string_prop paragraph "text-overflow" = Some "ellipsis");
  check "Marketplace repository links use Master's filled GitHub mark"
    (List.exists (fun node -> M.string_prop node "icon" = Some "app:github-mark") (nodes card)
     && String.starts_with ~prefix:"<svg" (List.assoc "github-mark" Icons.custom_icons));
  ignore (Lui_app.dispose card.S.app);
  let token = Ui_services.storage_get "id-token"
  and server = Ui_services.storage_get "sync-server-url"
  and remotes = !Graphs_ops.remote_cache
  and rtc_uuid = !Rtc_flows.db_rtc_uuid
  and rtc_repo = !Rtc_flows.db_rtc_repo
  and settings = !Settings_state.st in
  Fun.protect ~finally:(fun () ->
    restore_storage "id-token" token; restore_storage "sync-server-url" server;
    Graphs_ops.remote_cache := remotes; Rtc_flows.db_rtc_uuid := rtc_uuid;
    Rtc_flows.db_rtc_repo := rtc_repo;
    Settings_state.st := settings) (fun () ->
    let model = {Model.initial with repo = Some (Graph.full_graph_name "Recent")} in
    Ui_services.storage_remove "id-token";
    Ui_services.storage_set "sync-server-url" "https://sync.invalid";
    Rtc_flows.db_rtc_uuid := Some "remote-uuid";
    Rtc_flows.db_rtc_repo := model.repo;
    let recent_controls_visible model =
      Rtc_indicator.recent_controls_visible ~graphs:(Graphs_ops.remote_graphs ())
        ~resolved:(Option.bind !Rtc_flows.db_rtc_uuid (fun _ -> !Rtc_flows.db_rtc_repo)) model in
    check "Signed-out recent highlights do not mount their controls"
      (not (recent_controls_visible model));
    Settings_state.st := None;
    let recent = mount (fun _ -> Lui_elements.scoped (fun context ->
      Settings_state.ensure context;
      Settings_state.toggle_recent ();
      let source = Signal.state context.Lui_ui.ui_scheduler model in
      (Rtc_indicator.recent_slider (Signal.value source)))) in
    check "Plain local-page shortcut mode has no Quit highlight button or slider"
      (not (List.exists (fun node -> node.M.kind = "slider"
        || button_label node = Some (I18n.t "header/quit-highlight-recent-blocks")) (nodes recent))
       && Settings_state.Recent_blocks.is_empty (Settings_state.value ()).recent_blocks);
    ignore (Lui_app.dispose recent.S.app);
    Ui_services.storage_set "id-token" "test-token";
    Graphs_ops.set_remote_graphs
      [{name = "Recent"; uuid = "remote-uuid"; e2ee = false; role = "manager";
        ready = true; schema_version = None; created_at = None}];
    check "Eligible remote graphs can show recent controls"
      (recent_controls_visible model);
    check "A DB UUID from another graph cannot enable the slider"
      (not (Rtc_indicator.recent_controls_visible ~graphs:(Graphs_ops.remote_graphs ())
        ~resolved:(Some (Graph.full_graph_name "Other")) model));
    Settings_state.st := None;
    let remote = mount (fun _ -> Lui_elements.scoped (fun context ->
      Settings_state.ensure context;
      Settings_state.toggle_recent ();
      let source = Signal.state context.Lui_ui.ui_scheduler model in
      (Rtc_indicator.recent_slider (Signal.value source)))) in
    check "Eligible remote highlight mode mounts its slider"
      (List.exists (fun node -> node.M.kind = "slider") (nodes remote));
    let quit = List.find (fun node -> button_label node =
      Some (I18n.t "header/quit-highlight-recent-blocks")) (nodes remote) in
    S.press remote quit.M.id;
    check "Quit highlight unmounts the controls and clears recent rows"
      (not (List.exists (fun node -> node.M.kind = "slider") (nodes remote))
       && not (Settings_state.value ()).highlight_recent
       && Settings_state.Recent_blocks.is_empty (Settings_state.value ()).recent_blocks);
    ignore (Lui_app.dispose remote.S.app);
    check "No open graph has no recent controls"
      (not (recent_controls_visible Model.initial));
    Rtc_flows.db_rtc_uuid := None;
    let rtc = Decode.rtc_of_wire (Wire.Map []) in
    check "An RTC state without a graph UUID cannot show recent controls"
      (not (recent_controls_visible {model with rtc = Some rtc}));
    check "Another remote graph's RTC state cannot show recent controls"
      (not (recent_controls_visible
        {model with rtc = Some {rtc with rtc_graph_uuid = Some "another-uuid"}}));
    check "Matching RTC state enables controls before the DB UUID resolves"
      (recent_controls_visible
        {model with rtc = Some {rtc with rtc_graph_uuid = Some "remote-uuid"}});
    Graphs_ops.set_remote_graphs [];
    check "Signed-in local graphs still do not show recent controls"
      (not (recent_controls_visible model)));
  let market_state = ref None in
  let marketplace = mount (fun _ -> Lui_elements.scoped (fun ctx ->
    let filter = Signal.state ctx.Lui_ui.ui_scheduler Plugins_view.All
    and search = Signal.state ctx.ui_scheduler "" in
    market_state := Some (filter, search);
    (Lui_elements.column
      [Plugins_view.search_input ~key:"market-search" search;
       Plugins_view.options_menu ~key:"market-filter" ~icon:"filter"
         ~label:(I18n.t "cmdk.action/filter") ~state:filter
         [Plugins_view.All, I18n.t "plugin/all";
          Plugins_view.Installed, I18n.t "plugin/installed"]]))) in
  let market_option label =
    let trigger = List.find (fun node -> button_label node = Some (I18n.t "cmdk.action/filter"))
      (nodes marketplace) in
    S.press marketplace trigger.M.id;
    let option = List.find (fun node -> M.string_prop node "text" = Some label)
      (nodes marketplace) in
    S.press marketplace option.M.id in
  let applied_market_option () = List.exists (fun node ->
    match M.string_prop node "data-attrs" with
    | Some value -> I18n.contains_ci value "data-plugin-option-active"
    | None -> false) (nodes marketplace) in
  check "The default marketplace filter has no applied marker" (not (applied_market_option ()));
  market_option (I18n.t "plugin/installed");
  check "Choosing the installed marketplace filter applies its state and marker"
    (Runtime.signal_get (fst (Option.get !market_state)) = Plugins_view.Installed
     && applied_market_option ());
  market_option (I18n.t "plugin/all");
  check "Clearing the marketplace filter clears its state and applied marker"
    (Runtime.signal_get (fst (Option.get !market_state)) = Plugins_view.All
     && not (applied_market_option ()));
  let market_input = List.find (fun node -> node.M.kind = "search-field") (nodes marketplace) in
  S.text_changed marketplace market_input.M.id "No marketplace match";
  check "Marketplace search remains editable while filtering"
    (Runtime.signal_get (snd (Option.get !market_state)) = "No marketplace match");
  S.text_changed marketplace market_input.M.id "";
  check "Marketplace search accepts an empty query"
    (Runtime.signal_get (snd (Option.get !market_state)) = "");
  ignore (Lui_app.dispose marketplace.S.app);
  List.iter (fun (source, expected) ->
    check "Markdown thematic breaks accept repeated markers but not empty or malformed text"
      (Render.horizontal_rule source = expected))
    ["---",true;"* * *",true;"___",true;"",false;"--",false;"--x",false];
  let legacy = { (Test_check.block "legacy" "## [[2026-12-27]]") with
    Model.block_heading = Some (`Level 2) } in
  let row = mount (fun _ -> Tree.block_row_static ~collapse_scope:"template"
    ~persist_collapse:false legacy) in
  let source = List.find_map (fun node ->
    List.assoc_opt "data-block-title" (P.data_attrs_decode
      (Option.value (M.string_prop node "data-attrs") ~default:""))) (nodes row)
    |> Option.get in
  ignore (Lui_app.dispose row.S.app);
  eqs "Copying a complete rendered journal heading preserves the link"
    "[[2026-12-27]]" (Edit_runs.rendered_copy ~source ~before:"" ~selected:"2026-12-27" ~after:"");
  eqs "A partial journal heading selection stays literal"
    "12" (Edit_runs.rendered_copy ~source ~before:"2026-" ~selected:"12" ~after:"-27");
  eqs "A different explicit heading level keeps its literal title" legacy.block_title
    (fst (Render.heading_content ~heading:1 legacy.block_title));
  let template_heading = mount (fun _ -> Lui_elements.column
    [ Render.content ~heading:2 "## [[2026-12-27]]"
    ; Render.content ~heading:2 "[[2026-12-28]]"
    ; Render.content "## [[2026-12-29]]"
    ; Render.content ~heading:2 "#topic" ]) in
  let heading_nodes = nodes template_heading in
  let texts = List.filter_map (fun n -> M.string_prop n "text") heading_nodes in
  check "Template headings consume matching Markdown markers once and retain journal links"
    (List.length (List.filter (fun n -> class_has n "as-heading") heading_nodes) = 4
     && not (List.exists (fun text -> String.trim text = "##") texts)
     && List.for_all (fun date -> List.mem date texts)
          ["2026-12-27"; "2026-12-28"; "2026-12-29"]);
  ignore (Lui_app.dispose template_heading.S.app);
  let markup source =
    let session = mount (fun _ -> Lui_elements.column (Render.title ~editable:false source)) in
    let rendered = nodes session in
    ignore (Lui_app.dispose session.S.app);
    rendered
  in
  let checklist = markup {js|Pack 😀
- [ ] map
* [X] map
+ [x] water
- [link](https://example.org)|js} in
  let boxes = List.filter (fun n -> n.M.kind = "checkbox") checklist in
  check "Markdown checklists preserve duplicate labels and each marker's checked state"
    (List.length boxes = 3 &&
     List.length (List.filter (fun n ->
       Hashtbl.find_opt n.M.props "checked" = Some (P.BoolValue true)) boxes) = 2 &&
     List.for_all (fun n -> Hashtbl.find_opt n.M.props "enabled" = Some (P.BoolValue false)) boxes);
  check "Inline links in adjacent paragraphs still render"
    (List.exists (fun n -> n.M.kind = "link") checklist);
  check "Checkbox examples inside source fences stay literal"
    (not (List.exists (fun n -> n.M.kind = "checkbox")
      (markup "Example\n```md\n- [ ] literal\n```")));
  let literal = "#+BEGIN_TIP\nCheck this\n#+END_NOTE" in
  check "Mismatched callout delimiters stay literal"
    (not (List.exists (fun n -> n.M.kind = "icon") (markup literal)));
  List.iter (fun kind ->
    let source = "#+BEGIN_" ^ kind ^ "\nCheck this\n#+end_" ^ String.lowercase_ascii kind in
    let rendered = markup source in
    check ("Callout icon and body render for " ^ kind)
      (List.exists (fun n -> n.M.kind = "icon") rendered
       && List.exists (fun n -> M.string_prop n "text" = Some "Check this") rendered))
    ["TIP"; "NOTE"; "WARNING"; "IMPORTANT"; "CAUTION"; "PINNED"];
  let inline_image = mount (fun _ -> Lui_elements.column
    (Render_inline.parse "![Fixture](https://example.invalid/fixture(1).png)after-image-fixture")) in
  check "A Markdown image keeps the balanced source URL"
    (List.exists (fun node -> M.string_prop node "url" = Some "https://example.invalid/fixture(1).png")
      (nodes inline_image));
  check "A Markdown image commits its render transaction and preserves following content"
    (List.exists (fun node -> M.string_prop node "text"=Some "after-image-fixture")
      (nodes inline_image));
  ignore (Lui_app.dispose inline_image.S.app);
  let native_inline_image =
    S.mount ~registry
      ~profile:(Lui_protocol.profile Lui_protocol.LinuxOS Lui_protocol.GenericHost)
      ~initial:Model.initial ~reducer:(fun m () -> m)
      ~view:(fun _ctx ms _send ->
        ignore ms;
        Lui_elements.column
          (Render_inline.parse "![Fixture](https://example.invalid/fixture.png)"))
      ()
  in
  check "Native Markdown images use the host-measured image kind"
    (List.exists (fun node ->
       node.M.kind = "image"
       && M.string_prop node "url" = Some "https://example.invalid/fixture.png"
       && M.string_prop node "alt" = Some "Fixture")
      (nodes native_inline_image));
  ignore (Lui_app.dispose native_inline_image.S.app);
  let in_app_links host =
    let session = S.mount ~registry ~profile:host ~initial:Model.initial
      ~reducer:(fun model () -> model) ~view:(fun context _ _ ->
      Lui_elements.column
        [ Render_inline.page_link ~tag:false
            ~uuid_sig:(Signal.constant context.Lui_ui.ui_scheduler "") "Fixture page"
        ; Tree.tag_chip ~key:"chip" ~owner_uuid:"" ~tag:"Project" ~tuuid:"tag-id"
            ~ident:"" ~dbid:0 ]) () in
    let links = List.filter_map (fun node ->
      if node.M.kind <> "link" then None
      else Some (M.string_prop node "style-class", M.string_prop node "target",
                 M.string_prop node "position")) (nodes session) in
    ignore (Lui_app.dispose session.S.app);
    links
  in
  check "Generic native page and tag links omit the web-only target and relative position"
    (in_app_links (Lui_protocol.profile Lui_protocol.LinuxOS Lui_protocol.GenericHost) = [Some "page-ref", None, None; Some "tag", None, None]
     && in_app_links Logseq_el.web_profile
        = [Some "page-ref", Some "_self", Some "relative";
           Some "tag", Some "_self", Some "relative"]);
  let file_pdf = "FILE:///Workspace/sample%2520%23name.pdf?download=1#page=2" in
  let local_image = mount (fun _ -> Lui_elements.column
    (Render_inline.parse "![Local](file:///tmp/image%2520.png)")) in
  check "Markdown file images keep the original file URL"
    (List.exists (fun node ->
       node.M.kind = "image" && M.string_prop node "url" = Some "file:///tmp/image%2520.png")
       (nodes local_image));
  ignore (Lui_app.dispose local_image.S.app);
  check "relative PDF names remain literal"
    (Pdf_assets.inline_asset_name "../assets/Reference%20Guide.pdf" = "Reference%20Guide.pdf");
  check "relative PDF dot segments preserve literal Unicode paths"
    (Pdf_assets.inline_asset_name {js|./课程/./😀%20.pdf|js} = {js|课程/😀%20.pdf|js});
  check "inline PDF URLs decode complete UTF-8 components once"
    (Pdf_assets.inline_asset_name "file:///assets/%E4%B8%AD%F0%9F%98%80%2520.pdf"
     = (U.han_grin ^ "%20.pdf"));
  let pdf_key stem =
    let path = "file:///" ^ stem ^ ".pdf" in
    Option.get (Pdf_assets.inflate_asset ~original_path:path ~href:path
      ~block_uuid:None ~block_db_id:None ~block_external_url:None) in
  let prefix = String.make 252 'a' and suffix = String.make 14 'b' in
  check "PDF key respects the UTF-8 byte budget"
    ((pdf_key (prefix ^ {js|😀|js})).Model.pdf_key = prefix);
  check "PDF identity skips a partial emoji"
    ((pdf_key ({js|😀|js} ^ suffix)).Model.pdf_identity = suffix);
  check "an interior assets directory belongs to the literal PDF filename"
    (Pdf_assets.inline_asset_name "notes/assets/Reference%20Guide.pdf"
     = "notes/assets/Reference%20Guide.pdf");
  let previous = !Pdf_state.current and notify = !Pdf_state.open_request in
  let highlight = !Pdf_state.ref_hl in
  Fun.protect ~finally:(fun () ->
      Pdf_state.current := previous;
      Pdf_state.ref_hl := highlight;
      Pdf_state.open_request := notify)
    (fun () ->
       let first = pdf_key (prefix ^ {js|😀|js}) in
       let next = pdf_key (prefix ^ {js|😁|js}) in
       Pdf_state.current := Some first;
       Pdf_state.open_request := ignore;
       Pdf_state.set_current (Some next);
       check "two long PDF names with the same clipped label open different files"
         (!Pdf_state.current = Some next));
  let pdf = Pdf_assets.inflate_asset ~original_path:file_pdf ~href:file_pdf
    ~block_uuid:None ~block_db_id:None ~block_external_url:None in
  check "Local PDF inflation uses the preview URL without changing its original identity"
    (Option.map (fun asset -> asset.Model.pdf_url,asset.pdf_original_path) pdf
      =Some (file_pdf,file_pdf));
  let pdf_link = mount (fun _ -> Lui_elements.column
    (Render_inline.parse ("![Local PDF](" ^ file_pdf ^ ")"))) in
  check "PDF URLs with query and fragment still render the PDF opener"
    (List.exists (fun n -> class_has n "is-pdf") (nodes pdf_link));
  ignore (Lui_app.dispose pdf_link.S.app);
  check "Browser previews retain file URLs"
    (Platform.media_url file_pdf=file_pdf);
  let install_browser_host : bool -> (string -> unit) -> (unit -> unit) =
    [%mel.raw {|function (shim, open) {
      const previousApis = window.apis, previousOpen = window.open;
      if (shim) window.apis = {on() {}, emit() {}}; else delete window.apis;
      window.open = open;
      return () => {
        if (previousApis === undefined) delete window.apis; else window.apis = previousApis;
        window.open = previousOpen;
      };
    }|}] in
  List.iter (fun shim ->
    let browser_opened = ref [] in
    let restore_browser = install_browser_host shim (fun url -> browser_opened:=url::!browser_opened) in
    let browser_link = mount (fun _ -> Lui_elements.column
      (Render_inline.parse ("[Local](" ^ file_pdf ^ ")"))) in
    let anchor = List.find (fun n -> n.M.kind="link"
      && M.string_prop n "url"=Some file_pdf) (nodes browser_link) in
    check "Browser file links keep native navigation without an application press handler"
      (!browser_opened=[] && M.string_prop anchor "target"=Some "_blank"
       && Hashtbl.find_opt anchor.M.props "press-enabled"<>Some (P.BoolValue true)
       && M.string_prop anchor "icon"=Some "app:file");
    Platform.open_url file_pdf;
    Platform.open_url "";
    check "Browser open_url uses window.open, with or without the plugin shim"
      (!browser_opened=["";file_pdf] && Platform.media_url file_pdf=file_pdf);
    ignore (Lui_app.dispose browser_link.S.app);
    restore_browser ()) [false;true];
  List.iter (fun code ->
    let results = mount (fun _ -> Render.code_block "calc" code) in
    let lines = List.filter (fun node ->
      class_has node "extensions__code-calc-output-line") (nodes results) in
    check "Calculator output uses one imperative-owned container without retained rows"
      (lines = []
       && List.exists (fun node -> class_has node "extensions__code-calc") (nodes results));
    ignore (Lui_app.dispose results.S.app))
    ["1+1"; "2^256"; ""; "bad(" ];
  let footnote_document : Js.Json.t = Stub_dom.get_field Stub_dom.global "document" in
  let previous_query : string -> Js.Json.t = Stub_dom.get_field footnote_document "querySelector" in
  let jumped = ref [] in
  let target name =
    let el = Stub_dom.make_element "a" in
    Stub_dom.set_field el "scrollIntoView" (fun () -> jumped := name :: !jumped);
    el in
  let note_target = target "definition" and reference_target = target "reference" in
  Stub_dom.set_field footnote_document "querySelector" (fun selector ->
    if selector = "[id=\"fn.1\"]" then note_target
    else if selector = "[id=\"fnr.1\"]" then reference_target
    else if selector = "[id=\"fn.missing\"]" then Js.Json.null
    else previous_query selector);
  Fun.protect ~finally:(fun () -> Stub_dom.set_field footnote_document "querySelector" previous_query)
    (fun () ->
      let notes = mount (fun _ -> Lui_elements.column
        (Render.title "Footnote[^1]\n\n[^1]: footnote text")) in
      let anchor id = List.find (fun node ->
        M.string_prop node "accessibility-identifier" = Some id) (nodes notes) in
      check "Footnote definitions render their body instead of raw Markdown syntax"
        (List.exists (fun node -> M.string_prop node "text" = Some "footnote text") (nodes notes));
      check "Footnote backlinks preserve the Unicode return marker"
        (List.exists (fun node -> M.string_prop node "text" = Some {js|1↩︎|js}) (nodes notes));
      S.press notes (anchor "fnr.1").M.id;
      S.press notes (anchor "fn.1").M.id;
      check "Footnote links navigate to the definition and back to their reference"
        (!jumped = ["reference"; "definition"]);
      ignore (Lui_app.dispose notes.S.app);
      List.iter (fun source ->
        let session = mount (fun _ -> Lui_elements.column (Render.title source)) in
        check "Empty and malformed footnotes do not create navigation targets"
          (not (List.exists (fun node ->
            Option.fold ~none:false ~some:(fun id -> Str_util.starts_with id "fn.")
              (M.string_prop node "accessibility-identifier")) (nodes session)));
        ignore (Lui_app.dispose session.S.app)) [""; "Footnote[^]\n\n[^]: invalid"];
      let missing = mount (fun _ -> Lui_elements.column (Render.title "Unresolved[^missing]")) in
      let link = List.find (fun node ->
        M.string_prop node "accessibility-identifier" = Some "fnr.missing") (nodes missing) in
      S.press missing link.M.id;
      check "An unresolved footnote leaves navigation unchanged" (!jumped = ["reference"; "definition"]);
      ignore (Lui_app.dispose missing.S.app));
  let startup_error=I18n.t "graph/load-error" in
  let failed_startup=mount (fun _ -> Lui_elements.scoped (fun context ->
    (Page.region (Signal.constant context.Lui_ui.ui_scheduler
      {Model.initial with phase=Model.Failed startup_error})))) in
  check "A failed graph startup renders its message instead of a loading placeholder"
    (List.exists (fun n -> M.string_prop n "text"=Some startup_error) (nodes failed_startup)
     && not (List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "ui/loading")) (nodes failed_startup)));
  ignore (Lui_app.dispose failed_startup.S.app);
  let neutral_controls = mount (fun _ -> Lui_elements.scoped (fun context ->
    let sched = context.Lui_ui.ui_scheduler in
    let keymap = Signal.state sched
      {Settings_shortcuts.km_query="";km_filter=Keymap_data.All;km_collapsed=[];
       km_keys=[];km_recording=false;km_committed=false;km_revision=0;
       km_list_rev=0} in
    let created = Views_state.make ~sched ~kind:Views_state.KAllPages
      ~feature:"neutral-button-parity" ~owner:Wire.Nil in
    let selected = { (Views_state.empty_vstate ()) with
      Views_state.selected=Views_state.Sset.singleton "neutral-row";
      data=Views_wire.VFlat { rows=["neutral-row"]; count=1;
        previews=Hashtbl.create 0; qprops=[] } } in
    let table = {created with Views_state.st=Signal.state sched selected} in
    (Lui_elements.column
      [Settings_shortcuts.keymap_controls ~identifier:"test-keymap-controls" keymap;
       Views_table.action_bar table]))) in
  let neutral_buttons = List.filter (fun n -> n.M.kind="button") (nodes neutral_controls) in
  check "neutral control fixture renders keymap and selection actions"
    (List.length neutral_buttons>=9);
  List.iter (fun n ->
    let label = Option.value (M.string_prop n "accessibility-label")
      ~default:(Option.value (M.string_prop n "text") ~default:"button") in
    check (label ^ " suppresses the default button ring")
      (M.string_prop n "focus-shadow" = Some "none");
    check (label ^ " declares a neutral semantic button appearance")
      (match M.string_prop n "variant" with
       | Some ("ghost" | "outline" | "secondary") -> true | _ -> false);
    check (label ^ " does not inherit the primary action foreground")
      (M.string_prop n "foreground"<>Some "hsl(var(--primary-foreground))")) neutral_buttons;
  ignore (Lui_app.dispose neutral_controls.S.app);
  let navigate selector input event =
    if Hashtbl.find_opt input.M.props "navigate-enabled"=Some (P.BoolValue true)
    then S.dispatch selector event
  in
  let calendar_structure session expected_label =
    let attrs n=Option.value (M.string_prop n "data-attrs") ~default:""
      |> P.data_attrs_decode in
    let has_role role n=List.assoc_opt "role" (attrs n)=Some role in
    let grids=List.filter (has_role "grid") (nodes session) in
    check "A calendar exposes exactly one named date grid" (List.length grids=1);
    match grids with
    | [grid] ->
        check "Calendar grid names the displayed month and year"
          (List.assoc_opt "aria-label" (attrs grid)=Some expected_label);
        check "Calendar grid declares single-date selection"
          (List.assoc_opt "aria-multiselectable" (attrs grid)=Some "false");
        let rows=M.children session.S.tree grid.M.id in
        let days=List.filter (fun n -> class_has n "ui__calendar-day") (nodes session) in
        check "Calendar groups date buttons into complete semantic weeks"
          (List.length rows=List.length days/7 && List.for_all (has_role "row") rows);
        List.iter (fun week ->
          let cells=M.children session.S.tree week.M.id in
          check "Each calendar week exposes seven date cells"
            (List.length cells=7 && List.for_all (has_role "gridcell") cells);
          List.iter (fun cell ->
            check "Every calendar cell retains one ordinary date button"
              (match M.children session.S.tree cell.M.id with
               | [button] -> button.M.kind="button" && class_has button "ui__calendar-day"
               | _ -> false)) cells) rows
    | _ -> ()
  in
  List.iter (fun (week_starts_on,year,month,first,rows) ->
    let session=mount (fun _ -> Ui_components.calendar ~week_starts_on
      ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label
      ~initial:(Dates.make ~year ~month ~day:1 ()) ~translate:I18n.t ~on_pick:ignore ()) in
    let grid=List.find (fun n -> List.assoc_opt "role"
      (P.data_attrs_decode (Option.value (M.string_prop n "data-attrs") ~default:""))=Some "grid") (nodes session) in
    let weeks=M.children session.S.tree grid.M.id in
    check "Configured calendars retain the expected week count" (List.length weeks=rows);
    let cell=List.hd (M.children session.S.tree (List.hd weeks).M.id) in
    let day=List.hd (M.children session.S.tree cell.M.id) in
    check "Calendar columns begin with the configured weekday"
      (M.string_prop day "accessibility-identifier"=Some first);
    ignore (Lui_app.dispose session.S.app))
    [0,2024,2,"calendar-day-2024-01-28",5;
     1,2024,2,"calendar-day-2024-01-29",5;
     2,2024,2,"calendar-day-2024-01-30",5;
     3,2024,2,"calendar-day-2024-01-31",5;
     4,2024,2,"calendar-day-2024-02-01",5;
     5,2024,2,"calendar-day-2024-01-26",5;
     6,2024,2,"calendar-day-2024-01-27",5;
     0,2024,3,"calendar-day-2024-02-25",6;
     1,2024,3,"calendar-day-2024-02-26",5;
     1,2021,2,"calendar-day-2021-02-01",4];
  let picked_date = ref None in
  let calendar = mount (fun _ -> Ui_components.date_picker ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~translate:I18n.t
      ~on_pick:(fun date -> picked_date:=Some date)) in
  let today = Dates.fields (Dates.date_now ()) in
  let day_name y m d = Printf.sprintf "calendar-day-%04d-%02d-%02d" y m d in
  let find_day session y m d = List.find (fun n -> M.string_prop n "accessibility-identifier"
      =Some (day_name y m d)) (nodes session) in
  let day = find_day calendar today.year today.month today.day in
  check "Calendar today labels include the current-day context"
    (match M.string_prop day "accessibility-label" with
     | Some label -> String.starts_with ~prefix:"Today, " label
     | None -> false);
  let header_names = ["calendar-prev";"calendar-next";"calendar-month";"calendar-year"] in
  let header = List.filter_map (fun n -> match M.string_prop n "accessibility-identifier" with
    | Some name when List.mem name header_names -> Some name | _ -> None) (nodes calendar) in
  check "Calendar header order matches navigation, month and year traversal" (header=header_names);
  check "Standalone calendar initially focuses previous-month navigation"
    (List.exists (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-prev"
      && Hashtbl.find_opt n.M.props "autofocus"=Some (P.BoolValue true)) (nodes calendar));
  check "Calendar dates must be ordinary activation buttons, not pressed toggles"
    (List.for_all (fun n -> not (Hashtbl.mem n.M.props "selected"))
      (List.filter (fun n -> class_has n "ui__calendar-day") (nodes calendar)));
  check "Standalone calendars expose a single date in the Tab sequence"
    (List.length (List.filter (fun n -> class_has n "ui__calendar-day"
      && M.string_prop n "data-attrs"=Some (P.data_attrs_encode ["tabindex","0"])) (nodes calendar))=1);
  navigate calendar day (P.NavigationKey (day.M.id,"ArrowRight",false));
  let next = Dates.fields (Dates.shift_day (Dates.make ~year:today.year ~month:today.month ~day:today.day ()) 1) in
  let target = find_day calendar next.year next.month next.day in
  if next.year=today.year && next.month=today.month then
    check "Moving calendar focus within the month retains its date buttons"
      (List.exists (fun n -> n.M.id=day.M.id) (nodes calendar));
  check "Calendar keyboard navigation moves the focused day without committing"
    (Hashtbl.find_opt target.M.props "autofocus"=Some (P.BoolValue true) && !picked_date=None);
  S.press calendar target.M.id;
  check "Calendar activation commits the navigated date"
    (Option.map Dates.journal_day_of !picked_date=Some (next.year*10000+next.month*100+next.day));
  ignore (Lui_app.dispose calendar.S.app);
  let datetime_picks = ref [] in
  let flush_time = ref (fun () -> ()) in
  let datetime_calendar = mount (fun _ -> Ui_components.calendar ~week_starts_on:0
      ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label
      ~initial:(Dates.make ~year:2024 ~month:1 ~day:31 ~hours:12 ~minutes:45 ())
      ~datetime:true
      ~register_flush:(fun flush -> flush_time := flush) ~translate:I18n.t
      ~on_pick:(fun date -> datetime_picks := date :: !datetime_picks) ()) in
  let find_identifier session id = List.find (fun n -> M.string_prop n "accessibility-identifier"
      =Some id) (nodes session) in
  S.press datetime_calendar (find_identifier datetime_calendar "calendar-next").M.id;
  let time_input = find_identifier datetime_calendar "calendar-time-input" in
  S.dispatch datetime_calendar (P.TextChanged (time_input.M.id,"14:30"));
  check "Datetime time edits do not commit before the picker is dismissed"
    (!datetime_picks=[]);
  !flush_time ();
  check "Dismissing a datetime picker commits the edited time on the selected date"
    (!datetime_picks=[Dates.make ~year:2024 ~month:1 ~day:31 ~hours:14 ~minutes:30 ()]);
  List.iter (fun precise ->
    let date_input = find_identifier datetime_calendar "calendar-date-input" in
    S.dispatch datetime_calendar (P.TextChanged (date_input.M.id, precise));
    S.submit datetime_calendar date_input.M.id;
    check "Datetime submissions retain distinct instants within a minute"
      (Some (List.hd !datetime_picks) = Dates.parse precise))
    ["2026-05-04T12:34:56.789"; "2026-05-04T12:34:57.123"];
  ignore (Lui_app.dispose datetime_calendar.S.app);
  let invalid_picks = ref [] in
  let flush_invalid = ref (fun () -> ()) in
  let invalid_calendar = mount (fun _ -> Ui_components.calendar ~week_starts_on:0
      ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label
      ~initial:(Dates.make ~year:2024 ~month:1 ~day:31 ~hours:12 ~minutes:45 ())
      ~datetime:true
      ~register_flush:(fun flush -> flush_invalid := flush) ~translate:I18n.t
      ~on_pick:(fun date -> invalid_picks := date :: !invalid_picks) ()) in
  let invalid_input = find_identifier invalid_calendar "calendar-time-input" in
  S.dispatch invalid_calendar (P.TextChanged (invalid_input.M.id,"14:3"));
  !flush_invalid ();
  check "Dismissing a datetime picker does not write an incomplete time"
    (!invalid_picks=[]);
  ignore (Lui_app.dispose invalid_calendar.S.app);
  let clear_picks = ref [] and clears = ref 0 in
  let flush_cleared = ref (fun () -> ()) in
  let clear_calendar = mount (fun _ -> Ui_components.calendar ~week_starts_on:0
      ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label
      ~initial:(Dates.make ~year:2024 ~month:1 ~day:31 ~hours:12 ~minutes:45 ())
      ~datetime:true
      ~on_clear:(fun () -> incr clears)
      ~register_flush:(fun flush -> flush_cleared := flush) ~translate:I18n.t
      ~on_pick:(fun date -> clear_picks := date :: !clear_picks) ()) in
  let clear_time_input = find_identifier clear_calendar "calendar-time-input" in
  S.dispatch clear_calendar (P.TextChanged (clear_time_input.M.id,"14:30"));
  S.press clear_calendar (find_identifier clear_calendar "calendar-clear").M.id;
  !flush_cleared ();
  check "Clearing a datetime picker discards its pending time edit"
    (!clear_picks=[] && !clears=1);
  ignore (Lui_app.dispose clear_calendar.S.app);
  let untouched_picks = ref [] in
  let flush_untouched = ref (fun () -> ()) in
  let untouched_calendar = mount (fun _ -> Ui_components.calendar ~week_starts_on:0
      ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label
      ~initial:(Dates.make ~year:2024 ~month:2 ~day:29 ~hours:12 ~minutes:45 ())
      ~datetime:true
      ~register_flush:(fun flush -> flush_untouched := flush) ~translate:I18n.t
      ~on_pick:(fun date -> untouched_picks := date :: !untouched_picks) ()) in
  !flush_untouched ();
  check "Dismissing an untouched datetime picker does not write its initial value"
    (!untouched_picks=[]);
  ignore (Lui_app.dispose untouched_calendar.S.app);
  let labelled_calendar = mount (fun _ -> Ui_components.calendar ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label
      ~initial:(Dates.make ~year:2024 ~month:2 ~day:29 ()) ~translate:I18n.t
      ~on_pick:(fun _ -> ()) ()) in
  calendar_structure labelled_calendar "February 2024";
  List.iter (fun (y,m,d,label) ->
    let button = find_day labelled_calendar y m d in
    check "Calendar date labels distinguish weekdays, months and years"
      (M.string_prop button "accessibility-label"=Some label);
    check "Full calendar labels do not replace visible day numbers"
      (M.string_prop button "text"=Some (string_of_int d)))
    [2024,1,28,"Sunday, January 28th, 2024";
     2024,2,1,"Thursday, February 1st, 2024";
     2024,2,11,"Sunday, February 11th, 2024";
     2024,2,22,"Thursday, February 22nd, 2024";
     2024,2,29,"Thursday, February 29th, 2024";
     2024,3,2,"Saturday, March 2nd, 2024"];
  ignore (Lui_app.dispose labelled_calendar.S.app);
  let old_calendar = !Editor_commands.active and old_calendar_signal = !Editor_commands.popup_vs in
  let previous_calendar_model = !Runtime.read_model in
  Runtime.read_model:=(fun () -> {Model.initial with repo=Some "editor-week-fixture";
    graph_config=Wire.Map [Wire.kw "start-of-week",Wire.Int 0]});
  let popup : Editor_commands.popup =
    {kind=Cal_insert "";configured=None;uuid="calendar-keyboard-owner";from=0;cy=2024;cm=1;cd=31;
     hour=0;tmin=0;session=ref ();anchor=Some {left=0.;top=0.;line_top=0.};menu=None;rpt=None} in
  Editor_commands.active:=Some popup;Editor_commands.popup_vs:=None;
  Editor_commands.nav_month 1;
  check "Editor month controls clamp the focused day to the target month"
    (match !Editor_commands.active with Some current -> current.cy=2024 && current.cm=2 && current.cd=29 | None -> false);
  Editor_commands.active:=Some popup;
  let editor_calendar = mount (fun _ ->
    Lui_elements.column [Editor_commands.popup_view]) in
  let editor_header = List.filter (fun n -> n.M.kind="button"
    && not (class_has n "ui__calendar-day")) (nodes editor_calendar) in
  check "Editor calendars use the same navigation-first header order"
    (List.map (fun n -> match M.string_prop n "accessibility-label" with
       | Some label -> label | None -> Option.get (M.string_prop n "text")) editor_header
     = [I18n.t "editor.date-picker/previous-month";I18n.t "editor.date-picker/next-month";
        I18n.t "format.month/january"]);
  check "Editor calendar dates also remain ordinary activation buttons"
    (List.for_all (fun n -> not (Hashtbl.mem n.M.props "selected"))
      (List.filter (fun n -> class_has n "ui__calendar-day") (nodes editor_calendar)));
  let prevented = ref false in
  check "Editor calendar navigation is consumed before editor commands"
    (Editor_commands.popup_key ~key:"ArrowRight" ~inside:(fun () -> true)
       ~prevent_default:(fun () -> prevented:=true));
  check "The editor key router leaves calendar navigation to the focused button"
    (!Editor_commands.active=Some popup && not !prevented);
  calendar_structure editor_calendar "January 2024";
  let first_editor_date=List.find (fun n -> class_has n "ui__calendar-day") (nodes editor_calendar) in
  check "Editor calendars inherit the graph's Monday start"
    (M.string_prop first_editor_date "accessibility-identifier"=Some "calendar-day-2024-01-01");
  let day = find_day editor_calendar 2024 1 31 in
  check "Editor calendars share complete date labels"
    (M.string_prop day "accessibility-label"=Some "Wednesday, January 31st, 2024");
  check "The selected calendar day uses the accent primary token like the web calendar"
    (M.string_prop day "background"=Some "hsl(var(--primary))"
     && M.string_prop day "foreground"=Some "hsl(var(--primary-foreground))");
  navigate editor_calendar day (P.NavigationKey (day.M.id,"ArrowRight",false));
  calendar_structure editor_calendar "February 2024";
  check "Editor calendar navigation updates the day exactly once"
    (match !Editor_commands.active with Some current -> current.cy=2024 && current.cm=2 && current.cd=1 | None -> false);
  ignore (Lui_app.dispose editor_calendar.S.app);
  Editor_commands.active:=old_calendar;Editor_commands.popup_vs:=old_calendar_signal;
  Runtime.read_model:=previous_calendar_model;
  (* The native host answers an empty rect until its async measurement
     lands; the editor date picker's month and repeat menus must wait. *)
  (let window : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
   let previous_timeout : Js.Json.t = Stub_dom.get_field window "setTimeout" in
   let timers = ref [] in
   Stub_dom.set_field window "setTimeout" (fun f _ ->
     timers := f :: !timers; List.length !timers);
   let fire () = let ready = List.rev !timers in timers := []; List.iter (fun f -> f ()) ready in
   let pending = ref true in
   let base = Ui_services.dom_body () in
   let measured x y w h =
     {base with Ui_services.rect=(fun () -> if !pending then 0.,0.,0.,0. else x,y,w,h);
      rect_pending=(fun () -> !pending)} in
   let root = measured 489. 214. 566. 346. and anchor = measured 786. 341. 256. 32. in
   let placed = ref None in
   Fun.protect ~finally:(fun () -> Stub_dom.set_field window "setTimeout" previous_timeout)
     (fun () ->
       Editor_commands.measure_menu_offsets ~is_current:(fun () -> true) root anchor
         (fun mx my -> placed := Some (mx, my));
       check "Editor date picker menus wait for a pending anchor measurement"
         (!placed = None && List.length !timers = 1);
       pending := false; fire ();
       check "Editor date picker menus anchor under their trigger once measured"
         (!placed = Some (297., 159.));
       let active = ref true and calls = ref 0 in
       let request () =
         Ui_services.with_measured_rects ~is_current:(fun () -> !active)
           ~pending:(fun () -> true) (fun () -> incr calls)
       in
       request (); active := false; fire ();
       check "Retired measurement never retries or opens" (!calls = 0 && !timers = []);
       active := true; request (); fire (); fire (); fire ();
       check "Pending geometry waits through three retries" (!calls = 0);
       fire ();
       check "Fourth retry runs the caller fallback once" (!calls = 1 && !timers = [])));
  let popup_anchor () =
    let body = Ui_services.dom_body () in
    {body with Ui_services.attr=(fun name ->
      if name="id" then Some "shared-popup-trigger" else body.attr name)} in
  let popup_layer = Lui_elements.column
    [Lui_elements.button ~accessibility_identifier:"shared-popup-trigger"
       ~text:"Trigger" []; Views_popup.layer] in
  let previous_popup_stack = !Views_popup.stack_cells in
  Views_popup.stack_cells := [];
  let anchored = mount (fun _ -> Lui_elements.column
    [Lui_elements.button ~accessibility_identifier:"retained-popup-trigger"
       ~text:"Trigger" []; Views_popup.layer]) in
  let body = Ui_services.dom_body () in
  let trigger = {body with Ui_services.attr=(fun name ->
    if name="id" then Some "retained-popup-trigger" else body.attr name)} in
  let assert_anchored label =
    let surface = List.find (fun n -> n.M.kind="popover") (nodes anchored) in
    check (label ^ " uses the retained trigger")
      (M.string_prop surface "anchor-target"=Some "retained-popup-trigger");
    check (label ^ " delegates side and alignment to the host")
      (M.string_prop surface "anchor"=Some "below"
       && M.string_prop surface "anchor-alignment"=Some "end");
    check (label ^ " has no competing point coordinates")
      (not (Hashtbl.mem surface.M.props "x" || Hashtbl.mem surface.M.props "y"));
    Views_popup.close_all () in
  Views_popup.show_menu ~anchor:trigger ~align_end:true
    [Views_popup.MItem ("Item",fun () -> ())];
  assert_anchored "View menu";
  Views_popup.show_select ~anchor:trigger ~align_end:true
    ~items:(Views_popup.fixed_items []) ~placeholder:"Choice"
    ~on_chosen:(fun _ _ _ -> ()) ();
  assert_anchored "View select";
  Views_popup.show_custom ~anchor:trigger ~align_end:true ~cls:"popup-fixture"
    (Lui_elements.text ~value:"Content" []);
  assert_anchored "Custom popup";
  ignore (Lui_app.dispose anchored.S.app);
  Views_popup.stack_cells := previous_popup_stack;
  let previous_property = !Properties_dialog.current
  and previous_property_signal = !Properties_dialog.current_sig
  and previous_worker = !Runtime.worker in
  Properties_dialog.current := None;Properties_dialog.current_sig := None;
  Runtime.worker := Some {Worker_client.invoke_fn=(fun _ _ ->
    Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  let property_ctx index : Properties_value.ctx =
    {owner_key=Printf.sprintf "inline-property-%d" index;
     block_uuid="inline-property-owner";block_id=Some 123;refresh=(fun () -> ());
     navigation_owner=Property_navigation.owner ~scope:"main" ~container:"inline-property-owner";
     is_page=true;class_schema=false} in
  let window : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
  let previous_timeout : Js.Json.t = Stub_dom.get_field window "setTimeout" in
  let pending_timers = ref [] in
  Stub_dom.set_field window "setTimeout" (fun f _ ->
    pending_timers := f :: !pending_timers;
    List.length !pending_timers);
  let inline_properties = mount (fun _ -> Lui_elements.column
    [Lui_elements.column
       [Properties_area.new_property_btn (property_ctx 0) ~for_class:false ~owner_title:"Owner";
        Properties_area.new_property_btn (property_ctx 1) ~for_class:true ~owner_title:"Owner";
        Properties_area.new_property_btn (property_ctx 2) ~for_class:false ~owner_title:"Owner"];
     Properties_dialog.view]) in
  let restore_inline () =
    Properties_dialog.current:=previous_property;
    Properties_dialog.current_sig:=previous_property_signal;
    Runtime.worker:=previous_worker;
    Stub_dom.set_field window "setTimeout" previous_timeout in
  (let buttons = List.filter (fun n -> n.M.kind="button") (nodes inline_properties) in
    let popups () = List.filter (fun n -> n.M.kind="popover") (nodes inline_properties) in
    let trigger_key index = Printf.sprintf "new-property-inline-property-%d" index in
    List.iteri (fun index button ->
      S.press inline_properties button.M.id;
      check "inline Add property uses its known owner without a worker round trip"
        (match !Properties_dialog.current with
         | Some d -> d.Properties_dialog.d_target=
             {uuid="inline-property-owner";uuids=[];db_id=Some 123;is_tag=(index=1);title="Owner"}
         | None -> false);
      check "inline Add property opens exactly one anchored popup" (List.length (popups ())=1);
      check "inline Add property popup belongs to the clicked occurrence"
        (match popups () with
         | [popup] -> M.string_prop popup "anchor-target"=Some (trigger_key index)
         | _ -> false);
      S.press inline_properties button.M.id;
      check "pressing the same Add property button closes its workflow"
        (not (Properties_dialog.is_open ()) && popups ()=[])) buttons;
    S.press inline_properties (List.nth buttons 0).M.id;
    S.press inline_properties (List.nth buttons 2).M.id;
    check "another occurrence of the same block replaces the popup owner"
      (match popups () with
       | [popup] -> M.string_prop popup "anchor-target"=Some (trigger_key 2)
       | _ -> false);
    (match popups () with [popup] -> S.dismiss inline_properties popup.M.id | _ -> ());
    check "dismissing the inline popup closes its workflow" (not (Properties_dialog.is_open ()));
    S.press inline_properties (List.hd buttons).M.id;
    ignore (Lui_app.dispose inline_properties.S.app);
    let ready = List.rev !pending_timers in
    pending_timers := [];
    List.iter (fun f -> f ()) ready;
    check "disposing an inline Add property owner closes its workflow" (not (Properties_dialog.is_open ())));
  restore_inline ();
  let previous_stack = !Views_popup.stack_cells in
  Views_popup.stack_cells := [];
  let filter_instance = ref None in
  let delayed_filter = mount (fun _ -> Lui_elements.scoped (fun context ->
      let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
          ~kind:Views_state.KAllPages ~feature:"delayed-filter-columns"
          ~owner:Wire.Nil in
      filter_instance := Some inst;
      popup_layer)) in
  let filter_inst = Option.get !filter_instance in
  let options () = List.filter (fun n -> class_has n "ls-view-select-option")
      (nodes delayed_filter) in
  let rec caption node = match M.string_prop node "text" with
    | Some text -> Some text
    | None -> List.find_map caption (M.children delayed_filter.S.tree node.M.id) in
  let option_labels () = List.filter_map caption (options ()) in
  Views_head.filter_popup filter_inst (popup_anchor ());
  let filter_input = List.find (fun n -> n.M.kind="input") (nodes delayed_filter) in
  S.text_changed delayed_filter filter_input.M.id "Later";
  let column id name =
    Views_table.builtin_column id name "string" () in
  let earlier = column "fixture/earlier" "Earlier"
  and later = column "fixture/later" "Later" in
  Views_state.update filter_inst (fun state ->
      {state with columns=[earlier;later]});
  S.flush delayed_filter;
  check "Filter options arrive in the already open popup and retain its query"
    (option_labels ()=["Later"]);
  check "Loading filter columns preserves the mounted input"
    (List.exists (fun n -> n.M.id=filter_input.M.id) (nodes delayed_filter));
  S.text_changed delayed_filter filter_input.M.id "";
  check "Clearing a pending Filter query exposes the current columns"
    (option_labels ()=["Earlier";"Later"]);
  S.dispatch delayed_filter (P.NavigateNext filter_input.M.id);
  let existing : Views_state.filter_clause =
    {c_prop="fixture/existing";c_op="text-contains";c_val=None} in
  Views_state.update filter_inst (fun state ->
      {state with columns=[{later with c_name="Latest"}];
        filters=[existing];filters_or=true});
  S.flush delayed_filter;
  check "An open Filter replaces renamed and removed columns"
    (option_labels ()=["Latest"]);
  check "Filter keeps a visible selected option after its source shrinks"
    (List.exists (fun n -> Hashtbl.find_opt n.M.props "selected"=Some (P.BoolValue true))
       (options ()));
  S.submit delayed_filter filter_input.M.id;
  check "Filter submits the current column without overwriting newer clauses"
    ((Views_state.get filter_inst).filters_or
     && match (Views_state.get filter_inst).filters with
       | [first;second] -> first=existing && second.c_prop="fixture/later"
           && second.c_op="text-contains"
       | _ -> false);
  check "Filter submission closes the open surface" (!Views_popup.open_popups=[]);
  Views_popup.close_all ();
  ignore (Lui_app.dispose delayed_filter.S.app);
  Views_popup.stack_cells := previous_stack;
  let builder_property_values_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_stack = !Views_popup.stack_cells and previous_flush = !Runtime.app_flush in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "builder-property-values"});
    Views_popup.stack_cells := [];
    let instance = ref None in
    let selector = mount (fun _ -> Lui_elements.scoped (fun context ->
      instance := Some (Views_state.make ~sched:context.Lui_ui.ui_scheduler
        ~kind:Views_state.KAllPages ~feature:"builder-property-values" ~owner:Wire.Nil);
      popup_layer)) in
    let inst = Option.get !instance in
    let saved = ref [] and tree = ref (Views_builder.COp ("and",[])) in
    let editor = { (Views_builder.editor_of_inst inst ~active:(fun () -> true)) with
      save=(fun clause -> saved := Views_builder.tree_to_dsl clause :: !saved) } in
    let ident = "user.property/t101-filter-number" in
    let prop = Wire.Map [Wire.kw "db/ident",Wire.kw ident;
      Wire.kw "block/title",Wire.String "T101FilterNumber"] in
    let choice label = Wire.Map [Wire.kw "label",label;Wire.kw "value",Wire.Map
      [Wire.kw "db/id",Wire.Int 101;Wire.kw "block/uuid",Wire.Uuid "number-value"]] in
    let later f = ignore (Js.Global.setTimeout ~f 10) in
    let press label =
      match List.find_opt (fun n -> button_label n=Some label) (nodes selector) with
      | Some node -> S.press selector node.M.id
      | None -> check ("Query property picker exposes " ^ label) false in
    let rec next = function
      | [] ->
          Views_popup.close_all ();ignore (Lui_app.dispose selector.S.app);
          Runtime.worker := previous_worker;Runtime.read_model := previous_model;
          Views_popup.stack_cells := previous_stack;Runtime.app_flush := previous_flush;done_ ()
      | (closed,used,label,argument)::rest ->
          saved := [];tree := Views_builder.COp ("and",[]);
          let worker = Fake_worker.install (fun name _ -> match name with
            | "thread-api/get-all-properties" -> Wire.Array [prop]
            | "thread-api/get-property-closed-values" -> Wire.Array closed
            | "thread-api/get-property-values" -> Wire.Array (Option.value used ~default:[])
            | "thread-api/get-block-property-areas" -> Fake_worker.empty_property_areas
            | _ -> Wire.Nil) in
          Runtime.worker := Some {worker with invoke_fn=(fun name args ->
            if name="thread-api/get-property-values" && used=None then
              Js.Promise.reject (Failure "property choices fixture failure")
            else worker.invoke_fn name args)};
          Views_builder.picker editor ~tree ~loc:[0] ~anchor:(popup_anchor ());
          press (Views_builder.item_label "property");
          later (fun () ->
            S.flush selector;press "T101FilterNumber";
            later (fun () ->
              S.flush selector;
              let options = nodes selector |> List.filter (fun n -> n.M.kind="list-item")
                |> List.filter_map button_label |> List.sort String.compare in
              let select_all = I18n.t "query.builder/any-value" in
              let expected = if used=None then [] else
                select_all :: Option.to_list label |> List.sort String.compare in
              check "Query property choices prefer presets over used values and include Any value"
                (options=expected);
              if used=None then
                check "Failed property choices cannot save a query clause" (!saved=[])
              else begin
                press (Option.value label ~default:select_all);
                check "Query property selection preserves the original argument type"
                  (!saved=["(property :" ^ ident ^ argument ^ ")"])
              end;
              Views_popup.close_all ();next rest))
    in
    next
      [[],Some [choice (Wire.Int 19)],Some "19"," 19";
       [],Some [choice (Wire.String "Alpha")],Some "Alpha"," \"Alpha\"";
       [Wire.Map [Wire.kw "logseq.property/value",Wire.Int 19]],
         Some [choice (Wire.Int 42)],Some "19"," 19";
       [Wire.Map [Wire.kw "logseq.property/value",Wire.Float 2.5;
                  Wire.kw "block/title",Wire.String "2.5"]],
         Some [],Some "2.5"," 2.5";
       [Wire.Map [Wire.kw "logseq.property/value",Wire.String "19"]],
         Some [],Some "19"," \"19\"";
       [Wire.Map [Wire.kw "block/title",Wire.String "Closed"]],
         Some [choice (Wire.Int 42)],Some "Closed"," \"Closed\"";
       [],Some [],None,"";
       [],Some [choice Wire.Nil],None,"";
       [],None,None,""]
  in
  let reference_facet_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_stack = !Views_popup.stack_cells and previous_ops = !Views_state.ops_ref in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "reference-facets"});
    Views_state.install_ops
      {o_refresh=Views_head.load_ref_filters; o_select_view=(fun _ _ -> ());
       o_reconfigure=(fun _ _ _ -> ());
       o_refresh_src=(fun _ _ -> ()); o_create_view=(fun _ ~on_created:_ -> ()); o_move_view=(fun _ _ _ -> ());
       o_rename_box=(fun _ _ -> Lui_elements.spacer [], (fun () -> false)); o_export=(fun _ -> ());
       o_add_object=(fun ?title:_ _ -> ()); o_title_of_uuid=(fun _ uuid -> uuid);
       o_load_more=(fun _ -> ()); o_full_action_rows=(fun ?current:_ _ reply -> reply (Error "Full action rows are not installed"))};
    let rec next = function
      | [] ->
          Runtime.worker:=previous_worker; Runtime.read_model:=previous_model;
          Views_popup.stack_cells:=previous_stack; Views_state.ops_ref:=previous_ops; done_ ()
      | scenario::rest ->
          Views_popup.stack_cells := [];
          let selected = ref false and requests = ref 0 in
          let counts = ["Page",2;"tags",2;"Ref A",1;"Ref B",1;"Zebra",1;"Alpha",1] in
          let key = Views_db.key_ref_pages_count "facet-owner" in
          ignore (Fake_worker.install (fun name args -> match name with
            | "thread-api/get-render-snapshots" ->
                let resources = Wire.get (List.nth args 1) "resources" |> Option.get |> Wire.elems in
                let slots = List.map (fun resource ->
                  let value = if resource=key then begin
                    incr requests;
                    let counts = if scenario=`Empty then [] else if !selected
                      then ["Page",1;"Ref B",1;"tags",1] else counts in
                    if scenario=`Error then Wire.Map [Wire.kw "error",Wire.String "facet request failed"]
                    else Wire.Map [Wire.kw "ref-pages-count",Wire.Array
                      (List.mapi (fun i (title,n) -> Wire.Array [Wire.Int i;Wire.String title;Wire.Int n]) counts)]
                  end else Wire.Int 1 in
                  Wire.Array [Wire.kw "resource";resource],Wire.Map [Wire.kw "value",value]) resources in
                Wire.Map [Wire.kw "slots",Wire.Map slots]
            | "thread-api/pull" -> Wire.Map [Wire.kw "db/id",Wire.Int 12]
            | "thread-api/apply-outliner-ops" -> selected:=true; Wire.Map []
            | "thread-api/pull-many" -> Wire.Array [Wire.Map
                (if !selected then [Wire.kw Views_db.includes_prop,Wire.Array [Wire.Map
                  [Wire.kw "db/id", Wire.Int 5;Wire.kw "block/title",Wire.String "Alpha"]]] else [])]
            | _ -> Wire.Nil));
          let instance = ref None and scope = ref None in
          let popup = mount (fun _ -> Lui_elements.scoped (fun context ->
            instance:=Some (Views_state.make ~sched:context.Lui_ui.ui_scheduler
              ~kind:Views_state.KLinkedRefs ~feature:"linked-references" ~owner:(Wire.Uuid "facet-owner"));
            scope:=Some context.ui_scope; popup_layer)) in
          let inst = Option.get !instance in
          let open_popup () =
            Views_head.ref_filter_dialog ~owner_scope:(Option.get !scope) inst (popup_anchor ());
            S.flush popup in
          let chips () = List.filter (fun n -> class_has n "ls-ref-btn") (nodes popup) in
          let labels () = List.filter_map button_label (chips ()) in
          let count_labels () = nodes popup |> List.filter_map (fun n ->
            match M.string_prop n "text" with Some (" 1"|" 2" as value) -> Some value | _ -> None)
            |> List.sort String.compare in
          let includes () = List.exists (fun n -> M.string_prop n "text"=
            Some (I18n.t "reference.filter/includes")) (nodes popup) in
          open_popup ();
          ignore (Js.Global.setTimeout ~f:(fun () ->
            S.flush popup;
            let finish () = Views_popup.close_all (); ignore (Lui_app.dispose popup.S.app); next rest in
            match scenario with
            | `Empty -> check "Empty reference facets leave an editable search without chips"
                (chips ()=[] && List.exists (fun n -> M.string_prop n "placeholder"=
                  Some (I18n.t "reference.filter/search-placeholder")) (nodes popup)); finish ()
            | `Error -> check "Failed reference facets show the existing error, not stale options"
                (chips ()=[] && List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "view/error")) (nodes popup)); finish ()
            | `Select ->
                let original_counts = count_labels () in
                check "Reference popup opens with all original facets" (labels ()=List.map fst counts);
                let alpha = List.find (fun n -> button_label n=Some "Alpha") (chips ()) in
                S.dispatch popup (P.PressDetail (alpha.M.id,
                  {x=0.;y=0.;modifiers=0;button=0;target_class=""}));
                ignore (Js.Global.setTimeout ~f:(fun () ->
                  S.flush popup; Runtime.run_sync_subs [];
                  ignore (Js.Global.setTimeout ~f:(fun () ->
                    S.flush popup;
                    check "Selecting Alpha saves the live page filter"
                      (!selected && (Views_state.get inst).ref_includes=[5,"Alpha"]);
                    check "Selection moves Alpha into Includes without refetching the remaining choices"
                      (includes () && List.sort String.compare (labels ())=List.sort String.compare (List.map fst counts)
                       && count_labels ()=List.tl original_counts && !requests=1);
                    Views_popup.close_all (); S.flush popup; open_popup ();
                    ignore (Js.Global.setTimeout ~f:(fun () ->
                      S.flush popup;
                      check "Reopening reflects the saved Includes section and fresh filtered counts"
                        (includes () && labels ()=["Alpha";"Page";"Ref B";"tags"]
                         && count_labels ()=[" 1";" 1";" 1"] && !requests=2);
                      finish ()) 20)) 200)) 0)) 200)
    in next [`Select;`Empty;`Error]
  in
  let filter_value_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_stack = !Views_popup.stack_cells in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "filter-value-fixture"});
    let rec next = function
      | [] ->
          Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
          Views_popup.stack_cells:=previous_stack;done_ ()
      | (column,data,expected,scenario)::rest ->
          Views_popup.stack_cells := [];
          Runtime.worker:=Some {Worker_client.invoke_fn=(fun name args ->
              if name="thread-api/get-view-filter-data" then
                check "filter value requests include their complete property type"
                  (match args with
                   | [_;options] -> (match Wire.get options "property" with
                     | Some property -> Wire.get property "logseq.property/type"=Some (Wire.Keyword column.Views_state.c_type)
                     | None -> false)
                   | _ -> false);
              Js.Promise.resolve (if name="thread-api/get-view-filter-data" then data else Wire.Nil));
            on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
          let instance = ref None in
          let selector = mount (fun _ -> Lui_elements.scoped (fun context ->
            let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
              ~kind:Views_state.KAllPages ~feature:"filter-value-fixture" ~owner:Wire.Nil in
            instance:=Some inst;popup_layer)) in
          let inst=Option.get !instance in
          Views_head.filter_value_phase inst ~anchor:(popup_anchor ()) column;
          ignore (Js.Promise.then_ (fun () ->
            let rendered = List.exists (fun n -> n.M.kind="input") (nodes selector) in
            check "asynchronous view popups publish their own frame without another input event" rendered;
            if rendered then begin
              let multiple=Wire.get data "value-source"=Some (Wire.Keyword "property-values") in
              check "filter value controls satisfy the portable button naming contract"
                (List.for_all (fun node -> node.M.kind<>"button"
                  || P.node_properties_supported P.Button (button_properties node)) (nodes selector));
              eqi "view filter values use the same portable option list" expected
                (List.length (List.filter (fun n -> class_has n "ls-view-select-option") (nodes selector)));
              let input=List.find (fun n -> n.M.kind="input") (nodes selector) in
              check "property-value filters expose checkbox choices"
                (List.length (List.filter (fun node -> node.M.kind="checkbox") (nodes selector))
                 =if multiple then expected else 0);
              check "live property-value filters have no Apply action"
                (not (List.exists (fun node -> node.M.kind="button"
                  && M.string_prop node "text"=Some (I18n.t "ui/apply")) (nodes selector)));
              (match scenario with
              | `Empty key ->
                S.text_changed selector input.M.id "No matching value";
                let action=List.find_opt (fun n -> n.M.kind="button"
                  && button_label n=Some (I18n.t key)) (nodes selector) in
                check "value search preserves its empty-value footer action" (Option.is_some action);
                Option.iter (fun n -> S.press selector n.M.id) action;
                check "empty-value footer commits the chosen operator"
                  (match (Views_state.get inst).filters with
                   | [clause] -> clause.c_op=(if key="view.filter/is-empty" then "is" else "is-not")
                       && clause.c_val=Some (Wire.Keyword "empty")
                   | _ -> false);
                check "empty-value footer keeps its popup open" (!Views_popup.open_popups<>[])
              | `Choose ->
                  S.submit selector input.M.id;
                  check "view filter value selection updates one clause"
                    (List.length (Views_state.get inst).filters=1);
                  check "only multi-value filters retain their popup after selection"
                    ((!Views_popup.open_popups<>[])=multiple);
                  if multiple then
                    check "property-value filters persist a value set"
                      (match (Views_state.get inst).filters with
                       | [{c_val=Some (Wire.Set [Wire.String "alpha"]);_}] -> true | _ -> false)
              | `Multiple ->
                  let previous={Views_state.c_prop="fixture/previous";c_op="text-contains";c_val=Some (Wire.String "keep")}
                  and newer={Views_state.c_prop="fixture/newer";c_op="text-contains";c_val=Some (Wire.String "also keep")} in
                  Views_state.update inst (fun state -> {state with filters=[previous]});
                  let rows ()=List.filter (fun node -> class_has node "ls-view-select-option") (nodes selector) in
                  let choose index=match List.nth_opt (rows ()) index with
                    | Some node -> S.press selector node.M.id
                    | None -> check "requested multi-value choice remains available" false in
                  let values ()=List.find_map (fun (clause:Views_state.filter_clause) ->
                    if clause.Views_state.c_prop=column.c_id then match clause.c_val with
                      | Some (Wire.Set values) -> Some values | _ -> None
                    else None) (Views_state.get inst).filters in
                  choose 0;
                  check "first tag selection creates a set and keeps the picker open"
                    (values ()=Some [Wire.Uuid "tag-a"] && !Views_popup.open_popups<>[]);
                  Views_state.update inst (fun state -> {state with filters=state.filters @ [newer]});
                  S.text_changed selector input.M.id "Omega";
                  S.submit selector input.M.id;
                  check "filtered selection preserves hidden checked values"
                    (values ()=Some [Wire.Uuid "tag-a";Wire.Uuid "tag-c"]);
                  check "multi-value selection preserves the searched result list"
                    (List.length (rows ())=1);
                  S.text_changed selector input.M.id "";
                  choose 1;
                  check "identical tag labels retain distinct reference values"
                    (values ()=Some [Wire.Uuid "tag-a";Wire.Uuid "tag-b";Wire.Uuid "tag-c"]);
                  check "repeated tag selection updates one owned clause and preserves other filters"
                    (List.length (Views_state.get inst).filters=3
                     && List.mem previous (Views_state.get inst).filters && List.mem newer (Views_state.get inst).filters);
                  (match List.find_opt (fun (clause:Views_state.filter_clause) -> clause.c_prop=column.c_id) (Views_state.get inst).filters with
                   | Some clause -> check "selected tag sets display titles instead of UUIDs"
                       (Views_head.filter_value_label inst clause="Same, Same, Omega")
                   | None -> check "selected tag clause exists" false);
                  List.iter choose [0;1;2];
                  check "unchecking all tags removes only the owned filter"
                    ((Views_state.get inst).filters=[previous;newer] && !Views_popup.open_popups<>[]);
                  choose 0;
                  let empty=List.find_opt (fun node -> node.M.kind="button"
                    && button_label node=Some (I18n.t "view.filter/is-empty")) (nodes selector) in
                  Option.iter (fun node -> S.press selector node.M.id) empty;
                  check "empty footer replaces the live tag clause and keeps the picker open"
                    (List.length (Views_state.get inst).filters=3 && !Views_popup.open_popups<>[]));
              if column.Views_state.c_type="datetime" then
                check "timestamp filter presets use the reference after operator"
                  (List.exists (fun f -> f.Views_state.c_op="after") (Views_state.get inst).filters)
            end;
            Views_popup.close_all ();
            ignore (Lui_app.dispose selector.S.app);
            next rest;Js.Promise.resolve ()) (Js.Promise.resolve ()))
    in
    let data source values=Wire.Map [Wire.kw "value-source",Wire.Keyword source;
      Wire.kw "values",Wire.Array values] in
    let checked={(Views_table.created_column ()) with Views_state.c_id="fixture/checked";c_name="Checked";c_type="checkbox"}
    and value={(Views_table.created_column ()) with Views_state.c_id="fixture/value";c_name="Value";c_type="default"} in
    let values=data "property-values" [Wire.Map [Wire.kw "label",Wire.String "Alpha";Wire.kw "value",Wire.String "alpha"]] in
    next [(Views_table.created_column ()),data "timestamp" [],List.length (I18n.timestamp_options ()),`Choose;
      checked,data "checkbox" [],2,`Empty "view.filter/is-empty";
      checked,data "checkbox" [],2,`Empty "view.filter/is-not-empty";
      value,values,1,`Choose;
      value,values,1,`Empty "view.filter/is-empty";
      value,values,1,`Empty "view.filter/is-not-empty";
      {value with c_id="fixture/tags";c_name="Tags"},data "property-values"
        (List.map (fun (label,uuid) -> Wire.Map [Wire.kw "label",Wire.String label;Wire.kw "value",Wire.Uuid uuid])
          ["Same","tag-a";"Same","tag-b";"Omega","tag-c"]),3,`Multiple]
  in
  let filter_reference_titles_check done_ =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model in
    Runtime.read_model:=(fun () -> {Model.initial with repo=Some "filter-reference-fixture"});
    let requested=ref [] in
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
      let results=if method_="thread-api/get-blocks" then
        match args with
        | [_;Wire.Array requests] ->
            List.map (fun request ->
              let uuid=Option.get (Option.bind (Wire.get request "id") Wire.as_uuid) in
              requested:= !requested @ [uuid];
              Wire.Map [Wire.kw "id",Wire.Uuid uuid;Wire.kw "block",Wire.Map
                [Wire.kw "block/uuid",Wire.Uuid uuid;Wire.kw "block/title",Wire.String
                  (match uuid with "tag-a" -> "Journal" | "tag-b" -> "Page" | _ -> "Row")]]) requests
        | _ -> []
        else [] in
      let window=Wire.Map
        [Wire.kw "partition",Wire.kw "flat";Wire.kw "count",Wire.Int 1;
         Wire.kw "table-rows",Wire.Array [Wire.Array
           [Wire.String "row";Wire.Int 1;Wire.String "row";Wire.String "Row";Wire.Int 0;
            Wire.Array [];Wire.Int 0;Wire.Int 0]]] in
      Js.Promise.resolve (match method_,args with
        | "thread-api/get-render-snapshots",[_;request] ->
            let resources=match Wire.get request "resources" with
              | Some (Wire.Array resources) -> resources
              | _ -> invalid_arg "Snapshot request lacks resources" in
            Wire.Map [Wire.kw "slots",Wire.Map (List.map (fun key ->
              Wire.Array [Wire.kw "resource";key],Wire.Map [Wire.kw "value",window]) resources)]
        | _ -> Wire.List results));on_message=(fun _ _ -> ());
      dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let instance=ref None in
    let selector=mount (fun _ -> Lui_elements.scoped (fun context ->
      let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
        ~kind:Views_state.KAllPages ~feature:"filter-reference-fixture" ~owner:Wire.Nil in
      instance:=Some inst;(Views_head.filters_row inst))) in
    let inst=Option.get !instance in
    let clause={Views_state.c_prop="block/tags";c_op="is";
      c_val=Some (Wire.Set [Wire.Uuid "tag-a";Wire.Uuid "tag-b"])} in
    Views_state.update inst (fun state -> {state with filters=[clause]});
    S.flush selector;
    let retained_label=List.find (fun node -> M.string_prop node "text"=Some "tag-a, tag-b") (nodes selector) in
    Views_view.load_blocks inst ["row"] (fun () ->
      S.flush selector;
      check "view loading fetches filter references with row metadata"
        (!requested=["row";"tag-a";"tag-b"]);
      check "reloaded filter sets resolve reference titles"
        (Views_head.filter_value_label inst clause="Journal, Page");
      check "hydrating reference titles updates the existing filter label"
        (List.exists (fun node -> node.M.id=retained_label.M.id
          && M.string_prop node "text"=Some "Journal, Page") (nodes selector));
      Views_state.update inst (fun state -> {state with blocks=Hashtbl.create 0});
      Views_view.load_view_data inst ~after:(fun () ->
        check "a row window keeps only its own rows"
          (not (Hashtbl.mem (Views_state.get inst).Views_state.blocks "tag-a"));
        check "a row window resolves the titles of filter references outside it"
          (Views_head.filter_value_label inst clause="Journal, Page");
        ignore (Lui_app.dispose selector.S.app);Runtime.worker:=previous_worker;
        Runtime.read_model:=previous_model;done_ ()))
  in
  let linked_embed_hydration_check done_ =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model
    and previous_flush = !Runtime.app_flush in
    let previous_collapsed=(Editor_state.read()).Editor_state.collapsed in
    Editor_state.set (fun st ->
      {st with Editor_state.collapsed=
        Editor_state.String_set.add "cycle-target" previous_collapsed});
    Runtime.read_model:=(fun () -> {Model.initial with repo=Some "linked-embed-fixture"});
    let tree_requests=ref [] in
    let nested_target=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "nested-target"
      ; Wire.kw "db/id",Wire.Int 60
      ; Wire.kw "block/title",Wire.String "Nested target"
      ; Wire.kw "block/children",Wire.Array [] ] in
    let embedded_page_child=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "embedded-page-child"
      ; Wire.kw "db/id",Wire.Int 81
      ; Wire.kw "block/title",Wire.String "Embedded page child"
      ; Wire.kw "block/children",Wire.Array [] ] in
    let embedded_page=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "embedded-page"
      ; Wire.kw "db/id",Wire.Int 80
      ; Wire.kw "block/name",Wire.String "embedded-page" ] in
    let plain_page_child=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "plain-page-child"
      ; Wire.kw "db/id",Wire.Int 91
      ; Wire.kw "block/title",Wire.String "Plain page child"
      ; Wire.kw "block/parent-uuid",Wire.Uuid "plain-page-row"
      ; Wire.kw "block/children",Wire.Array [] ] in
    let nested_host=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "nested-host"
      ; Wire.kw "db/id",Wire.Int 43
      ; Wire.kw "block/title",Wire.String ""
      ; Wire.kw "block/link",Wire.Map [Wire.kw "db/id",Wire.Int 60]
      ; Wire.kw "block/children",Wire.Array [] ] in
    let fallback_target=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "embed-target"
      ; Wire.kw "db/id",Wire.Int 42
      ; Wire.kw "block/title",Wire.String "Linked source"
      ; Wire.kw "block/collapsed?",Wire.Bool true ] in
    let cycle_inner=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "cycle-inner"
      ; Wire.kw "db/id",Wire.Int 72
      ; Wire.kw "block/title",Wire.String ""
      ; Wire.kw "block/link",Wire.Map [Wire.kw "db/id",Wire.Int 70]
      ; Wire.kw "block/children",Wire.Array [] ] in
    let cycle_target=Wire.Map
      [ Wire.kw "block/uuid",Wire.Uuid "cycle-target"
      ; Wire.kw "db/id",Wire.Int 70
      ; Wire.kw "block/title",Wire.String "Cycle target"
      ; Wire.kw "block/children",Wire.Array [cycle_inner] ] in
    let restore () =
      Runtime.worker:=previous_worker;
      Runtime.read_model:=previous_model;
      Runtime.app_flush := previous_flush;
      Editor_state.set (fun st -> {st with Editor_state.collapsed=previous_collapsed})
    in
    let snapshot_response resources =
      let value_for key =
        match key with
        | Wire.Array [Wire.Keyword "block-ref-counts"; Wire.Array uuids] ->
            Wire.Map (List.map (fun uuid ->
              uuid, Wire.Int (if uuid=Wire.Uuid "embed-target" then 7 else 0)) uuids)
        | _ -> Wire.Map [] in
      Wire.Map
        [ Wire.kw "slots", Wire.Map (List.map (fun key ->
            Wire.Array [Wire.Keyword "resource";key],
            Wire.Map [Wire.kw "value",value_for key]) resources) ] in
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
      let response=
        if method_="thread-api/get-page-blocks-tree" then
          match args with
          | [_;Wire.Int 42;_] -> tree_requests:= !tree_requests @ [42]; Wire.Array [nested_host]
          | [_;Wire.Int 60;_] -> tree_requests:= !tree_requests @ [60]; Wire.Array [nested_target]
          | [_;Wire.Int 70;_] -> tree_requests:= !tree_requests @ [70]; Wire.Array [cycle_target]
          | [_;Wire.Int 80;_] -> tree_requests:= !tree_requests @ [80]; Wire.Array [embedded_page_child]
          | _ -> Wire.Nil
        else if method_="thread-api/get-blocks" then
          match args with
          | [_;Wire.Array requests] ->
              Wire.List (List.map (fun request ->
                match Wire.get request "id" with
                | Some (Wire.Int 42) ->
                    Wire.Map [Wire.kw "id",Wire.Int 42;Wire.kw "block",fallback_target]
                | Some (Wire.Int 80) ->
                    Wire.Map [Wire.kw "id",Wire.Int 80;Wire.kw "block",embedded_page]
                | Some id -> (
                    let uuid=Option.get (Wire.as_uuid id) in
                    let block=
                      if uuid="embed-host" then Wire.Map
                        [ Wire.kw "block/uuid",Wire.Uuid uuid
                        ; Wire.kw "db/id",Wire.Int 20
                        ; Wire.kw "block/title",Wire.String ""
                        ; Wire.kw "block/link",Wire.Map [Wire.kw "db/id",Wire.Int 42] ]
                      else if uuid="page-embed-host" then Wire.Map
                        [ Wire.kw "block/uuid",Wire.Uuid uuid
                        ; Wire.kw "db/id",Wire.Int 22
                        ; Wire.kw "block/title",Wire.String ""
                        ; Wire.kw "block/link",Wire.Map [Wire.kw "db/id",Wire.Int 80] ]
                      else if uuid="plain-page-row" then Wire.Map
                        [ Wire.kw "block/uuid",Wire.Uuid uuid
                        ; Wire.kw "db/id",Wire.Int 90
                        ; Wire.kw "block/name",Wire.String "plain-page" ]
                      else Wire.Map
                        [ Wire.kw "block/uuid",Wire.Uuid uuid
                        ; Wire.kw "db/id",Wire.Int 30
                        ; Wire.kw "block/title",Wire.String "Normal reference" ] in
                    let children=
                      if uuid="plain-page-row" then Wire.Array [plain_page_child]
                      else if uuid="normal-row" then Wire.Array
                        [ Wire.Map
                            [ Wire.kw "block/uuid",Wire.Uuid "cycle-host"
                            ; Wire.kw "block/parent-uuid",Wire.Uuid uuid
                            ; Wire.kw "db/id",Wire.Int 21
                            ; Wire.kw "block/title",Wire.String ""
                            ; Wire.kw "block/link",Wire.Map [Wire.kw "db/id",Wire.Int 70] ] ]
                      else Wire.Array [] in
                    Wire.Map [Wire.kw "id",Wire.Uuid uuid;Wire.kw "block",block;
                      Wire.kw "children",children])
                | None -> invalid_arg "Unexpected get-blocks id") requests)
          | _ -> Wire.List []
        else if method_="thread-api/get-render-snapshots" then
          match args with
          | [_;Wire.Map fields] -> (
              match Wire.get (Wire.Map fields) "resources" with
              | Some resources -> snapshot_response (Wire.elems resources)
              | None -> Wire.Map [])
          | _ -> Wire.Map []
        else Wire.Nil in
      Js.Promise.resolve response);on_message=(fun _ _ -> ());
      dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let instance=ref None in
    let mounted=mount (fun _ -> Lui_elements.scoped (fun context ->
      let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
        ~kind:Views_state.KLinkedRefs ~feature:"linked-references" ~owner:Wire.Nil in
      instance:=Some inst;Logseq_el.nothing)) in
    let inst=Option.get !instance in
    Views_state.update inst (fun state -> {state with Views_state.display_type="list"});
    let row_uuids=["embed-host";"normal-row";"page-embed-host";"plain-page-row"] in
    let load = Views_view.load_blocks ~metadata:false inst ~list_row_uuids:row_uuids row_uuids in
    load (fun () ->
        let state=Views_state.get inst in
        let host_model=Hashtbl.find state.Views_state.list_models "embed-host"
        and normal_model=Hashtbl.find state.Views_state.list_models "normal-row"
        and page_embed_model=Hashtbl.find state.Views_state.list_models "page-embed-host"
        and plain_page_model=Hashtbl.find state.Views_state.list_models "plain-page-row" in
        let source = Model.empty_block ~uuid:"repeated" ~title:"Repeated" ~is_page:false in
        let embed uuid = {host_model with Model.block_uuid=Some uuid;
          block_embed_children=[source]} in
        let parent = {normal_model with Model.block_children=
          [source; embed "first-host"; embed "last-host"]} in
        let row = mount (fun _ ->
          !Render_state.block_row_static ~collapse_scope:"linked-references-test:normal-row"
            ~persist_collapse:false
            (Editor_state.rendered_block_tree ~scope:"linked-references-test:normal-row" parent)) in
        let owners = nodes row |> List.filter_map (fun node ->
          if M.string_prop node "accessibility-identifier" <> Some "ls-block-repeated"
          then None else
          let attrs = P.data_attrs_decode (Option.get (M.string_prop node "data-attrs")) in
          let scope = List.assoc "data-cid" attrs in
          check "nested embeds share the row selection with ordinary siblings"
            (Editor_state.selection_owner_scope scope = "linked-references-test:normal-row");
          Some (Editor_state.original_uuid_in_scope ~scope "repeated")) in
        check "repeated source and nested embeds have distinct structural owners"
          (List.sort String.compare owners = ["first-host"; "last-host"; "repeated"]);
        ignore (Lui_app.dispose row.S.app);
        let count id=List.length (List.filter (fun x -> x=id) !tree_requests) in
        check "list hydration fetches each independent embed target once" (count 42=1 && count 70=1);
        check "list hydration follows a nested embed target" (count 60=1);
        let rendered=Editor_state.rendered_block_tree ~scope:"linked-references-test" host_model in
        check "hydrated linked-reference embed uses the fallback entity root"
          (rendered.Model.block_title="Linked source");
        check "hydrated linked-reference embed resolves target reference counts"
          (rendered.Model.block_ref_count=7);
        check "hydrated linked-reference embed projects nested linked content"
          ((List.hd rendered.Model.block_children).Model.block_title="Nested target");
        let cycle_model = List.hd normal_model.Model.block_children in
        let rendered_cycle=Editor_state.rendered_block_tree ~scope:"linked-references-test" cycle_model in
        check "cyclic embed hydration terminates at the guarded child"
          (rendered_cycle.Model.block_title="Cycle target"
           && (List.hd rendered_cycle.Model.block_children).Model.block_title="");
        check "normal references keep their own row content"
          (normal_model.Model.block_title="Normal reference");
        let rendered_page_embed=Editor_state.rendered_block_tree ~scope:"linked-references-test" page_embed_model in
        check "hydrated linked-reference page embeds project the page outline"
          (rendered_page_embed.Model.block_is_page
           && rendered_page_embed.Model.block_original<>None
           && (List.hd rendered_page_embed.Model.block_children).Model.block_uuid=Some "embedded-page-child");
        check "ordinary page references hydrate their complete row tree"
          (plain_page_model.Model.block_is_page
           && plain_page_model.Model.block_original=None
           && (List.hd plain_page_model.Model.block_children).Model.block_uuid=Some "plain-page-child");
        let row_element uuid =
          mount (fun _ -> Views_table.list_row_el inst ~row_uuid:uuid
            ~blk:(Hashtbl.find state.Views_state.blocks uuid)) in
        let page_embed_row=row_element "page-embed-host"
        and plain_page_reference=row_element "plain-page-row" in
        let has_block session uuid=
          List.exists (fun node ->
            Drive.Model.string_prop node "accessibility-identifier"=Some ("ls-block-" ^ uuid))
            (nodes session) in
        let row_data_attr session uuid key=
          match List.find_opt (fun node ->
            Drive.Model.string_prop node "accessibility-identifier"=Some ("ls-block-" ^ uuid))
            (nodes session) with
          | Some node ->
              List.assoc_opt key (P.data_attrs_decode
                (Option.value (Drive.Model.string_prop node "data-attrs") ~default:""))
          | None -> None in
        check "linked-reference page embed rows mount the embedded page root"
          (has_block page_embed_row "embedded-page");
        check "linked-reference page embed rows retain the embedded page outline"
          (row_data_attr page_embed_row "embedded-page" "data-haschild"=Some "true");
        check "embedded pages show their outline by default"
          (has_block page_embed_row "embedded-page-child");
        check "ordinary linked-reference page rows mount their page root"
          (has_block plain_page_reference "plain-page-row");
        check "ordinary linked-reference page rows still strip page children"
          (row_data_attr plain_page_reference "plain-page-row" "data-haschild"=Some "false");
        ignore (Lui_app.dispose page_embed_row.S.app);
        ignore (Lui_app.dispose plain_page_reference.S.app);
        check "embedded target collapse state is collected"
          (Editor_state.is_collapsed_in ~scope:"linked-references-test" "embed-target");
        check "uncollapsed embedded targets clear stale collapse state"
          (not (Editor_state.is_collapsed_in ~scope:"linked-references-test" "cycle-target"));
        check "hydrated embed targets and descendants are watched"
          (List.for_all (Hashtbl.mem inst.Views_state.watch_entities)
            ["embed-target";"nested-host";"nested-target";"cycle-target";"cycle-inner"]);
        let keys = [Wire.Array [Wire.Keyword "entity";Wire.Uuid "other"]] in
        Views_state.set_catalog_watch inst keys false;
        Views_state.set_resource_watch inst keys false;
        check "unrelated child changes leave the hydrated list alone"
          (not (Views_state.resource_watch_hit inst
            [Wire.Array [Wire.Keyword "children";Wire.Uuid "other"]]));
        check "hydrated embed parents invalidate on structural child changes"
          (Views_state.resource_watch_hit inst
            [Wire.Array [Wire.Keyword "children";Wire.Uuid "embed-target"]]);
        let row_scope="linked-references-test:embed-host" in
        let rendered_row=Editor_state.rendered_block_tree ~scope:row_scope host_model in
        let remove_source=Editor_state.register_block_source ~scope:row_scope
          ~kind:Editor_state.Outliner (fun () -> [rendered_row]) in
        check "self-owned static embed scope resolves without recursion"
          (Editor_state.selection_owner_scope row_scope=row_scope);
        Editor_state.clear_collapse_scope ~descendants:true
          ~scope:"linked-references-test" ();
        remove_source ();
        load (fun () ->
          check "identical hydration preserves list model identity"
            ((Views_state.get inst).Views_state.list_models == state.Views_state.list_models);
          ignore (Lui_app.dispose mounted.S.app);restore ();done_ ()))
  in
  let filter_edit_check done_ =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model
    and previous_stack= !Views_popup.stack_cells in
    Runtime.read_model:=(fun () -> {Model.initial with repo=Some "filter-edit-fixture"});
    let rec next = function
      | [] -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
          Views_popup.stack_cells:=previous_stack;done_ ()
      | (column,operator,initial,source,many,choices)::rest ->
          Views_popup.stack_cells := [];
          Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
            if method_="thread-api/get-view-filter-data" then
              check "reopening a filter requests values for its current operator"
                (match args with [_;opts] -> Wire.get opts "operator"=Some (Wire.Keyword operator) | _ -> false);
            Js.Promise.resolve (if method_="thread-api/get-view-filter-data" then Wire.Map
              [Wire.kw "value-source",Wire.Keyword source;Wire.kw "many?",Wire.Bool many;
               Wire.kw "values",Wire.Array (List.map (fun (label,value) -> Wire.Map
                 [Wire.kw "label",Wire.String label;Wire.kw "value",value]) choices)] else Wire.Nil));
            on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
          let previous={Views_state.c_prop="fixture/previous";c_op="is";c_val=Some (Wire.Bool true)}
          and current={Views_state.c_prop=column.Views_state.c_id;c_op=operator;c_val=Some initial}
          and following={Views_state.c_prop="fixture/following";c_op="is";c_val=Some (Wire.Bool false)} in
          let unlisted=initial=Wire.Set [Wire.Uuid "tag-a";Wire.Uuid "tag-c"] in
          let retained=if unlisted then [Wire.Uuid "tag-c"] else [] in
          let instance=ref None in
          let selector=mount (fun _ -> Lui_elements.scoped (fun context ->
            let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
              ~kind:Views_state.KAllPages ~feature:"filter-edit-fixture" ~owner:Wire.Nil in
            instance:=Some inst;
            Views_state.update inst (fun state ->
              Hashtbl.replace state.ref_titles "tag-c" "Retained";
              {state with columns=[column];filters=[previous;current;following]});
            (Lui_elements.column [Views_head.filters_row inst;popup_layer]))) in
          let inst=Option.get !instance in
          let value_id="vchip-value-" ^ string_of_int inst.Views_state.id ^ "-1" in
          let button ()=List.find_opt (fun node -> M.string_prop node "accessibility-identifier"=Some value_id) (nodes selector) in
          check "every existing filter has an editable value button"
            (match button () with Some node -> node.M.kind="button" | None -> false);
          (match button () with
          | None -> ignore (Lui_app.dispose selector.S.app);next rest
          | Some trigger ->
              let document= !(Stub_dom.document_ref) in
              let lookup : string -> Js.Json.t=Stub_dom.get_field document "getElementById" in
              let anchor=Stub_dom.make_element "button" in
              let set_attribute : string -> string -> unit=Stub_dom.get_field anchor "setAttribute" in
              set_attribute "id" value_id;
              Stub_dom.set_field document "getElementById" (fun id -> if id=value_id then anchor else lookup id);
              S.press selector trigger.M.id;
              Stub_dom.set_field document "getElementById" lookup;
              ignore (Js.Promise.then_ (fun () ->
                let input=List.find_opt (fun node -> node.M.kind="input") (nodes selector) in
                check "clicking an existing filter opens its value picker" (Option.is_some input);
                Option.iter (fun input ->
                  check "reopening a value picker does not alter its filter"
                    ((Views_state.get inst).filters=[previous;current;following]);
                  check "only many-value editors expose checkboxes"
                    ((List.exists (fun node -> node.M.kind="checkbox") (nodes selector))=many);
                  if many then begin
                    let boxes ()=List.filter (fun node -> node.M.kind="checkbox") (nodes selector) in
                    check "reopened multi-value filters restore their checked choice"
                      (List.exists (fun node -> M.string_prop node "accessibility-label"=Some "First"
                        && Hashtbl.find_opt node.M.props "checked"=Some (P.BoolValue true)) (boxes ()));
                    S.text_changed selector input.M.id "Second";
                    S.submit selector input.M.id;
                    check "editing updates one clause and retains hidden selected references"
                      ((Views_state.get inst).filters=[previous;{current with c_val=Some
                        (Wire.Set ([Wire.Uuid "tag-a";Wire.Uuid "tag-b"] @ retained))};following]);
                    check "live filter edits retain the value trigger"
                      (match button () with Some node -> node.M.id=trigger.M.id | None -> false);
                    S.submit selector input.M.id;
                    S.text_changed selector input.M.id "First";
                    S.submit selector input.M.id;
                    check "clearing available choices preserves unlisted references and the operator"
                      ((Views_state.get inst).filters=[previous;{current with c_val=Some (Wire.Set retained)};following]);
                    if not unlisted then
                      check "empty selections display the translated All label"
                        (Views_head.filter_value_label inst {current with c_val=Some (Wire.Set [])}=I18n.t "view/all");
                    let empty=List.filter (fun node -> node.M.kind="button"
                      && button_label node=Some (I18n.t "view.filter/empty")) (nodes selector) in
                    check "existing value filters offer exactly one Empty footer action" (List.length empty=1);
                    check "filter footer actions keep the reference height"
                      (List.for_all (fun node -> Hashtbl.find_opt node.M.props "height"=Some (P.IntValue 28)) empty);
                    List.iter (fun node -> S.press selector node.M.id) empty;
                    check "the Empty action preserves the existing operator and popup"
                      ((Views_state.get inst).filters=[previous;{current with c_val=Some (Wire.Keyword "empty")};following]
                       && !Views_popup.open_popups<>[])
                  end else begin
                    S.submit selector input.M.id;
                    check "single value replacement preserves adjacent clauses and its operator"
                      (match (Views_state.get inst).filters with
                       | [a;b;c] -> a=previous && c=following && b.c_op=operator && b.c_val<>current.c_val
                       | _ -> false);
                    check "single value replacement closes its picker" (!Views_popup.open_popups=[]);
                    if source="property-values" then
                        check "single reference choices publish their title immediately"
                          (Views_head.filter_value_label inst (List.nth (Views_state.get inst).filters 1)="First")
                  end) input;
                Views_popup.close_all ();ignore (Lui_app.dispose selector.S.app);next rest;Js.Promise.resolve ())
                (Js.Promise.resolve ())))
    in
    let tags=Views_table.tags_column () in
    let checked={tags with Views_state.c_id="fixture/checked";c_name="Checked";c_type="checkbox"} in
    next [tags,"is-not",Wire.Set [Wire.Uuid "tag-a"],"property-values",true,
        ["First",Wire.Uuid "tag-a";"Second",Wire.Uuid "tag-b"];
      tags,"is",Wire.Set [Wire.Uuid "tag-a";Wire.Uuid "tag-c"],"property-values",true,
        ["First",Wire.Uuid "tag-a";"Second",Wire.Uuid "tag-b"];
      checked,"is",Wire.Bool false,"checkbox",false,[];
      (Views_table.created_column ()),"before",Wire.String "1 year ago","timestamp",false,[];
      {tags with c_id="fixture/date";c_name="Date";c_type="date"},"date-before",Wire.Uuid "tag-b","property-values",false,
        ["First",Wire.Uuid "tag-a";"Second",Wire.Uuid "tag-b"]]
  in
  let filter_operator_check done_ =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model
    and previous_stack= !Views_popup.stack_cells in
    Runtime.read_model:=(fun () -> {Model.initial with repo=Some "filter-operator-fixture"});
    let rec next = function
      | [] -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
          Views_popup.stack_cells:=previous_stack;done_ ()
      | (before,operand,after,normalized)::rest ->
          Views_popup.stack_cells := [];
          let requests=ref [] in
          Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
            let response=if method_="thread-api/get-view-filter-data" then begin
              let opts=List.nth args 1 in
              requests:=opts::!requests;
              if Wire.get opts "operator"=Some (Wire.Keyword after) then
                Wire.Map [Wire.kw "value-after-operator-change",normalized]
              else Wire.Map [Wire.kw "operators",Wire.Array [Wire.Keyword after]]
            end else Wire.Nil in
            Js.Promise.resolve response);on_message=(fun _ _ -> ());
            dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
          let instance=ref None in
          let previous={Views_state.c_prop="fixture/other";c_op="is";c_val=Some (Wire.Bool false)}
          and clause={Views_state.c_prop="fixture/value";c_op=before;c_val=operand}
          and following={Views_state.c_prop="fixture/following";c_op="is";c_val=Some (Wire.Bool true)} in
          let retire=after="number-lt" in
          let retire_on_open=after="number-gte" in
          let hydrate=operand=Some (Wire.String "hydrate") in
          let selector=mount (fun _ -> Lui_elements.scoped (fun context ->
            let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
              ~kind:Views_state.KAllPages ~feature:"filter-operator-fixture" ~owner:Wire.Nil in
            instance:=Some inst;Views_state.update inst (fun state -> {state with filters=[previous;clause;following]});
            (Lui_elements.column [Views_head.filters_row inst;popup_layer]))) in
          let inst=Option.get !instance in
          let identifier="vchip-op-" ^ string_of_int inst.Views_state.id ^ "-1" in
          let trigger=List.find (fun node -> M.string_prop node "accessibility-identifier"=Some identifier) (nodes selector) in
          let document= !(Stub_dom.document_ref) in
          let lookup : string -> Js.Json.t=Stub_dom.get_field document "getElementById" in
          let anchor=Stub_dom.make_element "button" in
          let set_attribute : string -> string -> unit=Stub_dom.get_field anchor "setAttribute" in
          set_attribute "id" identifier;
          Stub_dom.set_field document "getElementById" (fun id -> if id=identifier then anchor else lookup id);
          S.press selector trigger.M.id;Stub_dom.set_field document "getElementById" lookup;
          if retire_on_open then Views_state.update inst (fun state -> {state with filters=[previous;following]});
          S.flush selector;
          ignore (Js.Promise.then_ (fun () ->
            if retire_on_open then begin
              check "a retired operator trigger cannot publish its delayed menu" (!Views_popup.open_popups=[]);
              Views_popup.close_all ();ignore (Lui_app.dispose selector.S.app);next rest
            end else begin
            let choice=List.find (fun node -> node.M.kind="menu-item"
              && M.string_prop node "text"=Some (I18n.operator_text after)) (nodes selector) in
            S.press selector choice.M.id;
            if retire then Views_state.update inst (fun state -> {state with filters=[previous;following]});
            if hydrate then Views_state.update inst (fun state ->
              let filters,filters_or=Views_state.filters_of_wire
                (Views_state.filters_to_wire state.filters state.filters_or) in
              {state with filters;filters_or;loading=not state.loading});
            S.flush selector;
            ignore (Js.Promise.then_ (fun () ->
              S.flush selector;
              check "operator changes request normalization with their current operand"
                (List.exists (fun opts -> Wire.get opts "operator"=Some (Wire.Keyword after)
                   && Wire.get opts "value"=Some (Option.value operand ~default:Wire.Nil)) !requests);
              if retire then
                check "a retired clause cannot apply its delayed operator reply to the next filter"
                  ((Views_state.get inst).filters=[previous;following])
              else check (if hydrate then "equivalent resource rehydration preserves a pending operator change"
                else "operator changes apply the worker's normalized value and preserve adjacent clauses")
                ((Views_state.get inst).filters=[previous;{clause with c_op=after;
                    c_val=(if normalized=Wire.Nil then None else Some normalized)};following]);
              Views_popup.close_all ();ignore (Lui_app.dispose selector.S.app);next rest;Js.Promise.resolve ())
              (Js.Promise.resolve ()))
            end;Js.Promise.resolve ()) (Js.Promise.resolve ()))
    in
    next ["is",Some (Wire.Set [Wire.Uuid "tag"]),"text-contains",Wire.Nil;
      "is",Some (Wire.Keyword "empty"),"is-not",Wire.Nil;
      "text-contains",Some (Wire.String U.Bytes.cafe_chinese_grin),"text-not-contains",Wire.String U.Bytes.cafe_chinese_grin;
      "text-contains",Some (Wire.String "12"),"number-gt",Wire.Nil;
      "number-gt",Some (Wire.Float 0.),"number-lte",Wire.Float 0.;
      "between",Some (Wire.Array [Wire.Int 1;Wire.Int 2]),"between",Wire.Array [Wire.Int 1;Wire.Int 2];
      "after",Some (Wire.Date_ms 0L),"before",Wire.Date_ms 0L;
      "is",None,"text-contains",Wire.Nil;
      "text-contains",Some (Wire.String "retire"),"number-lt",Wire.Nil;
      "text-contains",Some (Wire.String "retire menu"),"number-gte",Wire.Nil;
      "text-contains",Some (Wire.String "hydrate"),"text-not-contains",Wire.String "hydrate"]
  in
  let page_name_filter_check done_ =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model
    and previous_stack= !Views_popup.stack_cells in
    Views_popup.stack_cells := [];
    Runtime.read_model:=(fun () -> {Model.initial with repo=Some "page-name-filter-fixture"});
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ _ -> Js.Promise.resolve
      (if method_="thread-api/get-view-filter-data" then Wire.Map
        [Wire.kw "value-source",Wire.Keyword "property-values";Wire.kw "values",Wire.Array []]
       else Wire.Nil));on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let instance=ref None in
    let selector=mount (fun _ -> Lui_elements.scoped (fun context ->
      let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
        ~kind:Views_state.KAllPages ~feature:"page-name-filter-fixture" ~owner:Wire.Nil in
      instance:=Some inst;Views_state.update inst (fun state -> {state with columns=[Views_table.page_title_column ()]});
      (Lui_elements.column [Views_head.filters_row inst;popup_layer]))) in
    let inst=Option.get !instance in
    Views_head.filter_popup inst (popup_anchor ());S.flush selector;
    let search=List.find (fun node -> node.M.kind="input") (nodes selector) in
    S.submit selector search.M.id;
    ignore (Js.Promise.then_ (fun () ->
      S.flush selector;
      check "choosing Page name creates a text-contains filter directly"
        ((Views_state.get inst).filters=[{Views_state.c_prop="block/title";c_op="text-contains";c_val=None}]);
      check "Page name exposes an inline field instead of opening a value picker"
        (!Views_popup.open_popups=[] && List.exists (fun node -> node.M.kind="input"
          && match M.string_prop node "accessibility-identifier" with
             | Some id -> String.starts_with ~prefix:"vchip-input-" id | None -> false) (nodes selector));
      Views_popup.close_all ();ignore (Lui_app.dispose selector.S.app);
      Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
      Views_popup.stack_cells:=previous_stack;done_ ();Js.Promise.resolve ()) (Js.Promise.resolve ()))
  in
  let filter_input_check () =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model in
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun _ _ -> Js.Promise.resolve Wire.Nil);
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    Runtime.read_model:=(fun () -> Model.initial);
    List.iter (fun (operator,initial) ->
      let instance=ref None in
      let previous={Views_state.c_prop="fixture/other";c_op="is";c_val=Some (Wire.Bool false)}
      and clause={Views_state.c_prop="fixture/value";c_op=operator;c_val=initial} in
      let selector=mount (fun _ -> Lui_elements.scoped (fun context ->
        let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
          ~kind:Views_state.KAllPages ~feature:"filter-input-fixture" ~owner:Wire.Nil in
        instance:=Some inst;Views_state.update inst (fun state -> {state with filters=[previous;clause]});
        (Views_head.filters_row inst))) in
      let inst=Option.get !instance in
      let inputs ()=List.filter (fun node -> node.M.kind="input") (nodes selector) in
      let range=operator="between" in
      check "text, numeric and range operators render their inline fields"
        (List.length (inputs ())=(if range then 2 else 1));
      (match inputs () with
       | [] -> ()
       | first::rest ->
          let current ()=List.nth (Views_state.get inst).filters 1 in
          let write node draft expected =
            S.text_changed selector node.M.id draft;
            check "inline input persists its typed operand" ((current ()).c_val=expected);
            check "inline edits preserve adjacent filters and the operator"
              (List.hd (Views_state.get inst).filters=previous && (current ()).c_op=operator);
            check "typing preserves the field and its exact draft"
              (List.exists (fun live -> live.M.id=node.M.id && M.string_prop live "text"=Some draft) (inputs ())) in
          check "inline fields use the reference ninety-six by twenty-four bounds"
            (List.for_all (fun node -> Hashtbl.find_opt node.M.props "width"=Some (P.IntValue 96)
              && Hashtbl.find_opt node.M.props "height"=Some (P.IntValue 24)) (inputs ()));
          if range then begin
            let last=List.hd rest in
            check "range fields expose translated endpoint placeholders"
              (M.string_prop first "placeholder"=Some (I18n.t "view.filter/from")
               && M.string_prop last "placeholder"=Some (I18n.t "view.filter/to"));
            write first "" None;
            write last "0" (Some (Wire.Array [Wire.Nil;Wire.Float 0.]));
            write first "1." (Some (Wire.Array [Wire.Float 1.;Wire.Float 0.]));
            write first "1.5" (Some (Wire.Array [Wire.Float 1.5;Wire.Float 0.]));
            write last "10" (Some (Wire.Array [Wire.Float 1.5;Wire.Float 10.]));
            write first "" (Some (Wire.Array [Wire.Nil;Wire.Float 10.]));
            write last "" None
          end else if String.starts_with ~prefix:"number-" operator then begin
            List.iter (fun (draft,number) -> write first draft (Option.map (fun n -> Wire.Float n) number))
              ["-",None;"-1",Some (-1.);"-1.",Some (-1.);"-1.25",Some (-1.25);
               "",None;"0",Some 0.;"1e",None;"1e2",Some 100.;"NaN",None;"infinity",None];
            Views_state.update inst (fun state -> {state with filters=[previous;{clause with c_val=Some (Wire.Int 42)}]});
            S.flush selector;
            check "external numeric changes refresh the retained field"
              (List.exists (fun node -> node.M.id=first.M.id && M.string_prop node "text"=Some "42") (inputs ()))
          end else begin
            write first U.Bytes.cafe_chinese_grin (Some (Wire.String U.Bytes.cafe_chinese_grin));
            for count=1 to 200 do
              let draft=String.make count 'x' in
              S.text_changed selector first.M.id draft
            done;
            check "rapid filter typing retains every character and its input"
              ((current ()).c_val=Some (Wire.String (String.make 200 'x'))
               && List.exists (fun node -> node.M.id=first.M.id) (inputs ()));
            write first "" (Some (Wire.String ""))
          end);
      ignore (Lui_app.dispose selector.S.app))
      ["text-contains",Some (Wire.String "First");"text-not-contains",None;
       "number-gt",Some (Wire.Int 2);"between",Some (Wire.Array [Wire.Int 2;Wire.Nil])];
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_model
  in
  let filter_row_visibility_check () =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model in
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun _ _ -> Js.Promise.resolve Wire.Nil);
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    Runtime.read_model:=(fun () -> Model.initial);
    let view uuid title =
      Option.get (Views_wire.decode_view_ent (Wire.Map
        [Wire.kw "block/uuid",Wire.Uuid uuid;Wire.kw "block/title",Wire.String title])) in
    let named=view "named" "Journals" and other=view "other" "Projects" in
    let filters=[{Views_state.c_prop="block/tags";c_op="is";c_val=None}] in
    let with_view kind (view:Views_wire.view_ent) f =
      let instance=ref None in
      let session=mount (fun _ -> Lui_elements.scoped (fun context ->
        let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler ~kind
          ~feature:"all-pages" ~owner:Wire.Nil in
        instance:=Some inst;
        (* A query is its own view: it has a view entity but no view list. *)
        let views=match kind with Views_state.KQuery _ -> [] | _ -> [view;other] in
        Views_state.update inst (fun s ->
          {s with view_uuid=view.vu;view_ent=Some view;views;filters});
        Lui_elements.column [Views_head.render_head inst;Views_head.filters_row inst])) in
      S.flush session;
      f session (Option.get !instance);
      ignore (Lui_app.dispose session.S.app) in
    let shown session=List.exists (fun node -> class_has node "filters-row") (nodes session) in
    let button session inst =
      let id="vfilter-" ^ string_of_int inst.Views_state.id in
      List.find (fun node -> M.string_prop node "accessibility-identifier"=Some id) (nodes session) in
    List.iter (fun (title,expected) ->
      with_view Views_state.KAllPages (view "named" title) (fun session _ ->
        check ("filter row visibility follows the view title: " ^ title) (shown session=expected)))
      ["",true;I18n.t "view/all",true;"Journals",false];
    List.iter (fun kind -> with_view kind named (fun session _ ->
      check "reference sections always show their filters" (shown session)))
      Views_state.[KLinkedRefs;KUnlinkedRefs];
    List.iter (fun (title,expected) ->
      with_view (Views_state.KQuery {block_uuid="named"}) (view "named" title) (fun session inst ->
        check ("query filter row visibility follows the query title: " ^ title)
          (shown session=expected);
        S.press session (button session inst).M.id;S.flush session;
        check "the filter button folds a query's filter row"
          (shown session<>expected && (Views_state.get inst).filters=filters)))
      ["",true;"Open work",false];
    with_view Views_state.KAllPages named (fun session inst ->
      let update f=Views_state.update inst f;S.flush session in
      let counts ()=List.exists (fun node -> M.string_prop node "text"=Some "1") (nodes session) in
      check "a collapsed filter button announces its count"
        (button_label (button session inst) = Some (I18n.t "view.filter/filter" ^ " (1)"));
      check "a collapsed filter row leaves its filter count on the button" (counts ());
      S.press session (button session inst).M.id;S.flush session;
      check "the filter button expands the row without changing filters"
        (shown session && (Views_state.get inst).filters=filters);
      S.press session (button session inst).M.id;S.flush session;
      check "the filter button collapses the row again" (not (shown session));
      S.press session (button session inst).M.id;S.flush session;
      update (fun s -> Views_state.apply_view_entity s other);
      update (fun s -> {(Views_state.apply_view_entity s named) with filters});
      check "returning to a named view collapses its filter row" (not (shown session));
      update (fun s -> {s with filters=[]});
      check "removing the last filter restores the button label"
        (button_label (button session inst) = Some (I18n.t "view.filter/filter"));
      check "a view without filters has no filter count" (not (counts ())));
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_model
  in
  let filter_scope_check () =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model in
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun _ _ -> Js.Promise.resolve Wire.Nil);
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    Runtime.read_model:=(fun () -> Model.initial);
    List.iter (fun query -> List.iter (fun operator ->
      let instance=ref None in
      let selector=mount (fun _ -> Lui_elements.scoped (fun context ->
        let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
          ~kind:(if query then Views_state.KQuery {block_uuid="scope-query"} else Views_state.KAllPages)
          ~feature:"filter-scope-fixture" ~owner:Wire.Nil in
        instance:=Some inst;
        Views_state.update inst (fun state -> {state with qsrc="(task TODO)";loading=false;query_rows=["scope-result"];
          data=Views_wire.VFlat {rows=[];count=0;previews=Hashtbl.create 0;qprops=[]};
          filters=[{Views_state.c_prop="fixture/value";c_op=operator;c_val=None}]});
        (Lui_elements.column [if query then Views_view.query_view_el inst else Views_view.view_el inst]))) in
      let inst=Option.get !instance in
      let fields ()=List.filter (fun node -> match M.string_prop node "accessibility-identifier" with
        | Some id -> String.starts_with ~prefix:"vchip-input-" id | None -> false) (nodes selector) in
      let first=List.hd (fields ()) in
      S.text_changed selector first.M.id "-1.";
      check (if query then "query table updates preserve an active filter draft"
             else "ordinary table updates preserve an active filter draft")
        (List.exists (fun node -> node.M.id=first.M.id && M.string_prop node "text"=Some "-1.") (fields ()));
      Views_state.update inst (fun state -> {state with loading=not state.loading});S.flush selector;
      check "loading changes do not dispose filter inputs"
        (List.exists (fun node -> node.M.id=first.M.id && M.string_prop node "text"=Some "-1.") (fields ()));
      Views_state.update inst (fun state -> {state with view_uuid="another-view";
        filters=[{Views_state.c_prop="fixture/value";c_op=operator;c_val=None}]});S.flush selector;
      check "switching views resets unfinished filter drafts"
        (fields ()<>[] && List.for_all (fun node -> M.string_prop node "text"=Some "") (fields ()));
      Views_state.update inst (fun state -> {state with columns=[
        Views_table.builtin_column "fixture/value" "Amount" "number" ()]});S.flush selector;
      check "retained filter chips show property metadata loaded after their first frame"
        (List.exists (fun node -> node.M.kind="button"
          && Hashtbl.find_opt node.M.props "enabled"=Some (P.BoolValue false)
          && M.string_prop node "text"=Some "Amount") (nodes selector));
      ignore (Lui_app.dispose selector.S.app)) ["number-gt";"between"]) [false;true];
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_model
  in
  let config_boot_check done_ =
    let previous_worker = !Runtime.worker and previous_published = !Sdk_config.published_config
    and previous_send = !Runtime.app_send in
    let requests=ref [] and error_toasts=ref 0 in
    Runtime.app_send:=(fun action ->
      (match action with
       | Action.Toast_push {Model.toast_kind="error";_} -> incr error_toasts
       | _ -> ());
      previous_send action);
    let configs =
      [ "malformed-config-fixture", "[:invalid-config]"
      ; "invalid-schema-config-fixture", "{:start-of-week 99 :ui/show-brackets? \"false\" :ui/enable-tooltip? false :commands [[\"good\" \"echo\"] [1 \"bad\"]] :macros {cm-symbol \"x\"} :query/result-transforms {:plain sort-by} :default-queries {:journals [\"bad\"]} :default-home {:page \"Home\"}}"
      ; "calendar-config-fixture", "{:start-of-week 0}" ]
    in
    Sdk_config.published_config:=None;
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
      requests:=(method_,args)::!requests;
      Js.Promise.resolve (match method_,args with
        | "thread-api/get-file-content",[Wire.String repo;Wire.String "logseq/config.edn"] ->
            Wire.String (List.assoc repo configs)
        | "thread-api/create-or-open-db",_ -> Wire.Map [Wire.kw "schema",Wire.Map []]
        | _ -> failwith ("Unexpected config boot request: " ^ method_)));
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let open_case repo next =
      Js.Promise.then_ next (Graph.open_graph repo)
    in
    ignore (Js.Promise.then_ (fun malformed ->
      check "A malformed graph config does not prevent graph startup"
        (Wire.get malformed "start-of-week"=None);
      check "A malformed graph config reports a user-facing error" (!error_toasts > 0);
      ignore (open_case "invalid-schema-config-fixture" (fun sanitized ->
        let nested_values_preserved =
          (match Wire.get sanitized "default-home" with
           | Some home ->
               Wire.get home "page"=Some (Wire.String "Home")
           | None -> false)
          && Wire.get sanitized "commands"
             =Some (Wire.Array [Wire.Array [Wire.String "good";Wire.String "echo"]])
          && (match Wire.get sanitized "macros" with
              | Some macros -> Wire.get macros "cm-symbol"=Some (Wire.String "x")
              | None -> false)
          && (match Wire.get sanitized "query/result-transforms" with
              | Some transforms -> Wire.get transforms "plain"=Some (Wire.Symbol "sort-by")
              | None -> false)
        in
        let default_queries_survive =
          match Wire.get sanitized "default-queries" with
          | Some queries -> (
              match Wire.get queries "journals" with
              | Some (Wire.Array (_ :: _)) -> true
              | _ -> false)
          | None -> false
        in
        check "Invalid graph config entries are ignored without hiding valid entries"
          (Wire.get sanitized "start-of-week"=None
           && Wire.get sanitized "ui/show-brackets?"=None
           && Wire.get sanitized "ui/enable-tooltip?"=Some (Wire.Bool false)
           && nested_values_preserved && default_queries_survive);
        ignore (open_case "calendar-config-fixture" (fun config ->
          check "Graph opening loads its own calendar configuration"
            (Wire.get config "start-of-week"=Some (Wire.Int 0));
          check "Graph config is read from the opened repo"
            (List.exists (fun (name,args) -> name="thread-api/get-file-content"
              && args=[Wire.String "calendar-config-fixture";Wire.String "logseq/config.edn"]) !requests);
          Runtime.worker:=previous_worker;Sdk_config.published_config:=previous_published;
          Runtime.app_send:=previous_send;
          Runtime.send Action.Toasts_clear;
          done_ ();Js.Promise.resolve ()));
        Js.Promise.resolve ()));
      Js.Promise.resolve ()) (Graph.open_graph "malformed-config-fixture"))
  in
  let config_save_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_send = !Runtime.app_send in
    let original=Wire.Map [Wire.kw "start-of-week",Wire.Int 0]
    and updated=Wire.Map [Wire.kw "start-of-week",Wire.Int 5] in
    let mutation_preservation_check finish =
      let repo="config-mutation-fixture" in
      let stored={|{:start-of-week 2.0
 ;; Keep this note
 :ui/enable-tooltip?"false"
 :commands [["good" "echo"] [1 "bad"]]
 :macros {cm-symbol "x"}
 #_ignored}|} in
      let written=ref "" in
      let state=ref {Model.initial with repo=Some repo} in
      Runtime.read_model:=(fun () -> !state);
      Runtime.app_send:=(fun action -> state:=Update.update !state action;true);
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun name args ->
        match name,args with
        | "thread-api/get-file-content",[Wire.String _;Wire.String "logseq/config.edn"] ->
            Js.Promise.resolve (Wire.String stored)
        | "thread-api/transact",[Wire.String _;Wire.Array txs;_;_] ->
            (match txs with
             | file :: _ -> (
                 match Wire.get file "file/content" with
                 | Some (Wire.String content) -> written:=content
                 | _ -> ())
             | [] -> ());
            Js.Promise.resolve Wire.Nil
        | _ -> failwith ("Unexpected config mutation request: " ^ name));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      let write=Sdk_config.mutate_config repo (fun cfg ->
        match cfg with
        | Wire.Map kvs -> Wire.Map ((Wire.kw "ui/hide-empty-properties?",Wire.Bool true)
            :: (Wire.kw "ui/enable-tooltip?",Wire.Bool true)
            :: List.remove_assoc (Wire.kw "ui/enable-tooltip?") kvs)
        | _ -> invalid_arg "Graph configuration must be an EDN map") in
      let finish_restore passed =
        check "Config mutations preserve unexecutable user entries" passed;
        Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
        Runtime.app_send:=previous_send;
        finish ()
      in
      ignore
        (Js.Promise.then_ (fun () ->
           if !written="" then begin
             finish_restore false;
             Js.Promise.resolve ()
           end else begin
             let config=Edn.parse !written in
             let lines = String.split_on_char '\n' !written |> List.map String.trim in
             check "Settings preserve comments and put new keys on separate lines"
               (List.mem ";; Keep this note" lines
                && List.mem ":ui/enable-tooltip? true" lines
                && List.exists (String.starts_with ~prefix:":ui/hide-empty-properties? true") lines);
             finish_restore
               (Wire.get config "start-of-week"=Some (Wire.Float 2.)
                && Wire.get config "commands"
                   =(let parsed=Edn.parse stored in Wire.get parsed "commands")
                && Wire.get config "macros"
                   =(let parsed=Edn.parse stored in Wire.get parsed "macros")
                && Wire.get config "ui/hide-empty-properties?"=Some (Wire.Bool true));
             Js.Promise.resolve ()
           end) write
         |> Js.Promise.catch (fun _ ->
           finish_restore false;
           Js.Promise.resolve ()))
    in
    let rec next = function
      | [] -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
          Runtime.app_send:=previous_send;mutation_preservation_check done_
      | (file,stale,invalid)::rest ->
          let state=ref {Model.initial with repo=Some "calendar-save-fixture";graph_config=original}
          and complete=ref (fun () -> ()) in
          Runtime.read_model:=(fun () -> !state);
          Runtime.app_send:=(fun action -> state:=Update.update !state action;true);
          Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ ->
            match name with
            | "thread-api/transact" ->
                Js.Promise.make (fun ~resolve ~reject:_ ->
                  complete:=(fun () -> resolve Wire.Nil [@u]))
            (* config save re-applies custom.css (get-file-content) *)
            | "thread-api/get-file-content" -> Js.Promise.resolve (Wire.String "")
            | _ -> failwith ("Unexpected config save: " ^ name));
            on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
          if file then File_view.save "calendar-save-fixture" "logseq/config.edn"
            (if invalid then "[:invalid-config]" else "{:start-of-week 5}")
          else ignore (Sdk_config.write_config "calendar-save-fixture" updated);
          check "Graph preferences wait for successful file persistence" ((!state).graph_config=original);
          if stale then state:={(!state) with repo=Some "new-calendar-graph"};
          !complete ();
          ignore (Js.Promise.then_ (fun () ->
            check "Config saves refresh only their originating graph"
              (if stale || invalid then (!state).graph_config=original else
                 Wire.get (!state).graph_config "start-of-week"=Some (Wire.Int 5)
                 && Wire.get (!state).graph_config "ui/hide-empty-properties?"
                    =Some (Wire.Bool false));
            if invalid then check "Invalid config edits report an error and retain the last valid preferences"
              (List.exists (fun toast -> toast.Model.toast_kind="error"
                && toast.toast_text=I18n.t1 "file.config/invalid-title" "logseq/config.edn") (!state).toasts);
            next rest;Js.Promise.resolve ()) (Js.Promise.resolve ()))
    in next [false,false,false;true,false,false;false,true,false;true,true,false;true,false,true]
  in
  let batch_property_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_dialog = !Properties_dialog.current
    and previous_signal = !Properties_dialog.current_sig
    and previous_scope = !Properties_dialog.open_scope
    and previous_close = !Properties_dialog.current_on_close in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "batch-property-fixture"});
    Properties_dialog.current := None;
    Properties_dialog.current_sig := None;
    Properties_dialog.open_scope := None;
    let operations = ref [] and dismissed = ref 0 and available = ref [] in
    let previous_pending = !Properties_value.pending_edit in
    ignore (Fake_worker.install (fun name args ->
      if name="thread-api/apply-outliner-ops" then (
        operations := Wire.elems (List.nth args 1) @ !operations;
        Wire.Map [Wire.kw "result",Wire.Nil])
      else if name="thread-api/get-all-properties" then Wire.Array !available
      else Wire.Nil));
    let target : Properties_dialog.target =
      {uuid="batch-first";uuids=["batch-first";"batch-second"];
       db_id=None;is_tag=false;title=""} in
    let prop = Wire.Map [Wire.kw "db/ident",Wire.kw "fixture/batch-flag";
      Wire.kw "block/title",Wire.String "Flag";
      Wire.kw "logseq.property/type",Wire.kw "checkbox"] in
    let picker = mount (fun _ -> Properties_dialog.view) in
    let closed_choice id title =
      Wire.Map [Wire.kw "db/id",Wire.Int id;
        Wire.kw "block/uuid",Wire.Uuid ("choice-" ^ string_of_int id);
        Wire.kw "block/title",Wire.String title]
    in
    let first_choice = Wire.Map [
      Wire.kw "db/id", Wire.Int 90; Wire.kw "block/title", Wire.String "Scoped choice";
      Wire.kw "logseq.property/choice-classes", Wire.Array [Wire.Map [Wire.kw "db/id", Wire.Int 93]]] in
    let default_choice = closed_choice 91 "Default choice" in
    let rec defaults = function
      | [] ->
          ignore (Lui_app.dispose picker.S.app);
          Properties_dialog.current := previous_dialog;
          Properties_dialog.current_sig := previous_signal;
          Properties_dialog.open_scope := previous_scope;
          Properties_dialog.current_on_close := previous_close;
          Runtime.worker := previous_worker;
          Runtime.read_model := previous_model;
          Properties_value.pending_edit := previous_pending;
          done_ ()
      | (ty,default,closed,expectation)::rest ->
          operations := [];
          available := [Wire.Map ([Wire.kw "db/ident",Wire.kw "fixture/batch-flag";
            Wire.kw "block/title",Wire.String "Flag";
            Wire.kw "logseq.property/type",Wire.kw ty]
            @ (if closed then
                 [Wire.kw "property/closed-values",Wire.Array [first_choice;default_choice]]
               else [])
            @ match default with None -> [] | Some value ->
              [Wire.kw (if ty="checkbox" then "logseq.property/scalar-default-value"
                 else "logseq.property/default-value"),value])];
          Properties_dialog.open_at ~remove:false ~phase:Properties_dialog.Prop_select
            (Properties_dialog.Anchor_rect (120.,80.,104.,32.)) {target with uuids=[]};
          ignore (Js.Global.setTimeout ~f:(fun () ->
            S.flush picker;
            let choice=List.find (fun n -> n.M.kind="list-item") (nodes picker) in
            S.press picker choice.M.id;
            ignore (Js.Global.setTimeout ~f:(fun () ->
              (match expectation with
               | `write expected ->
                   check "Adding a property through its picker writes its configured default"
                     (match !operations,expected with
                      | [Wire.Array [Wire.Keyword "batch-set-property";
                          Wire.Array [Wire.List [Wire.Uuid "batch-first"];
                            Wire.Keyword "fixture/batch-flag";value;_]]],(Wire.Bool _ | Wire.Int _) ->
                          value=expected
                      | [Wire.Array [Wire.Keyword "create-property-text-block";
                          Wire.Array [Wire.Uuid "batch-first";
                            Wire.Keyword "fixture/batch-flag";value;_]]],Wire.String _ -> value=expected
                      | _ -> false);
                   check "Successful default application closes the Set property picker"
                     (not (Properties_dialog.is_open ()))
               | `prompt ->
                   check "A choice property without an eligible default still prompts for a value"
                     (!operations=[]
                      && match !Properties_dialog.current with
                         | Some {d_phase=Properties_dialog.Value_edit _;_} -> true
                         | _ -> false);
                   check "The value selection prompt remains open without a configured default"
                     (Properties_dialog.is_open ()));
              defaults rest) 0)) 0)
    in
    let rec next = function
      | [] -> defaults [
          "checkbox",Some (Wire.Bool true),false,`write (Wire.Bool true);
          "checkbox",Some (Wire.Bool false),false,`write (Wire.Bool false);
          "checkbox",None,false,`write (Wire.Bool false);
          "default",Some (Wire.Map [Wire.kw "block/title",Wire.String "Default text"]),false,`write (Wire.String "Default text");
          "url",Some (Wire.Map [Wire.kw "block/title",Wire.String "https://example.com"]),false,`write (Wire.String "https://example.com");
          "default",None,false,`write (Wire.String "");
          "default",Some default_choice,true,`write (Wire.Int 91);
          "default",Some first_choice,true,`prompt;
          "default",None,true,`prompt]
      | value :: rest ->
          operations := [];
          Properties_dialog.open_at ~on_close:(fun () -> incr dismissed)
            ~remove:false ~phase:Properties_dialog.Prop_select
            (Properties_dialog.Anchor_rect (120.,80.,104.,32.)) target;
          Properties_dialog.property_chosen (Option.get !Properties_dialog.current) prop;
          S.flush picker;
          check "Choosing a batch checkbox property does not write a default"
            (!operations=[] && match !Properties_dialog.current with
             | Some {d_phase=Properties_dialog.Value_edit _;_} -> true | _ -> false);
          ignore (Js.Global.setTimeout ~f:(fun () ->
            S.flush picker;
            let popup=List.find (fun n -> n.M.kind="popover") (nodes picker) in
            check "Batch property pickers keep the toolbar trigger's virtual reference"
              (M.string_prop popup "anchor-rect"=Some "116. 80. 1. 32."
               && M.string_prop popup "anchor"=Some "below"
               && M.string_prop popup "anchor-alignment"=Some "start");
            check "Batch property pickers have one compact surface without a modal card"
              (not (List.exists (fun n -> n.M.kind="dialog" || n.M.kind="card") (nodes picker))
               && List.exists (fun n -> n.M.kind="text-field"
                    && Hashtbl.find_opt n.M.props "height"=Some (P.IntValue 32)) (nodes picker));
            let choices=List.filter (fun n -> n.M.kind="list-item") (nodes picker) in
            check "Batch checkbox properties offer both explicit boolean values" (List.length choices=2);
            let label=I18n.t (if value then "ui/true" else "ui/false") in
            let choice=List.find (fun n -> M.string_prop n "key"=Some label) choices in
            S.press picker choice.M.id;
            ignore (Js.Global.setTimeout ~f:(fun () ->
              check "A batch boolean choice writes exactly once to the complete selection"
                (match !operations with
                 | [Wire.Array [Wire.Keyword "batch-set-property";
                     Wire.Array [Wire.List [Wire.Uuid "batch-first";Wire.Uuid "batch-second"];
                       Wire.Keyword "fixture/batch-flag";Wire.Bool actual;_]]] -> actual=value
                 | _ -> false);
              check "A scalar batch choice closes its picker and restores the action bar once"
                (not (Properties_dialog.is_open ()) && !dismissed=(if value then 1 else 2));
              next rest) 0)) 0)
    in next [true;false]
  in
  let embedded_indent_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_send = !Runtime.app_send and previous_flush = !Runtime.app_flush
    and previous_page = !Runtime.current_page
    and previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
    and previous_settings = !Settings_state.st in
    Editor_state.st := None; Editor_state.field_sigs_opt := None; Settings_state.st := None;
    let entity id uuid title children =
      {(Test_check.block ~children uuid title) with Model.block_db_id = Some id} in
    let child = entity 214 "embed-child" "Child" [] in
    let root = entity 213 "embed-target" "Target" [child] in
    let link id uuid target = {(entity id uuid "" []) with Model.block_link = Some target} in
    let first = link 210 "first-link" 213 and second = link 211 "second-link" 213
    and page_link = link 212 "page-link" 207 in
    let between = entity 215 "between" "Between" [] in
    let page_root = {(entity 207 "linked-page" "Source" [root]) with Model.block_is_page = true} in
    let host = {(Test_check.page
      [{first with Model.block_embed_children = [root]}; between;
       {second with Model.block_embed_children = [root]};
       {page_link with Model.block_embed_children = [page_root]}]) with
        Model.page_uuid = Some "host-page"; page_db_id = Some 208} in
    let model = ref {Model.initial with repo = Some "embed-indent";
      route = Model.Page "host-page"; route_page = Some host} in
    let state = ref None and viewport = ref None in
    Runtime.read_model := (fun () -> !model);
    Runtime.current_page := Some host;
    let moved = ref false and restored = ref false and writes = ref 0 and rejected = ref false in
    let source_view = ref false and source_restored = ref false in
    let completed = ref 0 and failures = ref 0 in
    let observe_structure () =
      Option.iter (fun operation -> ignore (operation.Editor_state.structure_completion
        |> Js.Promise.then_ (fun () -> incr completed; Js.Promise.resolve ())
        |> Js.Promise.catch (fun _ -> incr failures; Js.Promise.resolve ())))
        !Editor_actions.structure_owner in
    let rec wire (block : Model.block) = Wire.Map
      ([Wire.kw "db/id", Wire.Int (Option.get block.block_db_id);
        Wire.kw "block/uuid", Wire.Uuid (Option.get block.block_uuid);
        Wire.kw "block/title", Wire.String block.block_title;
        Wire.kw "block/children", Wire.List (List.map wire block.block_children)]
       @ (if block.block_is_page then [Wire.kw "block/name", Wire.String "source"] else [])
       @ (match block.block_link with None -> [] | Some id ->
         [Wire.kw "block/link", Wire.Map [Wire.kw "db/id",Wire.Int id]])) in
    Runtime.worker := Some {Worker_client.invoke_fn = (fun name args ->
      if name = "thread-api/apply-outliner-ops" && !rejected then
        Js.Promise.make (fun ~resolve:_ ~reject -> reject (Failure "indent rejected") [@u])
      else Js.Promise.resolve (match name,args with
      | "thread-api/apply-outliner-ops", [_;Wire.Array operations;_] ->
          List.iter (function
            | Wire.Array [Wire.Keyword "indent-outdent-blocks";
                Wire.Array [Wire.List [Wire.Uuid owner]; Wire.Bool indent; opts]] ->
                incr writes;
                if owner = "page-link" && indent then moved := true
                else if owner = "page-link" && not indent && !source_view
                  && Wire.get opts "parent-original" = None then begin
                  moved := false; source_restored := true
                end
                else if owner = "page-link" && not indent
                  && Option.bind (Wire.get opts "parent-original")
                      (fun value -> Wire.map_get_uuid value "block/uuid") = Some "second-link" then begin
                  moved := false; restored := true
                end
            | _ -> ()) operations;
          Wire.Map [Wire.kw "result",Wire.Nil]
      | "thread-api/get-page-blocks-tree", _ ->
          let root = if !moved then {root with Model.block_children = page_link :: root.block_children} else root in
          let blocks = match List.nth_opt args 1 with
            | Some (Wire.Int 213) -> [root]
            | Some (Wire.Int 207) -> [{page_root with Model.block_children = [root]}]
            | _ when !source_view -> [root] @ if !moved then [] else [page_link]
            | _ -> [first;between;second] @ if !moved then [] else [page_link] in
          Wire.List (List.map wire blocks)
      | "thread-api/get-render-snapshots", [_;request] ->
          Wire.Map [Wire.kw "slots", Wire.Map (List.map (fun key ->
            let value = match key with
              | Wire.Array [Wire.Keyword "block-ref-counts"; Wire.Array uuids] ->
                  Wire.Map (List.map (fun uuid -> uuid, Wire.Int 2) uuids)
              | _ -> Wire.Int 2 in
            Wire.Array [Wire.kw "resource";key], Wire.Map [Wire.kw "value",value])
            (Wire.elems (Option.value (Wire.get request "resources") ~default:Wire.Nil)))]
      | "thread-api/get-file-content", _ -> Wire.String "{}"
      | _ -> Wire.Nil));
      on_message = (fun _ _ -> ()); dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let mounted = mount (fun _ -> Lui_elements.scoped (fun context ->
      let source = Signal.state context.Lui_ui.ui_scheduler !model in
      state := Some source;
      viewport := Some (Outline_viewport_state.create context (Signal.value source));
      (Lui_elements.column []))) in
    Runtime.app_send := (fun action ->
      model := Update.update !model action;
      Option.iter (fun source -> Runtime.signal_set source !model) !state;
      true);
    let page_scope = Outliner_projection.embedded_scope ~scope:"main" page_link in
    Editor_state.set_collapsed "embed-target" true;
    Editor_actions.select_single_in ~scope:page_scope "linked-page";
    Editor_actions.indent_or_outdent ~indent:true;
    observe_structure ();
    check "Selection-only embedded indent does not wait for a nonexistent editor sink"
      (Editor_state.editing () = None && !Editor_state.pending_focus = None);
    check "Indenting an embedded root reveals only its target occurrence"
      (Editor_state.is_collapsed_in ~scope:(Outliner_projection.embedded_scope ~scope:"main" first) "embed-target"
       && not (Editor_state.is_collapsed_in ~scope:(Outliner_projection.embedded_scope ~scope:"main" second) "embed-target"));
    ignore (Js.Global.setTimeout ~f:(fun () ->
      S.flush mounted;
      check "Embedded-root Tab completes without a structural failure" (!completed = 1 && !failures = 0);
      let rows = Signal.get (Lazy.force (Option.get !viewport).Outline_viewport_state.rows) in
      check "Canonical embed relocation retains a visible selected root and live source scope"
        (!moved && Editor_state.is_selected "linked-page"
         && List.exists (function Outliner_projection.Block row ->
              row.block.Model.block_uuid = Some "linked-page"
              && row.scope = Editor_state.selection_scope () | _ -> false) rows);
      Editor_actions.indent_or_outdent ~indent:false;
      observe_structure ();
      ignore (Js.Global.setTimeout ~f:(fun () ->
        S.flush mounted;
        check "Outdenting the relocated embed moves its link back to the host container"
          (!restored && not !moved && Editor_state.is_selected "linked-page");
        check "Embedded-root Shift-Tab completes without a structural failure" (!completed = 2 && !failures = 0);
        check "Selection-only embedded outdent does not arm editor focus"
          (!Editor_state.pending_focus = None);
        Editor_state.set (fun st -> {st with selected = Editor_state.String_set.empty; anchor = None});
        let before = !writes in
        Editor_actions.indent_or_outdent ~indent:true;
        check "An empty embedded selection does not move a block" (!writes = before);
        check "An empty embedded selection does not arm editor focus"
          (!Editor_state.pending_focus = None);
        Editor_actions.select_single_in ~scope:page_scope "linked-page";
        rejected := true;
        Editor_actions.indent_or_outdent ~indent:true;
        check "A rejected selection-only move does not arm editor focus"
          (!Editor_state.pending_focus = None);
        ignore (Js.Global.setTimeout ~f:(fun () ->
          check "Rejected embedded moves retain selection ownership"
            (Editor_state.is_selected "linked-page" && not !moved);
          rejected := false; source_view := true; moved := true;
          Editor_state.set_collapsed "embed-target" false;
          let source_page = {host with Model.page_uuid = Some "linked-page";
            page_db_id = Some 207; page_blocks = [{root with Model.block_children = page_link :: root.block_children}]} in
          model := {!model with Model.route = Model.Page "source"; route_page = Some source_page};
          Runtime.current_page := Some source_page;
          Option.iter (fun source -> Runtime.signal_set source !model) !state;
          S.flush mounted;
          Editor_actions.select_single_in ~scope:page_scope "page-link";
          Editor_actions.indent_or_outdent ~indent:false;
          observe_structure ();
          ignore (Js.Global.setTimeout ~f:(fun () ->
          S.flush mounted;
          check "Source-view outdent follows its actual parent instead of returning to the host"
            (!source_restored && not !moved && Editor_state.is_selected "page-link"
             && !completed = 3 && !failures = 0);
          ignore (Lui_app.dispose mounted.S.app);
          Runtime.worker := previous_worker; Runtime.read_model := previous_model;
          Runtime.app_send := previous_send; Runtime.app_flush := previous_flush;
          Runtime.current_page := previous_page;
          Editor_state.st := previous_editor; Editor_state.field_sigs_opt := previous_fields;
          Settings_state.st := previous_settings;
          done_ ()) 20)) 20)) 20)) 20)
  in
  let threading_elbow_check () =
    let module Projection = Outliner_projection in
    let child = Test_check.block "thread-child" "Child" in
    let parent = {(Test_check.block "thread-parent" "Parent") with Model.block_children = [child]} in
    let page = Test_check.page [parent] in
    let projection = Projection.create ~expanded:(fun ~scope:_ _ -> true)
      ~children_of:(fun b -> b.Model.block_children)
      [{Projection.section_key="thread";repository=None;scope="main";page;is_last=true}] in
    let nested = List.find (function Projection.Block row -> row.ancestors <> [] | _ -> false)
      (Projection.rows projection) in
    let previous_flush = !Runtime.app_flush and chain = ref None in
    let mounted = mount (fun _ -> Lui_elements.scoped (fun context ->
      let scheduler = context.Lui_ui.ui_scheduler in
      let active = Signal.state scheduler ["thread-parent"] in
      chain := Some active;
      let threading = Signal.constant scheduler {Plugin_protocol.threading_enabled=true;
        threading_width=Some 2.; threading_color=Some "red"} in
      Lui_elements.column [Flat_outliner.threading_elbow ~library:false ~threading
        ~active_chain:(Signal.value active) ~source:(Signal.constant scheduler nested)])) in
    let elbows () =
      S.flush mounted;
      List.filter (fun node -> M.string_prop node "background" = Some "red") (nodes mounted) in
    check "A sibling on the thread does not light this child's connector" (elbows () = []);
    Signal.set (Option.get !chain) ["thread-parent"; "thread-child"];
    check "The focused child mounts a connector with the configured width"
      (List.exists (fun node -> Hashtbl.find_opt node.M.props "height" = Some (P.IntValue 2))
         (elbows ()));
    Signal.set (Option.get !chain) [];
    check "Leaving the thread removes the connector" (elbows () = []);
    ignore (Lui_app.dispose mounted.S.app);
    Runtime.app_flush := previous_flush
  in
  let ordinary_reference_count_check done_ =
    threading_elbow_check ();
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush
    and previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
    and previous_settings = !Settings_state.st in
    Editor_state.st := None; Editor_state.field_sigs_opt := None; Settings_state.st := None;
    let block = {(Test_check.block "ordinary-reference-target" "Target") with Model.block_db_id=Some 201} in
    let page = Test_check.page [block] in
    let model = {Model.initial with repo=Some "ordinary-references";route_page=Some page} in
    Runtime.read_model := (fun () -> model);
    let count = ref 1 and failed = ref false and count_reads = ref 0 in
    Runtime.worker := Some {Worker_client.invoke_fn=(fun name args ->
      if name="thread-api/get-render-snapshots" && !failed then
        Js.Promise.make (fun ~resolve:_ ~reject -> reject (Failure "reference count rejected") [@u])
      else Js.Promise.resolve (match name,args with
        | "thread-api/get-block-property-areas", _ -> Fake_worker.empty_property_areas
        | "thread-api/get-render-snapshots",[_;request] ->
            let resources=Option.value (Wire.get request "resources") ~default:Wire.Nil in
            Wire.Map [Wire.kw "slots",Wire.Map (List.map (fun key ->
              let value=match Wire.elems key with
                | [Wire.Keyword "block-ref-count";_] -> incr count_reads; Wire.Int !count
                | [Wire.Keyword "block-ref-counts"; Wire.Array uuids] ->
                    incr count_reads;
                    Wire.Map (List.map (fun uuid -> uuid, Wire.Int !count) uuids)
                | _ -> Wire.Array [] in
              Wire.Array [Wire.kw "resource";key],Wire.Map [Wire.kw "value",value]) (Wire.elems resources))]
        | "thread-api/get-file-content", _ -> Wire.String "{}"
        | _ -> Wire.Nil));on_message=(fun _ _ -> ());
      dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let row_source = ref None in
    let section : Outliner_projection.section = {section_key="ordinary";repository=model.repo;
      scope="main";page;is_last=true} in
    let project ?previous section = Outliner_projection.create ?previous
      ~expanded:(fun ~scope:_ _ -> false) ~children_of:Editor_state.children_of [section] in
    let target projection = List.find (function Outliner_projection.Block row -> row.block == block
      | _ -> false) (Outliner_projection.rows projection) in
    let before = project section in
    let mounted=mount (fun _ -> Lui_elements.scoped (fun context ->
      let ms=Signal.constant context.Lui_ui.ui_scheduler model in
      let state=Outline_viewport_state.ensure context ms in
      let source=Signal.state context.ui_scheduler (target before) in
      row_source := Some source;
      (Flat_outliner.block_row ~setup:(Flat_outliner.reference_rows context) ~state ~library:false
        ~threading:(Signal.constant context.Lui_ui.ui_scheduler
          {Plugin_protocol.threading_enabled=false; threading_width=None; threading_color=None})
        ~active_chain:(Signal.constant context.Lui_ui.ui_scheduler [])
        ~source:(Signal.value source)))) in
    let visible () = S.flush mounted;
      List.exists (fun node -> class_has node "block-refs-count") (nodes mounted) in
    let changed () = Subs_state.run_sync_subs [Wire.Array [Wire.kw "refs";Wire.Uuid "ordinary-reference-target"]] in
    ignore (Js.Global.setTimeout ~f:(fun () ->
      check "Ordinary rows expose their incoming reference count" (visible ());
      let source = Option.get !row_source in
      let reads = !count_reads in
      let inserted = Test_check.block "ordinary-reference-sibling" "New sibling" in
      let next = project ~previous:before {section with
        page = {page with Model.page_blocks = inserted :: page.page_blocks}} |> target in
      check "An unrelated outline splice retains the projected row's identity"
        (next == Signal.get_state source);
      Signal.set source next;
      check "An unrelated outline splice retains the row's loaded reference count" (visible ());
      check "An unrelated outline splice does not fetch the row's reference count" (!count_reads = reads);
      let counter = List.find (fun node -> class_has node "block-refs-count") (nodes mounted) in
      let references_visible () = List.exists (fun node ->
        Hashtbl.find_opt node.M.props "margin-left"=Some (P.IntValue 42)
        && Hashtbl.find_opt node.M.props "border-width"=Some (P.IntValue 1)) (nodes mounted) in
      List.iter (fun expected ->
        S.dispatch mounted (P.PressDetail (counter.M.id,
          {x=0.;y=0.;modifiers=0;button=0;target_class=""}));
        S.press mounted counter.M.id;
        S.flush mounted;
        check "Ordinary count-one clicks expand and re-collapse inline references exactly once"
          (references_visible ()=expected)) [true;false];
      failed:=true;changed ();
      ignore (Js.Global.setTimeout ~f:(fun () ->
        check "A rejected reference-count refresh retains the last successful count" (visible ());
        failed:=false;count:=0;changed ();
        ignore (Js.Global.setTimeout ~f:(fun () ->
          check "Removing the final incoming reference hides its count" (not (visible ()));
          ignore (Lui_app.dispose mounted.S.app);
          Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;Runtime.app_flush:=previous_flush;
          Editor_state.st := previous_editor; Editor_state.field_sigs_opt := previous_fields;
          Settings_state.st := previous_settings;
          done_ ()) 0)) 0)) 0)
  in
  let check_tag_preview mounted =
    let count () =
      S.flush mounted;
      List.length (List.filter (fun n -> M.string_prop n "text" = Some "Atlas") (nodes mounted)) in
    let begin_write () =
      Editor_state.preview_tag ~repo:(Runtime.repo ()) ~uuid:"optimistic-target" ~id:42 ~title:"Atlas" in
    let finish = begin_write () in
    check "The pending tag is visible before the worker replies" (count () = 1);
    let finish_second = begin_write () in
    check "Repeated selection shows a single chip" (count () = 1);
    finish ();
    check "An earlier reply cannot clear a later preview" (count () = 1);
    finish_second ();
    check "Rejected tags leave no preview on the row" (count () = 0)
  in
  let optimistic_reactions_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush
    and previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
    and previous_settings = !Settings_state.st in
    Editor_state.st := None; Editor_state.field_sigs_opt := None; Settings_state.st := None;
    Runtime.read_model := (fun () -> {Model.initial with repo = Some "optimistic-reactions"});
    let persisted = ref false and premature = ref false and source = ref None in
    Runtime.worker := Some {
      Worker_client.invoke_fn = (fun name args -> Js.Promise.resolve (match name,args with
        | "thread-api/get-block-property-areas", _ -> Fake_worker.empty_property_areas
        | "thread-api/get-render-snapshots", [_;request] ->
            let resources = Option.value (Wire.get request "resources") ~default:Wire.Nil in
            Wire.Map [Wire.kw "slots", Wire.Map (List.filter_map (fun key ->
              match Wire.elems key with
              | Wire.Keyword "block-reactions" :: Wire.Uuid "optimistic-target" :: _ ->
                  if not !persisted then premature := true;
                  let value = if not !persisted then Wire.Map [] else Wire.Array [Wire.Map
                    [Wire.kw "emoji-id", Wire.String "grinning"; Wire.kw "count", Wire.Int 1;
                     Wire.kw "reacted-by-me?", Wire.Bool false; Wire.kw "usernames", Wire.Nil]] in
                  Some (Wire.Array [Wire.kw "resource";key], Wire.Map [Wire.kw "value",value])
              | _ -> None) (Wire.elems resources))]
        | _ -> Wire.Nil));
      on_message = (fun _ _ -> ()); dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let block = Test_check.block "optimistic-target" "new block" in
    let mounted = mount (fun _ -> Lui_elements.scoped (fun context ->
      let state = Signal.state context.Lui_ui.ui_scheduler block in
      source := Some state;
      (Tree.block_row_sig ~scope:"optimistic-reactions" ~editable:false
        (Signal.value state)))) in
    ignore (Js.Global.setTimeout ~f:(fun () ->
      check_tag_preview mounted;
      check "Optimistic rows do not read reactions before their worker entity exists" (not !premature);
      persisted := true;
      Runtime.signal_set (Option.get !source) {block with Model.block_db_id = Some 101};
      S.flush mounted;
      ignore (Js.Global.setTimeout ~f:(fun () ->
        S.flush mounted;
        check "Canonical new rows load reactions after insertion is acknowledged"
          (List.exists (fun node -> button_label node = Some "grinning 1") (nodes mounted));
        ignore (Lui_app.dispose mounted.S.app);
        Runtime.worker := previous_worker;
        Runtime.read_model := previous_model;
        Runtime.app_flush := previous_flush;
        Editor_state.st := previous_editor; Editor_state.field_sigs_opt := previous_fields;
        Settings_state.st := previous_settings;
        done_ ()) 0)) 0)
  in
  let reaction_refresh_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush in
    Runtime.read_model := (fun () -> { Model.initial with repo = Some "reaction-refresh" });
    let count = ref 0 and failed = ref false in
    Runtime.worker := Some {
      Worker_client.invoke_fn = (fun name args ->
        if name = "thread-api/get-render-snapshots" && !failed then
          Js.Promise.make (fun ~resolve:_ ~reject -> reject (Failure "reaction read failed") [@u])
        else Js.Promise.resolve (match name, args with
          | "thread-api/get-render-snapshots", [_; request] ->
              let resources = Option.value (Wire.get request "resources") ~default:Wire.Nil in
              Wire.Map [ Wire.kw "slots", Wire.Map (List.map (fun key ->
                let value = if !count = 0 then Wire.Array [] else Wire.Array [Wire.Map
                  [ Wire.kw "emoji-id", Wire.String "grinning";
                    Wire.kw "count", Wire.Int !count;
                    Wire.kw "reacted-by-me?", Wire.Bool true;
                    Wire.kw "usernames", Wire.Nil ]] in
                Wire.Array [Wire.kw "resource"; key], Wire.Map [Wire.kw "value", value])
                (Wire.elems resources)) ]
          | "thread-api/apply-outliner-ops", _ ->
              count := 1;
              Wire.Map [Wire.kw "result", Wire.Nil]
          | _ -> Wire.Nil));
      on_message = (fun _ _ -> ()); dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
    let mounted = mount (fun _ -> Comments_view.reactions_el "reaction-target") in
    let has_count n = S.flush mounted;
      List.exists (fun node -> button_label node = Some ("grinning " ^ string_of_int n)) (nodes mounted) in
    let changed () = Subs_state.run_sync_subs
      [Wire.Array [Wire.kw "reactions"; Wire.Uuid "reaction-target"]] in
    ignore (Js.Global.setTimeout ~f:(fun () ->
      check "A block without reactions has no reaction badge" (not (has_count 1));
      Comments_view.toggle_reaction "reaction-target" "grinning";
      ignore (Js.Global.setTimeout ~f:(fun () ->
        check "A local reaction appears without navigating away" (has_count 1);
        failed := true;
        changed ();
        ignore (Js.Global.setTimeout ~f:(fun () ->
          check "A failed reaction refresh retains the successful badge" (has_count 1);
          failed := false;
          count := 0;
          changed ();
          ignore (Js.Global.setTimeout ~f:(fun () ->
            check "A remote reaction removal clears the badge without navigation" (not (has_count 1));
            ignore (Lui_app.dispose mounted.S.app);
            Runtime.worker := previous_worker;
            Runtime.read_model := previous_model;
            Runtime.app_flush := previous_flush;
            done_ ()) 0)) 0)) 0)) 0)
  in
  let graph_delete_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_send = !Runtime.app_send and previous_changed = !Graphs_ops.on_repos_changed
    and metadata = Graphs_meta.read () in
    let first = "logseq_db_Delete fixture" and last = "logseq_db_Last fixture" in
    let state = ref { Model.initial with repos = [first;last] } in
    let mode = ref `Pending and requests = ref [] and unlink_done = ref None in
    let rimraf_calls = ref [] in
    let window = Stub_dom.window () in
    let previous_thread : Js.Json.t = Stub_dom.get_field window "workerThread" in
    let previous_revoke : Js.Json.t = Stub_dom.get_field Stub_dom.global "revokeObjectURL" in
    let worker_thread = Js.Json.object_ (Js.Dict.empty ()) in
    Stub_dom.set_field worker_thread "rimraf" (fun (path : string) ->
      rimraf_calls := !rimraf_calls @ [path];
      Js.Promise.resolve ());
    Stub_dom.set_field window "workerThread" worker_thread;
    Stub_dom.set_field Stub_dom.global "revokeObjectURL" (fun (_ : string) -> ());
    let asset_key = Asset_store.cache_key first "delayed-asset.png" in
    let other_asset_key = Asset_store.cache_key last "delayed-asset.png" in
    let previous_asset_url = Hashtbl.find_opt Asset_store.url_cache asset_key in
    let previous_other_asset_url = Hashtbl.find_opt Asset_store.url_cache other_asset_key in
    let restore_cache_key key original =
      match original with
      | Some url -> Hashtbl.replace Asset_store.url_cache key url
      | None -> Hashtbl.remove Asset_store.url_cache key
    in
    Runtime.read_model := (fun () -> !state);
    Runtime.app_send := (fun action -> state := Update.update !state action; true);
    Graphs_ops.on_repos_changed := (fun () -> ());
    List.iter (fun repo -> Graphs_meta.remember_uuid repo repo) [first;last];
    Runtime.worker := Some { Worker_client.invoke_fn = (fun name args ->
      requests := (name,args) :: !requests;
      match !mode with
      | `Pending -> Js.Promise.make (fun ~resolve ~reject:_ -> unlink_done := Some resolve)
      | `Success -> Js.Promise.resolve Wire.Nil
      | `Error -> Js.Promise.resolve (Wire.Tagged ("error", Wire.String "locked"))
      | `Reject -> Js.Promise.make (fun ~resolve:_ ~reject -> reject (Failure "locked") [@u])
      | `Redirect_reject ->
          if name = "thread-api/create-or-open-db" then
            Js.Promise.make (fun ~resolve:_ ~reject -> reject (Failure "open failed") [@u])
          else Js.Promise.resolve Wire.Nil);
      on_message = (fun _ _ -> ()); dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
    let success_text name =
      List.exists (fun (toast : Model.toast) -> toast.toast_text = I18n.removed name) (!state).toasts in
    let redirect_success_text name next =
      List.exists
        (fun (toast : Model.toast) -> toast.toast_text = I18n.removed_redirecting name next)
        (!state).toasts in
    let delete_error_visible () =
      List.exists
        (fun (toast : Model.toast) ->
          toast.toast_text = I18n.t "graph/delete-local-error" && toast.toast_kind = "error")
        (!state).toasts in
    let open Promise_ext in
    let wait_ms ms =
      Js.Promise.make (fun ~resolve ~reject:_ ->
        ignore (Js.Global.setTimeout ~f:(fun () ->
          let value = () in
          resolve value [@u]) ms))
    in
    let rec wait_until remaining predicate =
      if predicate () || remaining = 0 then Js.Promise.resolve ()
      else
        let* () = wait_ms 10 in
        wait_until (remaining - 1) predicate
    in
    ignore (
      let deletion = Graphs_ops.delete_graph first in
      let* () = Js.Promise.resolve () in
      check "Pending graph deletion retains its row and metadata until storage completes"
        (!requests = ["thread-api/unsafe-unlink-db",
          [Wire.String first; Wire.Map [Wire.kw "broadcast?", Wire.Bool true]]]
         && (!state).repos = [first;last] && Graphs_meta.uuid_of first = Some first
         && (!state).toasts = []);
      (Option.get !unlink_done) Wire.Nil [@u];
      let* () = deletion in
      check "Graph deletion sends the internal repo to storage but displays its name"
        (!requests = ["thread-api/unsafe-unlink-db",
          [Wire.String first; Wire.Map [Wire.kw "broadcast?", Wire.Bool true]]]
         && (!state).repos = [last] && success_text "Delete fixture"
         && Graphs_meta.uuid_of first = None);
      check "Only the worker may remove assets during graph deletion" (!rimraf_calls = []);
      rimraf_calls := [];
      let rec failures = function
        | [] -> Js.Promise.resolve ()
        | failure :: rest ->
            mode := failure;
            state := { !state with toasts = [] };
            let* () = Graphs_ops.delete_graph last in
            check "Failed graph deletion restores membership and retains metadata"
              ((!state).repos = [last] && Graphs_meta.uuid_of last = Some last
               && not (success_text "Last fixture"));
            check "Failed graph deletion reports failure" (delete_error_visible ());
            check "Failed graph deletion never removes graph assets" (!rimraf_calls = []);
            failures rest
      in
      let* () = failures [`Error;`Reject] in
      mode := `Success;
      let* () = Graphs_ops.delete_graph last in
      check "Deleting the final listed graph leaves an empty list and uses its display name"
        ((!state).repos = [] && success_text "Last fixture" && Graphs_meta.uuid_of last = None);
      Graphs_meta.remember_uuid last last;
      state := { !state with repos = [last; first]; repo = Some last; toasts = [] };
      mode := `Redirect_reject;
      let* () = Graphs_ops.delete_graph last in
      check "A redirect failure does not misreport successful deletion"
        ((!state).repos = [first]
         && redirect_success_text "Last fixture" "Delete fixture"
         && not (delete_error_visible ()));
      rimraf_calls := [];
      Graphs_meta.remember_uuid first first;
      state := { !state with repos = [first]; repo = None; toasts = [] };
      let media_key = Asset_store.cache_key first "delayed-asset.mp4" in
      let other_media_key = Asset_store.cache_key (first ^ "|other") "delayed-asset.mp4" in
      let media = Signal.state (Signal.scheduler ()) "blob:media" in
      Hashtbl.replace Asset_store.media_signals media_key media;
      Hashtbl.replace Asset_store.media_signals other_media_key media;
      Hashtbl.replace Asset_store.url_cache asset_key "blob:deleted-graph";
      Hashtbl.replace Asset_store.url_cache other_asset_key "blob:other-graph";
      Worker_events.dispatch "local-graph-gone"
        (Wire.Map [ Wire.kw "repo", Wire.String first ]);
      let* () = wait_until 50 (fun () -> Graphs_meta.uuid_of first = None) in
      check "A stale local-graph-gone notification invalidates only that graph's object URLs"
        (Hashtbl.find_opt Asset_store.url_cache asset_key = None
         && Hashtbl.find_opt Asset_store.url_cache other_asset_key = Some "blob:other-graph");
      check "Deleting a graph evicts media signals without touching a similarly named graph"
        (not (Hashtbl.mem Asset_store.media_signals media_key)
         && Hashtbl.mem Asset_store.media_signals other_media_key);
      Hashtbl.remove Asset_store.media_signals other_media_key;
      check "A stale local-graph-gone notification never removes recreated graph assets"
        (!rimraf_calls = []);
      Stub_dom.set_field window "workerThread" previous_thread;
      Stub_dom.set_field Stub_dom.global "revokeObjectURL" previous_revoke;
      restore_cache_key asset_key previous_asset_url;
      restore_cache_key other_asset_key previous_other_asset_url;
      Runtime.worker := previous_worker;
      Runtime.read_model := previous_model;
      Runtime.app_send := previous_send;
      Graphs_ops.on_repos_changed := previous_changed;
      Graphs_meta.write metadata;
      done_ ();
      Js.Promise.resolve ())
  in
  let missing_reference_view_check done_ =
    let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model
    and previous_flush= !Runtime.app_flush in
    Runtime.read_model:=(fun () -> {Model.initial with repo=Some "missing-reference-view"});
    let rec next = function
      | [] -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
          Runtime.app_flush:=previous_flush;done_ ()
      | count::rest ->
          let stored=ref None and source_op=ref None and history_source=ref None in
          ignore (Fake_worker.install (fun name args -> match name,args with
            | "thread-api/get-render-snapshots",[_;request] ->
                let resources=Option.value (Wire.get request "resources") ~default:Wire.Nil in
                Wire.Map [Wire.kw "slots",Wire.Map (List.map (fun key ->
                  let value=match key with
                    | Wire.Array [Wire.Keyword "block-ref-count";_] ->
                        (match count with Some n -> Wire.Int n | None -> Wire.Nil)
                    | Wire.Array [Wire.Keyword "page-identity";_] -> Wire.Uuid "views-page"
                    | Wire.Array [Wire.Keyword "views";_;_] ->
                        Wire.Array (match !stored with None -> [] | Some block ->
                          [Option.get (Wire.get block "block/uuid")])
                    | Wire.Array (Wire.Keyword "view-data"::_) -> Wire.Map
                        [Wire.kw "count",Wire.Int 0;Wire.kw "partition",Wire.kw "grouped";
                         Wire.kw "groups",Wire.Array []]
                    | _ -> Wire.Nil in
                  Wire.Array [Wire.kw "resource";key],Wire.Map [Wire.kw "value",value])
                  (Wire.elems resources))]
            | "thread-api/get-blocks",[_;Wire.Array requests] ->
                Wire.Array (List.map (fun request ->
                  let id=Option.get (Wire.get request "id") in
                  let block=if id=Wire.Uuid "views-page" then
                      Wire.Map [Wire.kw "block/uuid",id;Wire.kw "block/children",Wire.Array []]
                    else Option.value !stored ~default:Wire.Nil in
                  Wire.Map [Wire.kw "id",id;Wire.kw "block",block]) requests)
            | "thread-api/apply-outliner-ops",[_;Wire.Array ops;tx_opts] ->
                history_source:=Wire.get tx_opts "source-outliner-op";
                List.iter (function
                  | Wire.Array [Wire.Keyword "insert-blocks";
                      Wire.Array [Wire.List [block];_;opts]] ->
                      stored:=Some block;source_op:=Wire.get opts "outliner-op"
                  | _ -> ()) ops;
                Wire.Map [Wire.kw "result",Wire.Nil]
            | _ -> Wire.Nil));
          let instance=ref None in
          let mounted=mount (fun _ -> Lui_elements.scoped (fun context ->
            instance:=Some (Views_state.make ~sched:context.Lui_ui.ui_scheduler
              ~kind:Views_state.KLinkedRefs ~feature:"linked-references" ~owner:(Wire.Uuid "owner"));
            (Lui_elements.column []))) in
          let inst=Option.get !instance in
          Views_view.ensure_default_view inst;
          ignore (Js.Global.setTimeout ~f:(fun () ->
            let state=Views_state.get inst in
            check "Missing linked-reference views are created only after a positive count, never on failure"
              (match count with
               | Some 0 -> !stored=None && not state.loading && state.view_error=None
                   && state.data=Views_wire.VGroupedList []
               | Some _ -> Option.is_some !stored && !source_op=Some (Wire.kw "create-view")
                   && state.views<>[] && state.view_error=None
               | None -> !stored=None && Option.is_some state.view_error);
            check "Automatic reference views carry the worker's non-undoable source marker"
              (!history_source=(if !stored=None then None else Some (Wire.kw "create-view")));
            ignore (Lui_app.dispose mounted.S.app);next rest) 0)
    in next [Some 0;Some 1;None]
  in
  let node_picker_lifetime_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_overlays = !Properties_state.view_overlays_state
    and previous_flush = !Runtime.app_flush in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "node-lifetime-fixture"});
    let entity id title = Wire.Map [Wire.kw "db/id",Wire.Int id;
      Wire.kw "block/uuid",Wire.Uuid ("node-" ^ string_of_int id);
      Wire.kw "block/title",Wire.String title] in
    let page = Wire.Map [Wire.kw "db/id",Wire.Int 4;
      Wire.kw "db/ident",Wire.kw "logseq.class/Page";Wire.kw "block/title",Wire.String "Page"] in
    let audit = entity 80 "Audit Target" and card = entity 81 "Card" in
    let rec next = function
      | [] ->
          Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
          Properties_state.view_overlays_state:=previous_overlays;
          Runtime.app_flush:=previous_flush;done_ ()
      | (table_view, ident, metadata, initial, closes)::rest ->
          Properties_state.view_overlays_state:=None;
          let chosen = ref initial and created = ref [] in
          let prop = Wire.Map [Wire.kw "db/id",Wire.Int 100;
            Wire.kw "db/ident",Wire.kw ident;
            Wire.kw "logseq.property/type",Wire.kw (if ident="block/tags" then "class" else if ident="block/alias" then "page" else "node");
            Wire.kw "db/cardinality",Wire.kw "db.cardinality/many"] in
          ignore (Fake_worker.install (fun name args -> match name with
            | "thread-api/entity" ->
                (match List.nth_opt args 1 with
                 | Some (Wire.List [Wire.Keyword "db/ident";Wire.Keyword "block/tags"]) -> prop
                 | _ -> Wire.Map [Wire.kw ident,Wire.Set (List.map (fun id -> Wire.Int id) !chosen)])
            | "thread-api/get-property-node-selector-data" -> Wire.Map
                [Wire.kw "all-classes",Wire.Array [page;audit;card];
                 Wire.kw "block",Wire.Map [Wire.kw ident, Wire.Set (List.map (fun id -> Wire.Int id) !chosen)];
                 Wire.kw "initial-choices",Wire.Array [page;audit;card];
                 Wire.kw "class-options",Wire.Array [audit;card]]
            | "thread-api/get-case-page" -> entity 82 "New Alias"
            | "thread-api/apply-outliner-ops" ->
                (match List.nth_opt args 1 with
                 | Some (Wire.Array ops) -> List.iter (function
                     | Wire.Array [Wire.Keyword "create-page";Wire.Array [Wire.String title;opts]] ->
                         created := [title];
                         check "New aliases create ordinary pages rather than classes"
                           (Wire.get opts "class?"=Some (Wire.Bool false))
                     | Wire.Array [Wire.Keyword "batch-set-property";
                         Wire.Array [Wire.List [Wire.Uuid "node-owner"];Wire.Keyword key;Wire.Int id;
                           Wire.Map [(Wire.Keyword "entity-id?",Wire.Bool true)]]] when key=ident ->
                         chosen:=id::List.filter ((<>) id) !chosen
                     | Wire.Array [Wire.Keyword "delete-property-value";
                         Wire.Array [_;Wire.Keyword key;Wire.Int id]] when key=ident ->
                         chosen:=List.filter ((<>) id) !chosen
                     | Wire.Array [Wire.Keyword "batch-set-property";
                         Wire.Array [Wire.List [Wire.Uuid "node-owner"];Wire.Keyword "block/alias";
                           Wire.Int id;Wire.Map []]] when ident="block/alias" -> chosen:=[id]
                     | _ -> ()) ops
                 | _ -> ());
                Wire.Map [Wire.kw "result",if !created=[] then Wire.Nil
                  else Wire.Array [Wire.Nil;Wire.Uuid "node-82"]]
            | _ -> Wire.Nil));
          let ctx : Properties_value.ctx = {owner_key="node-lifetime";block_uuid="node-owner";
            navigation_owner=Property_navigation.owner ~scope:"main" ~container:"node-owner";
            block_id=Some 196;refresh=ignore;is_page=false;class_schema=false} in
          let values = Wire.Array (List.filter (fun entity ->
            List.mem (Option.get (Properties_data.entity_id_of entity)) initial) [page;audit;card]) in
          let row = Wire.Map [Wire.kw "property-id",Wire.kw ident;
            Wire.kw "value",values;Wire.kw "property",prop] in
          let owner = ref ctx.owner_key in
          let picker = mount (fun _ -> Lui_elements.scoped (fun context ->
            let cell = if not table_view then
              Properties_value.node_view ~positioned:false ~register_control:false ctx row
            else
              let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
                ~kind:Views_state.KAllPages ~feature:"node-lifetime-fixture" ~owner:Wire.Nil in
              owner:="view-" ^ string_of_int inst.Views_state.id;
              let column={(Views_table.tags_column ()) with Views_state.c_id=ident;
                c_prop=(if metadata then Some prop else None)} in
              let blk=Wire.Map [Wire.kw ident,values] in
              let item = Signal.constant context.Lui_ui.ui_scheduler (ctx.block_uuid, blk) in
              Views_table.item_cell ~reuse:false ~group_key:None inst item column in
            (Lui_elements.column [cell;Properties_view.overlays]))) in
          if table_view && ident="block/tags" then
            check "Table Tags hide the implicit Page chip without changing stored references"
              (not (List.exists (fun n -> List.mem (button_label n) [Some "Page";Some "#Page"])
                (nodes picker)) && !chosen=initial);
          let id = "property-node-" ^ !owner ^ "-node-owner-" ^ ident in
          let control_id=id ^ "-picker" in
          let trigger = List.find_opt (fun n -> M.string_prop n "accessibility-identifier"=Some control_id)
            (nodes picker) in
          match trigger with
          | None ->
              check "Populated table node cells expose an editable picker" false;
              ignore (Lui_app.dispose picker.S.app);next rest
          | Some trigger ->
          if List.mem 81 initial then begin
            let chip=List.find (fun n -> (n.M.kind="button" || n.M.kind="link")
              && List.mem (button_label n) [Some "Card";Some "#Card"]) (nodes picker) in
            let previous_hash = Ui_services.nav_hash () in
            let nav_user_initiated = !Subs_state.nav_user_initiated in
            let destination = Fun.protect
                ~finally:(fun () ->
                  Ui_services.nav_set_hash previous_hash;
                  Subs_state.nav_user_initiated := nav_user_initiated)
                (fun () ->
                  S.press picker chip.M.id;
                  Ui_services.nav_hash ()) in
            check "A populated table node chip navigates without editing or opening a picker"
              (destination = Runtime.nav_hash "#/page/node-81"
               && !chosen=initial && not (Properties_state.view_overlay_open ()))
          end;
          let document = !(Stub_dom.document_ref) in
          let lookup : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
          let anchor = Stub_dom.make_element "button" in
          let set : string -> string -> unit = Stub_dom.get_field anchor "setAttribute" in
          set "id" id;
          Stub_dom.set_field document "getElementById" (fun key -> if key=id then anchor else lookup key);
          S.press picker trigger.M.id;
          Stub_dom.set_field document "getElementById" lookup;
          let toggle title checked =
            let option = List.find (fun n -> n.M.kind="checkbox"
              && M.string_prop n "accessibility-label"=Some title) (nodes picker) in
            S.toggle picker option.M.id checked in
          ignore (Js.Global.setTimeout ~f:(fun () ->
            if ident="block/alias" then begin
              let input=List.find (fun n -> n.M.kind="text-field") (nodes picker) in
              S.text_changed picker input.M.id "New Alias";
              ignore (Js.Global.setTimeout ~f:(fun () ->
                check "Alias search exposes a new option for a missing page"
                  (List.exists (fun n -> M.string_prop n "accessibility-label"=
                    Some (I18n.t1 "select/new-option" "New Alias")) (nodes picker));
                S.submit picker input.M.id;
                ignore (Js.Global.setTimeout ~f:(fun () ->
                check "Choosing a new alias creates its page and stores its entity reference"
                  (!created=["New Alias"] && !chosen=[82]);
                Properties_state.close_all_view_overlays ();
                ignore (Lui_app.dispose picker.S.app);
                let previous_dialog = !Properties_dialog.current in
                let d : Properties_dialog.dlg_state =
                  {d_target={uuid="node-owner";uuids=[];db_id=Some 79;is_tag=false;title=""};
                   d_remove=false;d_placement=Properties_dialog.Centered;
                   d_phase=Properties_dialog.Value_edit prop;d_phase_sig=None;
                   d_flush_time=(fun () -> ())} in
                chosen:=[];created:=[];
                Properties_dialog.current:=Some d;
                let dialog=mount (fun _ -> Properties_dialog.value_edit_view d prop) in
                ignore (Js.Global.setTimeout ~f:(fun () ->
                  let input=List.find (fun n -> n.M.kind="text-field") (nodes dialog) in
                  S.text_changed dialog input.M.id "Dialog Alias";
                  S.submit dialog input.M.id;
                  ignore (Js.Global.setTimeout ~f:(fun () ->
                    check "The Set property Alias picker also creates and stores a new page"
                      (!created=["Dialog Alias"] && !chosen=[82]);
                    ignore (Lui_app.dispose dialog.S.app);
                    Properties_dialog.current:=previous_dialog;
                    next rest) 0)) 0)) 0)) 0)
            end else begin
            check "Reopening a table node picker preserves and checks its existing values"
              (!chosen=initial && List.for_all (fun (title,id) ->
                List.exists (fun n -> n.M.kind="checkbox"
                  && M.string_prop n "accessibility-label"=Some title
                  && Hashtbl.find_opt n.M.props "checked"=Some (P.BoolValue (List.mem id initial)))
                  (nodes picker)) ["Page",4;"Card",81]);
            toggle "Audit Target" true;
            ignore (Js.Global.setTimeout ~f:(fun () ->
              check "A many-node add updates values and retains its popup"
                (List.sort compare !chosen=List.sort compare (80::initial)
                 && Properties_state.view_overlay_open ());
              toggle "Audit Target" false;
              ignore (Js.Global.setTimeout ~f:(fun () ->
                check "Table removal dismissal uses the opening raw value count, not the live count"
                  (List.sort compare !chosen=List.sort compare initial
                   && Properties_state.view_overlay_open ()=not closes);
                let finish () =
                  Properties_state.close_all_view_overlays ();
                  ignore (Lui_app.dispose picker.S.app);next rest in
                if table_view && initial=[4;81] then begin
                  toggle "Card" false;
                  ignore (Js.Global.setTimeout ~f:(fun () ->
                    check "An initially plural table value does not close merely because its last visible tag is removed"
                      (!chosen=[4] && Properties_state.view_overlay_open ());
                    finish ()) 0)
                end else finish ()) 0)) 0) end) 0)
    in
    next [true,"block/tags",false,[4],true;true,"block/tags",false,[],true;
      true,"block/tags",false,[4;81],false;false,"block/tags",false,[4],false;
      true,"block/tags",true,[4;81],false;true,"fixture/nodes",true,[4;81],false;
      false,"fixture/nodes",true,[4;81],false;false,"fixture/nodes",true,[],false;
      false,"block/alias",true,[],false]
  in
  let numeric_choices_menu_check done_ =
    let previous_worker = !Runtime.worker in
    let choices = Wire.Array (List.map (fun (id, value) -> Wire.Map
      [Wire.kw "db/id",Wire.Int id;Wire.kw "block/uuid",Wire.Uuid ("closed-" ^ string_of_int id);
       Wire.kw "logseq.property/value",value]) [80,Wire.Int 19;81,Wire.Float 21.]) in
    ignore (Fake_worker.install (fun name _ -> match name with
      | "thread-api/get-property-closed-values" -> choices
      | _ -> Wire.Nil));
    let row = Wire.Map [Wire.kw "property-id",Wire.kw "fixture/number";
      Wire.kw "property",Wire.Map [Wire.kw "db/ident",Wire.kw "fixture/number";
        Wire.kw "logseq.property/type",Wire.kw "number"]] in
    let menu = mount (fun _ ->
      Properties_menu.menu_view ~owner_uuid:"property-owner" ~owner_id:(Some 79)
        ~owner_is_tag:false ~owner_title:"" ~refresh:(fun () -> ())
        ~close:(fun () -> ()) row) in
    let choices_row = List.find (fun n ->
      M.string_prop n "accessibility-label" = Some (I18n.t "property/available-choices"))
      (nodes menu) in
    S.press menu choices_row.M.id;
    ignore (Js.Global.setTimeout ~f:(fun () ->
      List.iter (fun title ->
        check ("Available choices renders the saved numeric label " ^ title)
          (List.exists (fun n -> M.string_prop n "text"=Some title) (nodes menu))) ["19";"21"];
      let add_choice = List.find (fun n ->
        n.M.kind = "menu-item" && M.string_prop n "text" = Some (I18n.t "property/add-choice"))
        (nodes menu) in
      S.press menu add_choice.M.id;
      ignore (Js.Global.setTimeout ~f:(fun () ->
        check "Add choice opens a form without replacing the root menu or choices list"
          (List.length (List.filter (fun n -> n.M.kind = "popover") (nodes menu)) = 3
           && List.exists (fun n -> n.M.kind = "text-field") (nodes menu)
           && List.exists (fun n -> n.M.id = add_choice.M.id) (nodes menu));
        ignore (Lui_app.dispose menu.S.app);
        Runtime.worker:=previous_worker;
        done_ ()) 0)) 0)
  in
  let node_picker_pagination_check done_ =
    let chosen = ref [] and loads = ref 0 in
    let row index =
      let key = string_of_int index in
      Properties_select.item ~key key (fun () -> chosen := index :: !chosen) in
    let first = List.init 20 row in
    let picker = mount (fun _ -> Properties_select.view ~placeholder:"Search"
      ~presentation:Properties_select.Node_picker ~multiple_choices:true
      ~clear_input_on_choice:true
      ~on_load_more:(fun _ ->
        incr loads;
        Js.Promise.resolve (List.rev first @ List.init 80 (fun i -> row (20 + i))))
      first) in
    let input = List.find (fun n -> n.M.kind="text-field") (nodes picker) in
    for _ = 1 to 19 do S.dispatch picker (P.NavigateNext input.M.id) done;
    ignore (Js.Global.setTimeout ~f:(fun () ->
      S.flush picker;
      S.submit picker input.M.id;
      S.dispatch picker (P.NavigateNext input.M.id);
      S.submit picker input.M.id;
      check "Loading more nodes preserves the active result and lets Enter choose the next page"
        (!loads = 1 && !chosen = [20;19]);
      ignore (Lui_app.dispose picker.S.app);
      done_ ()) 0)
  in
  let property_picker_check done_ =
    List.iter (fun (value, title) ->
      eqs "Closed property content uses its typed value when untitled" title
        (Properties_data.ref_title value))
      [Wire.Map [Wire.kw "logseq.property/value",Wire.Int 19],"19";
       Wire.Map [Wire.kw "logseq.property/value",Wire.Float 21.],"21";
       Wire.Map [Wire.kw "logseq.property/value",Wire.Bool false],"false";
       Wire.Map [Wire.kw "block/title",Wire.String "Titled";
         Wire.kw "logseq.property/value",Wire.Int 19],"Titled";
       Wire.Map [Wire.kw "block/name",Wire.String "named"],"named";
       Wire.Map [],"";Wire.Nil,""];
    eqs "Closed numeric choices retain typed labels for user-defined idents" "19"
      (Properties_data.ref_title (Wire.Map
        [Wire.kw "db/ident",Wire.kw "fixture/number";
         Wire.kw "logseq.property/value",Wire.Int 19]));
    eqs "Closed built-in choices retain localized labels over typed fallback content"
      (I18n.t "property.status/todo")
      (Properties_data.ref_title (Wire.Map
        [Wire.kw "db/ident",Wire.kw "logseq.property/status.todo";
         Wire.kw "logseq.property/value",Wire.Int 19]));
    let items =
      List.map
        (fun (key, title) -> Properties_select.item ~key title (fun () -> ()))
        [ "entity-83", "Gamma"; "entity-81", "Alpha"; "entity-82", "Beta" ]
    in
    let visible ?(filter = "") ?(selected_keys = []) () =
      Properties_select.visible_items_with_selection ~multiple_choices:true ~selected_keys
        ~items ~filter ~searched:None ~new_option:None ~new_case_sensitive:false ()
    in
    let item_keys items = List.filter_map (fun item -> item.Properties_select.it_key) items in
    let initial = visible () in
    check "Selecting a many-value option does not reorder the unfiltered choices"
      (item_keys initial = item_keys (visible ~selected_keys:[ "entity-81" ] ()));
    let searched = visible ~filter:"a" () in
    let selected_searched = visible ~filter:"a" ~selected_keys:[ "entity-81" ] () in
    let selected, unselected =
      List.partition
        (fun item -> item.Properties_select.it_key = Some "entity-81") searched
    in
    check "A selected matching many-value choice leads the fuzzy results"
      (item_keys selected_searched = item_keys (selected @ unselected));
    let stable_searched =
      Properties_select.visible_items_with_selection ~multiple_choices:true
        ~stable_selection:true ~selected_keys:[ "entity-81" ]
        ~items ~filter:"a" ~searched:None ~new_option:None ~new_case_sensitive:false ()
    in
    check "Stable selection keeps the fuzzy result rank while checking choices"
      (item_keys stable_searched = item_keys searched);
    let toggle_count = ref 0 and selected_signal = ref None in
    let previous_flush = !Runtime.app_flush in
    let selector = mount (fun _ -> Lui_elements.scoped (fun context ->
      let selected = Signal.state context.Lui_ui.ui_scheduler [] in
      selected_signal := Some selected;
      let choose () =
        incr toggle_count;
        let current = Runtime.signal_get selected in
        Runtime.signal_set selected
          (if List.mem "entity-91" current then [] else ["entity-91"])
      in
      (Properties_select.view ~placeholder:"Search" ~multiple_choices:true
        ~clear_input_on_choice:true
        ~selected_keys:(Signal.value selected)
        [Properties_select.item ~key:"entity-91" "Alpha" choose])))
    in
    let input () = List.find (fun node -> node.M.kind = "text-field") (nodes selector) in
    let original_input = (input ()).M.id in
    S.text_changed selector original_input "a";
    S.flush selector;
    let option () = List.find_opt (fun node -> node.M.kind = "checkbox"
      && M.string_prop node "accessibility-label" = Some "Alpha") (nodes selector) in
    let checked = function
      | Some node -> Hashtbl.find_opt node.M.props "checked" = Some (P.BoolValue true)
      | None -> false
    in
    let selected () = Runtime.signal_get (Option.get !selected_signal) in
    check "A many-value property option has reactive checkbox semantics"
      (Option.is_some (option ()) && not (checked (option ())));
    Option.iter (fun node -> S.toggle selector node.M.id true)
      (option ());
    S.flush selector;
    check "A checkbox selection toggles once and clears the search query"
      (!toggle_count = 1 && selected () = ["entity-91"]
       && (input ()).M.id = original_input
       && M.string_prop (input ()) "text" = Some ""
       && checked (option ()));
    S.submit selector original_input;
    S.flush selector;
    check "Enter toggles the active many-value choice once and clears search"
      (!toggle_count = 2 && selected () = []
       && (input ()).M.id = original_input
       && M.string_prop (input ()) "text" = Some ""
       && not (checked (option ())));
    ignore (Lui_app.dispose selector.S.app);
    Runtime.app_flush := previous_flush;
    List.iter (fun (presentation, multiple_choices, query, index, enter) ->
      let chosen = ref [] in
      let selector = mount (fun _ -> Properties_select.view ~placeholder:"Search"
        ~presentation ~multiple_choices ~clear_input_on_choice:true
        (List.map (fun (key, title) -> Properties_select.item ~key title
          (fun () -> chosen:=key::!chosen))
          ["page","Page";"audit","Audit Target";"card","Card"])) in
      let input () = List.find (fun n -> n.M.kind="text-field") (nodes selector) in
      let original_input = (input ()).M.id in
      S.text_changed selector original_input query;
      for _ = 1 to index do
        S.dispatch selector (P.NavigateNext original_input)
      done;
      let list = List.find (fun n -> n.M.kind="list") (nodes selector) in
      let picked = Option.get (M.string_prop list "scroll-target") in
      let title = List.assoc picked ["page","Page";"audit","Audit Target";"card","Card"] in
      let option = List.find (fun n ->
        if multiple_choices then
          n.M.kind = "checkbox" && M.string_prop n "accessibility-label" = Some title
        else n.M.kind = "list-item" && button_label n = Some title) (nodes selector) in
      let highlight_row =
        if multiple_choices then begin
          let parent n = Hashtbl.find selector.S.tree.M.nodes (Option.get n.M.parent) in
          let row = parent (parent option) in
          check "The highlighted row insets the checkbox and label from both edges"
            (row.M.kind = "list-item"
             && Hashtbl.find_opt row.M.props "padding-horizontal" = Some (P.IntValue 8));
          row
        end else option in
      S.dispatch selector (P.PointerEnter highlight_row.M.id);
      if enter then S.submit selector original_input
      else if multiple_choices then S.toggle selector option.M.id true
      else S.press selector option.M.id;
      let expected = if presentation=Properties_select.Node_picker && multiple_choices
        then List.nth ["page";"audit";"card"] index else "page" in
      let list = List.find (fun n -> n.M.kind="list") (nodes selector) in
      check "Choice clears the query while only many-node pickers retain the numeric active index"
        (!chosen=[picked] && (input ()).M.id=original_input
         && M.string_prop (input ()) "text"=Some ""
         && M.string_prop list "scroll-target"=Some expected);
      S.submit selector original_input;
      check "Repeated Enter chooses the active index in the restored unfiltered results"
        (!chosen=[expected;picked]);
      ignore (Lui_app.dispose selector.S.app))
      [Properties_select.Node_picker,true,"",1,false;
       Properties_select.Node_picker,true,"",1,true;
       Properties_select.Node_picker,true,"Audit",0,false;
       Properties_select.Node_picker,true,"Audit",0,true;
       Properties_select.Node_picker,true,"a",1,false;
       Properties_select.Node_picker,true,"a",1,true;
       Properties_select.Standard,true,"",1,false;
       Properties_select.Standard,true,"",1,true;
       Properties_select.Node_picker,false,"",1,false;
       Properties_select.Node_picker,false,"",1,true];
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model in
    let previous_dialog = !Properties_dialog.current in
    let previous_dialog_sig = !Properties_dialog.current_sig in
    let previous_overlays = !Properties_state.view_overlays_state in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "property-picker-fixture"});
    let rec next = function
      | [] ->
          Properties_dialog.current := previous_dialog;
          Properties_dialog.current_sig := previous_dialog_sig;
          Properties_state.view_overlays_state := previous_overlays;
          Runtime.worker := previous_worker;
          Runtime.read_model := previous_model;
          node_picker_pagination_check (fun () -> numeric_choices_menu_check done_)
      | (ty, many, closed, in_panel) :: rest ->
          let ident = "fixture/" ^ ty in
          let chosen = ref [80] in
          let first_title, second_title =
            if ty="number" && closed then "19","21" else "First","Second" in
          let choice id title = Wire.Map ([Wire.kw "db/id",Wire.Int id;
            Wire.kw "block/uuid",Wire.Uuid ("value-" ^ string_of_int id)]
            @ (if ty="number" && closed then
              [Wire.kw "logseq.property/value",if id=80 then Wire.Int 19 else Wire.Float 21.]
            else [Wire.kw "block/title",Wire.String title])) in
          let first = choice 80 "First" and second = choice 81 "Second" in
          ignore (Fake_worker.install (fun name args -> match name with
            | "thread-api/get-property-values" -> Wire.Array (List.map (fun value ->
                Wire.Map [Wire.kw "value",value; Wire.kw "label",Wire.String (Properties_data.ref_title value)])
                [first;second])
            | "thread-api/entity" -> Wire.Map [Wire.kw ident,Wire.Set (List.map (fun id -> Wire.Int id) !chosen)]
            | "thread-api/apply-outliner-ops" ->
                (match List.nth_opt args 1 with
                 | Some (Wire.Array ops) -> List.iter (function
                     | Wire.Array [Wire.Keyword "batch-set-property";
                         Wire.Array [_;Wire.Keyword key;Wire.Int id;_]]
                     | Wire.Array [Wire.Keyword "set-block-property";
                         Wire.Array [_;Wire.Keyword key;Wire.Int id]] when key=ident ->
                         chosen := if many && ty="number" && id=23 then 82 :: !chosen
                           else if many then id :: List.filter ((<>) id) !chosen else [id]
                     | Wire.Array [Wire.Keyword "delete-property-value";
                         Wire.Array [_;Wire.Keyword key;Wire.Int id]] when key=ident ->
                         chosen := List.filter ((<>) id) !chosen
                     | Wire.Array [Wire.Keyword "batch-set-property";
                         Wire.Array [_;Wire.Keyword key;Wire.Float _;_]] when key=ident -> chosen := 82 :: !chosen
                     | _ -> ()) ops
                 | _ -> ());
                Wire.Map [Wire.kw "result",Wire.Nil]
            | _ -> Wire.Nil));
          let prop = Wire.Map [Wire.kw "db/ident",Wire.kw ident;
            Wire.kw "block/title",Wire.String ty;
            Wire.kw "logseq.property/type",Wire.kw ty;
            Wire.kw "db/cardinality",Wire.kw (if many then "db.cardinality/many" else "db.cardinality/one");
            Wire.kw "property/closed-values",Wire.Array (if closed then [first;second] else [])] in
          let d : Properties_dialog.dlg_state =
            {d_target={uuid="property-owner";uuids=[];db_id=Some 79;is_tag=false;title=""};
             d_remove=false;d_placement=Properties_dialog.Centered;
             d_phase=Properties_dialog.Value_edit prop;d_phase_sig=None;d_flush_time=(fun () -> ())} in
          Properties_dialog.current := (if in_panel then None else Some d);
          if in_panel then (Properties_state.view_overlays_state := None;Properties_dialog.current_sig := None);
          let picker = mount (fun _ -> Lui_elements.custom (fun context parent ->
            let open Lui_elements in
            if not in_panel then Lui_elements.mount context ?parent (Properties_dialog.value_edit_view d prop) else
            let ctx : Properties_value.ctx = {owner_key="property-picker";block_uuid="property-owner";
              navigation_owner=Property_navigation.owner ~scope:"main" ~container:"property-owner";
              block_id=Some 79;refresh=(fun () -> ());is_page=false;class_schema=false} in
            let row = Wire.Map [Wire.kw "property-id",Wire.kw ident;Wire.kw "property",prop;
              Wire.kw "value",Wire.Set [first]] in
            let view = column [Properties_value.view ~hover:None ctx row;Properties_view.overlays] in
            Lui_elements.mount context ?parent view)) in
          if in_panel then begin
            let trigger = List.find (fun n -> n.M.kind="button"
              && (not closed || class_has n "pv-closed-value")) (nodes picker) in
            let document = !(Stub_dom.document_ref) in
            let lookup : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
            let anchor = Stub_dom.make_element "button" in
            let id = (if closed then "property-closed-" else "property-number-")
              ^ "property-picker-property-owner-" ^ ident in
            let set : string -> string -> unit = Stub_dom.get_field anchor "setAttribute" in
            set "id" id;
            Stub_dom.set_field document "getElementById" (fun key -> if key=id then anchor else lookup key);
            S.press picker trigger.M.id;
            Stub_dom.set_field document "getElementById" lookup
          end;
          ignore (Js.Global.setTimeout ~f:(fun () ->
            let input () = List.find (fun n -> n.M.kind="text-field") (nodes picker) in
            let original_input = (input ()).M.id in
            let checks () = List.length (List.filter (fun n -> n.M.kind="icon"
              && M.string_prop n "name"=Some "app:check") (nodes picker)) in
            let owned () = if in_panel then Properties_state.view_overlay_open () else
              Option.fold ~none:false ~some:(fun current -> current==d) !Properties_dialog.current in
            let rec has_label node title =
              M.string_prop node "text"=Some title
              || List.exists (fun child -> has_label child title) (M.children picker.S.tree node.M.id) in
            if many then check "A reopened property chooser marks its current entity" (checks ()=1);
            let option = List.find_opt (fun n -> n.M.kind="list-item"
              && has_label n second_title) (nodes picker) in
            check ("Property dialog reuses existing " ^ ty ^ " value entities") (Option.is_some option);
            Option.iter (fun n -> S.press picker n.M.id) option;
            ignore (Js.Global.setTimeout ~f:(fun () ->
              check ("Choosing existing " ^ ty ^ " persists its entity rather than creating text")
                (List.sort compare !chosen=(if many then [80;81] else [81]));
              let finish () = ignore (Lui_app.dispose picker.S.app); next rest in
              if not many then finish () else begin
                check "A many property chooser retains its input and both selected entities"
                  ((input ()).M.id=original_input && checks ()=2
                   && owned ());
                let first = List.find_opt (fun n -> n.M.kind="list-item"
                  && has_label n first_title) (nodes picker) in
                Option.iter (fun n -> S.press picker n.M.id) first;
                ignore (Js.Global.setTimeout ~f:(fun () ->
                  check "Toggling a selected entity removes only that entity and keeps the chooser usable"
                    (!chosen=[81] && checks ()=1 && (input ()).M.id=original_input);
                  if closed then finish () else begin
                    S.text_changed picker (input ()).M.id "23";
                    S.submit picker (input ()).M.id;
                    ignore (Js.Global.setTimeout ~f:(fun () ->
                      check "A new number appends without closing the many chooser"
                        (List.sort compare !chosen=[81;82]
                         && owned ());
                      finish ()) 0)
                  end) 0)
              end) 0)) 0)
    in
    next ["number",false,false,false;"default",false,false,false;"url",false,false,false;
      "number",true,false,false;"default",true,true,false;"number",true,false,true;
      "number",false,true,false;"number",true,true,false;
      "number",false,true,true;"number",true,true,true]
  in
  let () =
    let ctx : Properties_value.ctx =
      {owner_key="property-url-warning";block_uuid="44444444-4444-4444-8444-444444444444";
       navigation_owner=Property_navigation.owner ~scope:"main" ~container:"44444444-4444-4444-8444-444444444444";
       block_id=Some 84;refresh=(fun () -> ());is_page=false;class_schema=false} in
    let property = Wire.Map [
      Wire.kw "db/ident",Wire.kw "fixture/url-warning";
      Wire.kw "block/title",Wire.String "URL warning";
      Wire.kw "logseq.property/type",Wire.kw "url";
      Wire.kw "db/cardinality",Wire.kw "db.cardinality/one"] in
    let row title = Wire.Map [
      Wire.kw "property-id",Wire.kw "fixture/url-warning";
      Wire.kw "property",property;
      Wire.kw "value",Wire.Map [
        Wire.kw "block/uuid",Wire.Uuid "55555555-5555-4555-8555-555555555555";
        Wire.kw "block/title",Wire.String title]] in
    let warning_icons session = List.filter (fun n ->
      n.M.kind="icon" && M.string_prop n "name"=Some "app:alert-triangle"
      && M.string_prop n "tooltip"=Some (I18n.t "block/invalid-url")) (nodes session) in
    List.iter (fun (title, warn) ->
      let session = mount (fun _ -> Properties_value.view ~hover:None ctx (row title)) in
      check ("URL property warning for " ^ title) ((warning_icons session <> []) = warn);
      ignore (Lui_app.dispose session.S.app))
      ["not a url", true; "file://server:443/path", true; "file:///tmp/a.pdf", false; "https://example.org:abc", true; "https://example.org:123abc", true;
       "https://example.org:999999999999999999999999", true; "https://example.org:443/path", false; "{{youtube example}}", false]
  in
  let property_text_many_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model in
    let previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt in
    let previous_settings = !Settings_state.st in
    let reset_editor () = Editor_state.st := None; Editor_state.field_sigs_opt := None; Settings_state.st := None in
    reset_editor ();
    let operations = ref [] in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "property-text-fixture"});
    ignore (Fake_worker.install (fun name args ->
      if name = "thread-api/apply-outliner-ops" then
        operations := List.nth args 1 :: !operations;
      Wire.Map [Wire.kw "result", Wire.Nil]));
    let value uuid title =
      Wire.Map [Wire.kw "block/uuid", Wire.Uuid uuid; Wire.kw "block/title", Wire.String title]
    in
    let row = Wire.Map [
      Wire.kw "property-id", Wire.kw "fixture/text";
      Wire.kw "property", Wire.Map [Wire.kw "db/cardinality", Wire.kw "db.cardinality/many"];
      Wire.kw "value", Wire.Set [
        value "11111111-1111-4111-8111-111111111111" "alpha";
        value "22222222-2222-4222-8222-222222222222" "beta"]
    ] in
    let ctx : Properties_value.ctx =
      {owner_key="property-text-fixture";block_uuid="33333333-3333-4333-8333-333333333333";
       navigation_owner=Property_navigation.owner ~scope:"main" ~container:"33333333-3333-4333-8333-333333333333";
       block_id=Some 79;refresh=(fun () -> ());is_page=false;class_schema=false} in
    let editor = mount (fun _ -> Properties_value.view ~hover:None ctx row) in
    let edit_beta session =
      let uuid = "22222222-2222-4222-8222-222222222222" in
      let node = List.find (fun n ->
        M.string_prop n "accessibility-identifier" = Some ("block-content-" ^ uuid))
        (nodes session) in
      let attrs = P.data_attrs_decode (Option.get (M.string_prop node "data-attrs")) in
      let target = Web_dom.create_element "div" in
      Web_dom.el_set_class target "block-content";
      Web_dom.el_set_attr target "data-blockid" (List.assoc "data-blockid" attrs);
      Web_dom.el_set_attr target "data-cid" (List.assoc "data-edit-scope" attrs);
      let down = Ui_dom_web.ev_of (Stub_dom.make_event ~target "mousedown") in
      Block_selection.pointerdown down;
      Editor_keys.on_mousedown down;
      Block_selection.pointerup down;
      Editor_keys.on_click (Ui_dom_web.ev_of (Stub_dom.make_event ~target "click"))
    in
    edit_beta editor;
    ignore (Js.Global.setTimeout ~f:(fun () ->
      check "Editing a many Text value retains its UUID and title, not the owner or a sibling"
        (match Editor_state.editing () with Some e ->
          e.uuid="22222222-2222-4222-8222-222222222222" && e.buffer="beta" | None -> false);
      Option.iter (fun _ -> Editor_state.set (fun st -> {st with editing=None})) !Editor_state.st;
      ignore (Lui_app.dispose editor.S.app);
      reset_editor ();
      let url_row = Wire.Map [Wire.kw "property-id",Wire.kw "fixture/text";
        Wire.kw "value",Properties_data.row_value row;
        Wire.kw "property",Wire.Map [
          Wire.kw "db/cardinality",Wire.kw "db.cardinality/many";
          Wire.kw "logseq.property/type",Wire.kw "url"]] in
      let url = mount (fun _ -> Properties_value.view ~hover:None ctx url_row) in
      edit_beta url;
      ignore (Js.Global.setTimeout ~f:(fun () ->
        check "Editing a many URL value preserves the selected existing UUID"
          (Editor_state.editing_uuid ()=Some "22222222-2222-4222-8222-222222222222");
        check "Editing a many URL value outside zoom keeps normal Enter splitting"
          (match Editor_state.editing () with
           | Some e -> not e.submit_on_enter
           | None -> false);
        Option.iter (fun _ -> Editor_state.set (fun st -> {st with editing=None})) !Editor_state.st;
        ignore (Lui_app.dispose url.S.app);
        reset_editor ();
        operations := [];
        let prop = Wire.Map [Wire.kw "db/ident",Wire.kw "fixture/text";
          Wire.kw "db/cardinality",Wire.kw "db.cardinality/many"] in
        let d : Properties_dialog.dlg_state =
          {d_target={uuid=ctx.block_uuid;uuids=[];db_id=ctx.block_id;is_tag=false;title=""};
           d_remove=false;d_placement=Properties_dialog.Centered;
           d_phase=Properties_dialog.Value_edit prop;d_phase_sig=None;d_flush_time=(fun () -> ())} in
        Properties_dialog.add_empty_text_block d prop;
        ignore (Js.Global.setTimeout ~f:(fun () ->
          let uuid = Option.get (List.find_map (function
            | Wire.Array [Wire.Array [Wire.Keyword "create-property-text-block";
                Wire.Array [_;_;_;opts]]] -> Option.bind (Properties_data.getf opts "new-block-id") Wire.as_uuid
            | _ -> None) !operations) in
          let row = Wire.Map [Wire.kw "property-id",Wire.kw "fixture/text";
            Wire.kw "property",prop;
            Wire.kw "value",Wire.Set (Properties_data.value_elems (Properties_data.row_value row)
              @ [value uuid ""])] in
          let pending = mount (fun _ -> Properties_value.view ~hover:None ctx row) in
          List.iter (fun n -> if Hashtbl.find_opt n.M.props "appear-enabled"=Some (P.BoolValue true)
            then S.appear pending n.M.id) (nodes pending);
          ignore (Js.Global.setTimeout ~f:(fun () ->
            check "A newly appended value activates its exact UUID instead of the first sibling"
              (Editor_state.editing_uuid ()=Some uuid);
            Option.iter (fun _ -> Editor_state.set (fun st -> {st with editing=None})) !Editor_state.st;
            ignore (Lui_app.dispose pending.S.app);
            Settings_state.st := previous_settings;
            Editor_state.st := previous_editor;
            Editor_state.field_sigs_opt := previous_fields;
            Runtime.worker := previous_worker;
            Runtime.read_model := previous_model;
            done_ ()) 0)) 0)) 0)) 0)
  in
  let property_value_completion_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model in
    let previous_pending = !Properties_value.pending_edit in
    let previous_active = !Properties_value.active_editor and previous_close = !Properties_value.close_editor in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "property-completion-fixture"});
    let finish () =
      Properties_value.pending_edit := previous_pending;
      Properties_value.active_editor := previous_active;
      Properties_value.close_editor := previous_close;
      Runtime.worker := previous_worker;Runtime.read_model := previous_model;done_ () in
    let rec escape = function
      | [] -> finish ()
      | ty::rest ->
          Properties_value.close_editor := (fun () -> ());
          let operations = ref [] in
          ignore (Fake_worker.install (fun name args ->
            if name="thread-api/apply-outliner-ops" then (
              operations := !operations @ Wire.elems (List.nth args 1);
              Wire.Map [Wire.kw "result",Wire.Nil]) else Wire.Nil));
          let ctx : Properties_value.ctx = {owner_key="property-completion";block_uuid="owner";
            navigation_owner=Property_navigation.owner ~scope:"main" ~container:"owner";
            block_id=None;refresh=(fun () -> ());is_page=false;class_schema=false} in
          let row = Wire.Map [Wire.kw "property-id",Wire.kw "fixture/escape";
            Wire.kw "value",(if ty="string" then Wire.String "seed" else Wire.Float 7.);
            Wire.kw "property",Wire.Map [Wire.kw "logseq.property/type",Wire.kw ty]] in
          let editor = mount (fun _ -> Properties_value.scalar_edit_cell ctx row) in
          S.press editor (List.find (fun n -> n.M.kind="button") (nodes editor)).M.id;
          let input = List.find (fun n -> n.M.kind="text-field") (nodes editor) in
          let draft = if ty="string" then "cancelled" else "23" in
          S.text_changed editor input.M.id draft;
          let target = Stub_dom.make_element "input" in
          let document = !(Stub_dom.document_ref) in
          let previous_focus : Js.Json.t = Stub_dom.get_field document "activeElement" in
          let set : string -> string -> unit = Stub_dom.get_field target "setAttribute" in
          set "id" (Option.get (M.string_prop input "accessibility-identifier"));
          Stub_dom.set_field target "value" "";
          Stub_dom.set_field target "contains" (fun other -> other == target);
          Stub_dom.set_field document "activeElement" target;
          let listener = List.find (fun listener -> listener.Stub_dom.l_name="keydown")
              (List.rev (Stub_dom.rec_r !(Stub_dom.window_ref)).listeners) in
          listener.l_fn (Stub_dom.make_event ~target ~fields:["key",Js.Json.string "Escape"] "keydown");
          Stub_dom.set_field document "activeElement" previous_focus;
          S.flush editor;
          ignore (Js.Global.setTimeout ~f:(fun () ->
            check (ty ^ " Escape exits only its active property cell")
              (not (List.exists (fun n -> n.M.kind="text-field") (nodes editor)));
            (if ty = "string" then check "String Escape cancels without writing" (!operations=[])
             else check "Number Escape commits the draft once" (match !operations with
               | [Wire.Array [Wire.Keyword "set-block-property"; Wire.Array [_;_;Wire.Float 23.]]] -> true
               | _ -> false));
            S.press editor (List.find (fun n -> n.M.kind="button") (nodes editor)).M.id;
            let original = if ty="string" then "seed" else draft in
            check ("Reopening the " ^ ty ^ " edit shows the retained value")
              (List.exists (fun n -> n.M.kind="text-field" && M.string_prop n "text"=Some original) (nodes editor));
            ignore (Lui_app.dispose editor.S.app);
            Properties_value.active_editor := None;
            escape rest) 0)
    in
    let rec next = function
      | [] -> escape ["string";"number"]
      | (ty,many)::rest ->
          let operations = ref [] in
          ignore (Fake_worker.install (fun name args ->
            if name="thread-api/apply-outliner-ops" then (
              operations := !operations @ Wire.elems (List.nth args 1);
              Wire.Map [Wire.kw "result",Wire.Nil]) else Wire.Nil));
          let shared = "44444444-4444-4444-8444-444444444444" in
          let prop = Wire.Map [Wire.kw "db/ident",Wire.kw "fixture/default";
            Wire.kw "logseq.property/type",Wire.kw ty;
            Wire.kw "db/cardinality",Wire.kw (if many then "db.cardinality/many" else "db.cardinality/one");
            Wire.kw "logseq.property/default-value",Wire.Map [Wire.kw "block/uuid",Wire.Uuid shared;
              Wire.kw "block/title",Wire.String "seed"]] in
          let d : Properties_dialog.dlg_state =
            {d_target={uuid="owner-a";uuids=["owner-a";"owner-b"];db_id=None;is_tag=false;title=""};
             d_remove=false;d_placement=Properties_dialog.Centered;
             d_phase=Properties_dialog.Value_edit prop;d_phase_sig=None;d_flush_time=(fun () -> ())} in
          Properties_dialog.add_empty_text_block d prop;
          ignore (Js.Global.setTimeout ~f:(fun () ->
            check ("Creating " ^ (if many then "many " else "single ") ^ ty ^ " seeds only fresh owned value blocks")
              (List.length !operations=2 && List.for_all (function
                | Wire.Array [Wire.Keyword "create-property-text-block";
                    Wire.Array [Wire.Uuid owner;Wire.Keyword "fixture/default";Wire.String title;opts]] ->
                    List.mem owner ["owner-a";"owner-b"] && title=(if many then "" else "seed")
                    && Option.bind (Properties_data.getf opts "new-block-id") Wire.as_uuid<>Some shared
                | _ -> false) !operations);
            next rest) 0)
    in next ["default",false;"url",false;"default",true]
  in
  let property_date_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "property-date-fixture"});
    let day = 20261110 in
    let page = Wire.Map [Wire.kw "db/id",Wire.Int 78;
      Wire.kw "block/journal-day",Wire.Int day] in
    let ctx : Properties_value.ctx =
      {owner_key="property-date-fixture";block_uuid="date-owner";block_id=Some 79;
       navigation_owner=Property_navigation.owner ~scope:"main" ~container:"date-owner";
       refresh=(fun () -> ());is_page=false;class_schema=false} in
    let reads = ref 0 in
    ignore (Fake_worker.install (fun name _ ->
      if name = "thread-api/entity" then incr reads;
      Wire.Nil));
    let area = Properties_state.area_data_of_block_wire (Wire.Map [
      Wire.kw "block.temp/owner-repeated?", Wire.Bool true;
      Wire.kw "block.temp/positioned-properties", Wire.Map [
        Wire.kw "block-below", Wire.Array [Wire.Map [
          Wire.kw "db/ident", Wire.kw "fixture/date";
          Wire.kw "logseq.property/type", Wire.kw "datetime"]]];
      Wire.kw "fixture/date", Wire.Float (Dates.make ~year:2000 ~month:1 ~day:1 ~hours:14 ~minutes:30 ())]) in
    let prior_settings = !Settings_state.st in
    Settings_state.st := None;
    let multi = Wire.Map [
      Wire.kw "property-id", Wire.kw "fixture/dates";
      Wire.kw "property", Wire.Map [
        Wire.kw "db/ident", Wire.kw "fixture/dates";
        Wire.kw "db/cardinality", Wire.kw "db.cardinality/many";
        Wire.kw "logseq.property/type", Wire.kw "datetime"];
      Wire.kw "value", Wire.Array [
        Wire.Float (Dates.make ~year:2000 ~month:1 ~day:1 ());
        Wire.Float (Dates.make ~year:2000 ~month:2 ~day:2 ())]] in
    let date = mount (fun _ -> Lui_elements.column [
      Properties_value.view ~hover:None ctx (List.hd area.below);
      Properties_value.view ~hover:None ctx multi]) in
    check "Packed date rows render repeat styling without another owner read"
      (!reads = 0 && List.exists (fun n -> n.M.kind = "link" &&
        M.string_prop n "foreground" = Some "var(--lx-property-overdue-fg)") (nodes date));
    List.iter (fun (date_format, expected) ->
      Settings_state.set (fun settings -> {settings with date_format});
      S.flush date;
      check "Datetime follows the journal format and keeps the local time"
        (List.exists (fun n -> n.M.kind = "link" && M.string_prop n "text" = Some expected) (nodes date)
         && List.exists (fun n -> M.string_prop n "text" = Some "14:30") (nodes date)))
      ["yyyy-MM-dd", "2000-01-01"; "EEEE, dd.MM.yyyy", "Saturday, 01.01.2000"];
    check "Multiple datetime labels follow the same graph format"
      (List.exists (fun n -> n.M.kind = "link" &&
        M.string_prop n "text" = Some "Wednesday, 02.02.2000") (nodes date));
    ignore (Lui_app.dispose date.S.app);
    Settings_state.st := prior_settings;
    ignore (Fake_worker.install (fun _ _ -> Wire.Nil));
    let check_icon_hover session =
      let button = List.find (fun n -> n.M.kind = "button") (nodes session) in
      let dimension name v = Hashtbl.find_opt button.M.props name = Some (P.IntValue v) in
      check "Positioned icons highlight the glyph and keep the 24-point hit area transparent"
        (M.string_prop button "hover-background" = Some "transparent"
         && M.string_prop button "pressed-background" = Some "transparent"
         && M.string_prop button "hover-foreground" <> M.string_prop button "foreground"
         && dimension "min-width" 24 && dimension "min-height" 24)
    in
    let node = mount (fun _ -> Properties_value.view ~positioned:true ~hover:None ctx
        (Wire.Map [Wire.kw "property-id",Wire.kw "fixture/owner";
          Wire.kw "property",Wire.Map [Wire.kw "db/ident",Wire.kw "fixture/owner";
            Wire.kw "logseq.property/ui-position",Wire.kw "block-right";
            Wire.kw "logseq.property/type",Wire.kw "node"];
          Wire.kw "value",Wire.Nil])) in
    check_icon_hover node;
    check "Empty right-side icons leave room for the neighboring target in the 2px gap"
      (List.exists (fun n -> n.M.kind = "button" && List.for_all (fun side ->
        Hashtbl.find_opt n.M.props side = Some (P.IntValue (-1))) ["margin-left"; "margin-right"])
        (nodes node));
    ignore (Lui_app.dispose node.S.app);
    let status = Wire.kw "logseq.property/status" in
    let todo = Wire.Map [Wire.kw "db/id", Wire.Int 80; Wire.kw "block/title", Wire.String "Todo";
      Wire.kw "logseq.property/icon", Wire.Map [Wire.kw "id", Wire.String "todo"]] in
    let task = mount (fun _ -> Properties_value.view ~positioned:true ~hover:None ctx
      (Wire.Map [Wire.kw "property-id", status;
        Wire.kw "property", Wire.Map [Wire.kw "db/ident", status;
          Wire.kw "logseq.property/type", Wire.kw "default";
          Wire.kw "property/closed-values", Wire.Array [todo]];
        Wire.kw "value", todo])) in
    let trigger = List.find (fun n -> n.M.kind = "button") (nodes task) in
    check_icon_hover task;
    check "Inline task status retains its status colors and accessible label"
      (M.string_prop trigger "foreground" = Some "#858585"
       && M.string_prop trigger "hover-foreground" = Some "var(--lx-gray-12, var(--rx-gray-12))"
       && M.string_prop trigger "accessibility-label" = Some "Todo");
    ignore (Lui_app.dispose task.S.app);
    let done_value = Wire.Map [Wire.kw "db/id", Wire.Int 81;
      Wire.kw "block/title", Wire.String "Done";
      Wire.kw "logseq.property/icon", Wire.Map [Wire.kw "id", Wire.String "done"]] in
    let choices = [todo; done_value] in
    let group = mount (fun _ -> Properties_value.view ~positioned:true ~hover:None ctx
      (Wire.Map [Wire.kw "property-id", status;
        Wire.kw "property", Wire.Map [Wire.kw "db/ident", status;
          Wire.kw "logseq.property/type", Wire.kw "default";
          Wire.kw "db/cardinality", Wire.kw "db.cardinality/many";
          Wire.kw "property/closed-values", Wire.Array choices];
        Wire.kw "value", Wire.Set choices])) in
    let group_button = List.find (fun n -> n.M.kind = "button") (nodes group) in
    check "Grouped positioned icons brighten together and keep their individual colors"
      (M.string_prop group_button "hover-background" = Some "transparent"
       && Hashtbl.find_opt group_button.M.props "opacity" = Some (P.FloatValue 0.7)
       && Hashtbl.find_opt group_button.M.props "hover-opacity" = Some (P.FloatValue 1.)
       && List.for_all (fun color -> List.exists (fun n ->
          n.M.kind = "icon" && M.string_prop n "foreground" = Some color) (nodes group))
          ["#858585"; "#5bb98c"]);
    ignore (Lui_app.dispose group.S.app);
    List.iter (fun (title, id, color) ->
      let ident = Wire.kw "logseq.property/priority" in
      let value = Wire.Map [Wire.kw "db/id", Wire.Int 82; Wire.kw "block/title", Wire.String title;
        Wire.kw "logseq.property/icon", Wire.Map [Wire.kw "id", Wire.String id]] in
      let row = Wire.Map [Wire.kw "property-id", ident;
        Wire.kw "property", Wire.Map [Wire.kw "db/ident", ident;
          Wire.kw "logseq.property/type", Wire.kw "default";
          Wire.kw "property/closed-values", Wire.Array [value]];
        Wire.kw "value", value] in
      let foreground kind session =
        M.string_prop (List.find (fun n -> n.M.kind = kind) (nodes session)) "foreground" in
      let inline = mount (fun _ -> Properties_value.view ~positioned:true ~hover:None ctx row) in
      (* Medium already rests at the strongest ink. *)
      if title <> "Medium" then check_icon_hover inline;
      check ("Inline priority uses its own color: " ^ title) (foreground "button" inline = Some color);
      ignore (Lui_app.dispose inline.S.app);
      let labelled = mount (fun _ -> Properties_value.view ~positioned:false ~hover:None ctx row) in
      check ("Labelled priority colors the icon, not the text: " ^ title)
        (foreground "icon" labelled = Some color
         && List.exists (fun n -> M.string_prop n "text" = Some title
              && M.string_prop n "foreground" = None) (nodes labelled));
      ignore (Lui_app.dispose labelled.S.app))
      [ "Low", "priorityLvlLow", "var(--lx-gray-11, var(--rx-gray-11))"
      ; "Medium", "priorityLvlMedium", "var(--lx-gray-12, var(--rx-gray-12))"
      ; "High", "priorityLvlHigh", "var(--rx-orange-10)"
      ; "Urgent", "priorityLvlUrgent", "var(--rx-red-09)" ];
    List.iter (fun (positioned,many,icon) ->
      let value=Wire.Map ([Wire.kw "db/id",Wire.Int 80;Wire.kw "block/title",Wire.String "High"]
        @ if icon then [Wire.kw "logseq.property/icon",Wire.Map
            [Wire.kw "id",Wire.String "priority-lvl-high"]] else []) in
      let prop=Wire.Map ([Wire.kw "db/ident",Wire.kw "logseq.property/priority";
        Wire.kw "logseq.property/type",Wire.kw "default";
        Wire.kw "property/closed-values",Wire.Array [value]]
        @ if many then [Wire.kw "db/cardinality",Wire.kw "db.cardinality/many"] else []) in
      let priority=mount (fun _ -> Properties_value.view ~positioned ~hover:None ctx
        (Wire.Map [Wire.kw "property-id",Wire.kw "logseq.property/priority";
          Wire.kw "property",prop;Wire.kw "value",if many then Wire.Set [value] else value])) in
      if positioned && icon then check_icon_hover priority
      else check "Closed values with text retain the button hover background"
        (List.exists (fun n -> n.M.kind = "button"
          && M.string_prop n "hover-background" = Some "var(--lx-gray-03)") (nodes priority));
      check "Positioned priority icons suppress visible labels, not accessible names"
        ((List.exists (fun n -> M.string_prop n "text"=Some "High") (nodes priority))
           =not (positioned && icon)
         && List.exists (fun n -> M.string_prop n "accessibility-label"=Some "High") (nodes priority));
      ignore (Lui_app.dispose priority.S.app))
      [true,false,true;false,false,true;true,false,false;true,true,true;false,true,true];
    List.iter (fun ident ->
      List.iter (fun future ->
        let row=Wire.Map [Wire.kw "property-id",Wire.kw ident;
          Wire.kw "property",Wire.Map [Wire.kw "db/ident",Wire.kw ident;
            Wire.kw "logseq.property/type",Wire.kw "datetime"];
          Wire.kw "value",Wire.Float (Dates.make ~year:(if future then 2999 else 2000) ~month:1 ~day:1 ())] in
        let date=mount (fun _ -> Properties_value.view ~hover:None ctx row) in
        let link=List.find (fun n -> n.M.kind="link") (nodes date) in
        let expected=if not future && ident<>"fixture/date" then "var(--lx-property-overdue-fg)"
          else "var(--lx-accent-11, var(--ls-link-text-color))" in
        check "Date links use link blue while scheduled/deadline overdue colors remain intact"
          (M.string_prop link "foreground"=Some expected);
        ignore (Lui_app.dispose date.S.app)) [true;false])
      ["logseq.property/scheduled";"logseq.property/deadline";"fixture/date"];
    let many_date_check () =
      let ident = "fixture/date" in
      let selected = ref None in
      ignore (Fake_worker.install (fun name args ->
        match name with
        | "thread-api/entity" ->
            Wire.Map [Wire.kw ident, Wire.Set [Wire.Int 80; Wire.Int 81]]
        | "thread-api/get-journal-page-by-day" -> page
        | "thread-api/apply-outliner-ops" ->
            selected := List.nth_opt args 1;
            Wire.Map [Wire.kw "result", Wire.Nil]
        | _ -> Wire.Nil));
      let prop = Wire.Map [Wire.kw "db/ident", Wire.kw ident;
        Wire.kw "logseq.property/type", Wire.kw "date";
        Wire.kw "db/cardinality", Wire.kw "db.cardinality/many"] in
      let d : Properties_dialog.dlg_state =
        {d_target={uuid="date-owner";uuids=[];db_id=Some 79;is_tag=false;title=""};
         d_remove=false;d_placement=Properties_dialog.Centered;
         d_phase=Properties_dialog.Value_edit prop;d_phase_sig=None;d_flush_time=(fun () -> ())} in
      let picker = mount (fun _ -> Properties_dialog.date_value_view d prop) in
      ignore (Js.Global.setTimeout ~f:(fun () ->
        let find id = List.find_opt (fun n ->
          M.string_prop n "accessibility-identifier" = Some id) (nodes picker) in
        check "A populated multi-value Date opens the calendar without a clear-all action"
          (Option.is_some (find "date-time-picker") && Option.is_none (find "calendar-clear"));
        Option.iter (fun n ->
          S.text_changed picker n.M.id "2026-11-10";
          S.submit picker n.M.id) (find "calendar-date-input");
        ignore (Js.Global.setTimeout ~f:(fun () ->
          check "The multi-value Date calendar writes the selected journal ID"
            (match !selected with
             | Some (Wire.Array [Wire.Array [Wire.Keyword "batch-set-property";
                 Wire.Array [_; Wire.Keyword "fixture/date"; Wire.Int 78; _]]]) -> true
             | _ -> false);
          ignore (Lui_app.dispose picker.S.app);
          Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;done_ ()) 0)) 0)
    in
    let rec next = function
      | [] -> many_date_check ()
      | (calendar,existing)::rest ->
          let journal = ref (if existing then Some page else None) and written = ref None in
          ignore (Fake_worker.install (fun name args ->
            if name="thread-api/get-journal-page-by-day" then
              Option.value !journal ~default:Wire.Nil
            else if name="thread-api/entity" then
              (match List.nth_opt args 1 with
               | Some (Wire.Int 78) -> Option.value !journal ~default:Wire.Nil
               | _ -> Wire.Map [Wire.kw "fixture/date",Option.value !written ~default:Wire.Nil])
            else if name="thread-api/apply-outliner-ops" then (
              (match List.nth_opt args 1 with
               | Some (Wire.Array ops) -> List.iter (function
                   | Wire.Array [Wire.Keyword "create-page";Wire.Array [Wire.String title;_]] ->
                       if Dates.journal_title_parts title=Some (10,11,2026) then journal:=Some page
                   | Wire.Array [Wire.Keyword "batch-set-property";
                       Wire.Array [Wire.List [Wire.Uuid "date-owner"];Wire.Keyword "fixture/date";value;_]] ->
                       written:=Some value
                   | _ -> ()) ops
               | _ -> ());
              Wire.Map [Wire.kw "result",Wire.Nil])
            else Wire.Nil));
          let selector = if calendar then
            Some (mount (fun _ -> Properties_value.date_picker_content ctx
              ~ident:"fixture/date" ~is_datetime:false
              ~value:(Wire.Map [Wire.kw "block/journal-day",Wire.Int 20261101])
              ~on_value:(fun value -> Properties_value.set_picker_value ctx ~ident:"fixture/date" ~value)
              ~register_flush:(fun _ -> ())
              ~on_clear:(fun () -> ()) ~on_dismiss:(fun () -> ())))
            else None in
          (match selector with
           | Some selector ->
               let button = List.find (fun n -> M.string_prop n "accessibility-identifier"
                 =Some "calendar-day-2026-11-10") (nodes selector) in
               S.press selector button.M.id
           | None -> Properties_value.commit_date_text ctx "fixture/date" ~is_datetime:false "2026-11-10");
          ignore (Js.Global.setTimeout ~f:(fun () ->
            check (Printf.sprintf "Date %s commits the requested %s journal entity"
              (if calendar then "picker" else "text") (if existing then "existing" else "new"))
              (!journal=Some page && !written=Some (Wire.Int 78));
            Option.iter (fun selector -> ignore (Lui_app.dispose selector.S.app)) selector;
            let prop=Wire.Map [Wire.kw "db/ident",Wire.kw "fixture/date";
              Wire.kw "logseq.property/type",Wire.kw "date"] in
            let d : Properties_dialog.dlg_state =
              {d_target={uuid="date-owner";uuids=[];db_id=Some 79;is_tag=false;title=""};
               d_remove=false;d_placement=Properties_dialog.Centered;
               d_phase=Properties_dialog.Value_edit prop;d_phase_sig=None;d_flush_time=(fun () -> ())} in
            let reopened=mount (fun _ -> Properties_dialog.date_value_view d prop) in
            ignore (Js.Global.setTimeout ~f:(fun () ->
              check "Reopening a saved Date selects its journal day rather than an epoch date"
                (List.exists (fun n -> M.string_prop n "accessibility-identifier"
                  =Some "calendar-day-2026-11-10" &&
                  Hashtbl.find_opt n.M.props "autofocus"=Some (P.BoolValue true)) (nodes reopened));
              ignore (Lui_app.dispose reopened.S.app);
              next rest) 0)) 0)
    in
    batch_property_check (fun () -> property_picker_check (fun () -> embedded_indent_check (fun () -> ordinary_reference_count_check (fun () -> optimistic_reactions_check (fun () -> reaction_refresh_check (fun () -> graph_delete_check (fun () -> missing_reference_view_check (fun () -> node_picker_lifetime_check
      (fun () -> property_text_many_check (fun () -> property_value_completion_check
        (fun () -> next [false,false;false,true;true,false;true,true])))))))))))
  in
  let custom_date_check done_ =
    let measured_options=Hashtbl.create 3 in
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
    and previous_stack = !Views_popup.stack_cells in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "custom-date-fixture"});
    Runtime.worker := Some {Worker_client.invoke_fn=(fun name _ ->
      Js.Promise.resolve (if name="thread-api/get-view-filter-data" then
        Wire.Map [Wire.kw "value-source",Wire.Keyword "timestamp"] else Wire.Nil));
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    let rec next = function
      | [] -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
          Views_popup.stack_cells:=previous_stack;done_ ()
      | mode::rest ->
          Views_popup.stack_cells := [];
          let instance=ref None in
          let selector=mount (fun _ -> Lui_elements.scoped (fun context ->
            let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
              ~kind:Views_state.KAllPages ~feature:"custom-date-fixture" ~owner:Wire.Nil in
            Views_state.update inst (fun st -> {st with filters_or=true});
            instance:=Some inst;popup_layer)) in
          let inst=Option.get !instance in
          Views_head.filter_value_phase inst ~anchor:(popup_anchor ()) (Views_table.created_column ());
          ignore (Js.Promise.then_ (fun () ->
            let input=List.find (fun n -> n.M.kind="input") (nodes selector) in
            S.text_changed selector input.M.id I18n.(t "view.filter/custom-date");
            let option_id=Option.get (List.find_map (fun node ->
              match M.string_prop node "accessibility-identifier" with
              | Some identifier when String.starts_with ~prefix:"ac-content-" identifier -> Some identifier
              | _ -> None) (nodes selector)) in
            check "replacement selectors own distinct measurement identifiers"
              (not (Hashtbl.mem measured_options option_id));
            Hashtbl.replace measured_options option_id ();
            let document = !(Stub_dom.document_ref) in
            let original_lookup : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
            let option_element=Stub_dom.make_element "div" in
            Stub_dom.set_field option_element "getBoundingClientRect" (fun () ->
              Js.Json.object_ (Js.Dict.fromList (List.map (fun (key,value) -> key,Js.Json.number value)
                ["x",320.;"y",240.;"width",208.;"height",20.])));
            Stub_dom.set_field document "getElementById" (fun id ->
              if id=option_id then option_element else original_lookup id);
            S.submit selector input.M.id;
            ignore (Js.Promise.then_ (fun () ->
            Stub_dom.set_field document "getElementById" original_lookup;
            check "custom date opens a calendar without changing the filter" ((Views_state.get inst).filters=[]);
            let calendar=List.find_opt (fun n -> M.string_prop n "accessibility-identifier"=Some "date-time-picker") (nodes selector) in
            check "custom date renders the shared calendar" (Option.is_some calendar);
            let popup=List.find (fun n -> n.M.kind="popover") (nodes selector) in
            check "custom date stays at the chosen option after the select unmounts"
              (M.string_prop popup "anchor-target"=None
               && M.string_prop popup "anchor-rect"=Some "320. 240. 208. 20.");
            (match calendar with
             | None -> ()
             | Some _ ->
                 let find id=List.find (fun n -> M.string_prop n "accessibility-identifier"=Some id) (nodes selector) in
                 let check_value y m d =
                   let state=Views_state.get inst in
                   check "custom date writes one typed local-midnight instant and preserves OR"
                     (state.filters_or && match state.filters with
                      | [{Views_state.c_prop="block/created-at";c_op="after";c_val=Some (Wire.Date_ms value)}] ->
                          Int64.to_float value=Dates.make ~year:y ~month:m ~day:d ()
                      | _ -> false);
                   check "custom date selection closes its popup" (!Views_popup.open_popups=[]);
                   let clause=List.hd state.filters in
                   eqs "custom date chip displays a readable date" (Printf.sprintf "%04d-%02d-%02d" y m d)
                     (Views_head.filter_value_label inst clause)
                 in
                 if mode="dismiss" then begin
                   let popup=List.find (fun n -> n.M.kind="popover") (nodes selector) in
                   S.dismiss selector popup.M.id;
                   check "calendar dismissal preserves the existing filter state"
                     ((Views_state.get inst).filters=[] && !Views_popup.open_popups=[])
                 end else if mode="text" then begin
                   let input=find "calendar-date-input" in
                   S.text_changed selector input.M.id "not a date";
                   S.submit selector input.M.id;
                   check "invalid calendar input does not commit or close"
                     ((Views_state.get inst).filters=[] && !Views_popup.open_popups<>[]);
                   S.text_changed selector input.M.id "2024-02-29";
                   S.submit selector input.M.id;
                   check_value 2024 2 29
                 end else begin
                   S.text_changed selector (find "calendar-year").M.id "2024";
                   S.press selector (find "calendar-month").M.id;
                   let feb=List.find (fun n -> n.M.kind="menu-item" && M.string_prop n "text"=Some (I18n.t "format.month/february")) (nodes selector) in
                   S.press selector feb.M.id;
                   check "choosing a month keeps the calendar open without committing"
                     ((Views_state.get inst).filters=[] && !Views_popup.open_popups<>[]);
                   S.press selector (find "calendar-next").M.id;
                   check "month navigation renders the following month"
                     (List.exists (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-day-2024-03-01") (nodes selector));
                   S.press selector (find "calendar-prev").M.id;
                   S.press selector (find "calendar-day-2024-02-29").M.id;
                   check_value 2024 2 29
                 end);
            Views_popup.close_all ();ignore (Lui_app.dispose selector.S.app);
            next rest;Js.Promise.resolve ()) (Js.Promise.resolve ()));
            Js.Promise.resolve ()) (Js.Promise.resolve ()))
    in next ["day";"text";"dismiss"]
  in
  let type_choice_check done_ =
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model in
    Runtime.read_model := (fun () -> {Model.initial with repo=Some "type-fixture"});
    let rec next = function
      | [] -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;done_ ()
      | (ty,label,name)::rest ->
          let requests = ref [] in
          let notified,notify =
            let callback = ref (fun () -> ()) in
            let promise = Js.Promise.make (fun ~resolve ~reject:_ -> callback := (fun () -> let value=() in resolve value [@u])) in
            promise,(fun () -> !callback ()) in
          Runtime.worker := Some {Worker_client.invoke_fn=(fun method_ args ->
            requests := (method_,args)::!requests;notify ();
            Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
            on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
          let d : Properties_dialog.dlg_state =
            {d_target={uuid="type-target";uuids=[];db_id=None;is_tag=false;title=""};
             d_remove=false;d_placement=Properties_dialog.Centered;
             d_phase=Properties_dialog.Type_select name;d_phase_sig=None;d_flush_time=(fun () -> ())} in
          let picker = mount (fun _ -> Properties_dialog.type_select_view d name) in
          let control = List.find_opt (fun n -> n.M.kind="select") (nodes picker) in
          check ("new property has a type selection control: "^ty) (Option.is_some control);
          check "entering property type selection does not write to the graph" (!requests=[]);
          match control with
          | None -> ignore (Lui_app.dispose picker.S.app);next rest
          | Some control ->
              let menus () = List.filter (fun n -> n.M.kind="dropdown-menu") (nodes picker) in
              check "new property opens its type menu immediately" (List.length (menus ())=1);
              eqs "new property preserves its Unicode name" name
                (List.find_map (fun n -> match M.string_prop n "text" with
                  | Some value when value=name -> Some value | _ -> None) (nodes picker) |> Option.value ~default:"");
              let menu = List.hd (menus ()) in
              check "web picker can find the sibling select for keyboard focus"
                (Option.is_some control.M.parent && menu.M.parent=control.M.parent);
              S.dismiss picker menu.M.id;
              check "type dismissal preserves the property workflow and control"
                (menus ()=[] && List.exists (fun n -> n.M.id=control.M.id) (nodes picker));
              S.press picker control.M.id;
              check "type control reopens the dismissed menu" (List.length (menus ())=1);
              let options = List.filter (fun n -> n.M.kind="menu-item") (nodes picker) in
              check "type selection exposes all eight supported types" (List.length options=8);
              let option = List.find (fun n -> M.string_prop n "text"=Some (I18n.t label)) options in
              S.press picker option.M.id;
              check "choosing a type closes only its menu" (menus ()=[]);
              ignore (Js.Promise.then_ (fun () ->
                check ("type choice sends its exact name and schema: "^ty)
                  (match !requests with
                   | ["thread-api/apply-outliner-ops",[_;Wire.Array [Wire.Array
                       [Wire.Keyword "upsert-property";Wire.Array [Wire.Nil;schema;opts]]];_]] ->
                       Wire.get schema "logseq.property/type"=Some (Wire.Keyword ty)
                       && Wire.get opts "property-name"=Some (Wire.String name)
                   | _ -> false);
                ignore (Lui_app.dispose picker.S.app);next rest;Js.Promise.resolve ()) notified)
    in
    next ["default","property/type-text","Type fixture";
      "number","property/type-number",U.chinese_cafe_grin;
      "date","property/type-date","A property with a deliberately long display name";
      "datetime","property/type-datetime","Type fixture";
      "checkbox","property/type-checkbox","Type fixture";
      "url","property/type-url","Type fixture";
      "node","property/type-node","Type fixture";
      "asset","property/type-asset","Type fixture"]
  in
  List.iter (fun (label,case_sensitive,allow_new,titles,query,expected) ->
    let chosen = ref None in
    let selector = mount (fun _ -> Properties_select.view ~placeholder:"Rank fixture"
      ~compact:true ~new_case_sensitive:case_sensitive
      ?new_option:(if allow_new then Some (fun value -> chosen:=Some ("new:"^value)) else None)
      (List.map (fun title -> Properties_select.item title (fun () -> chosen:=Some title)) titles)) in
    let input = List.find (fun n -> n.M.kind="text-field") (nodes selector) in
    S.text_changed selector input.M.id query;
    let list = List.find (fun n -> n.M.kind="list") (nodes selector) in
    let rows = M.children selector.S.tree list.M.id |> List.filter (fun n -> n.M.kind="list-item") in
    eqs ("property ranking: "^label) (String.concat " | " expected)
      (String.concat " | " (List.filter_map (fun n -> M.string_prop n "key") rows));
    S.submit selector input.M.id;
    let expected_choice = match expected with
      | "__new__"::_ -> Some ("new:"^String.trim query)
      | first::_ -> Some first | [] -> None in
    check ("property ranking submits the first choice: "^label) (!chosen=expected_choice);
    check ("property ranking retains its focused input node: "^label)
      (List.exists (fun n -> n.M.id=input.M.id) (nodes selector));
    ignore (Lui_app.dispose selector.S.app))
    ["sparse match",true,true,["User Avatar";"Status";"Tags"],"Sta",["Status";"__new__";"User Avatar"];
     "new before sparse-only matches",true,true,["User Avatar"],"Sta",["__new__";"User Avatar"];
     "exact property",true,true,["Status";"User Avatar"],"Status",["Status"];
     "case-sensitive property creation",true,true,["Status"],"status",["Status";"__new__"];
     "case-insensitive value",false,true,["Status"],"status",["Status"];
     "creation disabled",true,false,["User Avatar";"Status"],"Sta",["Status";"User Avatar"];
     "empty query preserves order",true,true,["Zebra";"Alpha";"Beta"],"",["Zebra";"Alpha";"Beta"];
     "empty source",true,true,[],"",[];
     "unmatched new value",true,true,["Status"],"Missing",["__new__"];
     "unmatched query",true,false,["Status"],"Missing",[];
     "Unicode accent",true,true,[{js|Café|js};"Cafe menu";{js|中文|js}],"cafe",[{js|Café|js};"__new__";"Cafe menu"];
     "Unicode sparse match",true,true,[{js|中文|js};{js|中间文字|js};{js|世界|js}],{js|中文|js},[{js|中文|js};{js|中间文字|js}];
     "emoji",true,true,[{js|😀 note|js};"Other";U.technologist],{js|😀|js},[{js|😀 note|js};"__new__"];
     "canonical forms remain distinct new names",true,true,[U.cafe_nfc],U.cafe_nfd,["__new__";U.cafe_nfc]];
  let many = List.init 120 (fun index -> Printf.sprintf "Choice %03d" index) in
  let selector = mount (fun _ -> Properties_select.view ~placeholder:"Limit fixture"
    (List.map (fun title -> Properties_select.item title (fun () -> ())) many)) in
  check "property selector limits the mounted fuzzy result set to 100"
    (List.length (List.filter (fun n -> n.M.kind="list-item") (nodes selector))=100);
  ignore (Lui_app.dispose selector.S.app);
  List.iter (fun compact ->
    let chosen = ref [] in
    let selector = mount (fun _ -> Properties_select.view ~placeholder:"Select fixture"
      ~compact [Properties_select.item "Alpha" (fun () -> chosen:="Alpha"::!chosen);
                Properties_select.item "Beta" (fun () -> chosen:="Beta"::!chosen);
                Properties_select.item "Gamma" (fun () -> chosen:="Gamma"::!chosen)]) in
    let rows () = nodes selector |> List.filter (fun n -> n.M.kind="list-item")
      |> List.sort (fun a b -> Int.compare a.M.id b.M.id) in
    let input = List.find (fun n -> n.M.kind="text-field") (nodes selector) in
    let original_rows = List.map (fun n -> n.M.id) (rows ()) in
    let selected () = rows () |> List.filter (fun n -> M.string_prop n "background"=
        Some "var(--lx-gray-04, var(--ls-menu-hover-color, hsl(var(--secondary))))")
      |> List.map (fun n -> M.string_prop n "key") in
    check "property selector starts on the first result" (selected ()=[Some "Alpha"]);
    check "Search-result highlighting must not expose a pressed control"
      (List.for_all (fun n -> not (Hashtbl.mem n.M.props "selected")) (rows ()));
    check "Property results share the reference foreground and hover recipe"
      (List.for_all (fun n ->
        M.string_prop n "foreground"=Some (if M.string_prop n "key"=Some "Alpha"
          then "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))" else "hsl(var(--popover-foreground) / 0.75)")
        && M.string_prop n "hover-foreground"=Some "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))"
        && M.string_prop n "hover-background"=
          Some "var(--lx-gray-04, var(--ls-menu-hover-color, hsl(var(--secondary))))") (rows ()));
    check "property selector opts into input navigation"
      (Hashtbl.find_opt input.M.props "navigate-enabled"=Some (P.BoolValue true));
    navigate selector input (P.NavigatePrevious input.M.id);
    check "property selector previous wraps to the last result" (selected ()=[Some "Gamma"]);
    navigate selector input (P.NavigateNext input.M.id);
    check "property selector next wraps to the first result" (selected ()=[Some "Alpha"]);
    navigate selector input (P.NavigateNext input.M.id);
    check "property selector next selects the second result" (selected ()=[Some "Beta"]);
    let list = List.find (fun n -> n.M.kind="list") (nodes selector) in
    check "property selector requests minimal reveal for keyboard selection"
      (M.string_prop list "scroll-anchor"=Some "nearest"
       && M.string_prop list "scroll-target"=Some "Beta");
    S.submit selector input.M.id;
    check "property selector Enter chooses the keyboard result" (!chosen=["Beta"]);
    chosen:=[];
    S.dispatch selector (P.PointerEnter (List.nth (rows ()) 2).M.id);
    S.dispatch selector (P.PointerEnter (List.nth (rows ()) 1).M.id);
    check "property selector hover moves selection" (selected ()=[Some "Beta"]);
    S.submit selector input.M.id;
    check "property selector Enter chooses the hovered result" (!chosen=["Beta"]);
    check "property selector retains input and row identities while selecting"
      (List.exists (fun n -> n.M.id=input.M.id) (nodes selector)
       && List.map (fun n -> n.M.id) (rows ())=original_rows);
    S.text_changed selector input.M.id "Gamma";
    check "property selector filtering resets selection" (selected ()=[Some "Gamma"]);
    S.submit selector input.M.id;
    check "property selector submits its filtered result" (!chosen=["Gamma";"Beta"]);
    S.text_changed selector input.M.id "missing";
    navigate selector input (P.NavigatePrevious input.M.id);
    navigate selector input (P.NavigateNext input.M.id);
    S.submit selector input.M.id;
    check "property selector empty results do not choose a stale item" (!chosen=["Gamma";"Beta"]);
    ignore (Lui_app.dispose selector.S.app)) [false;true];
  let stable_chosen = ref [] in
  let long_title = "Beta page with a deliberately long title that should wrap within two lines" in
  let stable_selector = mount (fun _ -> Lui_elements.scoped (fun context ->
    let selected = Signal.state context.Lui_ui.ui_scheduler [] in
    let choose key () =
      let current = Runtime.signal_get selected in
      let removing = List.mem key current in
      stable_chosen := ((if removing then "-" else "+") ^ key) :: !stable_chosen;
      Runtime.signal_set selected
        (if removing then List.filter ((<>) key) current else key :: current)
    in
    (Properties_select.view ~placeholder:"Stable fixture" ~compact:true
       ~multiple_choices:true ~stable_selection:true
       ~selected_keys:(Signal.value selected)
       [Properties_select.item ~key:"first" ~detail:"Library / Alpha" "Alpha page" (choose "first");
        Properties_select.item ~key:"second" ~detail:"Library / Beta" long_title (choose "second");
        Properties_select.item ~key:"third" "Gamma page" (choose "third")]))) in
  let stable_input_node () = List.find (fun n -> n.M.kind="text-field") (nodes stable_selector) in
  let stable_list_node () = List.find (fun n -> n.M.kind="list") (nodes stable_selector) in
  let stable_input = stable_input_node () in
  let stable_rows () =
    let list = stable_list_node () in
    M.children stable_selector.S.tree list.M.id
    |> List.filter (fun n -> n.M.kind="list-item")
  in
  let stable_row_keys () = List.filter_map (fun n -> M.string_prop n "key") (stable_rows ()) in
  let stable_row_ids () = List.map (fun n -> n.M.id) (stable_rows ()) in
  let stable_row_for key =
    List.find (fun n -> M.string_prop n "key"=Some key) (stable_rows ())
  in
  let stable_scroll_target () =
    let list = List.find (fun n -> n.M.kind="list") (nodes stable_selector) in
    M.string_prop list "scroll-target"
  in
  let stable_data_attr node key =
    match M.string_prop node "data-attrs" with
    | Some attrs -> List.assoc_opt key (P.data_attrs_decode attrs)
    | None -> None
  in
  S.text_changed stable_selector stable_input.M.id "page";
  S.flush stable_selector;
  let initial_keys = stable_row_keys () in
  let initial_row_ids = stable_row_ids () in
  check "stable selection mounts every filtered result" (List.length initial_keys=3);
  let second_key = List.nth initial_keys 1 in
  navigate stable_selector stable_input (P.NavigateNext stable_input.M.id);
  S.flush stable_selector;
  check "stable selection wires the search input to the active listbox option"
    (let input_now = stable_input_node () and list_now =
       List.find (fun n -> stable_data_attr n "role"=Some "listbox") (nodes stable_selector) in
     stable_data_attr input_now "role"=Some "combobox"
     && stable_data_attr input_now "aria-autocomplete"=Some "list"
     && stable_data_attr input_now "aria-controls"
        =M.string_prop list_now "accessibility-identifier"
     && stable_data_attr input_now "aria-expanded"=Some "true"
     && stable_data_attr input_now "aria-activedescendant"
        =M.string_prop (stable_row_for second_key) "accessibility-identifier"
     && stable_data_attr list_now "role"=Some "listbox"
     && stable_data_attr list_now "aria-multiselectable"=Some "true"
     && stable_data_attr list_now "tabindex"=Some "0");
  S.submit stable_selector stable_input.M.id;
  S.flush stable_selector;
  check "stable selection keeps query rank and focus after checking"
    (stable_row_keys ()=initial_keys
     && stable_row_ids ()=initial_row_ids
     && stable_scroll_target ()=Some second_key
     && !stable_chosen=["+" ^ second_key]);
  check "stable selection exposes checked state on the whole row"
    (Hashtbl.find_opt (stable_row_for second_key).M.props "selected"
     =Some (P.BoolValue true)
     && stable_data_attr (stable_row_for second_key) "aria-selected"=Some "true");
  S.submit stable_selector stable_input.M.id;
  S.flush stable_selector;
  check "stable selection keeps Enter on the same UUID after unchecking"
    (!stable_chosen=["-" ^ second_key;"+" ^ second_key]
     && stable_row_keys ()=initial_keys
     && stable_row_ids ()=initial_row_ids
     && stable_scroll_target ()=Some second_key
     && Hashtbl.find_opt (stable_row_for second_key).M.props "selected"
        =Some (P.BoolValue false)
     && stable_data_attr (stable_row_for second_key) "aria-selected"=Some "false");
  S.press stable_selector (stable_row_for "third").M.id;
  S.flush stable_selector;
  check "stable selection row press toggles without a nested checkbox"
    (!stable_chosen=["+third";"-" ^ second_key;"+" ^ second_key]
     && stable_row_keys ()=initial_keys
     && not (List.exists (fun n -> n.M.kind="checkbox") (nodes stable_selector)));
  let beta_row = stable_row_for "second" in
  check "stable selection rows are not keyboard stops outside the search input"
    (stable_data_attr beta_row "tabindex"=Some "-1"
     && Hashtbl.find_opt beta_row.M.props "min-height"=Some (P.IntValue (if Ui_services.dom_viewport_width () <= 600. then 44 else 32))
     && not (Hashtbl.mem beta_row.M.props "height"));
  check "stable selection exposes the result name and parent detail"
    (M.string_prop beta_row "accessibility-label"
     =Some (long_title ^ ", Library / Beta")
     && List.exists (fun n -> M.string_prop n "text"=Some "Library / Beta")
       (nodes stable_selector));
  let long_label = List.find (fun n -> M.string_prop n "text"=Some long_title)
    (nodes stable_selector) in
  check "stable selection long labels wrap within two lines"
    (M.string_prop long_label "white-space"=Some "normal"
     && Hashtbl.find_opt long_label.M.props "line-clamp"=Some (P.IntValue 2)
     && M.string_prop long_label "text-overflow"=Some "ellipsis");
  ignore (Lui_app.dispose stable_selector.S.app);
  let failed_search_enter_check done_ =
    let pending = ref [] in
    let search q = Js.Promise.make (fun ~resolve ~reject ->
      pending:= !pending @ [q,resolve,reject]) in
    let chosen = ref [] in
    let reported = ref [] in
    let selector = mount (fun _ -> Properties_select.view ~placeholder:"Failed search fixture"
      ~on_search_results:(fun items -> reported := List.map (fun it -> it.Properties_select.it_key) items)
      ~compact:true ~multiple_choices:true ~stable_selection:true
      ~on_search:(Some search) []) in
    let input = List.find (fun n -> n.M.kind="text-field") (nodes selector) in
    let result_item () =
      Properties_select.item ~key:"async-page" "Async page"
        (fun () -> chosen:="async-page"::!chosen)
    in
    let resolve index =
      let _,resolve,_ = List.nth !pending index in
      let more = List.init Properties_select.result_limit (fun i ->
        let title = "Async " ^ string_of_int (i+1) in
        Properties_select.item ~key:title title ignore) in
      resolve (result_item () :: more) [@u]
    in
    let reject index =
      let _,_,reject = List.nth !pending index in
      reject (Failure "search failed") [@u]
    in
    S.text_changed selector input.M.id "Async";
    S.submit selector input.M.id;
    reject 0;
    let open Promise_ext in
    let after_rejection () =
      (* A rejected search propagates through the success handler before catch. *)
      Js.Promise.then_ Js.Promise.resolve (Js.Promise.resolve ())
    in
    ignore (
      let* () = after_rejection () in
      S.flush selector;
      check "failed search keeps the submitted Enter from choosing immediately"
        (!chosen=[]
         && List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "search/select-error"))
           (nodes selector));
      let retry = List.find (fun n ->
        n.M.kind="button" && M.string_prop n "text"=Some (I18n.t "ui/retry"))
        (nodes selector) in
      S.press selector retry.M.id;
      resolve 1;
      let* () = Js.Promise.resolve () in
      S.flush selector;
      check "Accepted search results only report choices in the visible slice"
        (List.length !reported = 100 && List.hd (List.rev !reported) = Some "Async 99");
      check "retrying a failed search does not replay the failed pending Enter"
        (!chosen=[]
         && List.exists (fun n -> n.M.kind="list-item"
           && M.string_prop n "key"=Some "async-page") (nodes selector));
      S.submit selector input.M.id;
      check "a fresh Enter after retry chooses the loaded result" (!chosen=["async-page"]);
      S.text_changed selector input.M.id "Next search";
      reject 2;
      let* () = after_rejection () in
      S.flush selector;
      check "A failed follow-up search releases previously matched choices for deselection"
        (!reported = [] && not (List.exists (fun n -> n.M.kind="list-item"
          && M.string_prop n "key"=Some "async-page") (nodes selector)));
      ignore (Lui_app.dispose selector.S.app);
      done_ ();
      Js.Promise.resolve ())
  in
  let entered = ref [] in
  let raw = mount (fun _ -> Properties_select.view ~placeholder:"Raw fixture"
    ~on_enter_text:(Some (fun value -> entered:=value::!entered)) []) in
  let field = List.find (fun n -> n.M.kind="text-field") (nodes raw) in
  S.submit raw field.M.id;
  S.text_changed raw field.M.id "  free text  ";
  navigate raw field (P.NavigateNext field.M.id);
  S.submit raw field.M.id;
  check "property selector raw entry trims text and ignores blank submits" (!entered=["free text"]);
  ignore (Lui_app.dispose raw.S.app);
  let fresh = mount (fun _ -> Properties_select.view ~placeholder:"New fixture"
    ~new_option:(fun value -> entered:=value::!entered)
    [Properties_select.item "Alpha" (fun () -> entered:="existing"::!entered)]) in
  let field = List.find (fun n -> n.M.kind="text-field") (nodes fresh) in
  S.text_changed fresh field.M.id "Alpha";S.submit fresh field.M.id;
  S.text_changed fresh field.M.id "  Delta  ";S.submit fresh field.M.id;
  check "property selector retains existing and new-option submission" (!entered=["Delta";"existing";"free text"]);
  ignore (Lui_app.dispose fresh.S.app);
  let async_selection_check done_ =
    let pending = ref [] in
    let search q = Js.Promise.make (fun ~resolve ~reject:_ ->
      pending:= !pending @ [q,resolve]) in
    let selector = mount (fun _ -> Properties_select.view ~placeholder:"Async fixture"
      ~on_search:(Some search) [Properties_select.item "Alpha" (fun () -> ())]) in
    let input = List.find (fun n -> n.M.kind="text-field") (nodes selector) in
    let titles () = nodes selector |> List.filter (fun n -> n.M.kind="list-item")
      |> List.filter_map (fun n -> M.string_prop n "key") |> List.sort String.compare in
    List.iter (S.text_changed selector input.M.id) ["A";"B";"A"];
    let resolve index title =
      let callback = snd (List.nth !pending index) in
      callback [Properties_select.item title (fun () -> ())] [@u] in
    resolve 0 "Stale A";resolve 1 "Stale B";
    ignore (Js.Promise.then_ (fun () ->
      S.flush selector;
      check "property selector rejects stale results after A-B-A input" (titles ()=["Alpha"]);
      resolve 2 "Fresh";
      Js.Promise.then_ (fun () ->
        S.flush selector;
        check "property selector accepts the latest async result" (titles ()=["Fresh"]);
        let row = List.find (fun n -> n.M.kind="list-item") (nodes selector) in
        check "property selector async results start selected"
          (M.string_prop row "background"=
            Some "var(--lx-gray-04, var(--ls-menu-hover-color, hsl(var(--secondary))))");
        S.text_changed selector input.M.id "B";
        ignore (Lui_app.dispose selector.S.app);
        resolve 3 "Disposed";
        Js.Promise.then_ (fun () ->
          check "property selector ignores async completion after disposal" (nodes selector=[]);
          failed_search_enter_check done_;Js.Promise.resolve ()) (Js.Promise.resolve ())) (Js.Promise.resolve ()))
      (Js.Promise.resolve ()))
  in
  let previous_sidebar = !Sidebar_state.st_ref
  and previous_sidebar_model = !Sidebar_state.model_signal
  and previous_model = !Runtime.read_model
  and previous_worker = !Runtime.worker
  and previous_send = !Runtime.app_send in
  let page uuid = Option.get (Decode.page_of_summary
    (Wire.Map [Wire.Keyword "block/uuid",Wire.Uuid uuid;
               Wire.Keyword "block/title",Wire.String "Same title"])) in
  let target = page "menu-target" and current = page "current-route" in
  let sidebar = ref None in
  let menu = S.mount ~registry ~profile
    ~initial:{Model.initial with repo=Some "menu-fixture";route_page=Some current}
    ~reducer:(fun m () -> m) ~view:(fun ctx ms _ ->
      let state value = Signal.state ctx.Lui_ui.ui_scheduler value in
      let st : Sidebar_state.t =
        {favorites=state [target];home_page=state None;favorite_drop=state None;recents=state [];nav_checked=state [];
         nav_tag_uuids=state [];
         open_menu=state "";groups_collapsed=state [];
         left_width=state 246.;viewport_w=state 1440.} in
      sidebar:=Some st;Sidebar_state.st_ref:=Some st;Sidebar_state.model_signal:=Some ms;
      Lui_elements.column (Page_menu.page_items target @ [Left_sidebar_view.nav_edit_menu st])) () in
  let st = Option.get !sidebar in
  let item = nodes menu |> List.filter (fun n -> n.M.kind="menu-item")
    |> List.sort (fun a b -> Int.compare a.M.id b.M.id) |> List.hd in
  let label () = M.string_prop (List.find (fun n -> n.M.id=item.M.id) (nodes menu)) "text" in
  check "page menu reflects the target favorite instead of the current route"
    (label ()=Some (I18n.t "page/unfavorite"));
  check "navigation checkbox menu uses the translated Pages label"
    (List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "nav.all-pages/label")) (nodes menu));
  Runtime.signal_set st.favorites [current]; S.flush menu;
  check "page menu reacts to favorite changes without remounting its row"
    (label ()=Some (I18n.t "page/add-to-favorites"));
  Runtime.signal_set st.favorites [target]; S.flush menu;
  check "page menu restores the target's favorite label with the same row identity"
    (label ()=Some (I18n.t "page/unfavorite"));
  let queried = ref [] in
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun name args ->
      queried:=(name,args)::!queried;
      Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  Runtime.read_model:=(fun () -> Lui_app.model menu.S.app);
  Runtime.app_send:=(fun _ -> false);
  S.press menu item.M.id;
  check "page menu favorite action queries its target UUID"
    (List.exists (function
      | "thread-api/favorited-page?",[_;Wire.Uuid "menu-target"] -> true
      | _ -> false) !queried);
  check "page menu favorite action does not query the current route UUID"
    (not (List.exists (function
      | "thread-api/favorited-page?",[_;Wire.Uuid "current-route"] -> true
      | _ -> false) !queried));
  ignore (Lui_app.dispose menu.S.app);
  Sidebar_state.st_ref:=previous_sidebar;Sidebar_state.model_signal:=previous_sidebar_model;
  Runtime.read_model:=previous_model;Runtime.worker:=previous_worker;Runtime.app_send:=previous_send;
  List.iter (fun (name, title, query, expected) ->
    let palette = mount (fun ms ->
      let item : Cmdk_state.item =
        { ikey = name; idx = 0; gid = G_recently_updated; ititle = title
        ; info = None; header = None; iicon = None; inline_icon = None; isc = ""; ibadge = No_badge
        ; act = Open_page name; ihl = false; imouse = false; iq = query } in
      let item_s = Signal.state (Signal.signal_owner ms) item in
      Cmdk_view.hl_span "label" (Signal.value item_s) (fun it -> it.Cmdk_state.ititle)) in
    let runs = nodes palette
      |> List.sort (fun a b -> Int.compare a.M.id b.M.id)
      |> List.filter_map (fun n -> M.string_prop n "text") in
    check ("command palette preserves Unicode text and spacing: " ^ name)
      (runs = expected);
    ignore (Lui_app.dispose palette.S.app))
    [ "date", "Oct 17th, 2026", "", ["Oct 17th, 2026"]
    ; "highlighted date", "Oct 17th, 2026", "17th",
        ["Oct "; "17th"; ", 2026"]
    ; "Unicode", U.chinese_cafe_grin, U.cafe_nfc,
        [{js|中文 |js}; U.cafe_nfc; {js| 😀|js}]
    ; "existing spaces", {js|a b  c|js}, "", [{js|a b  c|js}]
    ; "empty", "", "", [] ];
  List.iter (fun value ->
    List.iter (fun (name, view) ->
      let rendered = mount view in
      let text = nodes rendered |> List.filter_map (fun n -> M.string_prop n "text") in
      check (name ^ " preserves runtime Unicode: " ^ value) (text=[value]);
      ignore (Lui_app.dispose rendered.S.app))
      [ "settings shortcut", (fun _ -> Settings_controls.kbd_seq
          ~key:"unicode" ~binding:"custom" [value])
      ; "context menu shortcut", (fun _ -> Popups_view.cm_shortcut_el ("custom",[value]))
      ; "journal format menu", (fun ms -> Lui_elements.scoped (fun context ->
          let state = Signal.state (Signal.signal_owner ms) true in
          (Settings_page.dfmt_menu ~scope:context.Lui_ui.ui_scope ~key:"unicode" state [value] value))) ])
    [ {js|中文|js}; U.cafe_nfc; U.e_nfd; {js|😀|js}; {js|a b|js} ];
  check "The canonical English help link preserves its Unicode arrow"
    (I18n.t "settings.editor/preferred-outdenting-tip-more" = {js|→ Learn more|js});
  let chosen = ref None in
  let picker = mount (fun _ ->
      Icon_picker.picker_view ~del:true ~emoji_only:false
        ~on_chosen:(fun c -> chosen := Some c) ~close:(fun () -> ())) in
  let buttons () = List.filter (fun n -> n.M.kind = "button") (nodes picker) in
  let labelled () = List.for_all (fun n ->
      P.node_properties_supported P.Button (button_properties n)) (buttons ()) in
  check "icon picker buttons satisfy the host label contract" (labelled ());
  let presets () = List.filter (fun n -> class_has n "it") (buttons ()) in
  check "icon color presets start closed" (presets () = []);
  let trigger = List.find (fun n -> class_has n "color-picker") (buttons ()) in
  S.press picker trigger.M.id;
  eqi "palette trigger opens every preset" 9 (List.length (presets ()));
  check "color preset buttons satisfy the host label contract" (labelled ());
  S.press picker trigger.M.id;
  check "palette trigger closes presets" (presets () = []);
  S.press picker trigger.M.id;
  (match List.find_opt (fun n -> button_label n = Some (I18n.t1 "icon/color-value" "#6e7b8b")) (presets ()) with
   | Some n -> S.press picker n.M.id
   | None -> check "gray preset exists" false);
  check "selecting a preset closes the palette" (presets () = []);
  eqs "selected icon color is persisted" "#6e7b8b"
    (Option.value (Ui_services.storage_get "ls-icon-color-preset") ~default:"");
  List.iter (fun n ->
    if n.M.kind = "virtual-list" then
      match Hashtbl.find_opt n.M.props "virtual-generation" with
      | Some (P.IntValue epoch) -> S.dispatch picker (P.VirtualWindow (n.M.id, epoch, 0, 20, []))
      | _ -> ()) (nodes picker);
  let icon = List.find_opt (fun n -> class_has n "ls-emoji-cell") (buttons ()) in
  (match icon with
   | Some n -> S.press picker n.M.id;
       check "selected icon carries the preset color"
         (match !chosen with Some (Icon_picker.Tabler (_, Some "#6e7b8b")) -> true | _ -> false)
   | None -> check "icon picker renders icon buttons" false);
  ignore (Lui_app.dispose picker.S.app);
  restore_storage "ls-icon-color-preset" previous_preset;
  List.iter (fun fail ->
    let accepted = ref [] and closed = ref 0 in
    let terminal = mount (fun _ ->
      Icon_picker.picker_view ~del:true ~emoji_only:false
        ~on_chosen:(fun choice ->
          accepted := choice :: !accepted;
          if fail then failwith "icon selection failed")
        ~close:(fun () -> incr closed)) in
    check "An unopened icon choice has no commit" (!accepted=[] && !closed=0);
    let choices = nodes terminal |> List.filter (fun n ->
      n.M.kind="button" && class_has n "ls-emoji-cell") in
    let activate node =
      try S.press terminal node.M.id with Failure _ -> () in
    activate (List.hd choices);
    activate (List.hd choices);
    activate (List.nth choices 1);
    check (if fail then "Failed icon selection remains terminal before teardown"
           else "One icon selection cannot commit again before teardown")
      (List.length !accepted=1 && !closed=1);
    ignore (Lui_app.dispose terminal.S.app)) [false;true];
  restore_storage "ls-icons-used" previous_used;
  let menu_row_style row =
    let is_destructive = M.string_prop row "variant" = Some "destructive" in
    let expected_bg =
      if is_destructive then Ui_theme.Semantic.danger_bg
      else "var(--lx-gray-05, hsl(var(--muted)))"
    in
    let expected_fg =
      if is_destructive then Ui_theme.Semantic.danger_text else "inherit"
    in
    Hashtbl.find_opt row.M.props "corner-radius" = Some (P.IntValue 4)
    && M.string_prop row "font-size" = Some "0.875rem"
    && M.string_prop row "hover-background" = Some expected_bg
    && M.string_prop row "hover-foreground" = Some expected_fg
    && M.string_prop row "focus-within-background" = Some expected_bg
  in
  let property_row = Wire.Map
    [ Wire.Keyword "property-id", Wire.Keyword "user.property/T98MenuNumber"
    ; Wire.Keyword "property", Wire.Map
        [ Wire.Keyword "block/uuid", Wire.Uuid "menu-number-property"
        ; Wire.Keyword "block/title", Wire.String "T98MenuNumber"
        ; Wire.Keyword "logseq.property/type", Wire.Keyword "number" ]
    ; Wire.Keyword "value", Wire.Int 42 ] in
  let property_menu_close_count = ref 0 in
  let property_menu = mount (fun _ -> Properties_menu.menu_view
    ~owner_uuid:"menu-number-owner" ~owner_id:None ~owner_is_tag:false
    ~owner_title:"Menu fixture" ~refresh:(fun () -> ())
    ~close:(fun () -> incr property_menu_close_count) property_row) in
  let surface = List.find (fun n -> n.M.kind = "popover") (nodes property_menu) in
  check "property-name menu applies its 260px width and 6px padding to the surface"
    (Hashtbl.find_opt surface.M.props "width" = Some (P.IntValue 260)
     && Hashtbl.find_opt surface.M.props "padding" = Some (P.IntValue 6)
     && M.string_prop surface "foreground" = Some "inherit");
  let property_items = List.filter (fun n -> n.M.kind = "menu-item") (nodes property_menu) in
  check "property-name rows share rounded, non-inverted hover and keyboard styling"
    (property_items <> [] && List.for_all menu_row_style property_items);
  let name_row = List.find (fun node ->
    M.string_prop node "accessibility-label" = Some (I18n.t "property/name")) property_items in
  let single_line value =
    List.exists (fun node ->
      M.string_prop node "text" = Some value
      && M.string_prop node "white-space" = Some "nowrap"
      && M.string_prop node "text-overflow" = Some "ellipsis"
      && M.string_prop node "overflow" = Some "hidden") (nodes property_menu) in
  check "Property names and menu labels share the single-line layout"
    (not (Hashtbl.mem name_row.M.props "min-height")
     && List.for_all single_line
          [I18n.t "property/name"; "T98MenuNumber"; I18n.t "property/ui-position";
           I18n.t "property/type-number"; I18n.t "property/hide-empty-value"]);
  let position_row = List.find (fun node ->
    M.string_prop node "accessibility-label" = Some (I18n.t "property/ui-position")) property_items in
  check "UI position exposes the property submenu trigger identifier used by native painting"
    (Option.fold ~none:false ~some:(String.starts_with ~prefix:"property-submenu-trigger-")
       (M.string_prop position_row "accessibility-identifier"));
  let popover_count () = List.length (List.filter (fun node -> node.M.kind = "popover")
    (nodes property_menu)) in
  let window : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
  let previous_timeout : Js.Json.t = Stub_dom.get_field window "setTimeout"
  and previous_clear : Js.Json.t = Stub_dom.get_field window "clearTimeout" in
  let pending_timers = ref [] and next_timer = ref 0 in
  Stub_dom.set_field window "setTimeout" (fun f _ ->
    incr next_timer;
    pending_timers := (!next_timer, f) :: !pending_timers;
    !next_timer);
  Stub_dom.set_field window "clearTimeout" (fun id ->
    pending_timers := List.filter (fun (timer, _) -> timer <> id) !pending_timers);
  Fun.protect
    ~finally:(fun () ->
      Stub_dom.set_field window "setTimeout" previous_timeout;
      Stub_dom.set_field window "clearTimeout" previous_clear)
    (fun () ->
      let fire_timers () =
        let ready = List.rev !pending_timers in
        pending_timers := [];
        List.iter (fun (_, f) -> f ()) ready;
        S.flush property_menu
      in
      S.dispatch property_menu (P.PointerEnter position_row.M.id);
      check "Hovering UI position waits for its submenu dwell" (popover_count () = 1);
      fire_timers ();
      check "Hovering UI position opens its submenu after the dwell" (popover_count () = 2);
      let submenu () = List.find (fun node ->
        node.M.kind = "popover" && node.M.id <> surface.M.id) (nodes property_menu) in
      check "UI position keeps menu navigation" (M.string_prop (submenu ()) "role" = Some "menu");
      let hide_row = List.find (fun node ->
        M.string_prop node "accessibility-label" = Some (I18n.t "property/hide-by-default")) property_items in
      S.dispatch property_menu (P.PointerLeave position_row.M.id);
      S.dispatch property_menu (P.PointerEnter hide_row.M.id);
      check "Crossing Hide by default en route to a lower position keeps the submenu open"
        (popover_count () = 2);
      S.dispatch property_menu (P.PointerLeave hide_row.M.id);
      S.dispatch property_menu (P.PointerEnter (submenu ()).M.id);
      fire_timers ();
      check "Entering the UI-position submenu cancels its close grace" (popover_count () = 2);
      let panel = (submenu ()).M.id in
      S.dispatch property_menu (P.PointerEnter position_row.M.id);
      S.dispatch property_menu (P.PointerLeave panel);
      fire_timers ();
      check "Returning through the overlap keeps the submenu open over its trigger"
        (popover_count () = 2);
      S.dispatch property_menu (P.PointerEnter panel);
      S.dispatch property_menu (P.PointerLeave position_row.M.id);
      fire_timers ();
      check "Crossing the overlap keeps the submenu open over its panel" (popover_count () = 2);
      S.dispatch property_menu (P.PointerLeave panel);
      fire_timers ();
      check "Leaving both surfaces closes the submenu" (popover_count () = 1);
      S.dispatch property_menu (P.PointerEnter position_row.M.id);
      fire_timers ();
      S.press property_menu position_row.M.id;
      check "Pressing an open UI-position row closes only its submenu" (popover_count () = 1);
      let default_row = List.find (fun node ->
        M.string_prop node "accessibility-label" = Some (I18n.t "property/default-value")) property_items in
      S.dispatch property_menu (P.PointerEnter default_row.M.id);
      fire_timers ();
      check "Hovering Default value opens a form without menu autofocus"
        (M.string_prop (submenu ()) "role" = Some "dialog");
      S.dispatch property_menu (P.PointerEnter name_row.M.id);
      check "Hovering another trigger closes its sibling submenu during the dwell"
        (popover_count () = 1);
      fire_timers ();
      check "The mounted rename popup belongs to the property configuration menu"
        (List.assoc_opt "data-property-menu-part"
           (P.data_attrs_decode (Option.get (M.string_prop (submenu ()) "data-attrs"))) = Some "nested");
      check "Hovering Property name opens the rename form beside the root menu"
        (popover_count () = 2
         && M.string_prop (submenu ()) "role" = Some "dialog"
         && List.exists (fun node -> node.M.kind = "text-field"
           && M.string_prop node "text" = Some "T98MenuNumber") (nodes property_menu)));
  S.press property_menu name_row.M.id;
  check "Pressing an open property-name row closes only the rename form"
    (popover_count () = 1);
  S.press property_menu name_row.M.id;
  check "Activating the property-name menu's first row opens the rename form"
    (List.exists (fun node -> node.M.kind = "text-field"
      && M.string_prop node "text" = Some "T98MenuNumber") (nodes property_menu));
  let dispatch_stub_event target name =
    let dispatch : Js.Json.t -> bool = Stub_dom.get_field target "dispatchEvent" in
    ignore (dispatch (Stub_dom.make_event ~target name)) in
  let menu_part = Stub_dom.make_element "div" in
  (Stub_dom.get_field menu_part "setAttribute" : string -> string -> unit)
    "data-property-menu-part" "true";
  dispatch_stub_event menu_part "mousedown";
  check "Pressing inside a nested property popup does not close the configuration menu"
    (!property_menu_close_count = 0);
  dispatch_stub_event (Stub_dom.make_element "div") "mousedown";
  check "One outside press closes a property configuration menu even while a nested popup is open"
    (!property_menu_close_count = 1);
  ignore (Lui_app.dispose property_menu.S.app);
  List.iter (fun empty ->
    let shared_menu = mount (fun _ -> Lui_elements.dropdown_menu_view
      (Ui_components.dropdown_menu ~key:"shared-menu-style"
         (if empty then [] else
           [ Ui_components.dropdown_menu_item ~text:"Enabled" []
           ; Ui_components.dropdown_menu_item ~text:"Disabled" ~disabled:true [] ]))) in
    let surface = List.find (fun n -> n.M.kind = "dropdown-menu") (nodes shared_menu) in
    check "shared dropdown surfaces retain typed chrome even without rows"
      (Hashtbl.find_opt surface.M.props "padding" = Some (P.IntValue 4)
       && M.string_prop surface "overflow" = Some "auto"
       && M.string_prop surface "font-size" = Some "0.875rem"
       && class_has surface "ui__dropdown-menu-content");
    let rows = List.filter (fun n -> n.M.kind = "menu-item") (nodes shared_menu) in
    check "enabled and disabled restricted rows receive the shared style"
      (List.for_all menu_row_style rows);
    ignore (Lui_app.dispose shared_menu.S.app)) [false;true];
  let popup = mount (fun _ ->
    Ui_components.popover_card ~key:"server-menu" ~anchor:`below ~anchor_alignment:`end_
      ~on_dismiss:(fun _ -> ())
      [Lui_elements.link ~url:"http://127.0.0.1:12315" ~text:"http://127.0.0.1:12315" []]) in
  let surface = List.find (fun n -> n.M.kind = "popover") (nodes popup) in
  check "popover cards provide menu typography for unstyled content"
    (M.string_prop surface "font-size" = Some "0.875rem"
     && M.string_prop surface "line-height" = Some "1.25rem");
  ignore (Lui_app.dispose popup.S.app);
  let custom_menu = mount (fun _ -> Lui_elements.dropdown_menu_view
    (Ui_components.dropdown_menu ~key:"custom-menu-style"
      [ Ui_components.dropdown_menu_item ~text:"Custom"
          ~style:(Lui_elements.Slot_style.make ~hover_background:"custom-background"
            ~hover_foreground:"custom-foreground" ()) [] ])) in
  let custom_row = List.find (fun n -> n.M.kind = "menu-item") (nodes custom_menu) in
  check "authored menu styles override shared colors without dropping row geometry"
    (M.string_prop custom_row "hover-background" = Some "custom-background"
     && M.string_prop custom_row "hover-foreground" = Some "custom-foreground"
     && Hashtbl.find_opt custom_row.M.props "corner-radius" = Some (P.IntValue 4));
  ignore (Lui_app.dispose custom_menu.S.app);
  let actions = ref 0 in
  let menu = mount (fun _ -> Menu_item.dots_menu ~key:"parity-actions"
      [ "", "Enabled", false, (fun () -> incr actions)
      ; "", "Disabled", true, (fun () -> incr actions) ]) in
  let trigger = List.find (fun n -> class_has n "graph-action-btn") (nodes menu) in
  check "graph and member action triggers have an accessible label"
    (P.node_properties_supported P.Button (button_properties trigger));
  let menu_nodes () = List.filter (fun n -> n.M.kind = "dropdown-menu") (nodes menu) in
  S.press menu trigger.M.id;
  eqi "action trigger opens one menu" 1 (List.length (menu_nodes ()));
  check "open action trigger announces expanded state"
    (match M.string_prop trigger "data-attrs" with
     | Some raw -> Str_util.contains raw "aria-expanded" && Str_util.contains raw "true"
     | None -> false);
  S.press menu trigger.M.id;
  check "action trigger toggles the menu closed" (menu_nodes () = []);
  S.press menu trigger.M.id;
  let disabled = List.find (fun n -> M.string_prop n "text" = Some "Disabled") (nodes menu) in
  check "disabled menu actions are disabled at the host boundary"
    (Hashtbl.find_opt disabled.M.props "enabled" = Some (P.BoolValue false));
  eqi "no action fires when the menu opens" 0 !actions;
  check "disabled menu action keeps the menu open" (menu_nodes () <> []);
  let enabled = List.find (fun n -> M.string_prop n "text" = Some "Enabled") (nodes menu) in
  S.press menu enabled.M.id;
  eqi "enabled menu action is invoked once" 1 !actions;
  check "enabled menu action closes its menu" (menu_nodes () = []);
  ignore (Lui_app.dispose menu.S.app);
  let standard_item = mount (fun _ ->
      Menu_item.el ~key:"parity-menu-item" ~icon:(Icons.name_ref "search")
        ~label:"Action" ~on_click:(fun () -> ()) ()) in
  let standard_row = List.find (fun n -> n.M.kind = "menu-item") (nodes standard_item) in
  check "shared menu rows carry typed icon spacing"
    (Hashtbl.find_opt standard_row.M.props "gap" = Some (P.IntValue 4)
     && Hashtbl.find_opt standard_row.M.props "padding-horizontal" = Some (P.IntValue 8));
  ignore (Lui_app.dispose standard_item.S.app);
  let language_view _ = Lui_elements.scoped (fun ctx ->
    let label = Signal.state ctx.Lui_ui.ui_scheduler "English" in
    (Settings_view.lang_trigger ~ctx ~key:"parity-language" ~height:40
      ~st:label))
  in
  let language = mount language_view in
  let trigger = List.find (fun n -> n.M.kind = "select") (nodes language) in
  check "the language picker distinguishes hover, press and rest"
    (M.string_prop trigger "hover-background" = Some Ui_components.control_hover
     && M.string_prop trigger "pressed-background" = Some Ui_components.control_pressed
     && M.string_prop trigger "hover-border" <> M.string_prop trigger "border-color");
  S.press language trigger.M.id;
  check "an expanded language picker keeps its active surface when the pointer leaves"
    (M.string_prop trigger "background" = Some Ui_components.control_hover);
  check "settings language picker opens"
    (List.exists (fun n -> n.M.kind = "dropdown-menu") (nodes language));
  let options = List.filter (fun n -> n.M.kind = "menu-item") (nodes language) in
  check "language options reserve a leading selection slot on every host"
    (options <> [] && List.for_all (fun n ->
         M.string_prop n "selection-placement" = Some "leading"
         && Hashtbl.find_opt n.M.props "padding-horizontal" = Some (P.IntValue 8)
         && Hashtbl.find_opt n.M.props "gap" = Some (P.IntValue 8)) options);
  check "Settings language options use shared non-inverted hover colors"
    (options <> [] && List.for_all (fun node ->
      menu_row_style node && M.string_prop node "foreground" = Some "inherit") options);
  ignore (Lui_app.dispose language.S.app);
  let reopened = mount language_view in
  check "reopening settings starts with its language picker closed"
    (not (List.exists (fun n -> n.M.kind = "dropdown-menu") (nodes reopened)));
  ignore (Lui_app.dispose reopened.S.app);
  let key_event ?(meta = false) ?(ctrl = false) ?(shift = false) ?(composing = false) key =
    { Ui_services.x = 0.; y = 0.; shift; meta; ctrl;
      alt = false; composing; key = Some key; key_char = None;
      buttons = 0; button = 0;
      repeat = false; movement_x = 0.; movement_y = 0.; default_prevented = false;
      target = None; touches = []; detail = (fun _ -> None);
      detail_json = (fun _ -> None); clipboard_get = (fun _ -> "");
      clipboard_snapshot = (fun () -> Ui_services.empty_clipboard_snapshot); clipboard_set = (fun _ _ -> ()); data_transfer_get = (fun _ -> "");
      files = []; has_files = false; prevent_default = (fun () -> ());
      stop_propagation = (fun () -> ()); stop_immediate = (fun () -> ()) }
  in
  let previous_view_overlays = !Properties_state.view_overlays_state in
  Properties_state.view_overlays_state := None;
  let escape_owner = mount (fun _ -> Properties_view.overlays) in
  let dismissed = ref 0 in
  let close_escape_owner () =
    incr dismissed;
    Properties_state.remove_view_overlay "escape-owner" in
  ignore (Properties_state.push_view_overlay_ctxfree ~transient:true ~key:"escape-owner"
    ~on_escape:close_escape_owner
    ~view:(Lui_elements.popover ~role:`dialog
      ~target:(Anchor {side=`below; source=Parent; align=`start; offset=0.; align_offset=0.})
      ~on_dismiss:(fun _ -> close_escape_owner ())
      [Lui_elements.text ~value:"Outer property surface" []]));
  S.flush escape_owner;
  let surface = List.find (fun n -> n.M.kind = "popover") (nodes escape_owner) in
  Properties_view.on_keydown (key_event "Escape");
  S.flush escape_owner;
  check "Document property shortcuts leave Escape dismissal to the mounted layer"
    (!dismissed = 0 && Properties_state.view_overlay_open ());
  if Properties_state.view_overlay_open () then
    S.dispatch escape_owner (P.Dismiss surface.M.id);
  check "The mounted property surface still owns its dismissal callback"
    (!dismissed = 1 && not (Properties_state.view_overlay_open ()));
  ignore (Lui_app.dispose escape_owner.S.app);
  Properties_state.view_overlays_state := previous_view_overlays;
  let previous_tip = !Tooltip.state and previous_armed = !Tooltip.armed_on
  and previous_timer = !Tooltip.timer in
  let pending = ref [] and next_timer = ref 0 and flushes = ref 0 in
  let window : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
  let document : Js.Json.t = Stub_dom.get_field Stub_dom.global "document" in
  let previous_timeout : Js.Json.t = Stub_dom.get_field window "setTimeout"
  and previous_clear : Js.Json.t = Stub_dom.get_field window "clearTimeout" in
  let previous_query : string -> Js.Json.t = Stub_dom.get_field document "querySelector" in
  let bubble = Stub_dom.make_element "div" in
  Stub_dom.set_field bubble "getBoundingClientRect" (fun () ->
    Js.Json.object_ (Js.Dict.fromList ["x",Js.Json.number 0.;"y",Js.Json.number 0.;
      "width",Js.Json.number 120.;"height",Js.Json.number 28.]));
  Stub_dom.set_field window "setTimeout" (fun f _ ->
    incr next_timer;pending:=(!next_timer,f)::!pending;!next_timer);
  Stub_dom.set_field window "clearTimeout" (fun id ->
    pending:=List.filter (fun (i,_) -> i<>id) !pending);
  Stub_dom.set_field document "querySelector" (fun q ->
    if q="#lui-tooltip" then bubble else previous_query q);
  let base = Ui_services.dom_body () in
  let connected = ref true in
  let trigger_pending = ref false in
  let trigger token tag attrs =
    let rec el = {base with token;tag=(fun () -> String.uppercase_ascii tag);
      id=(fun () -> string_of_int token);attr=(fun k -> List.assoc_opt k attrs);
      closest=(fun _ -> Some el);contains=(fun other -> other.Ui_services.token=token);
      connected=(fun () -> !connected);
      rect=(fun () -> if !trigger_pending then 0.,0.,0.,0. else 100.,100.,32.,32.);
      rect_pending=(fun () -> !trigger_pending)} in el in
  let button = trigger 901 "button" ["aria-label","Search"] in
  let toolbar = trigger 902 "div" ["role","toolbar";"aria-label","Selection actions"] in
  let tip_layer = ref None in
  let tooltip = mount (fun ms ->
    let layers = List.init 3 (fun _ -> Signal.state (Signal.signal_owner ms) false) in
    tip_layer := Some layers;
    Tooltip.state:=Some (Signal.state (Signal.signal_owner ms) None);
    Tooltip.armed_on:=None;Tooltip.timer:= -1;
    let open Lui_elements in
    column [Tooltip.el;
      if_ ~test:(Signal.value (List.nth layers 0)) (popover ~role:`menu ~target:(At (10.,10.)) []);
      if_ ~test:(Signal.value (List.nth layers 1)) (dialog ~text:"Tooltip dialog fixture" []);
      if_ ~test:(Signal.value (List.nth layers 2)) (popover ~role:`dialog ~target:(At (10.,10.)) [])]) in
  let set_tip_layer kind =
    List.iteri (fun index state -> Signal.set state (index + 1 = kind)) (Option.get !tip_layer);
    S.flush tooltip in
  Runtime.app_flush:=(fun () -> incr flushes;S.flush tooltip);
  let move target = Tooltip.on_mousemove {(key_event "") with key=None;target} in
  let fire () = let ready=List.rev !pending in pending:=[];List.iter (fun (_,f) -> f ()) ready in
  let shown () = Runtime.signal_get (Option.get !Tooltip.state) in
  Fun.protect ~finally:(fun () ->
    Tooltip.hide ();ignore (Lui_app.dispose tooltip.S.app);
    Tooltip.state:=previous_tip;Tooltip.armed_on:=previous_armed;Tooltip.timer:=previous_timer;
    Stub_dom.set_field window "setTimeout" previous_timeout;
    Stub_dom.set_field window "clearTimeout" previous_clear;
    Stub_dom.set_field document "querySelector" previous_query) (fun () ->
    move (Some toolbar);
    check "an accessible toolbar is not an implicit tooltip trigger" (List.length !pending=0);
    fire ();
    check "hovering popup ancestry never shows a toolbar name" (shown ()=None);
    Tooltip.hide ();pending:=[];
    move (Some button);
    check "button tooltip waits for its hover delay" (shown ()=None && List.length !pending=1);
    fire ();S.flush tooltip;
    check "the delayed tooltip mounts its button label"
      (List.exists (fun n -> M.string_prop n "text"=Some "Search") (nodes tooltip));
    fire ();
    let before = !flushes in
    move (Some button);
    check "moving within a shown tooltip trigger preserves its timer and content"
      (List.length !pending=0 && shown ()<>None && !flushes=before);
    move None;
    check "leaving the document target hides and disarms the tooltip"
      (shown ()=None && !Tooltip.armed_on=None && List.length !pending=0);
    let before = !flushes in
    let blank = {base with closest=(fun _ -> None)} in
    move (Some blank);move (Some blank);
    check "unlabelled pointer moves do not request redundant UI flushes" (!flushes=before);
    move (Some button);connected:=false;fire ();
    check "a detached trigger cannot display after its delay" (shown ()=None);
    connected:=true;Tooltip.hide ();pending:=[];
    let rec measured_button =
      { button with
        rect = (fun () ->
          let rect = button.Ui_services.rect () in
          (* The native host consumes a completed measurement when read. *)
          trigger_pending := true;
          rect)
      ; closest = (fun _ -> Some measured_button) } in
    trigger_pending:=true;move (Some measured_button);fire ();
    check "an unmeasured anchor never flashes a tooltip at zero coordinates"
      (shown ()=None && List.length !pending=1);
    trigger_pending:=false;fire ();
    check "resolved anchor geometry places the tooltip below its button"
      (Option.map (fun t -> t.Tooltip.tip_x,t.tip_y) (shown ())=Some (116.,132.));
    fire ();
    check "placement waits for the trigger measurement refreshed after the anchor read"
      (Option.map (fun t -> t.Tooltip.tip_visible) (shown ())=Some false
       && List.length !pending=1);
    trigger_pending:=false;fire ();
    check "the refreshed trigger measurement completes placement"
      (Option.map (fun t -> t.Tooltip.tip_visible) (shown ())=Some true);
    Tooltip.hide ();pending:=[];
    trigger_pending:=true;move (Some button);fire ();Tooltip.hide ();
    trigger_pending:=false;fire ();
    check "dismissal while measuring the trigger cancels deferred mounting" (shown ()=None);
    Tooltip.hide ();pending:=[];
    move (Some button);fire ();
    let stale = (match !pending with (_,f)::_ -> Some f | [] -> None) in
    Tooltip.hide ();
    check "dismissal cancels pending placement work" (List.length !pending=0);
    Option.iter (fun f -> f ()) stale;
    check "a dequeued placement cannot resurrect a dismissed tooltip" (shown ()=None);
    Tooltip.hide ();pending:=[];
    move (Some button);fire ();
    let stale = (match !pending with (_,f)::_ -> Some f | [] -> None) in
    Tooltip.hide ();move (Some button);
    Option.iter (fun f -> f ()) stale;
    check "old placement cannot bypass the delay after re-entering the same anchor"
      (shown ()=None && List.length !pending=1);
    Tooltip.hide ();pending:=[];
    move (Some button);fire ();
    let stale = (match !pending with (_,f)::_ -> Some f | [] -> None) in
    let other = trigger 906 "button" ["aria-label","Other action"] in
    move (Some other);fire ();
    Option.iter (fun f -> f ()) stale;
    check "old placement cannot replace the new anchor's content"
      (Option.map (fun t -> t.Tooltip.tip_label) (shown ())=Some "Other action");
    Tooltip.hide ();pending:=[];
    let suppressed = trigger 903 "button" ["aria-label","Accessible name";"data-tooltip",""] in
    move (Some suppressed);
    check "explicit suppression does not arm a tooltip timer" (List.length !pending=0);
    Tooltip.hide ();pending:=[];
    let explicit = trigger 904 "div" ["aria-label","Name";"data-tooltip","Explicit tip"] in
    move (Some explicit);fire ();
    check "explicit tooltip text can describe a non-button and owns its label"
      (Option.map (fun t -> t.Tooltip.tip_label) (shown ())=Some "Explicit tip");
    List.iter (fun kind ->
      Tooltip.hide (); pending:=[];
      move (Some button);
      let stale = List.map snd !pending in
      set_tip_layer kind;
      move (Some button); fire ();
      List.iter (fun callback -> callback ()) stale;
      check "An open menu, popup or dialog suppresses trigger tooltips and stale timers"
        (shown ()=None && !pending=[]);
      set_tip_layer 0;
      move (Some button); fire ();
      check "Closing the surface restores normal tooltip delay and display" (shown ()<>None))
      [1;2;3]);
  let keymap_state = ref None in
  let keymap = mount (fun _ -> Lui_elements.scoped (fun context ->
    let state = Signal.state context.Lui_ui.ui_scheduler (Settings_shortcuts.initial_keymap ()) in
    keymap_state := Some state;
    (Settings_shortcuts.keymap_pane ~state ()))) in
  check "keycap modifier glyphs are ready for the host text runtime"
    (Keymap_record.keycaps "meta+shift+k" =
      [{js|⌘|js};{js|⇧|js};"K"]);
  let dynamic_key = {js|é|js} in
  check "keycaps preserve runtime Unicode key names"
    (Keymap_record.keycaps dynamic_key=[dynamic_key]);
  (* G4 keymap catalog parity with master Settings → Keymap (web). *)
  let catalog_ids =
    Keymap_data.items
    |> List.filter_map (function
         | Keymap_data.Shortcut row -> Some (Keymap_data.command_id row.title)
         | Keymap_data.Category _ -> None)
  in
  let localized_command_label id =
    Keymap_data.items
    |> List.find_map (function
         | Keymap_data.Shortcut row
           when Keymap_data.command_id row.title = id ->
             Some (Settings_shortcuts.keymap_label row)
         | _ -> None)
  in
  check "Tab shortcut commands use localized names"
    (List.map localized_command_label ["tabs/new";"tabs/next";"tabs/prev"]
     = [Some "New tab";Some "Next tab";Some "Previous tab"]);
  check "Keymap catalog omits toggle-document-mode (master has no category row)"
    (not (List.mem "ui/toggle-document-mode" catalog_ids));
  check "Keymap catalog omits goto-plugins (master has no category row)"
    (not (List.mem "ui/goto-plugins" catalog_ids));
  check "Keymap catalog omits removed go/graph-view"
    (not (List.mem "go/graph-view" catalog_ids));
  check "The retired property shortcut has no catalog entry or default binding"
    (not (List.mem "editor/jump" catalog_ids)
     && not (Keymap_data.Command_map.mem "editor/jump" Keymap_data.default_shortcuts));
  eqi "Keymap All filter matches the catalog count" 113
    (Keymap_data.count Keymap_data.All);
  let chord_binding id =
    match Keymap_data.default_shortcut id with
    | Keymap_data.Binds [binding] ->
        Keymap_data.binding_of_data ~mac:false binding
    | _ -> failwith ("expected one default binding for " ^ id)
  in
  check "search/re-index default is one mod+c mod+s chord, not alternatives"
    (let b = chord_binding "search/re-index" in
     b.Keymap_data.kind = "chord" && b.data = "ctrl+c ctrl+s");
  check "unlisted master handlers stay in chord dispatch"
    (Keymap_data.command_handler "ui/toggle-document-mode"
     = Some "global-non-editing-only"
     && Keymap_data.command_handler "ui/goto-plugins"
       = Some "global-non-editing-only"
     && Keymap_data.command_handler "ui/select-theme-color"
       = Some "global-non-editing-only");
  let header_keys () =
    let header = mount (fun _ -> Chrome.search_button ()) in
    let keys = nodes header |> List.find_map (fun n ->
      if n.M.kind="button" then Option.bind (M.string_prop n "data-attrs")
        (fun encoded -> List.assoc_opt "data-tooltip-keys" (P.data_attrs_decode encoded))
      else None) in
    ignore (Lui_app.dispose header.S.app);keys in
  check "search tooltip emits decoded shortcut glyphs"
    (header_keys ()=Some {js|⌘ K|js});
  let help = mount (fun _ -> Help_view.shortcut_help ()) in
  let help_has_f8 () =
    S.flush help;
    let rec contains_f8 node =
      M.string_prop node "text" = Some "F8" ||
      List.exists contains_f8 (M.children help.S.tree node.M.id) in
    List.exists (fun n -> n.M.kind = "table" && contains_f8 n) (nodes help) in
  let stored_search_shortcut = Ui_services.storage_get "ls-shortcuts" in
  Ui_services.storage_set "ls-shortcuts" "{:go/search [\"f8\"]}";
  Keymap_data.reload_shortcuts ();
  check "shortcut reference shows the current search binding" (help_has_f8 ());
  check "search tooltip follows the configured binding" (header_keys ()=Some "F8");
  Ui_services.storage_set "ls-shortcuts" "{:go/search false}";
  Keymap_data.reload_shortcuts ();
  check "shortcut reference removes the disabled binding" (not (help_has_f8 ()));
  ignore (Lui_app.dispose help.S.app);
  check "disabled search binding has no shortcut keycaps" (header_keys ()=None);
  restore_storage "ls-shortcuts" stored_search_shortcut;
  Keymap_data.reload_shortcuts ();
  Runtime.app_flush:=(fun () -> S.flush keymap);
  let keymap_nodes () = nodes keymap in
  let keymap_rows () =
    List.filter (fun n -> class_has n "shortcut-row") (keymap_nodes ())
  in
  let input =
    List.find (fun n -> n.M.kind = "search-field") (keymap_nodes ())
  in
  let clear_buttons () =
    List.filter
      (fun n ->
        M.string_prop n "accessibility-label"
        = Some (I18n.t "keymap/clear-search"))
      (keymap_nodes ())
  in
  let category_headers () =
    List.filter (fun n -> class_has n "th") (keymap_nodes ())
  in
  let pill prefix =
    List.find
      (fun n ->
        match M.string_prop n "accessibility-label" with
        | Some text -> String.starts_with ~prefix text
        | None -> false)
      (keymap_nodes ())
  in
  let category_toggle () =
    List.find
      (fun n ->
        M.string_prop n "accessibility-label"
        = Some (I18n.t "keymap/toggle-categories-pane"))
      (keymap_nodes ())
  in
  let category_tools () =
    List.filter
      (fun n ->
        let label = M.string_prop n "accessibility-label" in
        label = Some (I18n.t "keymap/toggle-categories-pane")
        || label = Some (I18n.t "keymap/refresh-all"))
      (keymap_nodes ())
  in
  eqi "empty query shows category actions" 2 (List.length (category_tools ()));
  let categories =
    List.filter_map
      (function Keymap_data.Category label -> Some label | _ -> None)
      Keymap_data.items
  in
  eqi "unfiltered Keymap retains empty category headings"
    (List.length categories)
    (List.length (category_headers ()));
  let all_rows = List.length (keymap_rows ()) in
  S.text_changed keymap input.M.id "Undo";
  let undo_matches = List.length (keymap_rows ()) in
  S.text_changed keymap input.M.id "";
  let first_category () = List.hd (category_headers ()) in
  S.press keymap (first_category ()).M.id;
  check "individual category collapse leaves other commands visible"
    (List.length (keymap_rows ()) > 0 && List.length (keymap_rows ()) < all_rows);
  S.press keymap (category_toggle ()).M.id;
  eqi "global category toggle collapses a partly collapsed list" 0
    (List.length (keymap_rows ()));
  S.text_changed keymap input.M.id "Undo";
  eqi "search ignores category collapse" undo_matches (List.length (keymap_rows ()));
  eqi "query results hide category actions" 0 (List.length (category_tools ()));
  S.text_changed keymap input.M.id "";
  eqi "clearing search retains category collapse" 0
    (List.length (keymap_rows ()));
  eqi "clearing search restores category actions" 2
    (List.length (category_tools ()));
  S.press keymap (pill "Disabled").M.id;
  check "status filter shows commands independently of category collapse"
    (keymap_rows () <> [] && category_headers () = []);
  S.press keymap (pill "All").M.id;
  eqi "restoring All retains category collapse" 0 (List.length (keymap_rows ()));
  S.press keymap (first_category ()).M.id;
  check "individual expansion opens just one group"
    (List.length (keymap_rows ()) > 0 && List.length (keymap_rows ()) < all_rows);
  S.press keymap (category_toggle ()).M.id;
  eqi "global category toggle collapses a partly expanded list" 0
    (List.length (keymap_rows ()));
  S.press keymap (category_toggle ()).M.id;
  eqi "global category toggle expands every collapsed group" all_rows
    (List.length (keymap_rows ()));
  check "keymap initially hides query clear" (clear_buttons () = []);
  S.text_changed keymap input.M.id "Undo";
  check "keymap search uses fuzzy command identifiers and descriptions"
    (List.length (keymap_rows ()) > 1);
  check "query results flatten categories" (category_headers () = []);
  eqi "query results retain matches in their original categories" undo_matches
    (List.length (keymap_rows ()));
  check "query counts follow matching commands"
    (M.string_prop (pill "All") "accessibility-label"
    <> Some
         ((I18n.t "keymap/all")
         ^ {js| · |js}
         ^ string_of_int (Keymap_data.count Keymap_data.All)));
  eqi "nonempty query shows exactly one clear control" 1
    (List.length (clear_buttons ()));
  S.press keymap (pill "Disabled").M.id;
  eqi "filter applies to fuzzy query results" 1 (List.length (keymap_rows ()));
  S.press keymap (pill "Disabled").M.id;
  eqi "pressing the active filter restores all query results" undo_matches
    (List.length (keymap_rows ()));
  S.press keymap (pill "Disabled").M.id;
  (match clear_buttons () with
  | [ clear ] -> S.press keymap clear.M.id
  | _ -> ());
  check "query clear resets text without replacing the search field"
    (M.string_prop input "text" = Some ""
    && List.exists (fun n -> n.M.id = input.M.id) (keymap_nodes ()));
  check "query clear removes its control" (clear_buttons () = []);
  S.press keymap (pill "All").M.id;
  check "all without a query restores category headers"
    (category_headers () <> []);
  S.text_changed keymap input.M.id "zzzz-no-shortcut";
  check "empty keymap search shows its translated empty state"
    (List.exists
       (fun n ->
         M.string_prop n "text" = Some (I18n.t "keymap/no-matching-shortcuts"))
       (keymap_nodes ()));
  Settings_shortcuts.keymap_escape (Option.get !keymap_state);
  S.flush keymap;
  check "Escape clears shortcut search without replacing its owner"
    (M.string_prop input "text" = Some ""
     && List.exists (fun n -> n.M.id = input.M.id) (keymap_nodes ()));
  S.text_changed keymap input.M.id "  ";
  check "whitespace query restores categories and hides clear"
    (category_headers () <> [] && clear_buttons () = []);
  let key_search = List.find (fun n ->
      M.string_prop n "accessibility-label" = Some (I18n.t "keymap/search-by-keys")) (keymap_nodes ()) in
  let row_ids () = List.map (fun n -> n.M.id) (keymap_rows ()) |> List.sort Int.compare in
  let grouped_row_ids = row_ids () in
  S.press keymap key_search.M.id;
  check "opening the recorder preserves command row identity"
    (row_ids () = grouped_row_ids);
  let recorders = List.filter (fun n -> class_has n "shortcut-filter-popover") (keymap_nodes ()) in
  eqi "key search opens exactly one recorder" 1 (List.length recorders);
  check "recorder declares the shared 150 ms ease motion"
    (List.for_all
       (fun n -> M.string_prop n "transition" = Some "opacity 150ms ease, transform 150ms ease")
       recorders);
  check "the recorder exclusively owns keyboard input" (Keyboard_capture.active ());
  Keyboard_capture.dispatch (key_event ~meta:true "k");
  S.flush keymap;
  check "key events outside the recorder do not filter commands"
    (row_ids () = grouped_row_ids);
  let popover_target =
    { (Ui_services.dom_body ()) with
      Ui_services.closest =
        (fun selector ->
          if selector = ".shortcut-filter-popover"
          then Some (Ui_services.dom_body ())
          else None)
    }
  in
  Keyboard_capture.dispatch
    { (key_event ~meta:true "k") with target = Some popover_target };
  S.flush keymap;
  eqi "recording a shortcut filters commands" 1 (List.length (keymap_rows ()));
  check "dynamic recorder buttons satisfy the accessible-name contract"
    (List.for_all (fun n -> n.M.kind <> "button"
        || P.node_properties_supported P.Button (button_properties n)) (keymap_nodes ()));
  let module R = Keymap_record in
  let update strokes committed event = R.update ~strokes ~committed event in
  check "the plus key is distinct from the chord separator"
    (update [] false (key_event ~shift:true "+") = R.Set (["shift+="], false)
     && R.keycaps "shift+=" = [{js|⇧|js};"="]);
  check "shifted punctuation uses the same names as command bindings"
    (update [] false (key_event ~shift:true "?") = R.Set (["shift+/"], false));
  check "folded native Shift is restored for recorded modifiers"
    (update [] false (key_event ~meta:true "P") = R.Set (["meta+shift+p"], true));
  check "named keycaps retain their standard labels" (R.keycaps "delete" = ["Delete"]);
  check "modifier-only events do not alter recordings"
    (update ["g"] false (key_event "Shift") = R.Ignore);
  check "composition does not enter shortcut recordings"
    (update [] false (key_event ~composing:true "a") = R.Ignore);
  check "plain strokes append within a sequence"
    (update ["g"] false (key_event "j") = R.Set (["g";"j"], false));
  check "a committed sequence is replaced by the next stroke"
    (update ["g";"j"] true (key_event "k") = R.Set (["k"], false));
  check "modified strokes commit immediately"
    (update ["g"] false (key_event ~meta:true "k") = R.Set (["meta+k"], true));
  check "recordings stop at five strokes"
    (update ["a";"b";"c";"d";"e"] false (key_event "f") = R.Ignore);
  check "Backspace removes the last pending stroke"
    (update ["g";"j"] false (key_event "Backspace") = R.Set (["g"], false));
  check "Backspace clears committed strokes"
    (update ["g";"j"] true (key_event "Backspace") = R.Set ([], false));
  check "Escape dismisses recording without changing the filter"
    (update ["meta+k"] true (key_event "Escape") = R.Close);
  let filtered_row_ids = row_ids () in
  (match recorders with
   | [recorder] -> S.dismiss keymap recorder.M.id;
       check "dismissing the recorder preserves filtered command row identity"
         (row_ids () = filtered_row_ids);
       check "recorder dismissal retains the settings pane"
         (List.exists (fun n -> n.M.id = input.M.id) (keymap_nodes ()))
   | _ -> ());
  ignore (Lui_app.dispose keymap.S.app);
  check "recorder disposal releases keyboard capture" (not (Keyboard_capture.active ()));
  let reopened_keymap = mount (fun _ -> Settings_shortcuts.keymap_pane ()) in
  eqi "remounting Keymap restores every command" all_rows
    (List.length (List.filter (fun n -> class_has n "shortcut-row") (nodes reopened_keymap)));
  eqi "remounting Keymap retains every empty heading" (List.length categories)
    (List.length (List.filter (fun n -> class_has n "th") (nodes reopened_keymap)));
  ignore (Lui_app.dispose reopened_keymap.S.app);
  let previous_shortcuts = Ui_services.storage_get "ls-shortcuts" in
  Ui_services.storage_set "ls-shortcuts"
    "{:ui/toggle-left-sidebar [\"f8\"]}";
  let configured_keymap = mount (fun _ -> Settings_shortcuts.keymap_pane ()) in
  let configured_nodes () = nodes configured_keymap in
  let configured_binding () =
    List.find_opt (fun n -> M.string_prop n "text" = Some "F8")
      (configured_nodes ())
  in
  check "stored custom shortcut is shown by the real Keymap view"
    (configured_binding () <> None);
  let custom_label = (I18n.t "keymap/custom") ^ {js| · 1|js} in
  let custom_pill () = List.find (fun n ->
      M.string_prop n "accessibility-label" = Some custom_label)
      (configured_nodes ()) in
  check "stored custom shortcut contributes to the Custom count"
    (List.exists (fun n -> M.string_prop n "accessibility-label"
       = Some custom_label) (configured_nodes ()));
  (match List.find_opt (fun n -> M.string_prop n "accessibility-label"
       = Some custom_label) (configured_nodes ()) with
   | Some _ ->
       S.press configured_keymap (custom_pill ()).M.id;
       eqi "Custom filter contains the stored command" 1
         (List.length (List.filter (fun n -> class_has n "shortcut-row")
           (configured_nodes ())))
   | None -> ());
  let command_binding () =
    let command = List.find (fun (c : Cmdk_services.cmd) ->
        c.id = "ui/toggle-left-sidebar") ((Cmdk_host.services ()).commands ()) in
    command.sc
  in
  eqs "the command palette reads the same configured binding" "f8"
    (command_binding ());
  Ui_services.storage_set "ls-shortcuts"
    "{:ui/toggle-left-sidebar [\"f9\"]}";
  let refresh = List.find (fun n ->
      M.string_prop n "accessibility-label" = Some (I18n.t "keymap/refresh-all"))
      (configured_nodes ()) in
  S.press configured_keymap refresh.M.id;
  check "Refresh all re-reads stored bindings without resetting them"
    (List.exists (fun n -> M.string_prop n "text" = Some "F9")
       (configured_nodes ()) && configured_binding () = None);
  eqs "Refresh all updates the command palette binding" "f9"
    (command_binding ());
  ignore (Lui_app.dispose configured_keymap.S.app);
  restore_storage "ls-shortcuts" previous_shortcuts;
  let restored_keymap = mount (fun _ -> Settings_shortcuts.keymap_pane ()) in
  ignore (Lui_app.dispose restored_keymap.S.app);
  let storage_key = "parity-server-url" in
  let previous_url = Ui_services.storage_get storage_key in
  Ui_services.storage_remove storage_key;
  let editor = mount (fun ms -> Settings_url_view.url_editor_body
      ~key:"parity-url" ~storage_key ~title:"Server" ~desc:"Address"
      ~reset_label:"settings.sync-server/reset" ~placeholder:"https://example.com" ~saved_msg:"Saved" ~cleared_msg:"Cleared"
      ~on_saved:(fun () -> ()) ms) in
  let reset_buttons () = List.filter (fun n -> M.string_prop n "text" = Some (I18n.t "settings.sync-server/reset")) (nodes editor) in
  check "empty URL editor hides Reset" (reset_buttons () = []);
  let input = List.find (fun n -> n.M.kind = "input") (nodes editor) in
  let invalid_visible () = List.exists (fun n ->
      M.string_prop n "text" = Some (I18n.t "settings.sync-server/url-invalid-error")) (nodes editor) in
  S.text_changed editor input.M.id "invalid";
  S.submit editor input.M.id;
  check "invalid URL shows an inline error without modifying storage"
    (invalid_visible () && Ui_services.storage_get storage_key = None);
  S.text_changed editor input.M.id "https://example.com";
  check "editing clears the URL error" (not (invalid_visible ()));
  eqi "typing a URL reveals Reset" 1 (List.length (reset_buttons ()));
  check "URL input text follows the edit state"
    (M.string_prop input "text" = Some "https://example.com");
  S.text_changed editor input.M.id "";
  check "clearing a URL hides Reset" (reset_buttons () = []);
  check "URL input retains its mounted identity while editing"
    (List.exists (fun n -> n.M.id = input.M.id) (nodes editor));
  ignore (Lui_app.dispose editor.S.app);
  restore_storage storage_key previous_url;
  let notifications = S.mount ~registry ~profile ~initial:Model.initial
      ~reducer:Update.update ~view:(fun _ctx ms _send -> Toasts_view.render ms) () in
  let push kind text =
    ignore (Lui_app.send notifications.S.app
        (Action.Toast_push { Model.toast_id = 0; toast_text = text;
          toast_kind = kind; toast_key = None; toast_code = None; toast_duration = None }));
    S.flush notifications
  in
  push "success" "First";
  let first = List.find (fun n -> n.M.kind = "toast") (nodes notifications) in
  check "notifications use the platform toast lifecycle" (first.M.kind = "toast");
  push "warning" "Missing file";
  let warning = List.find (fun n -> class_has n "warning") (nodes notifications) in
  check "warnings stay visible for five seconds by default"
    (Hashtbl.find_opt warning.M.props "duration" = Some (P.IntValue 5000));
  push "error" "Persistent";
  check "adding a notification preserves previous toast identity"
    (List.exists (fun n -> n.M.id = first.M.id) (nodes notifications));
  let persistent = List.find (fun n -> class_has n "error") (nodes notifications) in
  check "error notifications have no auto-dismiss duration"
    (Hashtbl.find_opt persistent.M.props "duration" = Some (P.IntValue 0));
  ignore (Lui_app.dispose notifications.S.app);
  let key_handler = ref (fun (_ : Ui_services.ev) -> ()) in
  let empty_menu = mount (fun _ -> Views_popup.menu_level ~pid:9001 ~cls:""
      ~register:(fun h -> key_handler := h) [ Views_popup.MSep ]) in
  check "empty view-action menu safely ignores navigation"
    (try !key_handler (key_event "ArrowDown"); true with Division_by_zero -> false);
  ignore (Lui_app.dispose empty_menu.S.app);
  let submenu = mount (fun _ -> Views_popup.menu_level ~pid:9002 ~cls:""
      ~register:(fun h -> key_handler := h)
      [ Views_popup.MSub ("Nested", [ Views_popup.MItem ("Child", (fun () -> ())) ]) ]) in
  let trigger = List.find (fun n -> M.string_prop n "accessibility-identifier" = Some "vp9002-i0") (nodes submenu) in
  S.press submenu trigger.M.id;
  let submenus () = List.filter (fun n -> n.M.kind = "popover") (nodes submenu) in
  eqi "view-action submenu opens" 1 (List.length (submenus ()));
  !key_handler (key_event "ArrowLeft");
  S.flush submenu;
  check "ArrowLeft closes only the view-action submenu" (submenus () = []);
  check "closing a submenu preserves its parent trigger"
    (List.exists (fun n -> n.M.id = trigger.M.id) (nodes submenu));
  ignore (Lui_app.dispose submenu.S.app);
  let nested_key = ref (fun (_ : Ui_services.ev) -> ()) in
  let nested = mount (fun _ -> Views_popup.menu_level ~pid:9003 ~cls:""
      ~register:(fun handler -> nested_key := handler)
      [ Views_popup.MSub ("Parent",
          [Views_popup.MSub ("Nested", [Views_popup.MItem ("Deep action",ignore)]);
           Views_popup.MItem ("Child action",ignore)]);
        Views_popup.MSub ("Other parent",[Views_popup.MItem ("Other action",ignore)]) ]) in
  let nested_popups () = List.filter (fun n -> n.M.kind="popover") (nodes nested) in
  let unique_menu_ids () =
    let ids=List.filter_map (fun n -> M.string_prop n "accessibility-identifier") (nodes nested) in
    List.length ids=List.length (List.sort_uniq String.compare ids) in
  let press_nested key = !nested_key (key_event key) in
  press_nested "ArrowDown";
  press_nested "ArrowRight";
  check "submenu keyboard entry publishes without another input event"
    (List.length (nested_popups ())=1);
  S.flush nested;
  check "the first down-arrow from the menu container selects its first branch"
    (List.exists (fun n -> M.string_prop n "text"=Some "Nested") (nodes nested));
  check "parent and child menu controls have distinct retained identifiers" (unique_menu_ids ());
  let press_from identifier key =
    let row=List.find (fun n -> M.string_prop n "accessibility-identifier"=Some identifier) (nodes nested) in
    let target={ (Ui_services.dom_body ()) with Ui_services.attr=(fun name ->
      if name="id" then M.string_prop row "accessibility-identifier" else None) } in
    !nested_key {(key_event key) with target=Some target} in
  press_from "vp9003-s0-i0" "ArrowRight";
  S.flush nested;
  eqi "a second right-arrow opens the next submenu depth" 2 (List.length (nested_popups ()));
  check "deep submenu controls have distinct retained identifiers" (unique_menu_ids ());
  press_nested "ArrowLeft";
  S.flush nested;
  eqi "left-arrow closes only the deepest submenu" 1 (List.length (nested_popups ()));
  check "closing the deepest submenu preserves the immediate parent"
    (List.exists (fun n -> M.string_prop n "text"=Some "Nested") (nodes nested));
  press_nested "ArrowLeft";
  S.flush nested;
  check "a second left-arrow returns to the root menu" (nested_popups ()=[]);
  press_nested "ArrowRight";
  S.flush nested;
  let other=List.find (fun n -> M.string_prop n "accessibility-identifier"=Some "vp9003-i1") (nodes nested) in
  S.press nested other.M.id;
  check "switching submenu branches removes the previous branch"
    (List.length (nested_popups ())=1
     && List.exists (fun n -> M.string_prop n "text"=Some "Other action") (nodes nested)
     && not (List.exists (fun n -> M.string_prop n "text"=Some "Child action") (nodes nested)));
  ignore (Lui_app.dispose nested.S.app);
  let previous_context = !Popups_state.active in
  let previous_menu_query : string -> Js.Json.t array = Stub_dom.get_field document "querySelectorAll" in
  let previous_menu_id : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
  let previous_menu_dispatch : Js.Json.t -> bool = Stub_dom.get_field document "dispatchEvent" in
  let foreign_menu=Stub_dom.make_element "div" and foreign_item=Stub_dom.make_element "div" in
  let owned_menu=Stub_dom.make_element "div" and owned_item=Stub_dom.make_element "div" in
  let foreign_actions=ref 0 and owned_actions=ref 0 in
  Stub_dom.set_field document "dispatchEvent" (fun event ->
    let name : string = Stub_dom.get_field event "type" in
    if name="ls:editor-command" then (incr owned_actions; true)
    else previous_menu_dispatch event);
  List.iter (fun menu -> Stub_dom.set_field menu "getBoundingClientRect" (fun () ->
    Js.Json.object_ (Js.Dict.fromList ["x",Js.Json.number 0.;"y",Js.Json.number 0.;
      "width",Js.Json.number 200.;"height",Js.Json.number 100.]))) [foreign_menu;owned_menu];
  Stub_dom.set_field foreign_menu "querySelectorAll" (fun _ -> [|foreign_item|]);
  Stub_dom.set_field foreign_item "focus" (fun () -> incr foreign_actions);
  Stub_dom.set_field foreign_item "click" (fun () -> incr foreign_actions);
  Stub_dom.set_field owned_menu "querySelectorAll" (fun _ -> [|owned_item|]);
  Stub_dom.set_field owned_item "focus" (fun () -> incr owned_actions);
  Stub_dom.set_field owned_item "click" (fun () -> incr owned_actions);
  let set_menu_attr : string -> string -> unit = Stub_dom.get_field owned_menu "setAttribute" in
  set_menu_attr "id" "block-context-menu";
  ignore (Stub_dom.append_child owned_menu owned_item);
  check "the DOM fixture resolves selector lists through owned menu ancestry"
    (Option.is_some ((Ui_dom_web.el_of owned_item).Ui_services.closest
      "#missing-context-menu, #block-context-menu"));
  Stub_dom.set_field document "getElementById" (fun identifier ->
    if identifier="block-context-menu" then owned_menu
    else if identifier="cm-item-0" then owned_item else previous_menu_id identifier);
  Stub_dom.set_field document "querySelectorAll" (fun selector ->
    if selector=".ui__dropdown-menu-content" then [|foreign_menu|]
    else previous_menu_query selector);
  Fun.protect ~finally:(fun () ->
    Stub_dom.set_field document "querySelectorAll" previous_menu_query;
    Stub_dom.set_field document "getElementById" previous_menu_id;
    Stub_dom.set_field document "dispatchEvent" previous_menu_dispatch;
    Popups_state.active:=previous_context) (fun () ->
    let context_scheduler=Signal.scheduler () in
    let context=Popups_state.make context_scheduler in
    List.iter (fun key ->
      let consumed=ref false in
      Popups_view.handle_keydown context {(key_event key) with
        prevent_default=(fun () -> consumed:=true);
        stop_immediate=(fun () -> consumed:=true)};
      check ("a closed block menu cannot consume another menu's " ^ key)
        (not !consumed)) ["ArrowDown";"Enter"];
    check "block-menu listeners cannot focus or activate foreign menu items" (!foreign_actions=0);
    let cm : Popups_state.cm = {epoch=0;cx=0.;cy=0.;atop=0.;abot=0.;flip=false;block_id="context-fixture";occurrence_id=None;occurrence_type=None;scope="main";
      multi=false;entries=[Ci_item ("Action",None,"fixture-action")];
      sub_open=(-1);sub_xy=(0.,0.);sub_focus_first=false;highlighted=None;tag=None;ref_target=None;link_target=None;
      math_tex=None} in
    Signal.set context.vs {ac=None;cm=Some cm;pv=None};
    Signal.stabilize context_scheduler;
    let key_in target key =
      let consumed=ref false in
      Popups_view.handle_keydown context {(key_event key) with target=Some (Ui_dom_web.el_of target);
        prevent_default=(fun () -> consumed:=true);stop_immediate=(fun () -> consumed:=true)};
      !consumed in
    check "an open block menu cannot consume a foreign menu's navigation"
      (not (key_in foreign_item "ArrowDown"));
    check "the block menu keeps navigation for its own rows" (key_in owned_item "ArrowDown");
    check "the block menu keeps activation for its own rows" (key_in owned_item "Enter");
    check "owned context navigation and activation stay inside their menu" (!owned_actions=2));
  let previous_view_ops = !Views_state.ops_ref in
  let previous_popup_stack = !Views_popup.stack_cells in
  Views_popup.stack_cells := [];
  let refreshes = ref 0 in
  let fold_presses = ref 0 in
  let sorting_inst = ref None in
  let sorting = mount (fun _ -> Lui_elements.custom (fun context parent ->
      let sched = context.Lui_ui.ui_scheduler in
      let view = Option.get (Views_wire.decode_view_ent (Wire.Map
        [Wire.kw "block/uuid", Wire.Uuid "sort-parity";
         Wire.kw "db/id", Wire.Int 42;
         Wire.kw "block/title", Wire.String (I18n.t "view/all")])) in
      let created = Views_state.make ~sched ~kind:Views_state.KAllPages
          ~feature:"all-pages" ~owner:Wire.Nil in
      let initial = { (Views_state.empty_vstate ()) with
        Views_state.view_uuid=view.vu; views=[view]; view_ent=Some view;
        items_count=7; loading=false;
        columns=[(Views_table.updated_column ()); (Views_table.created_column ())];
        sorting=[{Views_state.s_id="block/updated-at"; s_asc=false};
                 {Views_state.s_id="block/created-at"; s_asc=true}] } in
      Hashtbl.replace initial.Views_state.blocks "width-a"
        (Wire.Map [Wire.kw "block/created-at", Wire.Int64 1775300400000L]);
      let inst = {created with Views_state.st=Signal.state sched initial} in
      sorting_inst := Some inst;
      Views_state.install_ops
        {o_refresh=(fun _ -> incr refreshes); o_select_view=(fun _ _ -> ());
         o_reconfigure=(fun _ _ _ -> ());
         o_refresh_src=(fun _ _ -> ());
         o_create_view=(fun _ ~on_created:_ -> ()); o_move_view=(fun _ _ _ -> ()); o_rename_box=(fun _ _ -> Lui_elements.spacer [], (fun () -> false));
         o_export=(fun _ -> ()); o_add_object=(fun ?title:_ _ -> ());
         o_title_of_uuid=(fun _ uuid -> uuid); o_load_more=(fun _ -> ());
         o_full_action_rows=(fun ?current:_ _ reply -> reply (Error "Full action rows are not installed"))};
      Views_head.sorting_popup inst (popup_anchor ());
      Lui_elements.mount context ?parent (Lui_elements.column
        [Views_table.foldable inst ~key:"tab-fixture"
           ~title:(Views_head.render_head inst)
           ~body:(Lui_elements.spacer []);
         Page.fold_arrow ~on_click:(fun () -> incr fold_presses) "page-fold-fixture";
         Views_table.with_column_width inst (Views_table.created_column ())
           (Lui_elements.column ~accessibility_identifier:"table-width-fixture" []);
         Views_table.row_stream inst
           [Views_table.created_column (); Views_table.updated_column ()] ["width-a"; "width-b"];
         Views_view.body_el inst;
         Views_table.grouped_table ~group_key:"g0" inst ~rows:[];
         (Lui_elements.scoped (fun context ->
           let grouped = Views_state.make ~sched:context.Lui_ui.ui_scheduler
             ~kind:(Views_state.KQuery {block_uuid="group-query-fixture"}) ~feature:"query" ~owner:Wire.Nil in
           let state = Views_state.empty_vstate () in
           Hashtbl.replace state.Views_state.ref_titles "group-journal-fixture" "T94 Journal";
           Hashtbl.replace state.Views_state.blocks "group-choice-fixture"
             (Wire.Map [Wire.kw "logseq.property/value", Wire.Int 125;
              Wire.kw "block/closed-value-property", Wire.Int 1]);
           Hashtbl.replace state.Views_state.blocks "group-status-choice-fixture"
             (Wire.Map [Wire.kw "block/title", Wire.String "Doing";
               Wire.kw "db/ident", Wire.kw "logseq.property/status.doing";
               Wire.kw "block/closed-value-property", Wire.Int 1;
               Wire.kw "logseq.property/icon", Wire.Map
                 [Wire.kw "type", Wire.kw "tabler-icon";
                  Wire.kw "id", Wire.String "InProgress50"]]);
           Hashtbl.replace state.Views_state.blocks "group-row-fixture"
             (Wire.Map [Wire.kw "block/title", Wire.String "Grouped row"]);
           let state = {state with Views_state.loading=false;
             columns=[Views_table.select_column ();Views_table.created_column ()];
             data=Views_wire.VFlat {rows=["group-row-fixture"];count=1;
               previews=Hashtbl.create 0;qprops=[]}} in
           Signal.set grouped.Views_state.st state;
           (Lui_elements.column
             [ Lui_elements.column ~accessibility_identifier:"flat-select-fixture"
                 [Views_table.table_el grouped state]
             ; Lui_elements.column ~accessibility_identifier:"grouped-select-fixture"
                 [Views_table.grouped_table ~group_key:"g0" grouped ~rows:["group-row-fixture"]]
             ; Lui_elements.column ~accessibility_identifier:"pages-select-fixture"
                 [Views_table.table_el {grouped with Views_state.kind=Views_state.KAllPages} state]
             ; Views_table.table_group_heading grouped {state with group_by=Some "block/page"}
                 (Wire.Map [Wire.kw "kind", Wire.Keyword "entity"; Wire.kw "uuid", Wire.Uuid "group-journal-fixture"])
             ; Views_table.table_group_heading grouped {state with group_by=Some "user.property/Project"}
                 (Wire.Map [Wire.kw "kind", Wire.Keyword "entity"; Wire.kw "uuid", Wire.Uuid "group-row-fixture"])
             ; Views_table.table_group_heading grouped state
                 (Wire.Map [Wire.kw "kind", Wire.Keyword "entity"; Wire.kw "uuid", Wire.Uuid "group-choice-fixture"])
             ; Views_table.table_group_heading grouped state
                 (Wire.Map [Wire.kw "kind", Wire.Keyword "entity"; Wire.kw "uuid", Wire.Uuid "group-status-choice-fixture"])
             ; Views_table.table_group_heading grouped state
                 (Wire.Map [Wire.kw "kind", Wire.Keyword "scalar"; Wire.kw "value", Wire.Float 123.45678])
             ; Views_table.table_group_heading grouped state
                 (Wire.Map [Wire.kw "kind", Wire.Keyword "scalar"; Wire.kw "value", Wire.Float 1e20])
             ; Views_table.table_group_heading grouped state Wire.Nil
             ; Views_table.table_group_heading grouped state
                 (Wire.Map [Wire.kw "kind", Wire.Keyword "entity"; Wire.kw "uuid", Wire.Uuid "unavailable-group-fixture"]) ])));
         Views_builder.clause_el (Views_builder.editor_of_inst inst ~active:(fun () -> true))
           ~tree:(ref (Views_builder.COp ("and",[]))) ~loc:[99]
           (Views_builder.CText "Wrapping clause fixture");
         Views_builder.editor_el (Views_builder.editor_of_inst inst ~active:(fun () -> true))
           ~tree:(ref (Views_builder.COp ("and", [Views_builder.CText "Alignment fixture";
             Views_builder.CText "Second alignment fixture"])));
         Views_view.query_content inst {initial with loading=false;qsrc="(between [[Nov 18th, 2026]] [[Nov 20th, 2026]])"};
         popup_layer]))) in
  let inst = Option.get !sorting_inst in
  let test_add_view (kind, pending) =
    let instance = ref None in
    let header = S.mount ~registry ~profile ~initial:Model.initial
        ~reducer:(fun model () -> model)
        ~view:(fun ctx _ _ ->
          let page = Views_state.make ~sched:ctx.Lui_ui.ui_scheduler ~kind
              ~feature:"test" ~owner:Wire.Nil in
          instance := Some page;
          Views_head.render_head page) () in
    let disabled () =
      let button = List.find (fun n -> class_has n "ls-add-view") (nodes header) in
      Hashtbl.find_opt button.M.props "enabled" = Some (P.BoolValue false) in
    check "Only pages that persist a default view wait before enabling Add view"
      (disabled () = pending);
    Views_state.update (Option.get !instance) (fun s ->
      {s with views=(Views_state.get inst).views});
    S.flush header;
    check "Add view is enabled after the catalog loads" (not (disabled ()));
    ignore (Lui_app.dispose header.S.app)
  in
  List.iter test_add_view Views_state.[KTagPage "tag", true; KPropertyPage "property", true; KLinkedRefs, false];
  let empty_query = {(Views_state.empty_vstate ()) with loading=false;qsrc="(between [[Nov 18th, 2026]] [[Nov 20th, 2026]])"} in
  check "Empty raw DSL results display Master's no-result message without a table"
    (Views_view.query_content_key empty_query=`Empty
     && List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "search/no-result")) (nodes sorting)
     && not (List.exists (fun n -> class_has n "query-result") (nodes sorting)));
  check "Raw block results retain the query view even when its filtered rows are empty"
    (Views_view.query_content_key {empty_query with qsrc="Search seed parity";query_rows=["self-match"]}=`Table);
  let scalar = Wire.Int 42 in
  let rows = [Wire.kw "rows", Wire.Array [scalar]] in
  let content fields =
    Views_query.decode_state (Wire.Map fields) empty_query |> Views_view.query_content_key in
  check "An explicit nil custom view suppresses default results"
    (content rows = `Scalar [scalar]
     && content ((Wire.kw "view", Wire.Nil) :: rows) = `Custom Wire.Nil);
  let scalar_content rows = content [Wire.kw "rows", Wire.Array rows] in
  let visible_rows = [Wire.String "nil"; Wire.Bool false; Wire.Int 0] in
  check "Default scalar results skip nil rows and keep nil-only results blank"
    (scalar_content (Wire.Nil :: visible_rows) = `Scalar visible_rows
     && scalar_content [Wire.Nil] = `Scalar []);
  check "Loading, blank and failed queries do not display the settled empty state"
    (Views_view.query_content_key {empty_query with loading=true}=`Loading
     && Views_view.query_content_key {empty_query with qsrc=""}=`Blank
     && Views_view.query_content_key {empty_query with query_error=Some "query unavailable"}=`Error "query unavailable");
  let cell = List.find (fun n -> M.string_prop n "accessibility-identifier"=Some "table-width-fixture") (nodes sorting) in
  check "The final table column retains both its own width and minimum"
    (Hashtbl.find_opt cell.M.props "min-width"=Some (P.IntValue 160)
     && Hashtbl.find_opt cell.M.props "width"=Some (P.IntValue 160));
  let width_cell row column =
    let id = Views_table.cell_id inst ~group_key:None row column in
    List.find (fun n -> M.string_prop n "accessibility-identifier" = Some id) (nodes sorting) in
  check "A timestamp cell links its local date to the journal"
    (List.exists (fun node -> node.M.kind = "link" &&
      Option.exists (String.starts_with ~prefix:"2026-04-") (M.string_prop node "text")) (nodes sorting));
  check "A table row spans the minimum width of both timestamp cells"
    (List.exists (fun node -> M.string_prop node "accessibility-identifier" = Some "ls-block-width-a"
       && Hashtbl.find_opt node.M.props "min-width" = Some (P.IntValue 320)) (nodes sorting));
  let created_cells = List.map (fun row -> row, width_cell row "block/created-at") ["width-a"; "width-b"] in
  let has_width node width =
    List.for_all (fun key -> Hashtbl.find_opt node.M.props key = Some (P.IntValue width))
      ["width"; "min-width"] in
  let resize width =
    Views_state.update inst (fun s ->
      {s with sized=Views_state.Smap.add "block/created-at" width s.sized});
    S.flush sorting;
    List.for_all (fun (row, original) ->
      let current = width_cell row "block/created-at" in
      current.M.id = original.M.id && has_width current width
      && has_width (width_cell row "block/updated-at") 160) created_cells in
  check "Resizing a column updates all its rows in place and leaves the adjacent column alone"
    (resize 224 && resize 160);
  let header = List.find (fun n -> class_has n "ls-table-header") (nodes sorting) in
  let parent node = List.find (fun n -> Some n.M.id=node.M.parent) (nodes sorting) in
  check "The real empty-table header overlay fills a column parent instead of shrink-to-fit"
    ((parent header).M.kind="overlay" && (parent (parent header)).M.kind="column");
  check "Grouped table frames can shrink to the viewport without clipping sticky body cells"
    (List.exists (fun n -> n.M.kind="column"
       && Hashtbl.find_opt n.M.props "min-width"=Some (P.IntValue 0)
       && List.exists (fun child -> child.M.kind="overlay") (M.children sorting.S.tree n.M.id))
       (nodes sorting));
  let body_of identifier =
    let root = List.find (fun n -> M.string_prop n "accessibility-identifier"=Some identifier) (nodes sorting) in
    let rec find node =
      if class_has node "ls-table-row" then Some node
      else List.find_map find (M.children sorting.S.tree node.M.id)
    in
    Option.get (find root)
  in
  check "Table rows retain their bottom border"
    (M.string_prop (body_of "flat-select-fixture") "shadow" =
     Some "inset 0 -1px 0 hsl(var(--border))");
  check "Table cells retain their vertical divider"
    (List.exists (fun n -> class_has n "ls-table-cell" &&
       M.string_prop n "shadow" = Some "inset -1px 0 0 hsl(var(--border))") (nodes sorting));
  check "Pinned cells share the horizontal scroller in all table bodies"
    (List.for_all (fun uuid -> M.string_prop (body_of uuid) "overflow" = None)
      ["flat-select-fixture"; "grouped-select-fixture"; "pages-select-fixture"]);
  let attr node key = List.assoc_opt key (P.data_attrs_decode
    (Option.value (M.string_prop node "data-attrs") ~default:"")) in
  let heading uuid = List.find (fun n -> attr n "data-uuid" = Some uuid) (nodes sorting) in
  let linked_heading uuid = List.exists (fun n -> attr n "data-uuid" = Some uuid) (nodes sorting) in
  let journal = heading "group-journal-fixture" in
  check "Table group headings show numeric choices without a block title"
    (List.exists (fun n -> M.string_prop n "text" = Some "125") (nodes sorting));
  check "Node group headings display their titles without navigating"
    (not (linked_heading "group-row-fixture")
     && List.exists (fun n -> M.string_prop n "text" = Some "Grouped row") (nodes sorting));
  check "Closed-choice table group headings use plain labels"
    (not (linked_heading "group-choice-fixture")
     && not (linked_heading "group-status-choice-fixture")
     && List.exists (fun n -> M.string_prop n "text" = Some "Doing") (nodes sorting));
  check "Closed-choice table group headings render the status icon and color"
    (List.exists (fun n -> n.M.kind = "icon"
       && M.string_prop n "name" = Some "app:in-progress50"
       && M.string_prop n "foreground" = Some "#ebbc00") (nodes sorting));
  check "Group headings preserve whole numbers outside the integer range"
    (List.exists (fun n -> M.string_prop n "text" = Some (string_of_float 1e20)) (nodes sorting));
  check "Table group headings preserve decimal values"
    (List.exists (fun n -> M.string_prop n "text" = Some "123.45678") (nodes sorting));
  let row_tab_stops uuid enabled =
    List.for_all (fun column ->
      let cell = width_cell uuid column in
      attr cell "tabindex" = Some (if enabled then "0" else "-1")
      && attr cell "data-table-keyboard-nav" = Some "true")
      ["block/created-at"; "block/updated-at"] in
  let select_row uuid =
    Views_state.update inst (fun state ->
      Views_state.table_select_row (Views_state.table_clear_selection state)
        ~rows:["width-a";"width-b"] ~uuid ~checked:true ~shift:false);
    S.flush sorting in
  select_row "width-a";
  check "Selection adds tab stops to every cell of just the selected row"
    (row_tab_stops "width-a" true && row_tab_stops "width-b" false);
  select_row "width-b";
  check "Moving selection clears the previous row's tab stops"
    (row_tab_stops "width-a" false && row_tab_stops "width-b" true);
  Views_state.update inst Views_state.table_clear_selection;
  S.flush sorting;
  check "Unchecked property cells retain arrow navigation without replacing the cells"
    (List.for_all (fun (uuid, original) ->
       row_tab_stops uuid false && (width_cell uuid "block/created-at").M.id = original.M.id)
       created_cells);
  check "Page group headings use the navigating page-reference target and link color"
    (class_has journal "page-ref"
     && M.string_prop journal "text" = Some "T94 Journal"
     && M.string_prop journal "foreground"=Some "var(--lx-accent-11, var(--ls-link-text-color))");
  check "Empty and unavailable table groups do not fabricate reference links"
    (not (List.exists (fun n -> attr n "data-uuid"=Some "unavailable-group-fixture") (nodes sorting)));
  let handle = List.find (fun n -> class_has n "ls-table-resize-handle") (nodes sorting) in
  check "The resize indicator only appears on hover or press"
    (Hashtbl.find_opt handle.M.props "opacity" = Some (P.FloatValue 0.)
     && Hashtbl.find_opt handle.M.props "hover-opacity" = Some (P.FloatValue 0.85)
     && Hashtbl.find_opt handle.M.props "pressed-opacity" = Some (P.FloatValue 1.));
  check "The full ten-pixel resize target stays inside the header"
    (Hashtbl.find_opt handle.M.props "width"=Some (P.IntValue 10)
     && Hashtbl.find_opt handle.M.props "min-width"=Some (P.IntValue 10)
     && Hashtbl.find_opt handle.M.props "inset-right"=Some (P.FloatValue 0.));
  let updated_id = Views_table.header_cell_id inst (Views_table.updated_column ()) in
  let resize_handle = List.find (fun n ->
    class_has n "ls-table-resize-handle"
    && M.string_prop (parent n) "accessibility-identifier" = Some updated_id) (nodes sorting) in
  let point x = P.{x; y=10.; button=0; modifiers=0; target_class=""} in
  S.dispatch sorting (P.PointerDown (resize_handle.M.id, point 160.));
  Views_state.update inst (fun state ->
    {state with views=List.map (fun v -> {v with Views_wire.vsized=["block/created-at",160]}) state.views});
  S.flush sorting;
  S.dispatch sorting (P.PointerMove (resize_handle.M.id, point 192.));
  check "An acknowledged column width does not cancel a drag on the next column"
    (has_width (width_cell "width-a" "block/updated-at") 192);
  S.dispatch sorting (P.PointerCancel (resize_handle.M.id, point 192.));
  let operator = List.find (fun n -> class_has n "query-clause"
    && M.string_prop n "text"=Some "AND") (nodes sorting) in
  check "Query groups expose a separate operator control before the wrapping filters"
    (M.string_prop operator "icon-placement"=Some "trailing"
     && M.string_prop (parent operator) "cross"=Some "start"
     && M.string_prop operator "foreground"=Some "var(--lx-accent-11)");
  let clause = List.find (fun n -> Option.fold ~none:false ~some:(fun text ->
    Str_util.contains text "Wrapping clause fixture") (M.string_prop n "text")) (nodes sorting) in
  check "Filter text wraps with theme-aware color and can grow taller than one line"
    (M.string_prop clause "foreground"=Some "var(--ls-primary-text-color)"
     && M.string_prop clause "white-space"=Some "normal"
     && M.string_prop clause "height"=Some "auto");
  let controls = M.children sorting.S.tree (parent clause).M.id in
  check "Filter values have separate accessible menu and removal actions"
    (List.for_all (fun key ->
       let label = I18n.t1 key (I18n.builder_search "Wrapping clause fixture") in
       List.exists (fun n -> M.string_prop n "accessibility-label"=Some label) controls)
       ["query.builder/filter-actions"; "query.builder/remove-filter"]);
  let tab = List.find (fun n -> class_has n "ls-view-tab") (nodes sorting) in
  check "Pages preserves the default All view title"
    (M.string_prop tab "accessibility-label" = Some (I18n.t "view/all"));
  check "Current view is marked selected and padded on both sides"
    (Hashtbl.find_opt tab.M.props "selected" = Some (P.BoolValue true)
     && Hashtbl.find_opt tab.M.props "padding-horizontal" = Some (P.IntValue 7));
  let tab_children = M.children sorting.S.tree tab.M.id in
  let view_icon = List.find (fun n -> n.M.kind = "icon") tab_children in
  check "view tabs match the reference's fifteen-point icon"
    (Hashtbl.find_opt view_icon.M.props "width" = Some (P.IntValue 15)
     && Hashtbl.find_opt view_icon.M.props "height" = Some (P.IntValue 15));
  let count = List.find (fun n -> M.string_prop n "text" = Some "7") tab_children in
  check "view counts use their own small-text line height without duplicate spacing"
    (M.string_prop count "line-height" = Some "1rem"
     && not (Hashtbl.mem count.M.props "margin-left"));
  check "view counts use the current theme's valid muted foreground"
    (M.string_prop count "foreground" = Some "hsl(var(--muted-foreground))");
  let tabs = List.find (fun n -> class_has n "views") (nodes sorting) in
  check "Padded view tabs keep the add button close"
    (Hashtbl.find_opt tabs.M.props "gap" = Some (P.IntValue 4));
  let add_view = List.find (fun n -> class_has n "ls-add-view") (nodes sorting) in
  check "Add view uses the same semantic muted foreground as the reference"
    (M.string_prop add_view "foreground" = Some "hsl(var(--muted-foreground))");
  check "Add view offset is portable typed geometry"
    (Hashtbl.find_opt add_view.M.props "margin-left" = Some (P.IntValue (-4))
     && not (Hashtbl.mem add_view.M.props "data-attrs"));
  check "Add view matches the reference's fifteen-point icon"
    (List.exists (fun n -> n.M.kind = "icon"
      && Hashtbl.find_opt n.M.props "width" = Some (P.IntValue 15))
      (M.children sorting.S.tree add_view.M.id));
  let toolbar = List.find (fun n -> n.M.kind = "toolbar"
    && M.string_prop n "accessibility-label" = Some "View actions") (nodes sorting) in
  check "view toolbar wrapper uses flex layout without an inline baseline gap"
    (match toolbar.M.parent with
     | Some id -> (List.find (fun n -> n.M.id = id) (nodes sorting)).M.kind = "row"
     | None -> false);
  check "flat toolbar chrome is portable typed geometry"
    (M.string_prop toolbar "background" = Some "transparent"
     && Hashtbl.find_opt toolbar.M.props "padding" = Some (P.IntValue 0)
     && Hashtbl.find_opt toolbar.M.props "border-width" = Some (P.IntValue 0)
     && not (Hashtbl.mem toolbar.M.props "data-attrs"));
  let rec toolbar_descendants node =
    List.concat_map (fun n -> n :: toolbar_descendants n)
      (M.children sorting.S.tree node.M.id) in
  let toolbar_buttons = List.filter (fun n -> n.M.kind = "button")
    (toolbar_descendants toolbar) in
  eqi "view actions include sort, filter, search, type and more" 5 (List.length toolbar_buttons);
  List.iter (fun n ->
    check "view actions match the reference's centered twenty-four-point hit area"
      ((* The filter button grows with its count. *)
       List.exists (fun prop -> Hashtbl.find_opt n.M.props prop = Some (P.IntValue 24))
         ["width"; "min-width"]
       && Hashtbl.find_opt n.M.props "height" = Some (P.IntValue 24));
    check "view action glyphs use the effective eighteen-point reference size"
      (List.exists (fun child -> child.M.kind = "icon"
        && Hashtbl.find_opt child.M.props "width" = Some (P.IntValue 18))
        (M.children sorting.S.tree n.M.id))) toolbar_buttons;
  List.iter (fun n ->
    List.iter (fun child ->
      if child.M.kind="icon" then
        check "view action glyphs use application assets rather than a second icon family"
          (match M.string_prop child "name" with
           | Some name -> String.starts_with ~prefix:"app:" name | None -> false))
      (M.children sorting.S.tree n.M.id)) toolbar_buttons;
  check "view search uses one supported control group with no internal gap"
    (List.exists (fun n -> n.M.kind = "button-group"
      && class_has n "view-action-search"
      && Hashtbl.find_opt n.M.props "gap" = Some (P.IntValue 0))
      (toolbar_descendants toolbar));
  let search_group = List.find (fun n -> class_has n "view-action-search")
    (toolbar_descendants toolbar) in
  check "view search has transparent group chrome on every host"
    (M.string_prop search_group "background" = Some "transparent"
     && Hashtbl.find_opt search_group.M.props "border-width" = Some (P.IntValue 0)
     && Hashtbl.find_opt search_group.M.props "corner-radius" = Some (P.IntValue 0));
  let search_action = List.find (fun n -> M.string_prop n "accessibility-label"
    = Some (I18n.t "cmdk.action/search")) toolbar_buttons in
  S.press sorting search_action.M.id;
  let search_input = List.find (fun n -> M.string_prop n "placeholder"
    = Some (I18n.t "view.filter/type-to-search")) (nodes sorting) in
  check "view search shares the measured reference width and padding across hosts"
    (Hashtbl.find_opt search_input.M.props "width" = Some (P.IntValue 190)
     && Hashtbl.find_opt search_input.M.props "padding-horizontal" = Some (P.IntValue 12));
  check "expanded search input stays inside its control group"
    (match search_input.M.parent with
     | Some id -> (List.find (fun n -> n.M.id = id) (nodes sorting)).M.kind = "button-group"
     | None -> false);
  let close_search = List.find (fun n -> n.M.kind = "button"
    && M.string_prop n "accessibility-label" = Some (I18n.t "ui/close"))
    (toolbar_descendants toolbar) in
  let refreshes_before_close = !refreshes in
  let limit_before_close = (Views_state.get inst).fetch_limit in
  S.press sorting close_search.M.id;
  check "closing grouped view search restores its collapsed state"
    (not (Views_state.get inst).search_open
     && not (List.exists (fun n -> n.M.id = search_input.M.id) (nodes sorting)));
  check "Closing an empty search keeps the existing results and skips a fetch"
    (!refreshes = refreshes_before_close
     && (Views_state.get inst).fetch_limit = limit_before_close);
  refreshes := 0;
  let fold_controls = List.filter (fun n -> class_has n "ls-foldable-title-control")
    (nodes sorting) in
  eqi "both page and view fold controls share the fixture" 2 (List.length fold_controls);
  List.iter (fun n ->
    check "fold controls use a pointer cursor" (M.string_prop n "cursor" = Some "pointer");
    check "fold controls include the reference's block-control geometry"
      (Hashtbl.find_opt n.M.props "width" = Some (P.IntValue 22)
       && Hashtbl.find_opt n.M.props "height" = Some (P.IntValue 22)
       && Hashtbl.find_opt n.M.props "padding" = Some (P.IntValue 2)
       && Hashtbl.find_opt n.M.props "margin-top" = Some (P.IntValue 1)))
    fold_controls;
  List.iter (fun n -> S.press sorting n.M.id) fold_controls;
  eqi "shared page fold geometry preserves its press action" 1 !fold_presses;
  check "shared view fold geometry preserves collapse behavior"
    (Views_state.Sset.mem "tab-fixture" (Views_state.get inst).collapsed_groups);
  let order () = List.find (fun n -> class_has n "ls-sort-order") (nodes sorting) in
  check "sorting direction exposes a select trigger" ((order ()).M.kind = "select");
  let parent_popups = List.length !Views_popup.open_popups in
  let options () = List.filter (fun n -> class_has n "ls-sort-option") (nodes sorting) in
  S.press sorting (order ()).M.id;
  eqi "opening sort direction does not refresh data" 0 !refreshes;
  check "opening sort direction preserves its value"
    (not (List.hd (Views_state.get inst).sorting).s_asc);
  eqi "sort direction offers both choices" 2 (List.length (options ()));
  (match List.find_opt (fun n -> class_has n "ls-sort-options") (nodes sorting) with
   | Some menu -> S.dismiss sorting menu.M.id
   | None -> check "sort direction has its own dismissible layer" false);
  eqi "cancelled sort direction does not refresh data" 0 !refreshes;
  check "cancelling direction preserves the sorting menu"
    (List.length !Views_popup.open_popups = parent_popups);
  S.press sorting (order ()).M.id;
  (match List.find_opt (fun n -> M.string_prop n "text" = Some (I18n.t "view.table/ascending")) (options ()) with
   | Some option -> S.press sorting option.M.id
   | None -> check "ascending sort option is available" false);
  check "choosing ascending updates sorting" (List.hd (Views_state.get inst).sorting).s_asc;
  eqi "choosing a direction refreshes exactly once" 1 !refreshes;
  check "choosing direction updates the retained trigger label"
    (M.string_prop (order ()) "text" = Some (I18n.t "view.table/ascending"));
  check "choosing direction closes only its option list"
    (options () = [] && List.length !Views_popup.open_popups = parent_popups);
  S.press sorting (order ()).M.id;
  (match List.find_opt (fun n -> M.string_prop n "text" = Some (I18n.t "view.table/ascending")) (options ()) with
   | Some option -> S.press sorting option.M.id
   | None -> ());
  eqi "reselecting the current direction does not refresh" 1 !refreshes;
  S.press sorting (order ()).M.id;
  (match List.find_opt (fun n -> M.string_prop n "text" = Some (I18n.t "view.table/descending")) (options ()) with
   | Some option -> S.press sorting option.M.id
   | None -> ());
  check "choosing descending restores sorting" (not (List.hd (Views_state.get inst).sorting).s_asc);
  eqi "choosing the other direction refreshes once" 2 !refreshes;
  let remove = List.find (fun n -> class_has n "ls-sort-x") (nodes sorting) in
  let removed = try S.press sorting remove.M.id; true with _ -> false in
  check "removing a sorting row closes its owner before invalidating its value" removed;
  check "removing one sorting row preserves the other row and parent menu"
    (List.map (fun so -> so.Views_state.s_id) (Views_state.get inst).sorting
       = ["block/created-at"]
     && List.length (List.filter (fun n -> class_has n "ls-sort-order") (nodes sorting)) = 1
     && List.length !Views_popup.open_popups = parent_popups);
  (match List.find_opt (fun n -> class_has n "ls-sort-x") (nodes sorting) with
   | Some remove ->
       check "removing the final sorting row is safe"
         (try S.press sorting remove.M.id; true with _ -> false)
   | None -> check "the remaining sorting row can be removed" false);
  check "removed sorting row and menu leave no controls behind"
    ((Views_state.get inst).sorting = []
     && not (List.exists (fun n -> class_has n "ls-sort-order") (nodes sorting)));
  Views_state.update inst (fun s -> {s with sorting=
    [{Views_state.s_id="block/updated-at"; s_asc=false}]});
  Views_head.sorting_popup inst (popup_anchor ());
  S.flush sorting;
  let delete = List.find (fun n -> class_has n "ls-sort-delete") (nodes sorting) in
  check "Delete sort closes the complete sorting configuration safely"
    (try S.press sorting delete.M.id;
       (Views_state.get inst).sorting = [] && !Views_popup.open_popups = []
     with _ -> false);
  Views_popup.close_all ();
  let selected_items = ref [] and applied_items = ref [] in
  let choices = List.init 30 (fun i ->
    {Views_popup.si_label=Printf.sprintf "Choice %02d" i;
     si_value=string_of_int i;si_extra=None}) in
  let open_choices ?(multiple=false) items =
    Views_popup.show_select ~anchor:(popup_anchor ()) ~items:(Views_popup.fixed_items items)
      ~placeholder:"Choice" ~multiple
      ~on_chosen:(fun item checked _ -> selected_items := !selected_items @ [item.Views_popup.si_value, checked])
      ~on_apply:(fun items -> applied_items := items) ();
    S.flush sorting in
  let choice_rows () = List.filter (fun n -> class_has n "ls-view-select-option") (nodes sorting) in
  let choice_input () = List.find (fun n -> n.M.kind="input"
    && M.string_prop n "placeholder"=Some "Choice") (nodes sorting) in
  open_choices choices;
  eqi "view select exposes every option as a portable interactive row" 30 (List.length (choice_rows ()));
  check "view select rows share a bounded scrolling list"
    (List.exists (fun n -> n.M.kind="list"
      && Hashtbl.find_opt n.M.props "height"=Some (P.IntValue 280)) (nodes sorting));
  check "view select labels use portable text nodes"
    (List.exists (fun n -> n.M.kind="text"
      && M.string_prop n "text"=Some "Choice 00") (nodes sorting));
  List.iter (fun (mode, expected) ->
    check "view select active background follows the reference theme mode"
      (List.assoc_opt "--lx-select-active-bg" (Ui_theme.snapshot mode).vars = Some expected))
    [Ui_theme.Light,"var(--lx-gray-03)";Ui_theme.Dark,"var(--lx-gray-02)"];
  let select_input = choice_input () in
  check "view select input and options share compact typography"
    (List.for_all (fun node ->
       M.string_prop node "font-size" = Some "14px"
       && M.string_prop node "line-height" = Some "20px")
       (select_input :: choice_rows ()));
  navigate sorting select_input (P.NavigateNext select_input.M.id);
  S.submit sorting select_input.M.id;
  check "native and web select navigation submit the next result exactly once"
    (!selected_items=["1",true] && !Views_popup.open_popups=[]);
  open_choices choices;
  let select_input = choice_input () in
  S.text_changed sorting select_input.M.id "Choice 29";
  eqi "view select query filters its portable result rows" 1 (List.length (choice_rows ()));
  S.submit sorting select_input.M.id;
  check "view select submits the filtered result" (List.nth_opt (List.rev !selected_items) 0 = Some ("29",true));
  let chosen_language = ref None in
  Views_popup.show_code_language_picker ~anchor:(popup_anchor ())
    ~languages:["JavaScript";"Python"] ~on_choose:(fun name -> chosen_language:=Some name);
  S.flush sorting;
  let language_input = List.find (fun n -> n.M.kind="input"
    && M.string_prop n "placeholder"=Some (I18n.t "editor/code-language-placeholder")) (nodes sorting) in
  S.text_changed sorting language_input.M.id "Java";
  check "Code language search narrows the available modes"
    (List.length (choice_rows ())=1);
  S.submit sorting language_input.M.id;
  check "Code language search submits the selected language and dismisses"
    (!chosen_language=Some "JavaScript" && !Views_popup.open_popups=[]);
  Views_popup.show_code_language_picker ~anchor:(popup_anchor ()) ~languages:[]
    ~on_choose:(fun name -> chosen_language:=Some name);
  S.flush sorting;
  let language_input = List.find (fun n -> n.M.kind="input"
    && M.string_prop n "placeholder"=Some (I18n.t "editor/code-language-placeholder")) (nodes sorting) in
  S.text_changed sorting language_input.M.id "Missing language";
  S.submit sorting language_input.M.id;
  check "An empty code language search cannot invent a mode"
    (!chosen_language=Some "JavaScript" && choice_rows ()=[]);
  open_choices [];
  let select_input = choice_input () in
  navigate sorting select_input (P.NavigateNext select_input.M.id);
  let before_empty = !selected_items in
  S.submit sorting select_input.M.id;
  check "empty view select does not submit a stale result" (!selected_items=before_empty);
  check "empty view select displays the shared no-result message"
    (List.exists (fun n -> n.M.kind="text"
      && M.string_prop n "text"=Some (I18n.t "search/no-result")) (nodes sorting));
  open_choices ~multiple:true choices;
  (match choice_rows () with
   | row::_ -> S.press sorting row.M.id; S.press sorting row.M.id; S.press sorting row.M.id
   | [] -> check "multiple view select has interactive rows" false);
  check "multiple view select toggles values while retaining its popup"
    ((match List.rev !selected_items with
      | ("0",true)::("0",false)::("0",true)::_ -> true | _ -> false)
     && !Views_popup.open_popups<>[]);
  (match List.find_opt (fun n -> n.M.kind="button"
     && M.string_prop n "text"=Some (I18n.t "ui/apply")) (nodes sorting) with
   | Some apply -> S.press sorting apply.M.id
   | None -> check "multiple view select exposes its apply action" false);
  check "multiple view select applies exactly the checked values and closes"
    (!applied_items=["0"] && !Views_popup.open_popups=[]);
  Views_popup.close_all ();
  let rename_error = ref "" in
  let rename =
    try Some (mount (fun _ -> fst (Views_view.rename_editor_box inst
      (Option.get (Views_state.get inst).view_ent))))
    with Invalid_argument reason -> rename_error:=reason;None in
  check ("view rename input only uses supported component properties: " ^ !rename_error) (Option.is_some rename);
  Option.iter (fun editor ->
    let input=List.find (fun n -> n.M.kind="input") (nodes editor) in
    check "view rename uses a compact layout"
      (List.exists (fun n -> n.M.kind="column"
        && Hashtbl.find_opt n.M.props "padding"=Some (P.IntValue 0)) (nodes editor)
       && Hashtbl.find_opt input.M.props "width"=Some (P.IntValue 144)
       && Hashtbl.find_opt input.M.props "height"=Some (P.IntValue 24));
    S.text_changed editor input.M.id "Renamed view";
    check "view rename retains the focused input while typing"
      (List.exists (fun n -> n.M.id=input.M.id) (nodes editor));
    ignore (Lui_app.dispose editor.S.app)) rename;
  Views_builder.full_text_picker
    (Views_builder.editor_of_inst inst ~active:(fun () -> true))
    ~tree:(ref (Views_builder.COp ("and",[])))
    ~loc:[] ~anchor:(popup_anchor ());
  let full_text_rendered = try S.flush sorting;true with Invalid_argument _ -> false in
  check "query builder full-text input only uses supported component properties" full_text_rendered;
  Views_popup.close_all ();
  let () =
    let saved = ref [] and active = ref true in
    let editor = { (Views_builder.editor_of_inst inst ~active:(fun () -> !active)) with
      save=(fun clause -> saved := Views_builder.tree_to_dsl clause :: !saved) } in
    let submit ?(before="") value =
      saved:=[];
      Views_builder.full_text_picker editor
        ~tree:(ref (Views_builder.COp ("and",[Views_builder.CText "Between88Marker"])))
        ~loc:[0] ~anchor:(popup_anchor ());
      S.flush sorting;
      let input = List.find (fun n ->
        M.string_prop n "accessibility-identifier"=Some "query-builder-search") (nodes sorting) in
      if before<>"" then S.text_changed sorting input.M.id before;
      ignore (Lui_app.dispatch_event sorting.S.app (P.TextChanged (input.M.id,value)));
      ignore (Lui_app.dispatch_event sorting.S.app (P.Submit input.M.id));
      S.flush sorting;
      let result = !saved in
      Views_popup.close_all ();
      result
    in
    let expected = ["(and \"Between88Marker\" \"19\")"] in
    check "Immediate full-text Enter commits the pending input alongside the original clause"
      (submit "19"=expected);
    check "Immediate full-text Enter uses the last edit rather than the published input"
      (submit ~before:"old" "19"=expected);
    check "Clearing full-text input immediately before Enter does not submit stale text"
      (submit ~before:"19" ""=[]);
    check "Immediate whitespace-only full-text Enter does not add a clause"
      (submit "   "=[]);
    active:=false;
    check "A retired full-text draft cannot save on immediate Enter"
      (submit "19"=[])
  in
  let () =
    let saved = ref [] and active = ref true in
    let editor = { (Views_builder.editor_of_inst inst ~active:(fun () -> !active)) with
      save=(fun clause -> saved := Views_builder.tree_to_dsl clause :: !saved) } in
    let open_range ?(src="") () =
      Views_builder.between_picker editor ~tree:(ref (Views_builder.tree_of_src src))
        ~loc:(if src="" then [0] else [0;1]) ~anchor:(popup_anchor ()); S.flush sorting
    in
    let press label =
      match List.find_opt (fun n -> n.M.kind="button" && M.string_prop n "text"=Some label) (nodes sorting) with
      | Some node -> S.press sorting node.M.id
      | None -> check ("Between exposes " ^ label) false
    in
    let pick () =
      match List.find_opt (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-date-input") (nodes sorting) with
      | Some input -> S.text_changed sorting input.M.id "2026-11-19";S.submit sorting input.M.id
      | None -> check "Between date field opens a retained calendar" false
    in
    List.iter (fun (year, month, day, offset, expected) ->
      let now = Dates.make ~year ~month ~day () in
      check ("Journal offset clamps to the target month " ^ offset)
        (Option.map Dates.journal_day_of (Views_builder.relative_day ~now offset) = Some expected))
      [2026,3,31,"-1m",20260228; 2024,1,31,"+1m",20240229;
       2024,2,29,"+1y",20250228; 2024,2,29,"-1y",20230228];
    open_range ~src:"(between [[Nov 19th, 2026]] [[Nov 25th, 2026]])" ();
    press "Nov 19th, 2026";
    let calendar_field id value =
      List.exists (fun n -> M.string_prop n "accessibility-identifier"=Some id
        && M.string_prop n "text"=Some value) (nodes sorting) in
    check "Reopening an absolute journal date preserves its month and year"
      (calendar_field "calendar-year" "2026"
       && calendar_field "calendar-month" (Ui_components.calendar_month_names I18n.t).(10));
    Views_popup.close_all ();
    List.iter (fun (key, expected) ->
      saved:=[]; open_range (); press (I18n.t key);
      check ("Rolling journal preset saves inclusive bounds " ^ expected)
        (!saved=[expected] && !Views_popup.open_popups=[]))
      ["query.builder/today", "(between :today :today)";
       "query.builder/last-seven-days", "(between :-6d :today)";
       "query.builder/last-thirty-days", "(between :-29d :today)"];
    saved:=[];open_range ();
    check "Between opens Start / End / Submit without forcing a calendar"
      (List.for_all (fun label -> List.exists (fun n -> M.string_prop n "text"=Some label) (nodes sorting))
        [I18n.t "query.builder/between-start-label";I18n.t "query.builder/between-end-label";I18n.t "ui/submit"]
       && not (List.exists (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-date-input") (nodes sorting)));
    press (I18n.t "ui/submit");
    check "An empty Between range does not submit or dismiss" (!saved=[] && List.length !Views_popup.open_popups=1);
    press (I18n.t "query.builder/between-start-label");
    S.flush sorting;
    check "Between keeps its range form mounted beneath the selected date calendar"
      (let calendar = List.find (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-date-input") (nodes sorting) in
       let rec owners node =
         match node.M.parent with
         | None -> 0
         | Some id -> let parent=Hashtbl.find sorting.S.tree.M.nodes id in
             (if parent.M.kind="popover" then 1 else 0) + owners parent
       in owners calendar=2);
    pick ();
    check "Picking the start date returns to End date without auto-opening another calendar"
      (!saved=[] && List.length !Views_popup.open_popups=1
       && List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "query.builder/between-end-label")) (nodes sorting));
    press (I18n.t "ui/submit");
    check "A partial Between range waits for its second date" (!saved=[]);
    press (I18n.t "query.builder/between-end-label");pick ();
    check "Both Between dates remain uncommitted until Submit" (!saved=[]);
    press (I18n.t "ui/submit");
    let title = Dates.journal_title_of (Dates.make ~year:2026 ~month:11 ~day:19 ()) in
    check "Between submits the two selected journal dates and dismisses the range"
      (!saved=["(between [[" ^ title ^ "]] [[" ^ title ^ "]])"] && !Views_popup.open_popups=[]);
    saved:=[];open_range ();press (I18n.t "query.builder/between-start-label");
    active:=false;pick ();
    check "A retired query cannot receive a date or submit a stale Between clause" (!saved=[]);
    Views_popup.close_all ()
  in
  let () =
    let uuid = "00000000-0000-0000-0000-000000000091" in
    let cache_key = Runtime.repo (), uuid, None in
    let previous_stack = !Views_popup.stack_cells in
    Views_popup.stack_cells := [];
    let title_revision = ref None in
    let owner = mount (fun _ -> Lui_elements.custom (fun context parent ->
      let open Lui_elements in
      let revision = Signal.state context.Lui_ui.ui_scheduler [0] in
      title_revision:=Some revision;
      Lui_elements.mount context ?parent (column [keyed ~source:(Signal.value revision) ~key:Fun.id ~cmp:Int.compare
        ~mount:(fun _ -> Views_view.query_title_el ~block_uuid:uuid ~title:None);
        popup_layer]))) in
    let previous_id : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
    let trigger = Stub_dom.make_element "button" in
    let attr : string -> string -> unit = Stub_dom.get_field trigger "setAttribute" in
    Stub_dom.set_field document "getElementById" (fun id -> attr "id" id;trigger);
    Fun.protect ~finally:(fun () ->
      Stub_dom.set_field document "getElementById" previous_id;
      Views_popup.close_all ();
      ignore (Lui_app.dispose owner.S.app);
      Option.iter Views_builder.drop_tree (Hashtbl.find_opt Views_view.query_insts cache_key);
      Hashtbl.remove Views_view.query_insts cache_key;
      Views_popup.stack_cells:=previous_stack;
      Runtime.app_flush:=(fun () -> S.flush sorting)) (fun () ->
      let press label =
        let node = List.find (fun n -> button_label n=Some label) (nodes owner) in
        S.press owner node.M.id in
      let early_query = Hashtbl.find Views_view.query_insts cache_key in
      Views_state.update early_query (fun s ->
        {s with loading=true});
      press (I18n.t "query.builder/filter");
      let filter = List.find (fun n -> button_label n=Some (I18n.t "query.builder/filter")) (nodes owner) in
      List.iter (fun (rows,error) ->
        Views_state.update early_query (fun s ->
          {s with query_block_uuid="00000000-0000-0000-0000-000000000092";
            qsrc="\"Between88Marker\"";loading=false;query_rows=rows;query_error=error});
        S.flush owner;
        check "Initial query completion preserves the open Filter menu's live anchor"
          (List.exists (fun n -> n.M.id=filter.M.id) (nodes owner)))
        [["initial-result"],None;[],None;[],Some "Query fixture error"];
      press (Views_builder.item_label "between");
      check "A Filter opened before query source hydration can open Between after results arrive"
        (List.exists (fun n -> button_label n=Some (I18n.t "query.builder/between-start-label")) (nodes owner));
      press (I18n.t "query.builder/between-start-label");
      let input = List.find (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-date-input") (nodes owner) in
      let query = Hashtbl.find Views_view.query_insts cache_key in
      Views_state.update query (fun s -> {s with loading=not s.loading;query_rows=["refresh-row"]});
      check "A query result refresh does not unmount the active Between calendar"
        (List.exists (fun n -> n.M.id=input.M.id) (nodes owner));
      S.text_changed owner input.M.id "2026-11-19";
      S.submit owner input.M.id;
      let title = Dates.journal_title_of (Dates.make ~year:2026 ~month:11 ~day:19 ()) in
      check "A date remains selectable after its query builder rerenders for result data"
        (List.exists (fun n -> M.string_prop n "text"=Some title) (nodes owner)
         && not (List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "query.builder/between-start-label")) (nodes owner)));
      press (I18n.t "query.builder/between-end-label");
      let input = List.find (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-date-input") (nodes owner) in
      Views_state.update query (fun s -> {s with qsrc="\"replacement\""});
      S.text_changed owner input.M.id "2026-11-20";S.submit owner input.M.id;
      check "Changing the query source retires its older date range draft"
        (List.exists (fun n -> M.string_prop n "text"=Some (I18n.t "query.builder/between-end-label")) (nodes owner));
      press (I18n.t "ui/submit");
      check "A stale Between form cannot overwrite a newer query source"
        ((Views_state.get query).qsrc="\"replacement\"");
      Views_popup.close_all ();
      press (I18n.t "query.builder/filter");
      Signal.set (Option.get !title_revision) [1];
      S.flush owner;
      press (Views_builder.item_label "between");
      check "A reattached query title keeps its open Filter draft usable"
        (List.exists (fun n -> button_label n=Some (I18n.t "query.builder/between-start-label")) (nodes owner));
      (match List.find_opt (fun n -> button_label n=Some (I18n.t "query.builder/between-start-label")) (nodes owner) with
       | None -> check "Removing the last query title owner retires its pending calendar" false
       | Some start ->
           S.press owner start.M.id;
           let input = List.find (fun n -> M.string_prop n "accessibility-identifier"=Some "calendar-date-input") (nodes owner) in
           Signal.set (Option.get !title_revision) [];
           S.flush owner;
           S.text_changed owner input.M.id "2026-11-21";
           S.submit owner input.M.id;
           check "Removing the last query title owner retires its pending calendar"
             (List.exists (fun n -> button_label n=Some (I18n.t "query.builder/between-start-label")) (nodes owner))))
  in
  ignore (Lui_app.dispose sorting.S.app);
  Views_popup.stack_cells := previous_popup_stack;
  Views_state.ops_ref := previous_view_ops;
  let previous_cmdk =
    (!Cmdk_state.latest_vs, !Cmdk_state.latest_t, !Cmdk_state.latest_st,
     !Cmdk_state.services_ref)
  in
  let handlers : Cmdk_services.handlers option ref = ref None in
  let shortcut_actions = ref 0 in
  let bracket_toggles = ref 0 in
  let shortcut_dialogs = ref [] in
  let highlight_toggles = ref 0 in
  let routed_commands = ref [] and legacy_selection = ref 0 in
  let restored_edits = ref [] in
  let restored_selections = ref 0 in
  let services =
    { (Cmdk_host.services ()) with
      repo = (fun () -> None)
    ; focus_input_init = (fun _ -> ())
    ; install_listeners = (fun _scope h -> handlers := Some h)
    ; toggle_left_sidebar = (fun () -> incr shortcut_actions)
    ; config_toggle = (fun key _ -> if key = "ui/show-brackets?" then incr bracket_toggles)
    ; dialogs_open = (fun name -> shortcut_dialogs := name :: !shortcut_dialogs)
    ; settings_toggle_recent = (fun () -> incr highlight_toggles)
    ; dialogs_is_open = (fun _ -> false)
    ; editor_command = (fun cid -> routed_commands := cid :: !routed_commands)
    ; extend_selection = (fun _ -> incr legacy_selection)
    ; move_selection_focus = (fun _ -> incr legacy_selection)
    ; move_blocks_vert = (fun _ -> incr legacy_selection)
    ; toggle_collapse = (fun _ -> incr legacy_selection)
    ; set_collapsed = (fun _ _ -> incr legacy_selection)
    ; restore_editing = (fun target -> restored_edits := target :: !restored_edits)
    }
  in
  let search = mount (fun ms -> Cmdk_view.render ~services ms) in
  let search_st = Option.get !Cmdk_state.latest_t in
  let footer_effects = ref [] in
  let record_effect value = footer_effects := value :: !footer_effects in
  let footer_services =
    { services with
      repo = (fun () -> Some "footer-fixture")
    ; invoke = (fun name _ -> record_effect name;
        Ui_task.create (fun ~resolve:_ ~reject:_ -> ()))
    ; create_page_op = (fun title -> record_effect ("page:" ^ title); Wire.Nil)
    ; create_class_op = (fun title -> record_effect ("tag:" ^ title); Wire.Nil)
    ; nav_hash = (fun hash -> record_effect hash; hash)
    ; layout_open_tab_uuid = (fun uuid -> record_effect ("tab:" ^ uuid))
    ; layout_open_beside = (fun uuid -> record_effect ("split:" ^ uuid))
    ; toggle_left_sidebar = (fun () -> record_effect "toggle-sidebar")
    ; editor_ready = (fun () -> true)
    ; selected_uuids = (fun () -> ["moving-block"])
    ; editing_uuid = (fun () -> None)
    ; clear_selection = (fun () -> ())
    ; move_blocks_bottom_op = (fun uuids target ->
        record_effect (String.concat "," uuids ^ "->" ^ target); Wire.Nil)
    ; apply_ops = (fun _ -> Ui_task.resolve ())
    ; exit_edit = (fun () -> ())
    ; mark_nav = (fun () -> ())
    }
  in
  let footer_state = ref None in
  let footer = mount (fun _ -> Lui_elements.scoped (fun ctx ->
    let st = Cmdk_state.make ~register:false ctx.Lui_ui.ui_scheduler footer_services in
    footer_state := Some st;
    (Cmdk_view.hints footer_services st))) in
  let footer_st = Option.get !footer_state in
  List.iter (fun cid ->
    let previous = !routed_commands in
    Option.iter (fun run -> run ()) (Cmdk_state.editor_action footer_st cid);
    check ("Editor command delegates to mode-aware dispatch: " ^ cid)
      (!routed_commands=cid :: previous && !legacy_selection=0))
    ["editor/select-up";"editor/select-down";
     "editor/select-block-up";"editor/select-block-down";
     "editor/move-block-up";"editor/move-block-down";
     "editor/collapse-block-children";"editor/expand-block-children";"editor/toggle-block-children"];
  let item index action : Cmdk_state.item =
    { ikey = string_of_int index; idx = index; gid = G_nodes;
      ititle = "Footer result"; info = None; header = None; iicon = None; inline_icon = None;
      isc = ""; ibadge = No_badge; act = action; ihl = false;
      imouse = false; iq = "" }
  in
  let select ?(move = false) items index =
    Cmdk_state.set footer_st
      { Cmdk_state.initial_view with open_ = true; hl = index; move_mode = move;
        groups = [{ gid = G_nodes; gtitle = "Results"; gitems = items;
          gtotal = List.length items; glimit = 10; gexpanded = false;
          gfilter_active = false }] };
    S.flush footer;
    footer_effects := []
  in
  let footer_button key = List.find (fun n ->
    M.string_prop n "accessibility-label" = Some (I18n.t key)) (nodes footer) in
  let press_footer key = S.press footer (footer_button key).M.id in
  List.iter (fun (meta, ctrl, shift) ->
    select [item 0 (Run "ui/toggle-left-sidebar")] 0;
    let answer = Cmdk_view.handle_keydown footer_st
      {key="Enter"; meta; ctrl; shift; alt=false; composing=true; query_text_selected=false} in
    check "IME confirmation preserves the palette without dispatching Enter actions"
      (!footer_effects = [] && (Cmdk_state.get footer_st).open_
       && not answer.prevent && not answer.stop))
    [false, false, false; true, false, false; false, true, false;
     false, false, true];
  List.iter (fun (action, expected) ->
    select [item 0 action] 0;
    press_footer "cmdk.action/create";
    check ("footer Create dispatches " ^ expected)
      (List.mem expected !footer_effects
       && List.mem "thread-api/apply-outliner-ops" !footer_effects
       && not (Cmdk_state.get footer_st).open_))
    [Create_page "Page title", "page:Page title";
     Create_tag "Tag", "tag:Tag"];
  select [item 0 (Run "ui/toggle-left-sidebar")] 0;
  press_footer "cmdk.action/trigger";
  check "footer Trigger executes its command once"
    (List.filter ((=) "toggle-sidebar") !footer_effects = ["toggle-sidebar"]);
  select [item 0 (Set_filter G_commands)] 0;
  press_footer "cmdk.action/filter";
  check "footer Filter applies the selected filter without closing"
    ((Cmdk_state.get footer_st).filter = Some G_commands
     && (Cmdk_state.get footer_st).open_);
  let pages = [item 0 (Open_page "first-page"); item 1 (Open_page "second-page")] in
  let previous_active : Js.Json.t = Stub_dom.get_field document "activeElement" in
  let previous_query : string -> Js.Json.t = Stub_dom.get_field document "querySelector" in
  let search_input = Stub_dom.make_element "input"
  and footer_action = Stub_dom.make_element "button" in
  Stub_dom.set_field search_input "closest" (fun selector ->
    if selector=".cp__cmdk-search-input" then search_input else Js.Json.null);
  Stub_dom.set_field footer_action "focus" (fun () ->
    Stub_dom.set_field document "activeElement" footer_action);
  let has_footer = ref true in
  Stub_dom.set_field document "querySelector" (fun selector ->
    if selector=".cp__cmdk__modal .cp__cmdk-hint" then
      (if !has_footer then footer_action else Js.Json.null)
    else previous_query selector);
  Fun.protect ~finally:(fun () ->
    Stub_dom.set_field document "activeElement" previous_active;
    Stub_dom.set_field document "querySelector" previous_query) (fun () ->
    select pages 0;
    Stub_dom.set_field document "activeElement" search_input;
    let tab shift = Cmdk_view.handle_keydown footer_st
      {key="Tab";meta=false;ctrl=false;shift;alt=false;composing=false;query_text_selected=false} in
    let answer = tab false in
    check "Tab from palette search transfers focus to the footer action"
      (answer.prevent && answer.stop
       && Stub_dom.get_field document "activeElement" == footer_action);
    Stub_dom.set_field document "activeElement" search_input;
    check "Reverse Tab retains default focus traversal" (not (tab true).prevent);
    has_footer:=false;
    select [] (-1);
    check "An empty palette without footer actions does not swallow Tab"
      (not (tab false).prevent));
  let () =
  let window : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
  let previous_timeout : Js.Json.t = Stub_dom.get_field window "setTimeout"
  and previous_clear : Js.Json.t = Stub_dom.get_field window "clearTimeout" in
  let previous_schedule = !Runtime.schedule_flush and previous_flush = !Runtime.app_flush
  and previous_pending = !Runtime.flush_pending in
  let previous_view = Cmdk_state.get search_st in
  let body : Js.Json.t = Stub_dom.get_field document "body" in
  let trigger = Stub_dom.make_element "button"
  and surface = Stub_dom.make_element "div"
  and input = Stub_dom.make_element "input" in
  ignore (Stub_dom.append_child body trigger);
  ignore (Stub_dom.append_child body surface);
  ignore (Stub_dom.append_child surface input);
  let focus element = (Stub_dom.get_field element "focus" : unit -> unit) () in
  let pending = Queue.create () and cancelled = Hashtbl.create 4 and next_timer = ref 0 in
  let run_timer () =
    let id, callback = Queue.take pending in
    if not (Hashtbl.mem cancelled id) then callback () in
  let drain () = while not (Queue.is_empty pending) do run_timer () done in
  let was_open = ref previous_view.open_ in
  Fun.protect ~finally:(fun () ->
    Stub_dom.set_field window "setTimeout" previous_timeout;
    Stub_dom.set_field window "clearTimeout" previous_clear;
    Runtime.schedule_flush := previous_schedule; Runtime.app_flush := previous_flush;
    Runtime.flush_pending := previous_pending;
    Signal.set search_st.Cmdk_state.vs previous_view; S.flush search;
    Stub_dom.detach trigger; Stub_dom.detach surface;
    Stub_dom.set_field document "activeElement" previous_active) (fun () ->
    Stub_dom.set_field window "setTimeout" (fun callback _ ->
      incr next_timer; Queue.add (!next_timer, callback) pending; !next_timer);
    Stub_dom.set_field window "clearTimeout" (fun id -> Hashtbl.replace cancelled id ());
    Runtime.flush_pending := false;
    Runtime.schedule_flush := (fun callback -> ignore (Ui_services.timers_timeout callback 0));
    Runtime.app_flush := (fun () ->
      S.flush search;
      let open_ = (Cmdk_state.get search_st).open_ in
      if !was_open && not open_ then begin
        focus trigger;
        ignore (Ui_services.timers_timeout (fun () ->
          if Stub_dom.get_field document "activeElement" == body then focus trigger) 0)
      end;
      was_open := open_);
    let open_search items =
      Cmdk_state.set search_st {Cmdk_state.initial_view with open_=true;
        groups=[{gid=G_nodes;gtitle="Results";gitems=items;gtotal=List.length items;
          glimit=10;gexpanded=false;gfilter_active=false}]};
      drain (); focus input in
    let escape () = ignore (Cmdk_view.handle_keydown search_st
      {key="Escape";meta=false;ctrl=false;shift=false;alt=false;composing=false;query_text_selected=false}) in
    List.iter (fun items ->
      open_search items; escape (); drain ();
      check "Palette Escape focuses BODY after deferred host trigger restoration"
        (not (Cmdk_state.get search_st).open_
         && Stub_dom.get_field document "activeElement" == body)) [pages;[]];
    let target = {Cmdk_services.target_uuid="block-under-edit";
      target_scope="main"; target_caret=7; target_submit_on_enter=false;
      target_reopen=None} in
    restored_edits := [];
    open_search pages;
    Cmdk_state.set search_st {(Cmdk_state.get search_st) with
      restore_edit_at_open=Some target};
    escape (); drain ();
    check "Palette Escape restores the edit session captured when it opened"
      (!restored_edits = [target]
       && not (Cmdk_state.get search_st).open_);
    let cancel_edit () =
      restored_edits := [];
      open_search pages;
      Cmdk_state.set search_st {(Cmdk_state.get search_st) with
        restore_edit_at_open=Some target};
      escape () in
    let read = !Runtime.read_model in
    cancel_edit ();
    Fun.protect ~finally:(fun () -> Runtime.read_model := read) (fun () ->
      Runtime.read_model := (fun () -> {(read ()) with repo=Some "replacement-graph"});
      drain ();
      check "Palette cancellation respects a graph switch" (!restored_edits = []));
    let scheduler = Signal.signal_owner (Signal.value search_st.Cmdk_state.vs) in
    let old_editor = !Editor_state.st and old_dialogs = !Dialogs_state.st in
    Fun.protect ~finally:(fun () ->
      Editor_state.st := old_editor; Dialogs_state.st := old_dialogs) (fun () ->
      Editor_state.st := Some (Signal.state scheduler Editor_state.initial);
      Dialogs_state.st := Some (Signal.state scheduler Dialogs_state.initial);
      cancel_edit ();
      let newer = Editor_state.mk_editing ~uuid:"block-under-edit" ~scope:"main"
          ~buffer:"new" ~base:"new" () in
      Editor_state.st := Some (Signal.state scheduler
        {Editor_state.initial with editing = Some newer});
      drain ();
      check "Palette cancellation leaves a newer editor in the same block alone"
        (!restored_edits = []);
      cancel_edit ();
      Dialogs_state.st := Some (Signal.state scheduler
        {Dialogs_state.initial with order = [Dialogs_state.Confirm]});
      drain ();
      check "Palette cancellation respects a newer dialog" (!restored_edits = []));
    cancel_edit ();
    Cmdk_state.set search_st {Cmdk_state.initial_view with open_=true};
    Cmdk_state.close search_st;
    drain ();
    check "Reopening and closing the palette cancels the old return" (!restored_edits = []);
    let selection () = incr restored_selections in
    restored_selections := 0;
    open_search pages;
    Cmdk_state.set search_st {(Cmdk_state.get search_st) with
      restore_selection_at_open = Some selection};
    escape (); drain ();
    check "Palette Escape restores the logical selection captured when it opened"
      (!restored_selections = 1
       && not (Cmdk_state.get search_st).open_
       && Stub_dom.get_field document "activeElement" == body);
    restored_selections := 0;
    open_search pages;
    Cmdk_state.set search_st {(Cmdk_state.get search_st) with
      restore_selection_at_open = Some selection};
    let outside_click () = Cmdk_view.handle_click search_st
      {search_button=false; inside_modal=false; mod_key=false; item_key=None; shift=false} in
    outside_click ();
    outside_click ();
    drain ();
    check "Palette outside dismissal restores its captured selection once"
      (!restored_selections = 1
       && not (Cmdk_state.get search_st).open_
       && Stub_dom.get_field document "activeElement" == body);
    Cmdk_state.set search_st Cmdk_state.initial_view;
    open_search pages; escape ();
    run_timer (); run_timer ();
    Cmdk_state.set search_st {Cmdk_state.initial_view with open_=true};
    focus input; drain ();
    check "Reopening the palette cancels pending Escape body focus"
      ((Cmdk_state.get search_st).open_
       && Stub_dom.get_field document "activeElement" == input)) in
  List.iter (fun (action, mod_key, shift, expected) ->
    select [item 0 action; item 1 (Open_page "other")] 1;
    Cmdk_view.handle_click footer_st
      {search_button=false; inside_modal=true; mod_key; item_key=Some "0"; shift};
    check "Document click opens the clicked result regardless of keyboard highlight"
      (!footer_effects = [expected] && not (Cmdk_state.get footer_st).open_))
    [Open_page "first-page", true, false, "tab:first-page";
     Open_block "first-block", true, false, "tab:first-block";
     Open_page "first-page", false, true, "split:first-page";
     Open_block "first-block", false, true, "split:first-block";
     Open_page "first-page", false, false, "#/page/first-page"];
  List.iter (fun (meta, expected) ->
    select pages 1;
    let answer = Cmdk_view.handle_keydown footer_st
      {key="Enter"; meta; ctrl=false; shift=false; alt=false; composing=false; query_text_selected=false} in
    check "Enter uses the requested destination for the highlighted search result"
      (answer.prevent && answer.stop && !footer_effects=[expected]
       && not (Cmdk_state.get footer_st).open_))
    [true, "tab:second-page"; false, "#/page/second-page"];
  select [] (-1);
  Cmdk_view.handle_click footer_st
    {search_button=false; inside_modal=true; mod_key=false; item_key=Some "0"; shift=false};
  check "An empty palette cannot dispatch a stale pointer result"
    (!footer_effects=[] && (Cmdk_state.get footer_st).open_);
  select pages 0;
  Cmdk_view.handle_click footer_st
    {search_button=false; inside_modal=true; mod_key=false; item_key=Some "absent"; shift=false};
  check "Unknown document result keys do not navigate"
    (!footer_effects=[] && (Cmdk_state.get footer_st).open_);
  List.iter (fun (action, modifiers, expected) ->
    select [item 0 action] 0;
    let pointer = mount (fun _ -> Lui_elements.scoped (fun context ->
      let value = Signal.state context.Lui_ui.ui_scheduler (item 0 action) in
      (Cmdk_view.item_row footer_services footer_st (Signal.value value)))) in
    let target = List.find (fun node ->
      Option.fold ~none:false ~some:(fun attrs ->
        List.assoc_opt "data-cmdk-item" (P.data_attrs_decode attrs) = Some "true")
        (M.string_prop node "data-attrs")) (nodes pointer) in
    S.dispatch pointer (P.PressDetail (target.M.id,
      {x=0.;y=0.;modifiers;button=0;target_class=""}));
    check "Result presses respect navigation modifiers without changing commands"
      (List.mem expected !footer_effects && not (Cmdk_state.get footer_st).open_);
    let effects = !footer_effects in
    S.press pointer target.M.id;
    check "the following plain press cannot replay a closed cmdk result"
      (!footer_effects = effects);
    ignore (Lui_app.dispose pointer.S.app))
    [Open_page "first-page", 4, "tab:first-page";
     Open_block "first-block", 4, "tab:first-block";
     Open_page "first-page", 2, "split:first-page";
     Open_page "first-page", 0, "#/page/first-page";
     Run "ui/toggle-left-sidebar", 2, "toggle-sidebar"];
  List.iter (fun (action, expected) ->
    select [item 0 (Open_page "first-page"); item 1 action] 1;
    check "creation hides all destination actions even after a page match"
      (not (List.exists (fun n ->
        List.exists (fun key -> M.string_prop n "accessibility-label" = Some (I18n.t key))
          ["cmdk.action/open";"cmdk.action/open-in-new-tab";
           "cmdk.action/copy-ref"]) (nodes footer)));
    press_footer "cmdk.action/create";
    check "Create dispatches only the highlighted creation action"
      (List.filter ((=) expected) !footer_effects = [expected]
       && not (Cmdk_state.get footer_st).open_))
    [Create_page "New page","page:New page"; Create_tag "New tag","tag:New tag"];
  select pages 0;
  let open_id = (footer_button "cmdk.action/open").M.id in
  select pages 1;
  check "changing between page results retains the footer button"
    ((footer_button "cmdk.action/open").M.id = open_id);
  press_footer "cmdk.action/open";
  check "retained Open reads the latest highlighted page"
    (List.mem "#/page/second-page" !footer_effects
     && not (List.mem "#/page/first-page" !footer_effects)
     && not (Cmdk_state.get footer_st).open_);
  select ~move:true pages 1;
  press_footer "cmdk.action/trigger";
  check "footer primary action preserves move-block mode"
    (!footer_effects = ["moving-block->second-page"]
     && not (Cmdk_state.get footer_st).open_);
  List.iter (fun action ->
    select [item 0 action] 0;
    press_footer "cmdk.action/open-in-new-tab";
    check "footer opens the selected page or block in a new tab once"
      (!footer_effects = ["tab:page-target"] && not (Cmdk_state.get footer_st).open_))
    [Open_page "page-target"; Open_block "page-target"];
  select [item 0 (Open_block "block-target")] 0;
  press_footer "cmdk.action/open";
  check "footer Open starts block reveal with a fresh block read"
    (List.mem "thread-api/get-blocks" !footer_effects);
  let document = !Stub_dom.document_ref in
  let previous_copy : Js.Json.t = Stub_dom.get_field document "execCommand" in
  Stub_dom.set_field document "execCommand" (fun (_ : string) ->
    let body = Stub_dom.get_field document "body" in
    let children = (Stub_dom.rec_r body).kids in
    let textarea = Stub_dom.arr_at children (Stub_dom.arr_len children - 1) in
    record_effect ("legacy-copy:" ^ Stub_dom.get_field textarea "value");
    true);
  let navigator : Js.Json.t = Stub_dom.get_field Stub_dom.global "navigator" in
  let previous_clipboard : Js.Json.t = Stub_dom.get_field navigator "clipboard" in
  let clipboard = Js.Json.object_ (Js.Dict.empty ()) in
  Stub_dom.set_field clipboard "writeText" (fun text ->
    record_effect ("copy:" ^ text); Js.Promise.resolve ());
  Stub_dom.set_field navigator "clipboard" clipboard;
  List.iter (fun action ->
    select [item 0 action] 0;
    press_footer "cmdk.action/copy-ref";
    check "footer Copy ref writes the selected UUID and closes"
      (!footer_effects = ["copy:[[ref-target]]"]
       && not (Cmdk_state.get footer_st).open_))
    [Open_page "ref-target"; Open_block "ref-target"];
  select pages 1;
  ignore (Cmdk_view.handle_keydown footer_st
    {key="c"; meta=true; ctrl=false; shift=false; alt=false; composing=false; query_text_selected=false});
  check "palette copy shortcut shares the selected-result copy action"
    (!footer_effects = ["copy:[[second-page]]"]
     && not (Cmdk_state.get footer_st).open_);
  Stub_dom.set_field document "execCommand" previous_copy;
  Stub_dom.set_field navigator "clipboard" previous_clipboard;
  select [] (-1);
  check "an empty selection exposes no inert action buttons"
    (not (List.exists (fun n -> class_has n "cp__cmdk-hint") (nodes footer)));
  select [item 0 (Open_file "logseq/config.edn")] 0;
  check "file results do not advertise a block-reference copy action"
    (not (List.exists (fun n -> M.string_prop n "accessibility-label"
      = Some (I18n.t "cmdk.action/copy-ref")) (nodes footer)));
  ignore (Lui_app.dispose footer.S.app);
  let stroke key = Editor_keys.on_global_key (key_event key) in
  let input = { (Ui_services.dom_body ()) with editable = (fun () -> true) } in
  let type_text text =
    let prevented = ref false in
    String.iter (fun c ->
      Editor_keys.on_global_key
        { (key_event (String.make 1 c)) with target = Some input;
          prevent_default = (fun () -> prevented := true) }) text;
    check ("Typing " ^ text ^ " preserves every key") (not !prevented)
  in
  type_text "football tn";
  stroke "t"; type_text "b";
  type_text "t"; stroke "b";
  eqi "Typing and focus changes cannot toggle brackets" 0 !bracket_toggles;
  stroke "t"; stroke "b";
  eqi "The brackets shortcut still works outside inputs" 1 !bracket_toggles;
  stroke "t"; stroke "l";
  eqi "default global sequence dispatches once" 1 !shortcut_actions;
  stroke "t"; stroke "p";
  check "The Plugins chord dispatches the same named dialog as its command"
    (!shortcut_dialogs = ["plugins"]);
  stroke "t"; stroke "s";
  check "The Settings chord retains its named-dialog dispatch alongside Plugins"
    (!shortcut_dialogs = ["settings"; "plugins"]);
  let highlight = List.find (fun (it : Cmdk_state.item) ->
    it.act=Cmdk_state.Run "ui/highlight-recent-blocks") (Cmdk_state.commands_items services "") in
  check "The recent-highlight command advertises Master's unmodified chord"
    (highlight.isc="t h");
  let shortcut = mount (fun _ -> Lui_elements.scoped (fun context ->
    (Cmdk_view.shortcut_slot services (Signal.constant context.Lui_ui.ui_scheduler highlight)))) in
  check "The command palette renders t and h without Command modifiers"
    (List.exists (fun n -> M.string_prop n "text"=Some "T") (nodes shortcut)
     && List.exists (fun n -> M.string_prop n "text"=Some "H") (nodes shortcut)
     && not (List.exists (fun n -> M.string_prop n "text"=Some {js|⌘|js}) (nodes shortcut)));
  ignore (Lui_app.dispose shortcut.S.app);
  let multi_binding = {(highlight : Cmdk_state.item) with isc="t s | ⌘+,"} in
  let multi_shortcut = mount (fun _ -> Lui_elements.scoped (fun context ->
    Cmdk_view.shortcut_slot services
      (Signal.constant context.Lui_ui.ui_scheduler multi_binding))) in
  let multi_texts =
    List.filter_map (fun n -> M.string_prop n "text") (nodes multi_shortcut) in
  let kbd_count =
    List.length
      (List.filter (fun n -> n.M.kind = "kbd") (nodes multi_shortcut)) in
  check "Alternative bindings keep the comma key as a single combo"
    (List.mem "T" multi_texts && List.mem "S" multi_texts
     && List.mem "|" multi_texts && List.mem "," multi_texts
     && not (List.mem "" multi_texts)
     && kbd_count = 4);
  ignore (Lui_app.dispose multi_shortcut.S.app);
  stroke "t"; stroke "h";
  check "The displayed recent-highlight chord dispatches its actual command once"
    (!highlight_toggles=1);
  let previous_shortcuts = Ui_services.storage_get "ls-shortcuts" in
  Ui_services.storage_set "ls-shortcuts"
    "{:ui/toggle-left-sidebar [\"f8\"]}";
  let binding_settings = mount (fun _ -> Settings_shortcuts.keymap_pane ()) in
  let refresh_bindings () =
    let refresh = List.find (fun n ->
      M.string_prop n "accessibility-label" = Some (I18n.t "keymap/refresh-all"))
      (nodes binding_settings) in
    S.press binding_settings refresh.M.id
  in
  Ui_services.storage_set "ls-shortcuts"
    {|{:ui/toggle-left-sidebar ["meta+8"] :ui/toggle-brackets ["q"]}|};
  refresh_bindings ();
  type_text "q";
  eqi "Custom single-letter bindings yield to text input" 1 !bracket_toggles;
  let before_meta = !shortcut_actions in
  Editor_keys.on_global_key (key_event ~meta:true "8");
  eqi "A recorded Command binding invokes the action" (before_meta + 1) !shortcut_actions;
  Ui_services.storage_set "ls-shortcuts" {|{:ui/toggle-left-sidebar ["f8"]}|};
  refresh_bindings ();
  let before_replaced = !shortcut_actions in
  stroke "t"; stroke "l";
  eqi "replacing a global sequence removes its previous execution" before_replaced
    !shortcut_actions;
  let before_configured = !shortcut_actions in
  stroke "F8";
  eqi "the configured stroke dispatches the existing command action" (before_configured + 1)
    !shortcut_actions;
  Ui_services.storage_set "ls-shortcuts" "{:ui/toggle-left-sidebar false}";
  refresh_bindings ();
  let before_disabled = !shortcut_actions in
  stroke "F8"; stroke "t"; stroke "l";
  eqi "disabling a global shortcut removes both custom and default execution" before_disabled
    !shortcut_actions;
  check "a disabled override counts as custom rather than unset"
    (Keymap_data.count Keymap_data.Custom = 1
     && Keymap_data.count Keymap_data.Disabled = 5
     && Keymap_data.count Keymap_data.Unset = 9);
  Ui_services.storage_remove "ls-shortcuts";
  refresh_bindings ();
  check "shortcut ownership excludes mutually exclusive navigation and popup contexts"
    (Keymap_data.conflicting_rows "ui/toggle-left-sidebar" "enter" = []);
  let before_reassign = Ui_services.storage_get "ls-shortcuts" in
  let chord = if Ui_services.env_is_mac () then "Cmd+C Command+S" else "Control+C Control+S" in
  check "typed aliases are normalized in every stroke of a chord"
    (Keymap_data.query_items ~query:chord ~label:(fun row -> row.label)
     |> Keymap_data.unique_rows
     |> List.exists (fun row -> Keymap_data.command_id row.Keymap_data.title = "search/re-index"));
  Ui_services.storage_set "ls-shortcuts"
    "{:ui/toggle-wide-mode [\"ctrl+shift+f10\"] :ui/toggle-help [\"f8\"]}";
  ignore (Keymap_data.reassign_binding "ui/toggle-left-sidebar" "ctrl+shift+f10");
  check "a stale shortcut editor preserves other edits and sees the latest conflicting owner"
    (Keymap_data.bindings "ui/toggle-help" = ["f8"]
     && Keymap_data.bindings "ui/toggle-wide-mode" = []
     && List.mem "ctrl+shift+f10" (Keymap_data.bindings "ui/toggle-left-sidebar"));
  restore_storage "ls-shortcuts" before_reassign;
  Keymap_data.reload_shortcuts ();
  Keymap_data.save_shortcuts
    [ "ui/toggle-wide-mode", Some (Keymap_data.Binds ["ctrl+shift+f10"; "t w"])
    ; "ui/toggle-help", Some (Keymap_data.Binds ["ctrl+shift+f10 x"])
    ; "auto-complete/complete", Some (Keymap_data.Binds ["ctrl+shift+f10"]) ];
  let owned_before = List.map (fun id -> id, Keymap_data.effective_shortcut id)
    ["ui/toggle-left-sidebar"; "ui/toggle-wide-mode"; "ui/toggle-help";
     "auto-complete/complete"] in
  let snapshot = ref None in
  Keymap_data.reassign_binding ~on_saved:(fun saved -> snapshot := Some saved)
    "ui/toggle-left-sidebar" "shift+ctrl+f10";
  List.iter (fun (id, expected) ->
    check ("reassign preserves legal bindings for " ^ id)
      (Keymap_data.effective_shortcut id = Keymap_data.Binds expected))
    [ "ui/toggle-left-sidebar", ["t l"; "shift+ctrl+f10"]
    ; "ui/toggle-wide-mode", ["t w"]
    ; "ui/toggle-help", ["ctrl+shift+f10 x"]
    ; "auto-complete/complete", ["ctrl+shift+f10"] ];
  Keymap_data.reload_shortcuts ();
  check "reassigned ownership survives storage reload"
    ((Keymap_data.binding_conflicts "ui/toggle-left-sidebar" "ctrl+shift+f10").exact = []);
  Keymap_data.undo_shortcuts (Option.get !snapshot);
  Keymap_data.reload_shortcuts ();
  check "undo restores all affected shortcut owners without touching legal overlaps"
    (List.for_all (fun (id, binding) -> Keymap_data.effective_shortcut id = binding)
      owned_before);
  restore_storage "ls-shortcuts" before_reassign;
  Keymap_data.reload_shortcuts ();
  let before_reset = !shortcut_actions in
  stroke "t"; stroke "l";
  eqi "removing an override restores the default sequence" (before_reset + 1)
    !shortcut_actions;
  Ui_services.storage_set "ls-shortcuts"
    "{:ui/toggle-left-sidebar [\"t x\"]}";
  refresh_bindings ();
  stroke "t";
  Ui_services.storage_set "ls-shortcuts"
    "{:ui/toggle-left-sidebar [\"t l\"]}";
  refresh_bindings ();
  let before_stale_prefix = !shortcut_actions in
  stroke "l";
  eqi "a binding reload discards a sequence started under the old bindings"
    before_stale_prefix !shortcut_actions;
  stroke "t"; stroke "l";
  eqi "the replacement sequence works after a fresh prefix"
    (before_stale_prefix + 1) !shortcut_actions;
  ignore (Lui_app.dispose binding_settings.S.app);
  restore_storage "ls-shortcuts" previous_shortcuts;
  let restored_bindings = mount (fun _ -> Settings_shortcuts.keymap_pane ()) in
  ignore (Lui_app.dispose restored_bindings.S.app);
  let toggle_search () =
    ignore ((Option.get !handlers).Cmdk_services.key
      { key = "k"; meta = true; ctrl = false; shift = false; alt = false;
        composing = false; query_text_selected = false });
    S.flush search
  in
  let search_inputs () =
    List.filter (fun n -> class_has n "cp__cmdk-search-input") (nodes search)
  in
  toggle_search ();
  check "search shortcut mounts its input" (search_inputs () <> []);
  List.iter (fun input ->
    let attrs=P.data_attrs_decode (Option.value (M.string_prop input "data-attrs") ~default:"") in
    check "search focus chrome uses typed properties instead of inline CSS" (List.assoc_opt "style" attrs=None);
    check "search field retains its typed focus override" (M.string_prop input "focus-shadow"=Some "none");
    check "search field uses typed automatic height" (M.string_prop input "height"=Some "auto")) (search_inputs ());
  (match List.find_opt (fun n -> n.M.kind = "dialog") (nodes search) with
   | None -> check "search exposes a host-owned dismissible modal" false
   | Some modal ->
       S.dismiss search modal.M.id;
       check "host dismissal closes the search input" (search_inputs () = []);
       toggle_search ();
       check "search reopens after host dismissal" (search_inputs () <> []);
       toggle_search ();
       check "search shortcut keeps the reopened input open" (search_inputs () <> []));
  ignore (Lui_app.dispose search.S.app);
  let vs, current, shortcuts, services = previous_cmdk in
  Cmdk_state.latest_vs := vs;
  Cmdk_state.latest_t := current;
  Cmdk_state.latest_st := shortcuts;
  Cmdk_state.services_ref := services;
  let repos_changed_before = !Graphs_ops.on_repos_changed in
  let visible = ref None in
  let s = mount (fun ms -> Lui_elements.scoped (fun ctx ->
      let st = Signal.state ctx.Lui_ui.ui_scheduler false in
      visible := Some st;
      (Lui_elements.column
        [ Lui_elements.if_ ~test:(Signal.value st)
            (Lui_elements.column [ Graphs_view.view ms; Collaborators.body ms ]) ]))) in
  (* new Signal.subscribers is an opaque linked registry — probe leaked
     downstream work instead: publishing to the sources after unmount must
     perform no more computation than it did before the views mounted *)
  let sched =
    (Signal.signal_owner (Signal.value (Option.get !visible)))
  in
  let publish_work () =
    Graphs_ops.publish_remote_graphs ();
    Signal.stabilize sched;
    let d = Signal.last_stabilization sched in
    d.Signal.stabilization_rounds + d.Signal.stabilization_dirty_tasks
  in
  let baseline = publish_work () in
  let metadata = Graphs_meta.read () in
  Graphs_meta.upsert "logseq_db_Layout fixture" [Wire.kw "created-at", Wire.Int 0];
  let graph_rows=mount (fun models -> Lui_elements.column
    [Graphs_view.graph_row "logseq_db_Layout fixture" models;
     Graphs_view.remote_row models
       ({name = "Remote fixture"; uuid = "layout-fixture"; e2ee = false;
         role = "manager"; ready = true; schema_version = None; created_at = None}, None)]) in
  Graphs_meta.write metadata;
  List.iter (fun label ->
    let name=List.find (fun n -> M.string_prop n "text"=Some label) (nodes graph_rows) in
    check "Graph names use the current theme accent"
      (M.string_prop name "foreground"=Some "var(--lx-accent-11)"))
    ["Layout fixture";"Remote fixture"];
  let timestamp=List.find (fun n -> match M.string_prop n "text" with
    | Some value -> I18n.contains value (I18n.sub (I18n.t "graph/last-opened-at-label") [""])
    | None -> false) (nodes graph_rows) in
  check "Graph timestamps use the canonical muted foreground"
    (M.string_prop timestamp "foreground"=Some "hsl(var(--muted-foreground))");
  let graph_list_rows=List.filter (fun n -> n.M.kind="row" && class_has n "group") (nodes graph_rows) in
  check "Local and remote graph rows retain the reference list gap"
    (List.length graph_list_rows=2
     && List.for_all (fun n -> Hashtbl.find_opt n.M.props "margin-bottom"=Some (P.IntValue 8)) graph_list_rows);
  ignore (Lui_app.dispose graph_rows.S.app);
  for cycle = 1 to 5 do
    Signal.set (Option.get !visible) true;
    S.flush s;
    if cycle=1 then begin
      let title=List.find (fun n -> M.string_prop n "text"=Some (I18n.t "graph/all-graphs")) (nodes s)
      and section=List.find (fun n -> M.string_prop n "text"=Some (I18n.t "graph/local-graphs")) (nodes s) in
      check "Graph page titles use the reference typography"
        (M.string_prop title "font-size"=Some "var(--ls-page-title-size, 32px)"
         && M.string_prop title "line-height"=Some "1.5"
         && M.string_prop title "foreground"=Some "var(--lx-gray-12, var(--ls-title-text-color, hsl(var(--foreground))))"
         && Hashtbl.find_opt title.M.props "font-weight"=Some (P.IntValue 500)
         && Hashtbl.find_opt title.M.props "margin"=Some (P.IntValue 0));
      check "Graph section headings retain their size and bottom spacing"
        (M.string_prop section "font-size"=Some "1.125rem"
         && M.string_prop section "line-height"=Some "1.75rem"
         && Hashtbl.find_opt section.M.props "font-weight"=Some (P.IntValue 500)
         && Hashtbl.find_opt section.M.props "margin-bottom"=Some (P.IntValue 16))
    end;
    Signal.set (Option.get !visible) false;
    S.flush s;
    check (Printf.sprintf "unmounted graph views release subscriptions (%d)" cycle)
      (publish_work () = baseline)
  done;
  ignore (Lui_app.dispose s.S.app);
  (* Logged-out graph refreshes resolve on the next web microtask. Let
     them finish against their original state before restoring globals. *)
  ignore (Js.Promise.then_ (fun () ->
      Graphs_ops.on_repos_changed := repos_changed_before;
      builder_property_values_check (fun () ->
      async_selection_check (fun () -> reference_facet_check (fun () -> filter_value_check (fun () ->
        linked_embed_hydration_check (fun () -> filter_reference_titles_check (fun () -> filter_edit_check (fun () -> filter_operator_check (fun () -> page_name_filter_check (fun () -> filter_input_check ();filter_row_visibility_check ();filter_scope_check ();config_boot_check (fun () -> config_save_check (fun () -> custom_date_check (fun () -> property_date_check (fun () -> type_choice_check (fun () -> Runtime.app_flush := previous_flush;finish ()))))))))))))));
      Js.Promise.resolve ()) (Js.Promise.resolve ()))))

let popup_press (ev : Ui_services.ev) =
  let state_before = Editor_state.read () in
  Editor_state.set (fun v -> { v with editing = Some
      (Editor_state.mk_editing ~uuid:"b1" ~buffer:"text"
         ~scope:"main" ~base:"text" ()) });
  let popup : Editor_commands.popup =
    { kind = Editor_commands.Link_form { image = false; url = ""; label = "" }; configured = None; uuid = "b1"; from = 0
    ; cy = 2026; cm = 10; cd = 9; hour = 0; tmin = 0; session = ref (); anchor = None
    ; menu = None; rpt = None } in
  Editor_commands.active := Some popup;
  Editor_keys.on_mousedown ev;
  check "pressing inside the editor popup keeps it open"
    (!Editor_commands.active <> None);
  check "pressing inside the editor popup does not schedule a blur commit"
    (!Editor_actions.pending_blur_uuid = None);
  Editor_actions.clear_pending_blur ();
  Editor_commands.active := None;
  Runtime.editor_popup_open := false;
  Editor_state.set (fun _ -> state_before)

let source_blocks () =
  List.iter
    (fun (source, edited, expected) ->
       match Render.src_block_with_save source with
       | Some (_, _, save_source, _) ->
           eqs "edited raw source blocks preserve their fences" expected
             (save_source edited)
       | None -> check "source block fixture did not parse" false)
    [ ( "```calc\n1+1\n```", "1+1\n2+3",
        "```calc\n1+1\n2+3\n```" );
      ( "#+begin_src calc\n1+1\n#+end_src", "1+1\n2+3",
        "#+begin_src calc\n1+1\n2+3\n#+end_src" );
      ( "```calc\n1+1\n```", "1+1\n",
        "```calc\n1+1\n\n```" );
      ( "```calc\n1+1\n", "1+1\n",
        "```calc\n1+1\n" );
      ( "```calc\n1+1\n````", "1+1\n2+3",
        "```calc\n1+1\n2+3\n````" );
      ( "```calc\n1+1\n  ```", "1+1\n2+3",
        "```calc\n1+1\n2+3\n  ```" );
      ( "```calc\n1+1\n  ``` trailing", "1+1\n2+3",
        "```calc\n1+1\n2+3\n  ``` trailing" ) ];
  List.iter
    (fun newline ->
      let source = "```calc" ^ newline ^ "```" in
      match Render.src_block_with_save source with
      | Some (_, "", save_source, _) ->
          let saved = save_source "\t" in
          eqs "whitespace-only code stays on its own line"
            ("```calc" ^ newline ^ "\t" ^ newline ^ "```") saved;
          check "a whitespace-only code edit survives reloading the fence"
            (Render.src_block saved = Some ("calc", "\t"))
      | _ -> check "empty source fence fixture did not parse" false)
    ["\n"; "\r\n"];
  let _, tags, hash =
    Title_refs.scan_title "#+begin_src calc\n1+1\n#+end_src"
  in
  check "Org source fences are not saved as tags" (tags = [] && hash = []);
  let refs, tags, hash = Title_refs.scan_title "```calc\n[[Page]] #tag\n```" in
  check "Markdown source contents are not saved as references"
    (refs = [] && tags = [] && hash = []);
  let refs, tags, hash =
    Title_refs.scan_title "```inline` [[Page]] #tag\n```"
  in
  check "Line-leading triple backticks follow mldoc fence semantics"
    (refs = [] && tags = [] && hash = []);
  (match Render.src_block_with_save "```calc\nuse ```" with
   | Some (_, body, _, _) ->
       eqs "inline trailing backticks are preserved" "use ```" body
   | None -> check "inline trailing backtick fixture did not parse" false);
  (match Render.src_block_with_save "```calc\n1+1\n```\nafter" with
   | Some (_, body, _, trailing) ->
       check "content after a closing fence remains visible"
         (body = "1+1" && trailing = "after")
   | None -> check "closed fence with trailing content did not parse" false);
  let refs, tags, hash =
    Title_refs.scan_title "````calc\n[[Inside]]\n```\n[[Outside]]"
  in
  check "Longer opening fences still close on a three-backtick fence line"
    (refs = [ "Outside" ] && tags = [] && hash = []);
  let refs, tags, hash =
    Title_refs.scan_title "```calc\n[[Inside]]\n  ```\n[[Outside]]"
  in
  check "Indented closing fences end source scanning"
    (refs = [ "Outside" ] && tags = [] && hash = []);
  let refs, tags, hash =
    Title_refs.scan_title
      "```calc\n[[Inside]]\n  ``` [[Page]] #tag\n[[Outside]]"
  in
  check "Closing fence trailing text is not scanned as prose"
    (refs = [ "Outside" ] && tags = [] && hash = []);
  let resolved =
    [ { Title_refs.name = "Page"; uuid = "page-uuid"; is_tag = false;
        is_hash = false; fresh = false; entity = Wire.Nil } ]
  in
  eqs "source fences do not rewrite code links"
    "[[page-uuid]]\n```calc\n[[Page]]\n```"
    (Title_refs.rewrite_title "[[Page]]\n```calc\n[[Page]]\n```" resolved)

let dates () =
  for month = 1 to 12 do
    let source = Printf.sprintf "2026-%02d-15T12:34:56" month in
    match Properties_value.parse_ms source with
    | None -> check ("property datetime parses " ^ source) false
    | Some ms ->
        let f = Ui_services.time_local_fields ms in
        check ("property datetime preserves local fields " ^ source)
          (f.year = 2026 && f.month = month && f.day = 15
           && f.hours = 12 && f.minutes = 34 && f.seconds = 56)
  done

let dialogs () =
  let previous = Dialogs_state.value () in
  (* This stack-shape fixture is not an overlay-focus restoration test:
     retire any captures left by earlier view scenarios before close-all. *)
  Dialogs_state.focus_returns := [];
  Dialogs_state.close_all ();
  check "close-all clears named dialogs without a pending request"
    ((Dialogs_state.value ()).dialogs = []);
  Dialogs_state.open_ "layer-parent";
  Dialogs_state.ask ~title:"Confirm" ~desc:"Question" ~destructive:false ~on_confirm:(fun () -> ()) ();
  Dialogs_state.open_ "layer-child";
  Dialogs_state.close_top ();
  check "closing the newest named dialog preserves its older confirmation"
    ((Dialogs_state.value ()).dialogs = [ "layer-parent" ]
     && Option.is_some (Dialogs_state.value ()).confirm);
  Dialogs_state.close_top ();
  check "the next dismissal closes the confirmation only"
    ((Dialogs_state.value ()).dialogs = [ "layer-parent" ]
     && (Dialogs_state.value ()).confirm = None);
  Dialogs_state.open_ "layer-child";
  Dialogs_state.close_all ();
  check "close-all clears every named layer"
    ((Dialogs_state.value ()).dialogs = []);
  let rejected = ref 0 in
  Dialogs_state.open_ui_request
    { ur_id = "parity-request"; ur_reason = "test";
      ur_reject = (fun () -> incr rejected) };
  Dialogs_state.close_all ();
  eqi "close-all rejects the blocking request once" 1 !rejected;
  check "close-all clears the blocking request" ((Dialogs_state.value ()).ui_request = None);
  let previous_editing = Editor_state.editing () in
  let previous_returns = !Dialogs_state.focus_returns in
  let dialog_editing =
    Editor_state.mk_editing ~caret:2 ~uuid:"dialog-editing" ~buffer:"dialog text"
      ~scope:"main" ~base:"dialog text" ()
  in
  Editor_state.set (fun st -> { st with Editor_state.editing = Some dialog_editing });
  Dialogs_state.open_ "layer-capture";
  check "opening a dialog captures the logical editing session for restoration"
    (match List.assoc_opt (Dialogs_state.Named "layer-capture") !Dialogs_state.focus_returns with
     | Some { Dialogs_state.return_editing = Some captured; _ } ->
         captured.Editor_state.uuid = "dialog-editing"
     | _ -> false);
  let previous_exited = Editor_state.exited_editing () in
  Editor_state.set (fun st ->
      { st with Editor_state.editing = None; Editor_state.selected = Editor_state.String_set.empty });
  let previous_editor = Editor_state.read () in
  Editor_state.note_exited_editing dialog_editing;
  Dialogs_state.open_ "layer-capture-exited";
  check "opening a dialog captures an editor blur-committed by its trigger"
    (match List.assoc_opt (Dialogs_state.Named "layer-capture-exited") !Dialogs_state.focus_returns with
     | Some { Dialogs_state.return_editing = Some captured; _ } ->
         captured.Editor_state.uuid = "dialog-editing"
     | _ -> false);
  let selected_blocks = Editor_state.String_set.of_list [ "selection-gamma"; "selection-beta" ] in
  Editor_state.set (fun st ->
      { st with
        Editor_state.editing = None
      ; selected = selected_blocks
      ; selection_scope = "main"
      ; selected_footer = None
      ; anchor = Some "selection-gamma"
      ; action_bar = true
      });
  Dialogs_state.open_ "layer-selection-restore";
  check "opening a dialog captures the logical block selection for restoration"
    (match List.assoc_opt (Dialogs_state.Named "layer-selection-restore") !Dialogs_state.focus_returns with
     | Some { Dialogs_state.return_selection = Some captured; _ } ->
         Editor_state.String_set.equal captured.Editor_state.snapshot_selected selected_blocks
         && captured.Editor_state.snapshot_scope = "main"
         && captured.Editor_state.snapshot_anchor = Some "selection-gamma"
         && captured.Editor_state.snapshot_action_bar
     | _ -> false);
  (* Quick add replaces that selection with its own editing scope while it is
     open. Clicking its close control blur-commits that editor before the
     dialog layer itself closes. *)
  Editor_state.set (fun st ->
      { st with
        Editor_state.editing = None
      ; selected = Editor_state.String_set.empty
      ; selection_scope = "quick-add"
      ; selected_footer = None
      ; anchor = None
      ; action_bar = false
      });
  let window : Js.Json.t = Stub_dom.get_field Stub_dom.global "window" in
  let previous_timeout : Js.Json.t = Stub_dom.get_field window "setTimeout" in
  let timers = Queue.create () in
  Stub_dom.set_field window "setTimeout" (fun callback _ms ->
      Queue.add callback timers; Queue.length timers);
  Fun.protect
    ~finally:(fun () -> Stub_dom.set_field window "setTimeout" previous_timeout)
    (fun () ->
      Dialogs_state.close_named "layer-selection-restore";
      while not (Queue.is_empty timers) do Queue.take timers () done);
  let restored = Editor_state.selection_state () in
  check "closing a dialog restores the prior logical block selection"
    (Editor_state.String_set.equal restored.Editor_state.selected selected_blocks
     && restored.Editor_state.selection_scope = "main"
     && restored.Editor_state.selected_footer = None
     && restored.Editor_state.anchor = Some "selection-gamma"
     && restored.Editor_state.action_bar);
  (* Browser Back can close the layer and navigate away in one gesture:
     the logical selection captured on the origin page must not be
     restored onto the new route, where normal-mode selection shortcuts
     would mutate off-screen blocks. *)
  Editor_state.set (fun st ->
      { st with
        Editor_state.editing = None
      ; selected = selected_blocks
      ; selection_scope = "main"
      ; selected_footer = None
      ; anchor = Some "selection-gamma"
      ; action_bar = true
      });
  let previous_read_model = !Runtime.read_model in
  Fun.protect
    ~finally:(fun () -> Runtime.read_model := previous_read_model)
    (fun () ->
      Dialogs_state.open_ "layer-selection-navigated";
      (* Quick add displaces that selection, then navigating away clears
         it before the close gesture reaches the layer. *)
      Editor_state.set (fun st ->
          { st with
            Editor_state.editing = None
          ; selected = Editor_state.String_set.empty
          ; selection_scope = "quick-add"
          ; selected_footer = None
          ; anchor = None
          ; action_bar = false
          });
      Runtime.read_model :=
        (fun () -> { Model.initial with Model.route = Model.All_graphs });
      Stub_dom.set_field window "setTimeout" (fun callback _ms ->
          Queue.add callback timers; Queue.length timers);
      Fun.protect
        ~finally:(fun () -> Stub_dom.set_field window "setTimeout" previous_timeout)
        (fun () ->
          Dialogs_state.close_named "layer-selection-navigated";
          while not (Queue.is_empty timers) do Queue.take timers () done);
      let after_navigation = Editor_state.selection_state () in
      check "closing a dialog after navigating away does not restore the prior selection"
        (Editor_state.String_set.is_empty after_navigation.Editor_state.selected
         && after_navigation.Editor_state.selection_scope = "quick-add"
         && after_navigation.Editor_state.anchor = None));
  Editor_state.set (fun _ -> previous_editor);
  (match previous_exited with
   | Some exited -> Editor_state.note_exited_editing exited
   | None -> Editor_state.clear_exited_editing ());
  Dialogs_state.focus_returns := previous_returns;
  Dialogs_state.set (fun _ -> previous);
  Editor_state.set (fun st -> { st with Editor_state.editing = previous_editing });
  List.iter (fun name -> check ("dialog event recognizes " ^ name) (Dialogs_state.known name))
    [ "sync-server"; "publish-server"; "rtc-collaborators"; "quick-add" ];
  Dialogs_state.set (fun _ -> previous)
