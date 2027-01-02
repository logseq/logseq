module U = Unicode_samples

open Plugin_protocol

let check label value = if not value then failwith label
let get = function Ok value -> value | Error err -> failwith (error_name err)
let spin condition =
  let deadline = Unix.gettimeofday () +. 10. in
  while not (condition ()) do
    if Unix.gettimeofday () > deadline then failwith "Channel probe timed out";
    Host.drain ();
    Thread.delay 0.001
  done

let await task =
  let result = ref None in
  ignore (Ui_task.bind task (fun value -> result := Some value; Ui_task.resolve ()));
  spin (fun () -> Option.is_some !result);
  Option.get !result

let () =
  if Sys.argv.(1) = "slow" then (Thread.delay 0.4; exit 0);
  if Sys.argv.(1) = "large" then (print_string (String.make 2097152 'a'); exit 0);
  if Sys.argv.(1) = "burst" then begin
    print_string (String.make 1048576 'a');
    exit 0
  end;
  if Sys.argv.(1) = "closed-stdin" then begin
    Unix.close Unix.stdin;
    print_endline "closed";
    Thread.delay 3.;
    exit 0
  end;
  let owner = Thread.id (Thread.self ()) in
  Platform.install_ui_services ~paints_caret:true
    ~assert_owner:(fun () -> check "owner" (Thread.id (Thread.self ()) = owner))
    ~request_flush:(fun () -> ()) ~dom:Ui_dom_native.ops ~timers:Ui_dom_native.timers
    ~files:Ui_dom_native.files;
  let socket = Sys.argv.(1) in
  let grant = { commands = ["echo"; "print"; "tail"; "fixture"]; sockets = [socket; socket ^ "/reject"]; imports = []; exports = []; source_hash = Some "approved" } in
  Runtime.read_model := (fun () -> Model.initial);
  let written = ref None in
  Plugin_broker.settings_persist_hook := (fun _ _ value -> written := Some value);
  let source = {js|
    export async function run(host) {
      await host.useSettingsSchema([{key:"received",type:"string"}]);
      const result = await host.processExec("print", ["%s", "target-1"]);
      if (result.stdout !== "target-1") throw Error("missing output");
      let id;
      await host.subscribeEvent("channel", async (current, event) => {
        if (event.channelId !== id) throw Error("wrong owner");
        if (event.type === "open") await current.channelWrite(id, false, "Hi 😀");
        if (event.type === "stdout") await current.updateSetting("received", event.data);
        return [];
      });
      id = (await host.processSpawn("echo", [])).channelId;
      await host.updateSetting("received", String(id));
      return [];
    }
  |js} in
  let id = get (plugin_id "test") in
  let plugin = get (await (Plugin_host.load_command_plugin ~renderers:[] ~id
    ~grants:[Editor_command; Local_services grant] ~source)) in
  let handle = match !written with Some (Json.String id) -> int_of_string id | _ -> failwith "No handle" in
  spin (fun () -> !written = Some (Json.String "Hi 😀"));
  Plugin_host.unload_command_plugin plugin;
  check "unload closes child" (not (Plugin_channel.close "test" handle));
  let source = {js|
    export async function run(host) {
      await host.useSettingsSchema([{key:"received",type:"string"}]);
      let total = 0;
      await host.subscribeEvent("channel", async (current, event) => {
        if (event.type === "stdout") {
          if (!total) await current.processExec("fixture", ["slow"]);
          total += event.data.length;
        }
        if (event.type === "exit") await current.updateSetting("received", String(total));
        return [];
      });
      await host.processSpawn("fixture", ["large"]);
      return [];
    }
  |js} in
  let plugin = get (await (Plugin_host.load_command_plugin ~renderers:[] ~id
    ~grants:[Editor_command; Local_services grant] ~source)) in
  spin (fun () -> !written = Some (Json.String "2097152") || not (Plugin_runner.current plugin.runner));
  check "slow callback consumed full output" (!written = Some (Json.String "2097152"));
  print_endline "PASS slow QuickJS callback consumed 2 MiB";
  Plugin_host.unload_command_plugin plugin;
  let events = Queue.create () in
  Plugin_local.install ~emit:(fun plugin args consumed ->
    check "wrong recipient" (plugin = "test");
    Queue.push args events; consumed ());
  let services = Option.get !Plugin_broker.channel_services_hook in
  let next id kind =
    spin (fun () -> not (Queue.is_empty events));
    let args = Queue.pop events in
    check "wrong handle" (Json.get "channelId" args = Some (Json.Number (float_of_int id)));
    check ("expected " ^ kind ^ ", got " ^ Json.stringify args) (Json.get "type" args = Some (Json.String kind));
    Json.get "data" args
  in
  let open_ = services.channel_open "test" in
  let denied = function Error Permission_denied -> () | _ -> failwith "unapproved channel" in
  denied (open_ {grant with source_hash = Some "other"} (Command ("echo", [])));
  denied (open_ grant (Command ("echo", ["--version"])));
  denied (open_ grant (Command ("print", ["%s"; "--flag"])));
  denied (open_ grant (Socket (socket ^ "/other")));
  denied (open_ {grant with source_hash = None} (Interval 500));
  let timer, start = get (open_ grant (Interval 500)) in
  start ();
  ignore (next timer "tick");
  check "foreign timer close" (not (services.channel_close "other" timer));
  check "close timer" (services.channel_close "test" timer);
  let tail = get (await (services.channel_exec "test" grant "tail" ["%1000000s😀ok"; "x"])) in
  check "complete UTF-8 suffix" (Json.get "stdout" tail = Some (Json.String "ok"));
  let text = ("A" ^ U.grin_nfd ^ "中文") in
  let result = get (await (services.channel_exec "test" grant "print" ["%s"; "target-1"])) in
  check "exec output" (Json.get "stdout" result = Some (Json.String "target-1"));
  let id, start = get (open_ grant (Command ("echo", []))) in
  start ();
  ignore (next id "open");
  check "foreign write" (Result.is_error (services.channel_write "other" id ~binary:false "x"));
  check "foreign close" (not (services.channel_close "other" id));
  get (services.channel_write "test" id ~binary:false text);
  check "echo" (next id "stdout" = Some (Json.String text));
  check "close process" (services.channel_close "test" id);
  let closed, start = get (open_ grant (Command ("fixture", ["closed-stdin"]))) in
  start ();
  ignore (next closed "open");
  ignore (next closed "stdout");
  get (services.channel_write "test" closed ~binary:false "late");
  ignore (next closed "error");
  print_endline "PASS closed stdin reports an error without terminating the host";
  let burst, start = get (open_ grant (Command ("fixture", ["burst"]))) in
  start ();
  ignore (next burst "open");
  Thread.delay 0.15;
  let rec drain count =
    if count < 1048576 then
      match next burst "stdout" with
      | Some (Json.String data) -> drain (count + String.length data)
      | _ -> failwith "Missing process output"
    else check "burst size" (count = 1048576)
  in
  drain 0;
  ignore (next burst "exit");
  let failed, start = get (open_ grant (Socket (socket ^ "/reject"))) in
  start ();
  ignore (next failed "error");
  print_endline "PASS rejected upgrade";
  let ws, start = get (open_ grant (Socket socket)) in
  start ();
  ignore (next ws "open");
  get (services.channel_write "test" ws ~binary:false text);
  check "text frame" (next ws "text" = Some (Json.String text));
  get (services.channel_write "test" ws ~binary:true "AP+AEQ==");
  check "binary frame" (next ws "binary" = Some (Json.String "AP+AEQ=="));
  let large = String.make 32768 'x' in
  get (services.channel_write "test" ws ~binary:false large);
  check "maximum text echo" (next ws "text" = Some (Json.String large));
  get (services.channel_write "test" ws ~binary:false "close");
  ignore (next ws "exit");
  Plugin_local.cancel_plugin "test";
  check "retired socket" (Result.is_error (services.channel_write "test" ws ~binary:false "x"));
  print_endline "PASS local approval, process I/O, owner isolation, socket frames and unload"
