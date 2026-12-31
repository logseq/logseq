open Plugin_protocol

let check name value = if not value then failwith name
let success = function Ok value -> value | Error error -> failwith (error_name error)
let repo = "logseq_db_quickjs_command_probe"
let page_uuid = "00000000-0000-0000-0000-000000000098"
let uuid = "00000000-0000-0000-0000-000000000099"
let model = ref Model.initial

let spin ready =
  let deadline = Unix.gettimeofday () +. 20. in
  let rec loop () =
    Host.drain ();
    if not (ready ()) then begin
      if Unix.gettimeofday () > deadline then failwith "command probe deadline";
      Thread.delay 0.001;
      loop ()
    end in
  loop ()

let promise task =
  spin (fun () -> match task.Js.Promise.state with Js.Promise.Pending -> false | _ -> true);
  match task.Js.Promise.state with
  | Js.Promise.Resolved value -> value
  | Js.Promise.Rejected error -> raise error
  | Js.Promise.Pending -> assert false

let observe task =
  let result = ref None in
  ignore (Ui_task.catch
    (Ui_task.bind task (fun value -> result := Some (Ok value); Ui_task.resolve ()))
    (fun error -> result := Some (Error error); Ui_task.resolve ()));
  result

let await result =
  spin (fun () -> Option.is_some !result);
  match Option.get !result with Ok value -> value | Error error -> raise error
let task pending = await (observe pending)

let source path =
  let channel = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in channel)
    (fun () -> really_input_string channel (in_channel_length channel))

let cleanup () =
  List.iter (fun (pid, _) ->
    try match Unix.waitpid [Unix.WNOHANG] pid with
    | 0, _ ->
        Unix.kill pid Sys.sigterm;
        let rec reap remaining =
          match Unix.waitpid [Unix.WNOHANG] pid with
          | 0, _ when remaining > 0 -> Thread.delay 0.01; reap (remaining - 1)
          | 0, _ -> Unix.kill pid Sys.sigkill; ignore (Unix.waitpid [] pid)
          | _ -> () in
        reap 200
    | _ -> ()
    with Unix.Unix_error (Unix.ECHILD, _, _) -> ()) (Daemon_client.read_server_list ())

