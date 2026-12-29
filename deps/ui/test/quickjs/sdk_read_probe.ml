open Plugin_protocol

let check name value = if not value then failwith name
let repo = "logseq_db_quickjs_sdk_probe"
let uuid = "00000000-0000-0000-0000-000000000099"
let first_uuid = "00000000-0000-0000-0000-000000000100"
let last_uuid = "00000000-0000-0000-0000-000000000101"
let model = ref Model.initial

let spin ready =
  let deadline = Unix.gettimeofday () +. 20. in
  let rec loop () =
    Host.drain ();
    if not (ready ()) then begin
      if Unix.gettimeofday () > deadline then failwith "probe deadline";
      Thread.delay 0.001;
      loop ()
    end
  in
  loop ()

let promise task =
  spin (fun () -> match task.Js.Promise.state with Js.Promise.Pending -> false | _ -> true);
  match task.Js.Promise.state with
  | Js.Promise.Resolved value -> value
  | Js.Promise.Rejected error -> raise error
  | Js.Promise.Pending -> assert false

let task pending =
  let result = ref None in
  let observer = Ui_task.bind pending (fun value -> result := Some (Ok value); Ui_task.resolve ()) in
  ignore (Ui_task.catch observer (fun error -> result := Some (Error error); Ui_task.resolve ()));
  spin (fun () -> Option.is_some !result);
  match !result with Some (Ok value) -> value | Some (Error error) -> raise error | None -> assert false

let success = function
  | Ok value -> value
  | Error error -> failwith (error_name error)

let source path =
  let channel = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in channel)
    (fun () -> really_input_string channel (in_channel_length channel))

let cleanup () =
  List.iter (fun (pid, _) ->
    try match Unix.waitpid [Unix.WNOHANG] pid with
    | 0, _ -> Unix.kill pid Sys.sigterm; ignore (Unix.waitpid [] pid)
    | _ -> ()
    with Unix.Unix_error (Unix.ECHILD, _, _) -> ()) (Daemon_client.read_server_list ())