let run path =
  check "owned graph root" (Sys.file_exists
    (Filename.concat (Sys.getenv "LOGSEQ_ROOT_DIR") ".quickjs-sdk-probe"));
  let owner = Thread.id (Thread.self ()) in
  Platform.install_ui_services ~paints_caret:true
    ~assert_owner:(fun () -> check "owner thread" (Thread.id (Thread.self ()) = owner))
    ~request_flush:(fun () -> ()) ~dom:Ui_dom_native.ops
    ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  Runtime.read_model := (fun () -> !model);
  let worker = Worker_client.create () in
  Runtime.worker := Some worker;
  let invoke name args = promise (Worker_client.invoke worker name args) in
  ignore (invoke "thread-api/create-or-open-db" [
    Wire.String repo;
    Wire.Map [Wire.kw "config", Wire.String "{:feature/enable-git-auto-commit? false}"]]);
  let page = Wire.Map [
    Wire.kw "block/name", Wire.String "quickjs command probe";
    Wire.kw "block/title", Wire.String "quickjs command probe";
    Wire.kw "block/uuid", Wire.Uuid page_uuid;
    Wire.kw "block/created-at", Wire.Int 1;
    Wire.kw "block/updated-at", Wire.Int 1;
    Wire.kw "block/tags", Wire.Set [Wire.kw "logseq.class/Page"]] in
  let block = Wire.Map [
    Wire.kw "block/uuid", Wire.Uuid uuid;
    Wire.kw "block/title", Wire.String "seed";
    Wire.kw "block/order", Wire.String "a0";
    Wire.kw "block/created-at", Wire.Int 1;
    Wire.kw "block/updated-at", Wire.Int 1;
    Wire.kw "block/parent", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid page_uuid];
    Wire.kw "block/page", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid page_uuid]] in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [page; block]; Wire.Nil; Wire.Nil]);
  let special_page name suffix tag fields = Wire.Map (
    [Wire.kw "block/name", Wire.String name; Wire.kw "block/title", Wire.String name;
     Wire.kw "block/uuid", Wire.Uuid ("00000000-0000-0000-0000-000000000" ^ suffix);
     Wire.kw "block/created-at", Wire.Int 1; Wire.kw "block/updated-at", Wire.Int 1;
     Wire.kw "block/tags", Wire.Set [Wire.kw tag]] @ fields) in
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [
    special_page "portable class" "111" "logseq.class/Tag"
      [Wire.kw "db/ident", Wire.kw "user.class/portable";
       Wire.kw "logseq.property.class/extends", Wire.Set [Wire.kw "logseq.class/Root"]];
    special_page "portable property" "112" "logseq.class/Property"
      [Wire.kw "db/ident", Wire.kw "plugin.property.command-probe/protected";
       Wire.kw "logseq.property/type", Wire.kw "default"];
    special_page "portable journal" "113" "logseq.class/Journal"
      [Wire.kw "block/journal-day", Wire.Int 20200101];
    special_page "builtin tag" "116" "logseq.class/Tag"
      [Wire.kw "db/ident", Wire.kw "user.class/builtin-tag";
       Wire.kw "logseq.property.class/extends", Wire.Set [Wire.kw "logseq.class/Root"];
       Wire.kw "logseq.property/built-in?", Wire.Bool true]]; Wire.Nil; Wire.Nil]);
  ignore (invoke "thread-api/transact" [Wire.String repo; Wire.Array [
    Wire.Map [Wire.kw "block/uuid", Wire.Uuid "00000000-0000-0000-0000-000000000117";
      Wire.kw "block/title", Wire.String "portable asset";
      Wire.kw "block/tags", Wire.Set [Wire.kw "logseq.class/Asset"];
      Wire.kw "block/created-at", Wire.Int 1; Wire.kw "block/updated-at", Wire.Int 1;
      Wire.kw "block/order", Wire.String "a2";
      Wire.kw "block/parent", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid page_uuid];
      Wire.kw "block/page", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid page_uuid];
      Wire.kw "logseq.property.asset/type", Wire.String "png";
      Wire.kw "logseq.property.asset/checksum", Wire.String "fixture";
      Wire.kw "logseq.property.asset/size", Wire.Int 42];
    special_page "portable url" "114" "logseq.class/Property"
      [Wire.kw "db/ident", Wire.kw "plugin.property.command-probe/url";
       Wire.kw "logseq.property/type", Wire.kw "url";
       Wire.kw "db/cardinality", Wire.kw "db.cardinality/one"];
    Wire.Map [Wire.kw "block/uuid", Wire.Uuid "00000000-0000-0000-0000-000000000115";
      Wire.kw "block/title", Wire.String "https://example.com";
      Wire.kw "block/created-at", Wire.Int 1; Wire.kw "block/updated-at", Wire.Int 1;
      Wire.kw "block/order", Wire.String "a1";
      Wire.kw "block/parent", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid page_uuid];
      Wire.kw "block/page", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid page_uuid];
      Wire.kw "logseq.property/created-from-property", Wire.kw "plugin.property.command-probe/url"]];
    Wire.Nil; Wire.Nil]);
  let page = Option.get (Decode.page_of_summary page) in
  let initial = {Model.initial with repo=Some repo; route=Model.Page page.Model.page_title;
    route_page=Some page} in
  model := initial;
  let scheduler = Signal.scheduler () in
  let backend = {Lui_protocol.backend_profile=Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost;
    apply_batch=(fun _ -> true)} in
  let application = Lui_runtime.create scheduler backend in
  let scope = Signal.scope "command-probe" in
  Runtime.app_flush := (fun () -> ignore (Lui_runtime.flush application));
  Runtime.schedule_flush := (fun callback -> callback ());
  Editor_state.ensure (Lui_ui.context application scope);
  let popup = Popups_state.make scheduler in
  let editing ?(tpos = 0) ?caret text =
    model := initial;
    let editor = Editor_state.mk_editing ~uuid ~buffer:text ~scope:"main" ~base:"seed"
      ~caret:(Option.value caret ~default:(String.length text)) () in
    Editor_state.set_silent (fun state -> {state with editing=Some editor});
    ignore (Lui_runtime.flush application);
    Popups_state.open_ac ~tpos popup Popups_state.Slash;
    ignore (Lui_runtime.flush application);
    Option.get (Popups_state.get popup).ac in
  let buffer () = Option.get (Editor_state.editing ()) |> fun editor -> editor.buffer in
  Plugin_broker.chrome_wired := true;
  let id = success (plugin_id "command-probe") in
  let source = source path in
  let grants = [Editor_read; Editor_command; Graph_read; Db_query; Graph_write] in
  let load ?(id=id) ?(grants=grants) ?(source=source) () =
    task (Plugin_host.load_command_plugin ~renderers:[] ~id ~grants ~source) |> success in
  let handle key =
    List.find (fun handle -> command_key (command_metadata handle) = key)
      (Plugin_host.portable_commands ()) in
  let runner = load () in
  check "all registrations published" (List.length (Plugin_host.portable_commands ()) = 25);
  let run_preserving_editor key =
    let text = "/" ^ key in
    let ac = editing text in
    (match task (Popups_state.run_portable_command popup ac (handle key)) with
     | Ok () -> ()
     | Error error -> failwith (key ^ ": " ^ error_name error));
    check (key ^ " preserves the active editor") (buffer () = text) in
  let invoke_link ?(plugin="command-probe") group payload =
    Plugin_host.invoke_external ~id:plugin ~group ~key:"clip" ~payload;
    let drained = ref false in
    ignore (Host.set_timeout (fun () -> drained := true) 0);
    spin (fun () -> !drained && not (Plugin_runner.invoking runner.Plugin_host.runner)) in
  invoke_link "commands" (Some "payload");
  invoke_link ~plugin:"other" "models" (Some "wrong target");
  invoke_link "models" (Some "a + %20 中");
  invoke_link "models" None;
  run_preserving_editor "check-links";
  let reports = Queue.create () in
  worker.on_message <- (fun kind payload ->
    if kind = "sync-db-changes" then Queue.add payload reports);
  run_preserving_editor "schema-test";
  worker.on_message <- (fun _ _ -> ());
  check "received worker transactions" (not (Queue.is_empty reports));
  Queue.iter Plugin_host.fire_db_hooks reports;
  let delivered = ref false in
  ignore (Host.set_timeout (fun () -> delivered := true) 0);
  spin (fun () -> !delivered && not (Plugin_runner.invoking runner.Plugin_host.runner));
  run_preserving_editor "schema-check";
  List.iter run_preserving_editor
    ["portable-batch-seed"; "portable-batch"; "portable-batch-order"; "portable-batch-verify"];
  let ac = editing "/delete-special-pages" in
  check "special pages cannot be permanently deleted"
    (task (Popups_state.run_portable_command popup ac (handle "delete-special-pages")) = Ok ());
  List.iter run_preserving_editor
    ["editor-api-v2"; "editor-api-v2-read-patch";
     "editor-api-v2-move"; "editor-api-v2-delete"];
  let ac = editing "/editor-api-v1" in
  check "editor graph writes preserve configured ownership and the editing buffer"
    (task (Popups_state.run_portable_command popup ac (handle "editor-api-v1")) = Ok ()
     && buffer () = "/editor-api-v1");
  let changed_uuid = "00000000-0000-0000-0000-000000000107" in
  let mutation = Plugin_protocol.Mutate (Update_block (Uuid changed_uuid, "must not commit", [])) in
  List.iter (fun mode ->
    model := initial;
    let services, reads, writes = Plugin_read_services.capture_editor ~id in
    let broker = Plugin_broker.create () in
    let grants = if mode = "denied" then [Editor_command] else [Editor_command; Graph_write] in
    let session = Plugin_broker.open_session broker id grants in
    if mode <> "registering" then ignore (Plugin_broker.activate_commands broker session |> success);
    let invocation = Plugin_broker.begin_invocation ~reads ~writes broker session services in
    let request = Plugin_broker.dispatch broker session invocation mutation in
    let observed = observe request in
    let expected = match mode with
      | "denied" -> Permission_denied
      | "registering" -> Unsupported
      | "stale" ->
          check "write preparation is pending" (!observed = None);
          model := {initial with context_revision=initial.context_revision + 1}; Stale_context
      | "cancelled" -> Plugin_broker.cancel broker invocation; Cancelled
      | "unloaded" -> Plugin_broker.close_session broker session; Cancelled
      | _ -> assert false in
    let result = try await observed with Ui_task.Cancelled -> Error Cancelled in
    check (mode ^ " cannot commit an editor write") (result = Error expected);
    Plugin_broker.close_session broker session;
    model := initial;
    ignore (promise (Sdk_util.get_entity_for_repo repo changed_uuid));
    let block = promise (Sdk_util.get_entity_for_repo repo changed_uuid) in
    check "refused writes leave the graph unchanged"
      (Wire.map_get_string block "block/title" = Some "portable updated")
  ) ["denied"; "registering"; "stale"; "cancelled"; "unloaded"];
  let services, reads, _writes = Plugin_read_services.capture_editor ~id in
  let broker = Plugin_broker.create () in
  let session = Plugin_broker.open_session broker id [Editor_command] in
  ignore (Plugin_broker.activate_commands broker session |> success);
  let invocation = Plugin_broker.begin_invocation ~reads broker session services in
  let () =
    let open Json in
    let state = ref (Array [||]) in
    let reads = { reads with Plugin_broker.query = (fun _ -> Ui_task.resolve (Ok !state)) } in
    let session = Plugin_broker.open_session broker id [Graph_read; Db_query] in
    let request = Plugin_broker.begin_invocation ~reads broker session services in
    let dispatch op = task (Plugin_broker.dispatch broker session request op) in
    let spec = success (query ~text:"fixture" ~inputs:[||]) in
    let refresh revision = dispatch (Query_window (1, revision, 128, spec)) in
    let receive revision = match success (refresh revision) with
      | Query_result value -> value
      | _ -> failwith "expected a window" in
    let row i title = Array [| Number (float i); String title |] in
    let fixture = Array.init 128 (fun i -> row i (String.make 80 'a')) in
    state := Array fixture;
    let initial = receive 0 in
    check "initial ordered window" (get "reset" initial = Some (Bool true) &&
      get "rows" initial = Some !state);
    check "unchanged window sends no payload" (receive 1 = Null);
    let changed = row 71 "updated" in
    let edited = Array.copy fixture in
    edited.(71) <- changed;
    state := Array edited;
    let delta = receive 1 in
    check "one edit transfers one row and no order"
      (get "order" delta = Some Null && get "rows" delta = Some (Array [|changed|]));
    Printf.printf "Query projection bytes, initial %d, one edit %d\n%!"
      (String.length (stringify initial)) (String.length (stringify delta));
    state := Array [|edited.(71); edited.(2); row 140 "new"|];
    let moved = receive 2 in
    check "ordered membership includes removals and additions"
      (get "order" moved = Some (Array [|Number 71.; Number 2.; Number 140.|]) &&
       get "rows" moved = Some (Array [|row 140 "new"|]) &&
       Option.map Array.length (Option.bind (get "removed" moved) as_array) = Some 126);
    check "missing revision resets" (get "reset" (receive 1) = Some (Bool true));
    state := Array [|edited.(2); edited.(2)|];
    check "duplicate identities rejected" (refresh 4 = Error Invalid_request);
    state := Array (Array.init 128 (fun i -> row i (String.make 520 'a')));
    check "oversized projection rejected locally" (refresh 4 = Error Invalid_request);
    state := Array [|edited.(71); edited.(2); row 140 "new"|];
    check "invalid results preserve last accepted revision" (receive 4 = Null);
    ignore (success (dispatch (Release_window 1)));
    state := Array [||];
    check "released projection carries no prior rows" (get "reset" (receive 4) = Some (Bool true));
    let start id = dispatch (Query_window (id, 0, 1, spec)) in
    for id = 2 to 16 do ignore (success (start id)) done;
    check "projection count bounded per session" (start 17 = Error Invalid_request);
    ignore (success (dispatch (Release_window 2)));
    ignore (success (start 17));
    Plugin_broker.close_session broker session in
  check "link-hover subscriptions require graph-read"
    (task (Plugin_broker.dispatch broker session invocation
      (Subscribe_event (Event_link_hover, callback_id ~owner:1))) = Error Permission_denied);
  Plugin_broker.close_session broker session;
  let identity = Json.String changed_uuid in
  List.iter (fun (operation, arguments, error) ->
    check "editor wire arguments fail closed"
      (Plugin_protocol.decode_request ~operation (Json.Array arguments) = Error error)) [
    11, [|Json.String "page name"|], Invalid_request;
    12, [|identity; Json.String "text"; Json.Object ["start", Json.Bool true; "end", Json.Bool true]|], Invalid_request;
    12, [|identity; Json.String "text"; Json.Object ["unknown", Json.Bool true]|], Invalid_request;
    12, [|identity; Json.String "text"; Json.Object ["properties", Json.Object []]|], Unsupported;
    13, [|identity; Json.String (String.make (max_string_bytes + 1) 'x')|], Resource_limit;
    14, [|identity; Json.String "db/id"; Json.Number 3.|], Invalid_request;
    14, [|identity; Json.String "value"; Json.Null|], Invalid_request;
    14, [|identity; Json.String "value"; Json.Array [||]|], Unsupported;
    15, [|identity; Json.String (String.make 65 'x')|], Resource_limit;
    15, [|identity|], Invalid_request;
  ];
  let property_name = "plugin.property.command-probe/portable-score" in
  let set_title title = ignore (invoke "thread-api/apply-outliner-ops" [Wire.String repo;
    Wire.Array [
      Wire.Array [Wire.kw "save-block"; Wire.Array [Wire.Map [Wire.kw "block/uuid", Wire.Uuid changed_uuid;
        Wire.kw "block/title", Wire.String title]; Wire.Map []]];
      Wire.Array [Wire.kw "set-block-property";
        Wire.Array [Wire.Uuid changed_uuid; Wire.kw property_name; Wire.Int 4]]];
    Wire.Map []]) in
  set_title (String.make (max_string_bytes + 1) 'x');
  let services, reads = Plugin_read_services.capture ~id in
  let broker = Plugin_broker.create () in
  let session = Plugin_broker.open_session broker id [Graph_read] in
  let invocation = Plugin_broker.begin_invocation ~reads broker session services in
  let properties = task (Plugin_broker.dispatch broker session invocation
      (Get_block_properties (Uuid changed_uuid))) |> success in
  check "property projection ignores an unrelated oversized title"
    (match properties with Properties value -> Json.get (":" ^ property_name) value = Some (Json.Number 4.)
     | _ -> false);
  Plugin_broker.close_session broker session;
  set_title "portable updated";
  check "duplicate live plugin ID denied"
    (task (Plugin_host.load_command_plugin ~renderers:[] ~id ~grants ~source) = Error Invalid_request);
  let greet = handle "greet" in
  let ac = editing "/greet" in
  let item = List.find (fun item -> match item.Popups_state.ai_act with
    | Popups_state.Portable_command handle -> command_key (command_metadata handle) = "greet"
    | _ -> false) ac.items in
  Popups_state.apply_item popup ac ~meta:false item;
  spin (fun () -> buffer () = "Hello 1 🦉");
  check "exact configured caret" ((Option.get (Editor_state.editing ())).model.caret = String.length "Hello 1 🦉");
  ignore (promise (Outliner_ops.flush_pending_save ()));
  let _, reads = Plugin_read_services.capture ~id in
  let stored = task (reads.get_block (Uuid uuid)) |> success |> Option.get in
  check "normal save persisted configured text"
    (Json.get "content" (reply_value (Block (Some stored))) = Some (Json.String "Hello 1 🦉"));
  let ac = editing "/greet" in
  check "same callback reuses initialized SDK"
    (task (Popups_state.run_portable_command popup ac greet) = Ok () && buffer () = "Hello 2 🦉");
  ignore (promise (Outliner_ops.flush_pending_save ()));
  let prefix = "🦉中" in
  let ac = editing ~tpos:(String.length prefix) (prefix ^ "/range") in
  let before = buffer () in
  check "range missing target rejects without consuming the trigger"
    (task (Popups_state.run_portable_command popup ac (handle "range")) = Error Invalid_request
     && buffer () = before);
  List.iter (fun prefix ->
    let ac = editing ~tpos:(String.length prefix) (prefix ^ "/invalid-range") in
    let before = buffer () in
    check "invalid UTF-16 range leaves source untouched"
      (task (Popups_state.run_portable_command popup ac (handle "invalid-range")) = Error Invalid_request
       && buffer () = before))
    [""; "🦉"; "[[00000000-0000-0000-0000-000000000099]]"];
  let ac = editing ~caret:6 ("/range\n" ^ prefix ^ "word!") in
  check "range after the slash uses the same logical text as the SDK read"
    (task (Popups_state.run_portable_command popup ac (handle "range")) = Ok ()
     && buffer () = "\n" ^ prefix ^ "你好🦉!");
  ignore (promise (Outliner_ops.flush_pending_save ()));
  let ac = editing ~tpos:(String.length (prefix ^ "word!")) (prefix ^ "word!/range") in
  check "range replaces only the word and consumes the reserved slash"
    (task (Popups_state.run_portable_command popup ac (handle "range")) = Ok ()
     && buffer () = prefix ^ "你好🦉!"
     && (Option.get (Editor_state.editing ())).model.caret = String.length (prefix ^ "你好🦉"));
  ignore (promise (Outliner_ops.flush_pending_save ()));
  let _, reads = Plugin_read_services.capture ~id in
  let saved = task (reads.get_block (Uuid uuid)) |> success |> Option.get in
  check "range edit persisted through outliner"
    (Json.get "content" (reply_value (Block (Some saved))) = Some (Json.String (prefix ^ "你好🦉!")));
  let replace_input = "https://example.com/repl" in
  let ac = editing ~tpos:(String.length "https://example.com") replace_input in
  check "replaceBlock consumes the reserved slash transaction"
    (task (Popups_state.run_portable_command popup ac (handle "replace")) = Ok ()
     && buffer () = "{{renderer :linkpreview,https://example.com}}");
  spin (fun () -> Editor_state.editing () = None);
  let ac = editing "/empty" in
  let ticket = success (Popups_state.prepare_command popup ac (handle "empty")) in
  check "empty program succeeds without erasing trigger"
    (task (Popups_state.invoke_command ticket) = Ok () && buffer () = "/empty");
  check "ticket cannot replay"
    (task (Popups_state.execute_command ticket (success (program []))) = Error Cancelled);
  let sink = ref None in
  Popups_state.install_configured_ui (fun checkpoint ~current action ->
    sink := Some (checkpoint, current, action); true);
  let ac = editing "/date" in
  check "terminal date program" (task (Popups_state.run_portable_command popup ac (handle "date")) = Ok ());
  let checkpoint, current, action = Option.get !sink in
  check "owned insert permits terminal handoff" (buffer () = "Date"
    && action = Popups_state.Configured_date_picker && current ()
    && Popups_state.configured_checkpoint_current checkpoint);
  Plugin_host.unload_command_plugin runner;
  check "unload invalidates delayed UI lease"
    (not (current ()) && not (Popups_state.configured_checkpoint_current checkpoint));
  Plugin_host.unload_command_plugin runner;
  let runner = load () in
  check "reload cannot revive old handle" (not (Plugin_host.command_current greet));
  let ac = editing "/explicit" in
  let ticket = success (Popups_state.prepare_command popup ac (handle "explicit")) in
  let accepted = task (Plugin_host.invoke_command ticket.ticket_handle ticket.ticket_services ticket.ticket_reads) |> success in
  Plugin_host.unload_command_plugin runner;
  check "unload between acceptance and application"
    (task (Popups_state.execute_command ticket accepted) = Error Stale_context && buffer () = "/explicit");
  List.iter (fun (key, expected) ->
    let runner = load () in
    let ac = editing ("/" ^ key) in
    let before = buffer () in
    check (key ^ " rejects without changing trigger")
      (task (Popups_state.run_portable_command popup ac (handle key)) = Error expected && buffer () = before);
    check (key ^ " does not retire registrations") (Plugin_host.portable_commands () <> []);
    Plugin_host.unload_command_plugin runner)
    ["invalid", Invalid_request; "late", Unsupported];
  let runner = load () in
  let ac = editing "/exit" in
  check "exit terminal" (task (Popups_state.run_portable_command popup ac (handle "exit")) = Ok ());
  spin (fun () -> Editor_state.editing () = None);
  Plugin_host.unload_command_plugin runner;
  let mutations = [
    "route", (fun () -> model := {!model with route=Model.Page "elsewhere"});
    "graph", (fun () -> model := {!model with repo=Some "other"});
    "context", (fun () -> model := {!model with context_revision=1});
    "generation", (fun () -> incr Runtime.load_gen);
    "epoch", (fun () -> let editor = Option.get (Editor_state.editing ()) in
      Editor_state.set_silent (fun state -> {state with editing=Some {editor with epoch=ref 0}}));
    "scope", (fun () -> let editor = Option.get (Editor_state.editing ()) in
      Editor_state.set_silent (fun state -> {state with editing=Some {editor with scope="sidebar"}}));
    "typing", (fun () -> Editor_actions.update_model uuid (fun editor -> Edit_model.splice editor 0 0 "new"));
    "caret", (fun () -> Editor_actions.update_model uuid (fun editor -> Edit_model.select editor ~anchor:0 ~focus:0));
    "selection", (fun () -> Editor_actions.update_model uuid (fun editor -> Edit_model.select editor ~anchor:0 ~focus:editor.caret));
    "composition", (fun () -> Editor_actions.update_model uuid (fun editor ->
      {editor with composition=Some (editor.caret, editor.caret)}));
    "input", (fun () -> incr Editor_state.edit_input_seq);
    "popup", (fun () -> Popups_state.open_ac ~tpos:0 popup Popups_state.Slash);
  ] in
  let reload_deferred () =
    Worker_events.ui_busy ~now:(Ui_services.time_now () +. 10000.) ~last_fire:0. in
  List.iter (fun (name, mutate) ->
    let runner = load () in
    let ac = editing "/read" in
    let ticket = success (Popups_state.prepare_command popup ac (handle "read")) in
    let pending, resolve, _ = Ui_task.pending () in
    let requested = ref false in
    let reads = {ticket.ticket_reads with Plugin_broker.current_block=(fun () -> requested := true; pending)} in
    let ticket = {ticket with Popups_state.ticket_reads=reads} in
    let invocation = Popups_state.invoke_command ticket in
    let result = observe invocation in
    spin (fun () -> !requested);
    check "pending command defers subscription publication" (reload_deferred ());
    check "busy invocation denied without disturbing active command"
      (task (Plugin_host.invoke_command ticket.ticket_handle ticket.ticket_services reads) = Error Invalid_request);
    mutate ();
    let before = buffer () in
    resolve (Ok None);
    check (name ^ " invalidates pending command") (await result = Error Stale_context && buffer () = before);
    check (name ^ " does not retire the session") (Plugin_host.command_current ticket.ticket_handle);
    check "completed command releases subscription deferral" (not (reload_deferred ()));
    Plugin_host.unload_command_plugin runner) mutations;
  List.iter (fun cancel ->
    let runner = load () in
    let ac = editing "/read" in
    let ticket = success (Popups_state.prepare_command popup ac (handle "read")) in
    let pending, resolve, _ = Ui_task.pending () in
    let requested = ref false in
    let reads = {ticket.ticket_reads with Plugin_broker.current_block=(fun () -> requested := true; pending)} in
    let ticket = {ticket with Popups_state.ticket_reads=reads} in
    let invocation = Popups_state.invoke_command ticket in
    let result = observe invocation in
    spin (fun () -> !requested);
    if cancel then Ui_task.cancel invocation else Plugin_host.unload_command_plugin runner;
    spin (fun () -> Option.is_some !result);
    check "unload/cancel retires pending work" (not (Plugin_host.command_current ticket.ticket_handle));
    resolve (Ok None);
    Host.drain ();
    check "late callback cannot edit" (buffer () = "/read");
    Plugin_host.unload_command_plugin runner) [false; true];
  List.iter (fun (name, source, expected) ->
    let id = success (plugin_id ("failed-" ^ name)) in
    check name (task (Plugin_host.load_command_plugin ~renderers:[] ~id ~grants ~source) = Error expected);
    check "failed activation publishes nothing" (Plugin_host.portable_commands () = [])) [
    "activation", {|export async function run(host) {
      await host.registerEditorCommand({key:"test",label:"Test"},()=>[]);
      throw new Error("activation failed"); }|}, Runtime_failure;
    "duplicate", {|export async function run(host) {
      await host.registerEditorCommand({key:"test",label:"Test"},()=>[]);
      await host.registerEditorCommand({key:"test",label:"Test"},()=>[]); return []; }|}, Invalid_request;
    "metadata", {|export async function run(host) {
      await host.registerEditorCommand({key:"test",label:"\u0080"},()=>[]); return []; }|}, Invalid_request;
    "limit", {|export async function run(host) {
      for(let i=0;i<33;i++) await host.registerEditorCommand({key:"test"+i,label:"Test"},()=>[]);
      return []; }|}, Resource_limit;
  ];
  let runner = load ~source:{|export async function run(host) {
    await host.registerEditorCommand({key:"missing",label:"Missing"},()=>{}); return [];
  }|} () in
  let ac = editing "/missing" in
  check "undefined is not an empty program"
    (task (Popups_state.run_portable_command popup ac (handle "missing")) = Error Invalid_request
     && buffer () = "/missing");
  Plugin_host.unload_command_plugin runner;
  check "command loader needs command authority"
    (task (Plugin_host.load_command_plugin ~renderers:[] ~id ~grants:[Editor_read] ~source) = Error Permission_denied);
  let runner = load ~grants:[Editor_command] () in
  let ac = editing "/greet" in
  check "command authority does not imply reads"
    (task (Popups_state.run_portable_command popup ac (handle "greet")) = Error Permission_denied
     && buffer () = "/greet");
  check "typed permission failure does not retire the command"
    (Plugin_host.command_current (handle "greet"));
  Plugin_host.unload_command_plugin runner;
  let runner = load ~grants:[Editor_command; Editor_read] () in
  let ac = editing ~tpos:(String.length "https://example.com") "https://example.com/repl" in
  check "editor command and read grants convert a reserved URL"
    (task (Popups_state.run_portable_command popup ac (handle "replace")) = Ok ()
     && buffer () = "{{renderer :linkpreview,https://example.com}}");
  spin (fun () -> Editor_state.editing () = None);
  Plugin_host.unload_command_plugin runner;
  ignore (invoke "thread-api/apply-outliner-ops" [Wire.String repo;
    Wire.Array [Wire.Array [Wire.kw "set-block-property";
      Wire.Array [Wire.Uuid uuid; Wire.kw "logseq.property/order-list-type";
        Wire.String "number"]]];
    Wire.Map []]);
  let runner = load () in
  run_preserving_editor "ordered-list-opt-out";
  Plugin_host.unload_command_plugin runner;
  Signal.dispose_scope scope;
  print_endline "SDK/QuickJS/command/configured/worker graph contract passed"

let () =
  if Array.length Sys.argv <> 2 then invalid_arg "sdk_command_probe <bundle.mjs>";
  Fun.protect ~finally:cleanup (fun () -> run Sys.argv.(1))