let check_shortcuts invoke =
  check "owned profile home" (Daemon_client.home () = Sys.getenv "LOGSEQ_ROOT_DIR");
  let write path text = Out_channel.with_open_bin path (fun out -> output_string out text) in
  Runtime.app_send := (fun _ -> true);
  model := { Model.initial with repo = Some repo };
  Native_shortcuts.install ();
  ignore (Global_files.config ());
  let global = Global_files.path "config.edn" in
  let graph_text () =
    match invoke "thread-api/get-file-content" [Wire.String repo; Wire.String Sdk_config.config_path] with
    | Wire.String text -> text
    | _ -> failwith "missing graph config" in
  let reload () =
    ignore (promise (Sdk_config.read_config repo));
    Keymap_data.reload_shortcuts () in
  let left = "ui/toggle-left-sidebar" and right = "ui/toggle-wide-mode" in
  let shortcut = "ctrl+shift+f10" and local = "ctrl+shift+f11" in
  let global_before = {|{:shortcuts {:ui/toggle-left-sidebar "ctrl+shift+f10"}}|} in
  let graph_before = {|{:shortcuts {:ui/toggle-left-sidebar "ctrl+shift+f11"}}|} in
  write global global_before;
  promise (Sdk_config.write_config repo (Edn.parse_exact graph_before));
  reload ();
  check "graph overrides the global shortcut" (Keymap_data.bindings left = [local]);
  check "the recorder asks for confirmation before replacing a hidden global binding"
    (List.exists (fun (row : Keymap_data.row) -> Keymap_data.command_id row.title = left)
       (Keymap_data.binding_conflicts right shortcut).exact);
  let save submit =
    let saved = ref None in
    submit (fun value -> saved := Some value);
    spin (fun () -> Option.is_some !saved);
    Option.get !saved in
  let snapshot = save (fun on_saved -> Keymap_data.reassign_binding ~on_saved right shortcut) in
  reload ();
  check "graph keeps its own binding" (Keymap_data.bindings left = [local]);
  check "graph saves the reassignment" (Keymap_data.already_bound right shortcut);
  model := { Model.initial with repo = Some "logseq_db_Second" };
  Keymap_data.reload_shortcuts ();
  check "global reassignment clears a conflict hidden by the first graph"
    (Keymap_data.already_bound right shortcut && not (Keymap_data.already_bound left shortcut));
  model := { Model.initial with repo = Some repo };
  reload ();
  ignore (save (fun on_saved -> Keymap_data.undo_shortcuts ~on_saved snapshot));
  check "undo restores both scopes"
    (Edn.parse_exact (source global) = Edn.parse_exact global_before &&
     Edn.parse_exact (graph_text ()) = Edn.parse_exact graph_before);
  let with_default = {|{:shortcuts {:ui/toggle-left-sidebar ["t l" "ctrl+shift+f11"]}}|} in
  promise (Sdk_config.write_config repo (Edn.parse_exact with_default));
  reload ();
  let removed = save (fun on_saved -> Keymap_data.remove_binding ~on_saved left local) in
  reload ();
  check "removing the extra graph shortcut keeps the default despite a custom global binding"
    (Keymap_data.bindings left = ["t l"] && source global = global_before);
  ignore (save (fun on_saved -> Keymap_data.undo_shortcuts ~on_saved removed));
  check "undo restores the extra graph shortcut" (Keymap_data.bindings left = ["t l"; local]);
  promise (Sdk_config.write_config repo (Edn.parse_exact graph_before));
  reload ();
  let completed = ref 0 in
  let last = ref None in
  let on_saved snapshot = last := Some snapshot; incr completed in
  Keymap_data.reassign_binding ~on_saved left "ctrl+shift+f8";
  Keymap_data.reassign_binding ~on_saved left "ctrl+shift+f9";
  spin (fun () -> !completed = 2);
  reload ();
  check "successive graph edits retain the local binding"
    (Keymap_data.bindings left = [local; "ctrl+shift+f8"; "ctrl+shift+f9"]);
  model := Model.initial;
  Keymap_data.reload_shortcuts ();
  check "the graph-only binding stays out of global config"
    (Keymap_data.bindings left = [shortcut; "ctrl+shift+f8"; "ctrl+shift+f9"]);
  model := { Model.initial with repo = Some repo };
  reload ();
  let expected = Keymap_data.revision () in
  let graph_saved = graph_text () in
  write global global_before;
  Keymap_data.reload_shortcuts ();
  check "the graph masks a concurrent global change" (Keymap_data.revision () = expected);
  Keymap_data.undo_shortcuts ~on_saved ~expected (Option.get !last);
  check "stale undo preserves the other window's change and the current graph"
    (graph_text () = graph_saved && !completed = 2 && source global = global_before);
  let worker = Option.get !Runtime.worker in
  let reject_write concurrent_edit =
    let rejected = ref false in
    let invoke_fn name args =
      if name <> "thread-api/transact" then worker.invoke_fn name args
      else begin
        concurrent_edit ();
        rejected := true;
        Js.Promise.reject (Failure "rejected graph write")
      end in
    Fun.protect ~finally:(fun () -> Runtime.worker := Some worker) (fun () ->
      Runtime.worker := Some {worker with invoke_fn};
      Keymap_data.reassign_binding ~on_saved right "ctrl+shift+f12";
      spin (fun () -> !rejected)) in
  let empty = ";; retain layout\n{}\n" in
  write global empty;
  reject_write (fun () -> ());
  check "a rejected graph transaction restores the original global file"
    (source global = empty && !completed = 2 && graph_text () = graph_saved);
  let concurrent = {|{:shortcuts {:ui/toggle-wide-mode "ctrl+shift+f5"}}|} in
  reject_write (fun () -> write global concurrent);
  check "rollback preserves a newer global shortcut from another window"
    (source global = concurrent && !completed = 2 && graph_text () = graph_saved);
  let now = Wire.Date_ms (Int64.of_float (Js.Date.now ())) in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [
    Wire.Map [Wire.kw "block/uuid", Wire.Uuid (Ui_services.env_random_uuid ());
              Wire.kw "file/path", Wire.String Sdk_config.config_path;
              Wire.kw "file/content", Wire.String "{";
              Wire.kw "file/created-at", now; Wire.kw "file/last-modified-at", now]];
    Wire.Map []; Wire.Nil]);
  reload ();
  Keymap_data.reassign_binding ~on_saved right "ctrl+shift+f12";
  spin (fun () -> !completed = 3);
  reload ();
  let parseable text = try ignore (Edn.parse_exact text); true with _ -> false in
  let paths = invoke "thread-api/q" [Wire.String repo; Wire.Array [
    Wire.String "[:find ?path :where [?file :file/path ?path]]"]] in
  let backups = Wire.elems paths |> List.filter_map (fun row ->
    match Wire.elems row with
    | [Wire.String path] when String.starts_with ~prefix:"logseq/config.edn.bak-" path ->
        Some (invoke "thread-api/get-file-content" [Wire.String repo; Wire.String path])
    | _ -> None) in
  check "config repair keeps the original source in a graph backup" (backups = [Wire.String "{"]);
  let global_after = source global in
  check "a malformed graph config is repaired before saving a later edit"
    (parseable (graph_text ()) && Keymap_data.already_bound right "ctrl+shift+f12"
     && parseable global_after
     && Str_util.contains global_after "ctrl+shift+f5"
     && Str_util.contains global_after "ctrl+shift+f12");
  model := Model.initial;
  write global empty;
  Ui_services.storage_set "ls-shortcuts" {|{:ui/toggle-left-sidebar ["f9"]}|};
  ignore (save (fun on_saved -> Keymap_data.reassign_binding ~on_saved right shortcut));
  Keymap_data.reload_shortcuts ();
  check "saving a global shortcut does not import legacy UI bindings"
    (Keymap_data.already_bound right shortcut &&
     not (Str_util.contains (source global) left))

let check_registry () =
  check "owned profile home" (Daemon_client.home () = Sys.getenv "LOGSEQ_ROOT_DIR");
  Runtime.app_send := (fun _ -> true);
  Graph_registry.install ();
  ignore (Global_files.config ());
  Out_channel.with_open_bin (Graph_registry.path ()) (fun _ -> ());
  Graph_registry.remember repo uuid uuid;
  check "register into empty Electron registry" (Graphs_meta.repo_of_uuid uuid = Some repo);
  let other = "logseq_db_Other" in
  Graph_registry.remember other first_uuid first_uuid;
  Graph_registry.register ~uuid repo;
  Graphs_meta.drop repo;
  ignore (promise (Runtime.invoke1 "thread-api/get-graph-uuid" (Wire.String repo)));
  check "a pending registration cannot undo a drop" (Graphs_meta.repo_of_uuid uuid = None);
  Graph_registry.remember repo uuid uuid;
  Graphs_meta.remember_uuid repo uuid;
  promise (Graphs_ops.delete_graph repo);
  check "deletion clears both lookup directions but preserves other graphs"
    (Graphs_meta.uuid_of repo = None && Graphs_meta.repo_of_uuid uuid = None &&
     Graphs_meta.repo_of_uuid first_uuid = Some other)

let check_flashcards invoke =
  model := { Model.initial with repo = Some repo };
  let card = "00000000-0000-0000-0000-000000000500" in
  let now = Int64.of_float (Ui_services.time_now ()) in
  let ref_page = Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid] in
  let block = Wire.Map [
    Wire.kw "block/uuid", Wire.Uuid card;
    Wire.kw "block/title", Wire.String "Capital of {{cloze Japan}}";
    Wire.kw "block/tags", Wire.Set [Wire.kw "logseq.class/Card"];
    Wire.kw "block/created-at", Wire.Int64 now;
    Wire.kw "block/updated-at", Wire.Int64 now;
    Wire.kw "block/order", Wire.String "a5";
    Wire.kw "block/page", ref_page; Wire.kw "block/parent", ref_page] in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [block]; Wire.Nil; Wire.Nil]);
  let due () = invoke "thread-api/get-fsrs-due-card-block-ids"
    [Wire.String repo; Wire.String "global"; Wire.Keyword "count"] |> Wire.as_int in
  check "one due card" (due () = Some 1);
  let st = Cards_state.create (Signal.scheduler ()) in
  Cards_state.start_all_cards st;
  spin (fun () -> Runtime.signal_get st.status = Failed || Runtime.signal_get st.due_labels <> []);
  check "card loaded" (Runtime.signal_get st.status = Ready);
  Cards_state.advance_phase st;
  check "reveal cloze" (Runtime.signal_get st.phase = "show-cloze");
  Cards_state.advance_phase st;
  check "reveal answer" (Runtime.signal_get st.phase = "show-answer");
  Cards_state.rate st "good";
  Cards_state.rate st "again";
  spin (fun () -> not (Runtime.signal_get st.grading));
  check "advance once" (Runtime.signal_get st.pos = 1);
  check "no due cards" (due () = Some 0);
  let props = invoke "thread-api/pull" [Wire.String repo;
    Wire.String "[:logseq.property.fsrs/state :logseq.property.fsrs/due]";
    Wire.Array [Wire.kw "block/uuid"; Wire.Uuid card]] in
  let state = Option.get (Wire.get props "logseq.property.fsrs/state") in
  check "last rating" (Wire.get state "logseq/last-rating" = Some (Wire.Keyword "good"));
  check "grade persisted" (Wire.map_get_int state "reps" = Some 1);
  check "due persisted" (Wire.get props "logseq.property.fsrs/due" = Wire.get state "due");
  Cards_state.start_all_cards st;
  spin (fun () -> Runtime.signal_get st.status = Ready);
  check "reviewed deck is not empty"
    (Runtime.signal_get st.has_cards && Runtime.signal_get st.cards = [||]);
  Cards_state.practice_again st;
  spin (fun () -> Runtime.signal_get st.status = Ready);
  check "practice loads the entire deck on demand"
    (Array.length (Runtime.signal_get st.cards) = 1 && Runtime.signal_get st.pos = 0);
  Cards_state.close st;
  model := Model.initial;
  print_endline "PASS Melange Flashcards review and graph write"

(* Used by the native workspace performance fixture inside a fresh profile. *)
let seed_workspace invoke =
  let repo = Wire.String "logseq_db_Demo" in
  let transact rows = ignore (invoke "thread-api/transact"
    [repo; Wire.Array rows; Wire.Nil; Wire.Nil]) in
  ignore (invoke "thread-api/create-or-open-db" [repo; Wire.Map [Wire.kw "config", Wire.String "{:feature/enable-git-auto-commit? false}"]]);
  let page = Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid] in
  transact [Wire.Map [
    Wire.kw "block/name", Wire.String "workspace fixture";
    Wire.kw "block/title", Wire.String "Workspace Fixture";
    Wire.kw "block/uuid", Wire.Uuid uuid;
    Wire.kw "block/created-at", Wire.Int 1;
    Wire.kw "block/updated-at", Wire.Int 1;
    Wire.kw "block/tags", Wire.Set [Wire.kw "logseq.class/Page"]]];
  for batch = 0 to 9 do
    transact (List.init 200 (fun i ->
      let n = 200 * batch + i in
      Wire.Map [
        Wire.kw "block/uuid", Wire.Uuid (Printf.sprintf "00000000-0000-4000-8000-%012d" n);
        Wire.kw "block/title", Wire.String (Printf.sprintf "Long page row %04d {{cloze example}}" n);
        Wire.kw "block/created-at", Wire.Int 1; Wire.kw "block/updated-at", Wire.Int 1;
        Wire.kw "block/tags", Wire.Set [Wire.kw "logseq.class/Card"];
        Wire.kw "block/order", Wire.String (Printf.sprintf "a0%04d1" n);
        Wire.kw "block/parent", page; Wire.kw "block/page", page]))
  done;
  let due opts =
    invoke "thread-api/get-fsrs-due-card-block-ids" (repo :: Wire.String "global" :: opts) in
  check "seeded 2000 cards" (List.length (Wire.elems (due [])) = 2000);
  check "count the same cards" (Wire.as_int (due [Wire.kw "count"]) = Some 2000)

let with_worker action =
  let root = Sys.getenv "LOGSEQ_ROOT_DIR" in
  check "probe requires an owned root"
    (Sys.file_exists (Filename.concat root ".quickjs-sdk-probe"));
  let owner = Thread.id (Thread.self ()) in
  let assert_owner () = check "owner thread" (Thread.id (Thread.self ()) = owner) in
  Platform.install_ui_services ~paints_caret:true ~assert_owner ~request_flush:(fun () -> ())
    ~dom:Ui_dom_native.ops ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  Runtime.read_model := (fun () -> !model);
  let worker = Worker_client.create () in
  Runtime.worker := Some worker;
  let invoke name args = promise (Worker_client.invoke worker name args) in
  action invoke

let run path invoke =
  ignore (invoke "thread-api/create-or-open-db" [
    Wire.String repo;
    Wire.Map [Wire.kw "config", Wire.String "{:feature/enable-git-auto-commit? false}"]]);
  let page = Wire.Map [
    Wire.kw "block/name", Wire.String "quickjs sdk probe";
    Wire.kw "block/title", Wire.String "quickjs sdk probe";
    Wire.kw "block/uuid", Wire.Uuid uuid;
    Wire.kw "block/created-at", Wire.Int 1;
    Wire.kw "block/updated-at", Wire.Int 1;
    Wire.kw "block/tags", Wire.Set [Wire.kw "logseq.class/Page"];
  ] in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [page]; Wire.Nil; Wire.Nil]);
  let block ?(page_uuid = uuid) block_uuid parent order title = Wire.Map [
    Wire.kw "block/uuid", Wire.Uuid block_uuid;
    Wire.kw "block/title", Wire.String title;
    Wire.kw "block/order", Wire.String order;
    Wire.kw "block/created-at", Wire.Int 1;
    Wire.kw "block/updated-at", Wire.Int 1;
    Wire.kw "block/parent", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid parent];
    Wire.kw "block/page", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid page_uuid]] in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [
    block first_uuid uuid "a0" "first";
    block last_uuid uuid "a1" "last";
    block "00000000-0000-0000-0000-000000000102" first_uuid "a0" "nested";
    block "00000000-0000-0000-0000-000000000108" "00000000-0000-0000-0000-000000000102" "a0" "deeper"];
    Wire.Nil; Wire.Nil]);
  let today = Dates.today () in
  let page_row ?(kind = "logseq.class/Page") page_uuid title extra = Wire.Map ([
    Wire.kw "block/uuid", Wire.Uuid page_uuid;
    Wire.kw "block/name", Wire.String (String.lowercase_ascii title);
    Wire.kw "block/title", Wire.String title;
    Wire.kw "block/created-at", Wire.Int 1;
    Wire.kw "block/updated-at", Wire.Int 1;
    Wire.kw "block/tags", Wire.Set [Wire.kw kind]] @ extra) in
  let today_page_wire =
    page_row "00000000-0000-0000-0000-000000000120" today
      [Wire.kw "block/journal-day", Wire.Int (Dates.today_journal_day ())]
  in
  let today_page_model =
    match Decode.page_of_summary today_page_wire with
    | Some page -> page
    | None -> failwith "today page model"
  in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [
    today_page_wire;
    page_row "00000000-0000-0000-0000-000000000111" "Hidden SDK page"
      [Wire.kw "logseq.property/hide?", Wire.Bool true];
    block ~page_uuid:"00000000-0000-0000-0000-000000000111" "00000000-0000-0000-0000-000000000112"
      "00000000-0000-0000-0000-000000000111" "a0" (String.make 32769 'x');
    block ~page_uuid:"00000000-0000-0000-0000-000000000120" "00000000-0000-0000-0000-000000000121"
      "00000000-0000-0000-0000-000000000120" "a0" "journal home block"];
    Wire.Nil; Wire.Nil]);
  let score = Wire.kw "plugin.property.sdk-probe/score" in
  let op name args = Wire.Array [Wire.kw name; Wire.Array args] in
  ignore (invoke "thread-api/apply-outliner-ops" [Wire.String repo; Wire.Array [
    op "upsert-property" [score; Wire.Map [
      Wire.kw "logseq.property/type", Wire.kw "number";
      Wire.kw "db/cardinality", Wire.kw "db.cardinality/many"]; Wire.Map []];
    op "set-block-property" [Wire.Uuid first_uuid; score; Wire.Int 7];
    op "set-block-property" [Wire.Uuid first_uuid; score; Wire.Int 9];
    op "set-block-property" [Wire.Uuid uuid; score; Wire.Int 11];
    op "set-block-property" [Wire.Uuid "00000000-0000-0000-0000-000000000112";
      score; Wire.Int 13];
    op "upsert-property" [Wire.kw "plugin.property.sdk-probe/checked"; Wire.Map [
      Wire.kw "logseq.property/type", Wire.kw "checkbox";
      Wire.kw "logseq.property/scalar-default-value", Wire.Bool true]; Wire.Map []];
    op "set-block-property" [Wire.Uuid last_uuid;
      Wire.kw "plugin.property.sdk-probe/checked"; Wire.Bool false]]; Wire.Map []]);
  let class_uuid = "00000000-0000-0000-0000-000000000114" in
  let member block_uuid = Wire.Map [Wire.kw "block/uuid", Wire.Uuid block_uuid;
    Wire.kw "block/tags", Wire.Set [Wire.Array [Wire.kw "block/uuid"; Wire.Uuid class_uuid]]] in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [
    page_row ~kind:"logseq.class/Tag" class_uuid "SDK probe checklist"
      [Wire.kw "logseq.property.class/properties", Wire.Set [Wire.kw "plugin.property.sdk-probe/checked"]];
    member uuid; member first_uuid; member last_uuid]; Wire.Nil; Wire.Nil]);
  let page = match Decode.page_of_summary page with Some page -> page | None -> failwith "page" in
  let source_page = "00000000-0000-0000-0000-000000000103" in
  let reference source_page suffix order = match block
      ("00000000-0000-0000-0000-000000000" ^ suffix) source_page order "[[quickjs sdk probe]]" with
    | Wire.Map fields -> Wire.Map ((Wire.kw "block/refs", Wire.Set [Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]])
        :: (Wire.kw "block/page", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid source_page])
        :: List.filter (fun (key, _) -> key <> Wire.kw "block/page") fields)
    | _ -> assert false in
  let source_page_map uuid title = Wire.Map [Wire.kw "block/uuid", Wire.Uuid uuid;
    Wire.kw "block/name", Wire.String title; Wire.kw "block/title", Wire.String title;
    Wire.kw "block/tags", Wire.Set [Wire.kw "logseq.class/Page"];
    Wire.kw "block/created-at", Wire.Int 1; Wire.kw "block/updated-at", Wire.Int 1] in
  let other_page = "00000000-0000-0000-0000-000000000106" in
  let unmatched_outline suffix order =
    block ~page_uuid:source_page ("00000000-0000-0000-0000-000000000" ^ suffix)
      "00000000-0000-0000-0000-000000000104" order (String.make 24000 'x') in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [
    source_page_map source_page "quickjs source page";
    source_page_map other_page "quickjs other source page";
    reference source_page "104" "a0"; reference other_page "107" "a0";
    reference source_page "105" "a1";
    unmatched_outline "130" "a0"; unmatched_outline "131" "a1";
    unmatched_outline "132" "a2"]; Wire.Nil; Wire.Nil]);
  let property = Wire.kw "plugin.property.sdk-probe/tree-score" in
  ignore (invoke "thread-api/apply-outliner-ops" [Wire.String repo; Wire.Array [
    Wire.Array [Wire.kw "upsert-property"; Wire.Array [property;
      Wire.Map [Wire.kw "logseq.property/type", Wire.kw "number"; Wire.kw "db/cardinality", Wire.kw "db.cardinality/one"];
      Wire.Map [Wire.kw "property-name", Wire.String "tree-score"]]];
    Wire.Array [Wire.kw "set-block-property"; Wire.Array [Wire.Uuid first_uuid; property; Wire.Int 7]];
    Wire.Array [Wire.kw "set-block-property"; Wire.Array [Wire.Uuid "00000000-0000-0000-0000-000000000102"; property; Wire.Int 11]];
    Wire.Array [Wire.kw "set-block-property"; Wire.Array [Wire.Uuid "00000000-0000-0000-0000-000000000108"; property; Wire.Int 13]];
    Wire.Array [Wire.kw "set-block-property"; Wire.Array [Wire.Uuid first_uuid; Wire.kw "block/collapsed?"; Wire.Bool true]]]; Wire.Map []]);
  model := { Model.initial with repo = Some repo; route = Model.Page page.Model.page_title;
    route_page = Some page };
  let scheduler = Signal.scheduler () in
  let backend = { Lui_protocol.backend_profile = Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost;
    apply_batch = (fun _ -> true) } in
  let application = Lui_runtime.create scheduler backend in
  let scope = Signal.scope "sdk-probe" in
  Editor_state.ensure (Lui_ui.context application scope);
  let editing = Editor_state.mk_editing ~uuid ~buffer:"unsaved probe text" ~scope:"main" ~base:"quickjs sdk probe" () in
  Editor_state.set_silent (fun state -> {state with editing = Some editing});
  let id = success (plugin_id "sdk-probe") in
  let source = source path in
  let grants = [Editor_read; Graph_read; Db_query] in
  for mask = 0 to 7 do
    let id = success (plugin_id ("sdk-probe-grants-" ^ string_of_int mask)) in
    let grants = List.filter_map (fun (bit, capability) ->
      if mask land bit <> 0 then Some capability else None)
      [1, Editor_read; 2, Graph_read; 4, Db_query] in
    let grants = List.rev (grants @ grants) in
    let runner = task (Plugin_host.load_read_plugin ~id ~grants ~source) |> success in
    Plugin_host.unload_read_plugin runner
  done;
  let runner = task (Plugin_host.load_read_plugin ~id ~grants ~source) |> success in
  Plugin_host.unload_read_plugin runner;
  Plugin_host.unload_read_plugin runner;
  check "graph permission" (task (Plugin_host.load_read_plugin ~id ~grants:[Editor_read] ~source) = Error Permission_denied);
  let scoped_block uuid = Decode.block_of_wire (block uuid first_uuid "a0" "Selection") in
  let selection_scope = "sdk-probe-selection" in
  let remove_source = Editor_state.register_block_source ~scope:selection_scope ~kind:Editor_state.Outliner
    (fun () -> [scoped_block last_uuid; scoped_block first_uuid]) in
  Editor_state.set_silent (fun state -> {state with editing = None; selection_scope;
    selected = Editor_state.String_set.of_list [first_uuid; last_uuid]});
  let selection_id = success (plugin_id selection_scope) in
  let runner = task (Plugin_host.load_read_plugin ~id:selection_id ~grants ~source) |> success in
  Plugin_host.unload_read_plugin runner;
  (* Command invocation selection is point-in-time context: if host chrome
     collapses the live selection before the drained invocation snapshot is
     taken, reads still see the selection captured when the command fired. *)
  let invocation_selection = Editor_actions.selected_uuids () in
  Editor_state.set_silent (fun state -> {state with selected = Editor_state.String_set.empty});
  let _, override_reads, _ =
    Plugin_read_services.capture_editor_with_selection ~id:selection_id invocation_selection
  in
  let override_selected = task (override_reads.selected_blocks ()) |> success in
  check "invocation selection survives host chrome selection collapse"
    (List.length override_selected = 2);
  Editor_state.set_silent (fun state -> {state with
    selected = Editor_state.String_set.of_list [first_uuid; last_uuid]});
  let services, reads = Plugin_read_services.capture ~id in
  let broker = Plugin_broker.create () in
  let session = Plugin_broker.open_session broker id [Editor_read; Graph_read] in
  let invocation = Plugin_broker.begin_invocation ~reads broker session services in
  let sibling = task (Plugin_broker.get_sibling_block broker session invocation
    ~direction:Next_sibling (Uuid first_uuid)) |> success in
  check "typed OCaml sibling read"
    (Option.map (fun value -> Json.get "uuid" (reply_value (Block (Some value)))) sibling
      = Some (Some (Json.String last_uuid)));
  let pending_sibling = Plugin_broker.get_sibling_block broker session invocation
    ~direction:Previous_sibling (Uuid last_uuid) in
  let pending = reads.get_block (Uuid uuid) in
  let unit_result read = Ui_task.bind read (fun result ->
    Ui_task.resolve (Result.map ignore result)) in
  let pending_batch = [
    unit_result (Plugin_broker.get_current_page_blocks_tree broker session invocation);
    unit_result (Plugin_broker.get_selected_blocks broker session invocation);
    unit_result (Plugin_broker.get_block_property broker session invocation (Uuid first_uuid)
      (success (property_ident "plugin.property.sdk-probe/score")));
    unit_result (Plugin_broker.get_page_properties broker session invocation (Page_name "quickjs sdk probe"));
    unit_result (Plugin_broker.get_today_page broker session invocation);
    unit_result (Plugin_broker.get_all_pages broker session invocation)] in
  let pending_tree = Plugin_broker.get_block_tree broker session invocation (Uuid first_uuid) in
  let pending_refs = Plugin_broker.get_page_linked_references broker session invocation (Uuid uuid) in
  (* Reads gate on graph identity only: a context-revision bump (route
     or reducer noise) must NOT invalidate in-flight graph reads —
     startup settling produces these constantly on a live device. *)
  model := {!model with context_revision = (!model).context_revision + 1};
  let not_stale result = match result with Error Stale_context -> false | _ -> true in
  check "late reply survives revision noise" (not_stale (task pending));
  check "late sibling reply survives revision noise" (not_stale (task pending_sibling));
  List.iter (fun pending ->
    check "late batch reply survives revision noise" (not_stale (task pending))) pending_batch;
  check "late tree reply survives revision noise" (not_stale (task pending_tree));
  check "late reference reply survives revision noise" (not_stale (task pending_refs));
  (* Journal Home/Journals routes carry no route_page. The plugin-facing
     current page is today's visible journal, not a stale last-route page. *)
  model := {!model with route = Model.Home; route_page = None; journals = [today_page_model]};
  let home_services, home_reads = Plugin_read_services.capture ~id in
  ignore home_services;
  let journal_home_tree = task (home_reads.current_page_blocks_tree ()) |> success in
  check "journal home route resolves current page blocks"
    (List.length journal_home_tree = 1);
  model := {!model with route = Model.Page page.Model.page_title; route_page = Some page; journals = []};

  (* Graph reload DOES invalidate: a read started before a load_gen bump
     resolves stale, and fresh reads fail immediately. *)
  let reload_pending = reads.get_block (Uuid uuid) in
  Runtime.load_gen := !Runtime.load_gen + 1;
  check "late reply after graph reload is stale" (task reload_pending = Error Stale_context);
  check "read after graph reload is stale"
    (task (reads.get_block (Uuid uuid)) = Error Stale_context);
  Runtime.load_gen := !Runtime.load_gen - 1;
  Plugin_broker.close_session broker session;
  remove_source ();
  check "read runner cannot receive command grants"
    (task (Plugin_host.load_read_plugin ~id ~grants:[Editor_command] ~source) = Error Permission_denied);
  model := Model.initial;
  Editor_state.set_silent (fun state -> {state with editing = None; selection_scope = "main";
    selected = Editor_state.String_set.empty});
  let id = success (plugin_id "sdk-probe-empty") in
  let runner = task (Plugin_host.load_read_plugin ~id ~grants ~source) |> success in
  Plugin_host.unload_read_plugin runner;
  Signal.dispose_scope scope;
  let failure_id = success (plugin_id "sdk-probe-failure") in
  let log_reader, log_writer = Unix.pipe () in
  let original_stderr = Unix.dup Unix.stderr in
  flush stderr;
  Unix.dup2 log_writer Unix.stderr;
  Unix.close log_writer;
  let failed = Fun.protect
    ~finally:(fun () -> flush stderr; Unix.dup2 original_stderr Unix.stderr; Unix.close original_stderr)
    (fun () -> task (Plugin_host.load_read_plugin ~id:failure_id ~grants:[] ~source)) in
  let log_channel = Unix.in_channel_of_descr log_reader in
  let diagnostic = Fun.protect ~finally:(fun () -> close_in log_channel)
    (fun () -> In_channel.input_all log_channel) in
  (* exact equality is wrong here: crash reporting deliberately adds a
     runtime-closed line with the error name, so the initialization
     diagnostic is now one of several lines *)
  let contains haystack needle =
    match String.split_on_char '
' haystack with
    | lines -> List.exists (fun line -> String.trim line = needle) lines in
  check "initialization diagnostics survive failure"
    (failed = Error Runtime_failure
     && contains diagnostic "[plugin:sdk-probe-failure] initialization failed");
  check_flashcards invoke;
  check_shortcuts invoke;
  check_registry ();
  print_endline "SDK/QuickJS/application/worker graph contract passed"

let () =
  if Array.length Sys.argv <> 2 then invalid_arg "sdk_read_probe <bundle.mjs>";
  let action = match Sys.argv.(1) with
    | "--seed-workspace" -> seed_workspace
    | path -> run path in
  Fun.protect ~finally:cleanup (fun () -> with_worker action)
