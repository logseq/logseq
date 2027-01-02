open Plugin_protocol

let queue = Queue.create ()
let owner = Domain.self ()
let () = Ui_task.install {
  enqueue = (fun callback -> Queue.add callback queue);
  assert_owner = (fun () -> if Domain.self () <> owner then failwith "Foreign task owner");
}

let get = function Ok value -> value | Error error -> failwith (error_name error)
let context = get (editing_context
  ~block_uuid:"12345678-1234-1234-1234-123456789abc" ~text:"portable 中文 🦉")
let capabilities = [Editor_read; Editor_command]
let flush () =
  let remaining = ref 1024 in
  while not (Queue.is_empty queue) do
    decr remaining;
    if !remaining < 0 then failwith "Task queue failed to yield";
    Queue.take queue ()
  done

let observe task =
  let result = ref None in
  ignore (Ui_task.catch
    (Ui_task.bind task (fun value -> result := Some value; Ui_task.resolve ()))
    (fun error ->
      result := Some (Error (match error with Ui_task.Cancelled -> Cancelled | _ -> Runtime_failure));
      Ui_task.resolve ()));
  result

let until runtime condition =
  let deadline = Unix.gettimeofday () +. 3. in
  while not (condition ()) do
    if Unix.gettimeofday () > deadline then failwith "Native bridge did not settle";
    ignore (Quickjs_runtime.pump runtime);
    flush ()
  done

type change = None_pending | Stale_pending | Unload_pending | Cancel_pending
type case = {
  name : string;
  source : string;
  grants : capability list;
  change : change;
  repeat : bool;
  expected : (action list, error) result;
}

let case ?(grants = capabilities) ?(change = None_pending) ?(repeat = false) name source expected =
  { name; source; grants; change; repeat; expected }

let cases = [
  case ~grants:[Graph_read] "query projections require query authority"
    {|export async function run(host) { await host.queryWindow([1,0,10,"[:find ?e :where [?e :block/uuid]]",[]]); return []; }|}
    (Error Permission_denied);
  case ~grants:[Graph_read;Db_query] "query windows are bounded"
    {|export async function run(host) { await host.queryWindow([1,0,129,"[:find ?e :where [?e :block/uuid]]",[]]); return []; }|}
    (Error Invalid_request);
  case ~grants:[Graph_read] "workspace operations require the UI grant"
    {|export async function run(host) { await host.workspace("snapshot","",""); return []; }|}
    (Error Permission_denied);
  case ~grants:[Graph_read] "DB subscriptions require query authority"
    {|export async function run(host) { await host.subscribeEvent("db", () => []); return []; }|}
    (Error Permission_denied);
  case ~grants:[Graph_write] "schema receipts require read authority"
    {|export async function run(host) { await host.graphSchema(["createTag", "Demo", {}]); return []; }|}
    (Error Permission_denied);
  case "schema updates reject arbitrary attributes"
    {|export async function run(host) {
      await host.graphSchema(["upsertProperty", "test", {"db/ident":"wrong"}, {}]); return [];
    }|} (Error Invalid_request);
  case "typed Promise read and configured result"
    {|export async function run(host) { const c = await host.getEditingContext();
      return [{kind:"insertText",text:c.text},{kind:"showDatePicker"}]; }|}
    (Ok [Insert_text "portable 中文 🦉"; Show_date_picker]);
  case "latex regex semantics"
    {|export function run() {
      const display=/\$\$([^$]+?)\$\$/.exec('$$E=mc^2$$');
      const inline=/(?<![$\\])\$([^$\n]+?)\$(?!\$)/.exec('a $x^2$ b');
      return [{kind:"insertText",text:(display&&display[1])+'|'+(inline&&inline[1])}]; }|}
    (Ok [Insert_text "E=mc^2|x^2"]);
  case "no blocking shared-memory intrinsics"
    {|export function run() { if (typeof Atomics !== "undefined" ||
      typeof SharedArrayBuffer !== "undefined") throw new Error("blocking intrinsic"); return []; }|}
    (Ok []);
  case ~grants:[Editor_command] "read capability required"
    {|export async function run(host) { await host.getEditingContext(); return []; }|}
    (Error Permission_denied);
  case ~grants:[Editor_read] "command capability required"
    {|export function run() { return []; }|} (Error Permission_denied);
  case ~grants:[Editor_command; Network { network_domains = ["api.example.com"]; network_private = false }] "host network fetch typed roundtrip"
    {|export async function run(host) {
      const response = await host.networkFetch({url:"https://api.example.com/v1/chat",method:"POST",headers:{authorization:"Bearer test"},body:"{}"});
      if (response.status !== 200 || response.body !== "{\"ok\":true}") throw new Error("network response");
      return [];
    }|} (Ok []);
  case "no UI source execution"
    {|export function run() { return [{kind:"eval",text:"anything"}]; }|} (Error Unsupported);
  case "unknown fields rejected"
    {|export function run() { return [{kind:"insertText",text:"x",html:"x"}]; }|}
    (Error Invalid_request);
  case "accessors are not invoked"
    {|export function run() { return [{get kind(){throw new Error("executed")}}]; }|}
    (Error Invalid_request);
  case "proxy values rejected"
    {|export function run() { return new Proxy([], {ownKeys(){throw new Error("executed")}}); }|}
    (Error Invalid_request);
  case "cyclic values rejected"
    {|export function run() { const a=[]; a.push(a); return a; }|} (Error Invalid_request);
  case "Unicode insert preserves combining marks, RTL and emoji"
    (Printf.sprintf {|export function run() { return [{kind:"insertText",text:%s}]; }|}
       (Json.stringify (Json.String Unicode_samples.mixed)))
    (Ok [Insert_text Unicode_samples.mixed]);
  case "invalid Unicode rejected"
    {|export function run() { return [{kind:"insertText",text:"\ud800"}]; }|}
    (Error Invalid_request);
  case "message budget enforced"
    {|export function run() { return [{kind:"insertText",text:"x".repeat(32769)}]; }|}
    (Error Resource_limit);
  case "terminal ordering enforced"
    {|export function run() { return [{kind:"exitEditing"},{kind:"insertText",text:"x"}]; }|}
    (Error Invalid_request);
  case "imports disabled" {|import "os"; export function run(){return [];}|} (Error Unsupported);
  case "simple query pagination arguments rejected"
    {|export function run(host) { return host.querySimple({text:"(and [[x]])", limit: 10}); }|}
    (Error Unsupported);
  case "simple query text type enforced"
    {|export function run(host) { return host.querySimple({text: 10}); }|}
    (Error Invalid_request);
  case "execution deadline enforced"
    {|export function run() { for (;;) {} }|} (Error Resource_limit);
  case "synchronous work beyond one pump slice"
    {|export function run() { const t = Date.now(); while (Date.now() - t < 20) {} return []; }|}
    (Ok []);
  case "async chain beyond one pump slice"
    {|export async function run(host) {
      const burn = (ms) => { const t = Date.now(); while (Date.now() - t < ms) {} };
      for (let turn = 0; turn < 3; turn++) { await host.getEditingContext(); burn(12); }
      return [];
    }|} (Ok []);
  case "heap allocation bounded"
    {|export async function run() { return new Uint8Array(32*1024*1024); }|} (Error Resource_limit);
  case ~change:Stale_pending "stale async completion rejected"
    {|let busy = false;
      export async function run(host) {
        if (busy) throw Error("Previous callback has not unwound");
        busy = true;
        try { await host.getEditingContext(); return [{kind:"exitEditing"}]; }
        finally { busy = false; }
      }|}
    (Error Stale_context);
  case ~change:Unload_pending "unload invalidates pending read"
    {|export async function run(host){ await host.getEditingContext(); return []; }|} (Error Cancelled);
  case ~change:Cancel_pending "cancellation retires queued continuations"
    {|export async function run(host){ await host.getEditingContext(); return []; }|} (Error Cancelled);
  case ~repeat:true "retained host cannot access next invocation"
    {|let saved; export async function run(host){
      if (!saved) { saved=host; return []; } await saved.getEditingContext(); return []; }|}
    (Error Cancelled);
  case ~grants:[Editor_read] "registration requires command authority"
    {|export async function run(host){
      await host.registerEditorCommand({key:"test",label:"Test"},()=>[]); return [];
    }|} (Error Permission_denied);
  case "a pane factory requires a live callback"
    {|export async function run(host){
      await host.registerSurface({kind:"pane",key:"notes",title:"Notes",instanceSlot:17}); return [];
    }|} (Error Invalid_request);
  case "versioned pane events require a factory"
    {|export async function run(host){
      await host.registerSurface({kind:"pane",key:"notes",title:"Notes",instanceVersion:2}); return [];
    }|} (Error Invalid_request);
  case "shared surfaces require a live dispatcher"
    {|export async function run(host){
      await host.registerSurface({kind:"sidebar",key:"notes",title:"Notes",actionSlot:17}); return [];
    }|} (Error Invalid_request);
  case "factories cannot install a second dispatcher"
    {|export async function run(host){
      const {slot} = await host.allocateCallback(() => []);
      await host.registerSurface({kind:"pane",key:"notes",title:"Notes",instanceSlot:slot,actionSlot:slot});
      return [];
    }|} (Error Invalid_request);
  case "unsupported pane event versions fail registration"
    {|export async function run(host){
      const {slot} = await host.allocateCallback(() => []);
      await host.registerSurface({kind:"pane",key:"notes",title:"Notes",instanceSlot:slot,instanceVersion:4});
      return [];
    }|} (Error Invalid_request);
  case "only pane descriptors can opt into agent navigation"
    {|export async function run(host){
      await host.registerSurface({kind:"sidebar",key:"notes",title:"Notes",agentOpen:true}); return [];
    }|} (Error Invalid_request);
  case "callback slots cannot be supplied by JavaScript"
    {|export async function run(host){
      await host.registerEditorCommand({key:"test",label:"Test"},1); return [];
    }|} (Error Invalid_request);
  case "duplicate command keys rejected"
    {|export async function run(host){
      await host.registerEditorCommand({key:"test",label:"Test"},()=>[]);
      await host.registerEditorCommand({key:"test",label:"Other"},()=>[]); return [];
    }|} (Error Invalid_request);
  case "command metadata bounded"
    {|export async function run(host){
      await host.registerEditorCommand({key:"test",label:"x".repeat(129)},()=>[]); return [];
    }|} (Error Resource_limit);
  case "command metadata accessors rejected"
    {|export async function run(host){
      await host.registerEditorCommand({get key(){throw new Error("accessor")},label:"Test"},()=>[]); return [];
    }|} (Error Invalid_request);
  case ~repeat:true "successful jobs drain before another epoch"
    {|let turn=0, completed=0;
      export function run(){
        if (turn++ && completed!==96) throw new Error("unfinished epoch");
        let chain=Promise.resolve();
        for(let i=0;i<96;i++) chain=chain.then(()=>{completed++});
        return [];
      }|} (Ok []);
  case ~grants:[Editor_read] "context menu requires command authority"
    {|export async function run(host) {
      const {slot} = await host.allocateCallback(() => []);
      await host.showContextMenu({x:10,y:20,items:[{id:"a",label:"A"}],onSelect:slot});
      return [];
    }|} (Error Permission_denied);
  case "context menu rejects unallocated select slot"
    {|export async function run(host) {
      await host.showContextMenu({x:10,y:20,items:[{id:"a",label:"A"}],onSelect:17});
      return [];
    }|} (Error Invalid_request);
  case "context menu rejects unallocated dismiss slot"
    {|export async function run(host) {
      const {slot} = await host.allocateCallback(() => []);
      await host.showContextMenu({x:10,y:20,items:[{id:"a",label:"A"}],onSelect:slot,onDismiss:19});
      return [];
    }|} (Error Invalid_request);
  case "context menu fails closed when host hook is absent"
    {|export async function run(host) {
      const {slot} = await host.allocateCallback(() => []);
      await host.showContextMenu({x:10,y:20,items:[{id:"a",label:"A"}],onSelect:slot});
      return [];
    }|} (Error Unsupported);
  case "successful infinite job chain retires under budget"
    {|export function run(){
      function loop(){Promise.resolve().then(loop)} loop(); return [];
    }|} (Error Resource_limit);
  case "non-UI RPC enforces generic max_depth = 16"
    {|export async function run(host){
      let value = "leaf";
      for (let i = 0; i < 16; i++) value = { next: value };
      await host.updateSetting("deep", value);
      return [];
    }|} (Error Resource_limit);
  case "deeply cyclic host request argument rejected cleanly"
    {|export async function run(host){
      const root = {};
      let cursor = root;
      for (let i = 0; i < 10; i++) { cursor.next = {}; cursor = cursor.next; }
      cursor.cycle = root;
      await host.updateSetting("cycle", root);
      return [];
    }|} (Error Invalid_request);
  case "repeated rejected UI tree marshaling is charged to CPU budget"
    {|const rows = [];
      for (let i = 0; i < 500; i++) {
        const row = [];
        for (let j = 0; j < 110; j++) row.push(j);
        rows.push(row);
      }
      rows.push("x".repeat(65537));
      export async function run(host){
        for (let i = 0; i < 200; i++) {
          try { await host.setUiTree("board", rows); } catch (_) {}
        }
        return [];
      }|} (Error Resource_limit);
]

let execute case =
  let broker = Plugin_broker.create () in
  let session = Plugin_broker.open_session broker (get (plugin_id "bridge-test")) case.grants in
  let runtime = get (Quickjs_runtime.create broker session) in
  Fun.protect ~finally:(fun () -> Quickjs_runtime.close runtime; flush ()) (fun () ->
    match Quickjs_runtime.load runtime ~source:case.source with
    | Error error -> Error error
    | Ok callback ->
        let invoke change =
          let current = ref true and pending = ref None in
          let services : Plugin_broker.services = {
            current = (fun () -> !current);
            get_editing_context = (fun () ->
              match change with
              | None_pending -> Ui_task.resolve (Ok context)
              | Stale_pending | Unload_pending | Cancel_pending ->
                  let task, resolve, _ = Ui_task.pending () in
                  pending := Some resolve;
                  task);
          } in
          let invocation = Plugin_broker.begin_invocation broker session services in
          let task = Quickjs_runtime.invoke_command runtime invocation callback in
          let result = observe task in
          (match change with
          | None_pending -> ()
          | Stale_pending | Unload_pending | Cancel_pending ->
              until runtime (fun () -> Option.is_some !pending);
              (match change with
              | Stale_pending -> current := false
              | Unload_pending -> Quickjs_runtime.close runtime
              | Cancel_pending ->
                  (Option.get !pending) (Ok context);
                  flush ();
                  Ui_task.cancel task
              | None_pending -> assert false));
          until runtime (fun () -> Option.is_some !result);
          let settled = Option.get !result in
          if change = Cancel_pending &&
             Quickjs_runtime.load runtime ~source:case.source <> Error Cancelled then
            failwith "Cancelled instance allowed reuse with queued continuations";
          Option.iter (fun resolve -> resolve (Ok context)) !pending;
          flush ();
          if !result <> Some settled then failwith "Late result changed settled invocation";
          (match settled with
          | Ok program when actions program = [Insert_text "portable 中文 🦉"; Show_date_picker] ->
              if Plugin_configured.output program <> Wire.Array [
                Wire.Array [Wire.kw "editor/input"; Wire.str "portable 中文 🦉"];
                Wire.Array [Wire.kw "editor/show-date-picker"]] then
                failwith "Configured command contract changed"
          | Ok _ | Error _ -> ());
          Result.map actions settled
        in
        if case.repeat && invoke case.change <> Ok [] then failwith "First invocation failed";
        let result = invoke case.change in
        if case.change = Stale_pending && invoke None_pending <> Ok [Exit_editing] then
          failwith "stale invocation blocked the next callback";
        result)

let channel_probe () =
  let socket = "ws://127.0.0.1:8799/chord" in
  let field name = Json.Array [|Json.String name|] in
  let manifest services =
    Plugin_manifest.validate (Json.Object [
      "id", Json.String "local-test"; "name", Json.String "Local"; "version", Json.String "1";
      "capabilities", field "local-services"; "localServices", Json.Object services])
  in
  let grant = match manifest ["commands", field "client"; "sockets", field socket] with
    | Ok { capabilities = [Local_services grant]; _ } -> grant
    | _ -> failwith "Local services manifest rejected" in
  List.iter (fun invalid ->
    if Result.is_ok (manifest invalid) then failwith "Unsafe service accepted")
    [[]; ["commands", field "/bin/sh"]; ["sockets", field "ws://127.0.0.1:80@elsewhere.io/"];
     ["sockets", field "ws://127.0.0.1:99999/"]; ["sockets", field "ws://localhost:9000/"]];
  let decode op args = decode_request ~operation:op (Json.Array args) in
  if decode 68 [|Json.String "client"; field "x\000y"|] <> Error Invalid_request ||
     decode 71 [|Json.Number 1.5|] <> Error Invalid_request then failwith "Bad channel arguments";
  let previous = !Plugin_broker.channel_services_hook in
  let called = ref false and started = ref false in
  Plugin_broker.channel_services_hook := Some {
    channel_open = (fun owner _ target ->
      if owner <> "local-test" || target <> Socket socket then failwith "Wrong owner or destination";
      called := true; Ok (11, fun () -> started := true));
    terminal_open = (fun _ _ _ _ -> failwith "Unexpected terminal");
    service_call = (fun ~timeout_ms:_ _ _ _ _ -> failwith "Unexpected service call");
    channel_exec = (fun _ _ _ _ -> failwith "Unexpected execution");
    channel_write = (fun _ _ ~binary:_ _ -> Error Invalid_request);
    channel_close = (fun _ _ -> false)
  };
  let broker = Plugin_broker.create () in
  let services : Plugin_broker.services = {
    get_editing_context = (fun () -> Ui_task.resolve (Ok context)); current = (fun () -> true) } in
  let run grants request =
    let session = Plugin_broker.open_session broker (get (plugin_id "local-test")) grants in
    let invocation = Plugin_broker.begin_invocation broker session services in
    let result = observe (Plugin_broker.dispatch broker session invocation request) in
    flush ();
    if !started then failwith "Started while the initiating invocation was active";
    Plugin_broker.cancel broker invocation;
    Plugin_broker.close_session broker session;
    Option.get !result in
  let grants = [Local_services grant] in
  if run [] (Channel_open (Socket socket)) <> Error Permission_denied ||
     run grants (Channel_open (Socket (socket ^ "/other"))) <> Error Permission_denied ||
     run grants (Terminal_open ("other", [])) <> Error Permission_denied ||
     run grants (Channel_exec ("other", [])) <> Error Permission_denied || !called
  then failwith "Manifest scope not enforced";
  ignore (get (run grants (get (decode 69 [|Json.String socket|]))));
  if not (!started && !called) then failwith "Missing socket callback";
  Plugin_broker.channel_services_hook := previous;
  print_endline "PASS local service grants and deferred start"

let network_probe () =
  let request_value ?(url = "https://api.example.com/v1/chat") ?body () =
    Json.Object
      ( [ "url", Json.String url
        ; "method", Json.String "POST"
        ; "headers", Json.Object [ "authorization", Json.String "Bearer test" ] ]
      @ match body with None -> [] | Some body -> [ "body", Json.String body ] )
  in
  let decoded = get (decode_network_request (request_value ())) in
  let network_grant ?(private_network = false) domains =
    Network { network_domains = domains; network_private = private_network }
  in
  if decoded.network_host <> "api.example.com" then failwith "network host parsing failed";
  if network_domain_matches "*.example.com" "example.com" then failwith "wildcard matched apex domain";
  if not (network_domain_matches "*.example.com" "api.example.com") then failwith "wildcard rejected subdomain";
  if decode_network_request (request_value ~url:"https://example.com\\evil.invalid/" ()) <> Error Invalid_request then
    failwith "ambiguous authority accepted";
  if decode_network_request (request_value ~url:"https://éxample.com/" ()) <> Error Invalid_request then
    failwith "non-ASCII authority accepted";
  if decode_network_request (request_value ~url:"file:///etc/passwd" ()) <> Error Invalid_request then
    failwith "non-http URL accepted";
  if decode_network_request (request_value ~url:"https://user@example.com/x" ()) <> Error Invalid_request then
    failwith "userinfo URL accepted";
  if decode_network_request (request_value ~body:(String.make (max_network_body_bytes + 1) 'x') ()) <> Error Resource_limit then
    failwith "oversized network body accepted";
  if utf8_byte_length "é" <> 2 || utf8_byte_length "🦉" <> 4 then
    failwith "native UTF-8 byte length miscounted";
  List.iter
    (fun host ->
      if not (network_private_host host) then failwith ("private network host accepted as public: " ^ host))
    [ "127.0.0.1"; "127.1"; "0x7f000001"; "0177.1"; "2130706433"; "10.0.0.1"; "172.16.0.1"; "192.168.0.1"
    ; "169.254.0.1"; "0.0.0.0"; "[::]"; "[::1]"; "[fe80::1]"; "[fc00::1]"; "[64:ff9b::a00:1]"
    ; "[::ffff:127.0.0.1]"; "localhost"; "printer"; "example.local"; "router.home.arpa" ];
  List.iter
    (fun host ->
      if network_private_host host then failwith ("public network host classified as private: " ^ host))
    [ "api.example.com"; "8.8.8.8"; "1.1.1.1"; "172.32.0.1"; "100.128.0.1"; "[2606:4700:4700::1111]"; "example.com" ];

  let manifest_with capabilities network =
    Plugin_manifest.validate
      (Json.Object
         ( [ "id", Json.String "network-probe"
           ; "name", Json.String "Network probe"
           ; "version", Json.String "1.0.0"
           ; "main", Json.String "main.js"
           ; "capabilities", Json.Array (Array.of_list (List.map (fun name -> Json.String name) capabilities)) ]
         @ network ))
  in
  let compatible version =
    Result.bind (manifest_with [] ["minHostVersion", Json.String version])
      (Plugin_manifest.check_host ~version:"2.10.3") in
  List.iter (fun required ->
    if Result.is_error (compatible required) then failwith ("compatible version rejected: " ^ required))
    ["2.9.99"; "2.10"; "2.10.3"];
  List.iter (fun required ->
    if compatible required <> Error (Plugin_manifest.Version_not_supported required) then
      failwith ("future version accepted: " ^ required))
    ["2.10.4"; "2.11"; "9999.0.0"];
  List.iter (fun required ->
    if compatible required <> Error (Plugin_manifest.Invalid_field "minHostVersion") then
      failwith ("invalid minimum accepted: " ^ required))
    ["2..3"; "x.y"; "-1.0"; "2.0.3.4"];
  (match manifest_with [ "network" ]
     [ "network", Json.Object [ "domains", Json.Array [| Json.String "API.EXAMPLE.com" |] ] ] with
   | Ok manifest when manifest.Plugin_manifest.capabilities = [network_grant [ "api.example.com" ]] -> ()
   | _ -> failwith "network manifest domains not validated");
  if manifest_with [ "network" ] [] <> Error (Plugin_manifest.Invalid_field "network") then
    failwith "network capability without domains accepted";
  (match manifest_with [ "network" ]
     [ "network", Json.Object
         [ "domains", Json.Array [| Json.String "API.EXAMPLE.com" |]
         ; "privateNetwork", Json.Bool true ] ] with
   | Ok manifest when manifest.Plugin_manifest.capabilities = [network_grant ~private_network:true [ "api.example.com" ]] -> ()
   | _ -> failwith "network manifest private opt-in not validated");
  if manifest_with [ "network" ]
     [ "network", Json.Object
         [ "domains", Json.Array [| Json.String "example.com" |]
         ; "privateNetwork", Json.String "yes" ] ]
     <> Error (Plugin_manifest.Invalid_field "network") then
    failwith "non-boolean privateNetwork accepted";
  if manifest_with [ "network" ]
     [ "network", Json.Object
         [ "domains", Json.Array [| Json.String "example.com" |]
         ; "private-network", Json.Bool true ] ]
     <> Error (Plugin_manifest.Invalid_field "network") then
    failwith "unknown network object key accepted";
  if manifest_with []
     [ "network", Json.Object [ "domains", Json.Array [| Json.String "example.com" |] ] ]
     <> Error (Plugin_manifest.Invalid_field "network") then
    failwith "network configuration without capability accepted";

  let broker = Plugin_broker.create () in
  let plugin = get (plugin_id "network-probe") in
  let services : Plugin_broker.services =
    { get_editing_context = (fun () -> Ui_task.resolve (Ok context)); current = (fun () -> true) }
  in
  let opened_session grants = Plugin_broker.open_session broker plugin grants in
  let invocation session = Plugin_broker.begin_invocation broker session services in
  let settle task =
    let observed = observe task in
    flush ();
    Option.get !observed
  in
  let response =
    { network_status = 200
    ; network_response_headers = [ "content-type", "application/json" ]
    ; network_response_body = "{\"ok\":true}"
    }
  in
  let started = ref false in
  let fetch_private = ref None in
  let stream_private = ref None in
  let services_hook = !Plugin_broker.network_services_hook in
  Plugin_broker.network_services_hook :=
    (fun () ->
      Some
        { Plugin_broker.network_fetch =
            (fun ~allow_private _ ->
              fetch_private := Some allow_private;
              Ui_task.resolve (Ok response))
        ; network_fetch_stream =
            (fun _plugin ~allow_private _request ->
              stream_private := Some allow_private;
              Ui_task.resolve (Ok (42, fun () -> started := true)))
        ; network_cancel_stream = (fun _plugin _stream -> true)
        });
  Fun.protect
    ~finally:(fun () -> Plugin_broker.network_services_hook := services_hook)
    (fun () ->
      let allowed_session = opened_session [network_grant [ "*.example.com" ]] in
      let allowed_invocation = invocation allowed_session in
      (match settle (Plugin_broker.dispatch broker allowed_session allowed_invocation (Network_fetch decoded)) with
       | Ok (Network_response reply) when reply.network_status = 200 -> ()
       | _ -> failwith "allowed network fetch rejected");

      let denied_session = opened_session [network_grant [ "other.example.com" ]] in
      let denied_invocation = invocation denied_session in
      if settle (Plugin_broker.dispatch broker denied_session denied_invocation (Network_fetch decoded)) <> Error Permission_denied then
        failwith "network domain allowlist not enforced";

      let stream_session = opened_session [network_grant [ "*.example.com" ]] in
      let stream_invocation = invocation stream_session in
      (match settle (Plugin_broker.dispatch broker stream_session stream_invocation (Network_fetch_stream decoded)) with
       | Ok (Network_stream_started 42) -> ()
       | _ -> failwith "stream registration failed");
      if !started then failwith "stream started before invocation retirement";
      Plugin_broker.cancel broker stream_invocation;
      if not !started then failwith "stream start hook did not run at invocation retirement";
      if !fetch_private <> Some false || !stream_private <> Some false then
        failwith "public network request did not use the default private policy";

      let loopback = get (decode_network_request (request_value ~url:"http://127.0.0.1:8787/v1" ())) in
      let private_denied_session = opened_session [network_grant [ "*" ]] in
      let private_denied_invocation = invocation private_denied_session in
      if settle (Plugin_broker.dispatch broker private_denied_session private_denied_invocation (Network_fetch loopback))
         <> Error Permission_denied then
        failwith "loopback fetch allowed without privateNetwork opt-in";
      if settle (Plugin_broker.dispatch broker private_denied_session private_denied_invocation (Network_fetch_stream loopback))
         <> Error Permission_denied then
        failwith "loopback stream allowed without privateNetwork opt-in";

      let wrong_domain_session = opened_session [network_grant ~private_network:true [ "example.com" ]] in
      let wrong_domain_invocation = invocation wrong_domain_session in
      if settle (Plugin_broker.dispatch broker wrong_domain_session wrong_domain_invocation (Network_fetch loopback))
         <> Error Permission_denied then
        failwith "privateNetwork bypassed the domain allowlist";

      let private_session = opened_session [network_grant ~private_network:true [ "*" ]] in
      let private_invocation = invocation private_session in
      (match settle (Plugin_broker.dispatch broker private_session private_invocation (Network_fetch loopback)) with
       | Ok (Network_response reply) when reply.network_status = 200 -> ()
       | _ -> failwith "loopback fetch rejected despite privateNetwork opt-in");
      if !fetch_private <> Some true then failwith "buffered transport did not receive private opt-in";
      started := false;
      (match settle (Plugin_broker.dispatch broker private_session private_invocation (Network_fetch_stream loopback)) with
       | Ok (Network_stream_started 42) -> ()
       | _ -> failwith "loopback stream rejected despite privateNetwork opt-in");
      if !stream_private <> Some true then failwith "streaming transport did not receive private opt-in";
      Plugin_broker.cancel broker private_invocation;

      Plugin_broker.close_session broker private_session;
      Plugin_broker.close_session broker wrong_domain_session;
      Plugin_broker.close_session broker private_denied_session;
      Plugin_broker.close_session broker stream_session;
      Plugin_broker.close_session broker denied_session;
      Plugin_broker.close_session broker allowed_session);
  Printf.printf "PASS network validation and broker probes\n%!"


let invocation_survival_probe () =
  let broker = Plugin_broker.create () in
  let plugin = get (plugin_id "invocation-survival-probe") in
  let session = Plugin_broker.open_session broker plugin [Editor_command] in
  let runtime = get (Quickjs_runtime.create broker session) in
  Fun.protect ~finally:(fun () -> Quickjs_runtime.close runtime; flush ()) (fun () ->
    let source =
      {|let invocations = 0;
        export async function run(host) {
          invocations++;
          if (invocations === 1) await host.getEditingContext();
          return [];
        }|}
    in
    match Quickjs_runtime.load runtime ~source with
    | Error error -> failwith ("survival probe load: " ^ error_name error)
    | Ok callback ->
        let services : Plugin_broker.services =
          { get_editing_context = (fun () -> Ui_task.resolve (Ok context))
          ; current = (fun () -> true) }
        in
        let invoke_once () =
          let invocation = Plugin_broker.begin_invocation broker session services in
          let observed = observe (Quickjs_runtime.invoke_command runtime invocation callback) in
          until runtime (fun () -> Option.is_some !observed);
          Option.get !observed
        in
        if invoke_once () <> Error Permission_denied then
          failwith "permission rejection did not settle as a typed invocation error";
        (match invoke_once () with
         | Ok program when actions program = [] -> ()
         | Ok _ -> failwith "survival probe returned unexpected actions"
         | Error error -> failwith ("permission rejection poisoned the runtime: " ^ error_name error));
        Printf.printf "PASS typed invocation failure leaves runtime usable\n%!")

let callback_slot_probe () =
  let broker = Plugin_broker.create () in
  let plugin = get (plugin_id "callback-slot-probe") in
  (* Editor_command only because the probe reports the slot it allocated
     through a command program; slot allocation itself needs no capability. *)
  let session = Plugin_broker.open_session broker plugin [Editor_command] in
  let runtime = get (Quickjs_runtime.create broker session) in
  Fun.protect ~finally:(fun () -> Quickjs_runtime.close runtime; flush ()) (fun () ->
    let source =
      {|let first = 0;
        export async function run(host) {
          if (first === 0) {
            const slot = (await host.allocateCallback(() => [])).slot;
            const other = (await host.allocateCallback(() => [])).slot;
            if (slot === other) throw new Error("slots collided");
            first = slot;
            return [{kind: "insertText", text: String(slot)}];
          }
          await host.releaseCallbacks([first]);
          const reused = (await host.allocateCallback(() => [])).slot;
          if (reused !== first) throw new Error("released slot was not reused");
          await host.releaseCallbacks([first]);
          return [];
        }|}
    in
    match Quickjs_runtime.load runtime ~source with
    | Error error -> failwith ("callback slot probe load: " ^ error_name error)
    | Ok callback ->
        let services : Plugin_broker.services =
          { get_editing_context = (fun () -> Ui_task.resolve (Ok context))
          ; current = (fun () -> true) }
        in
        let invoke () =
          let invocation = Plugin_broker.begin_invocation broker session services in
          let observed = observe (Quickjs_runtime.invoke_command runtime invocation callback) in
          until runtime (fun () -> Option.is_some !observed);
          Option.get !observed
        in
        let slot =
          match invoke () with
          | Ok program -> (
              match actions program with
              | [ Insert_text text ] -> int_of_string text
              | _ -> failwith "callback slot probe returned unexpected actions")
          | Error error -> failwith ("callback slot probe: " ^ error_name error)
        in
        (* [callback_count] is owner-scoped, so assert through the same predicate
           the runtime exposes rather than reconstructing a callback id. *)
        if Plugin_protocol.callback_slot (get (Quickjs_runtime.event_callback runtime slot)) <> slot then
          failwith "live callback slot was not invocable";
        (match invoke () with
         | Ok program when actions program = [] -> ()
         | Ok _ -> failwith "callback slot probe returned unexpected actions"
         | Error error -> failwith ("callback slot reuse: " ^ error_name error));
        if Quickjs_runtime.event_callback runtime slot <> Error Invalid_request then
          failwith "released callback slot stayed invocable";
        Printf.printf "PASS released callback slots are reusable\n%!")

let host_method_probe () =
  let table = Plugin_protocol.host_methods in
  let unique field values =
    List.length (List.sort_uniq compare values) = List.length values in
  if not (unique (fun m -> m.Plugin_protocol.host_method_name) table) then
    failwith "host method names are not unique";
  if not (unique (fun m -> m.Plugin_protocol.host_method_operation) table) then
    failwith "host method operations are not unique";
  List.iter (fun method_ ->
    let arguments = method_.Plugin_protocol.host_method_arguments in
    let callback = method_.Plugin_protocol.host_method_callback_argument in
    if arguments < 0 || callback < -1 || callback >= arguments then
      failwith ("invalid host method arity for " ^ method_.Plugin_protocol.host_method_name);
    let expected_budget =
      if method_.Plugin_protocol.host_method_name = "setUiTree"
      then Plugin_protocol.Ui_tree_budget
      else Plugin_protocol.Rpc_budget
    in
    if method_.Plugin_protocol.host_method_budget <> expected_budget then
      failwith ("unexpected wire budget class for " ^ method_.Plugin_protocol.host_method_name))
    table;
  let expected =
    List.map (fun method_ ->
      Printf.sprintf "[\"%s\",%d]"
        method_.Plugin_protocol.host_method_name
        method_.Plugin_protocol.host_method_arguments)
      table
    |> String.concat "," in
  let source =
    Printf.sprintf
      {|export function run(host) {
          const expected = [%s];
          for (const [name, arity] of expected) {
            if (typeof host[name] !== "function") throw new Error("missing " + name);
            if (host[name].length !== arity) throw new Error("arity " + name + " " + host[name].length);
          }
          return [];
        }|} expected in
  let broker = Plugin_broker.create () in
  let plugin = get (plugin_id "host-method-probe") in
  let session = Plugin_broker.open_session broker plugin [Editor_command] in
  let runtime = get (Quickjs_runtime.create broker session) in
  Fun.protect ~finally:(fun () -> Quickjs_runtime.close runtime; flush ()) (fun () ->
    match Quickjs_runtime.load runtime ~source with
    | Error error -> failwith ("host method probe load: " ^ error_name error)
    | Ok callback ->
        let services : Plugin_broker.services =
          { get_editing_context = (fun () -> Ui_task.resolve (Ok context))
          ; current = (fun () -> true) }
        in
        let invocation = Plugin_broker.begin_invocation broker session services in
        let observed = observe (Quickjs_runtime.invoke_command runtime invocation callback) in
        until runtime (fun () -> Option.is_some !observed);
        (match Option.get !observed with
         | Ok program when actions program = [] -> ()
         | Ok _ -> failwith "host method probe returned unexpected actions"
         | Error error -> failwith ("host method probe: " ^ error_name error));
        Printf.printf "PASS host method table matches the JS host surface\n%!")

let media_url_of node =
  let open Plugin_ui in
  match node with
  | Media media -> media.media_source
  | _ -> failwith "expected media node"

let media_redirect_probe () =
  let broker = Plugin_broker.create () in
  let plugin = get (plugin_id "media-redirect-probe") in
  let services : Plugin_broker.services =
    { get_editing_context = (fun () -> Ui_task.resolve (Ok context)); current = (fun () -> true) }
  in
  let network_grant domains = Network { network_domains = domains; network_private = false } in
  let probes = ref 0 in
  let scripted = Hashtbl.create 8 in
  let script url status headers = Hashtbl.replace scripted url (status, headers) in
  script "https://cdn.example.com/video.mp4" 302 [ "location", "https://cdn2.example.com/final.mp4" ];
  script "https://cdn2.example.com/final.mp4" 200 [];
  script "https://cdn.example.com/relative.mp4" 302 [ "location", "/media/final.mp4" ];
  script "https://cdn.example.com/media/final.mp4" 200 [];
  script "https://cdn.example.com/query.mp4?x=1" 302 [ "location", "?v=2" ];
  script "https://cdn.example.com/query.mp4?v=2" 200 [];
  script "https://cdn.example.com/a/b/media.mp4" 302 [ "location", "../final.mp4" ];
  script "https://cdn.example.com/a/final.mp4" 200 [];
  script "https://cdn.example.com/private.mp4" 302 [ "location", "http://192.168.1.10/x.mp4" ];
  script "https://cdn.example.com/offgrant.mp4" 302 [ "location", "https://evil.example.net/x.mp4" ];
  script "https://cdn.example.com/direct.mp4" 200 [];
  let services_hook = !Plugin_broker.network_services_hook in
  Plugin_broker.network_services_hook :=
    (fun () ->
      Some
        { Plugin_broker.network_fetch =
            (fun ~allow_private:_ request ->
              incr probes;
              match Hashtbl.find_opt scripted request.network_url with
              | Some (network_status, network_response_headers) ->
                  Ui_task.resolve
                    (Ok { network_status; network_response_headers; network_response_body = "" })
              | None -> Ui_task.resolve (Error Runtime_failure))
        ; network_fetch_stream = (fun _plugin ~allow_private:_ _request -> Ui_task.resolve (Error Unsupported))
        ; network_cancel_stream = (fun _plugin _stream -> false)
        });
  Fun.protect
    ~finally:(fun () -> Plugin_broker.network_services_hook := services_hook)
    (fun () ->
      let session = Plugin_broker.open_session broker plugin [Editor_command; network_grant [ "*.example.com" ]] in
      let invocation = Plugin_broker.begin_invocation broker session services in
      let settle task =
        let observed = observe task in
        flush ();
        Option.get !observed
      in
      let descriptor = get (surface_descriptor (Json.Object
        [ "key", Json.String "main"; "title", Json.String "Main"; "kind", Json.String "popup" ])) in
      (match settle (Plugin_broker.dispatch broker session invocation (Register_surface descriptor)) with
       | Ok Surface_registered -> ()
       | Error error -> failwith ("surface registration failed: " ^ error_name error)
       | Ok _ -> failwith "surface registration unexpected reply");
      if Plugin_broker.activate_commands broker session <> Ok () then failwith "activation failed";
      let media_tree url =
        Json.Object
          [ "type", Json.String "media"; "kind", Json.String "video"; "url", Json.String url ]
      in
      let set_tree url =
        settle (Plugin_broker.dispatch broker session invocation (Set_ui_tree ("main", media_tree url)))
      in
      let set_popover open_ =
        let tree = Json.Object
          [ "type", Json.String "popover"; "open", Json.Bool open_
          ; "trigger", Json.Object ["type", Json.String "text"; "content", Json.String "Show"]
          ; "content", media_tree "https://cdn.example.com/offgrant.mp4"
          ; "onDismiss", Json.Object ["slot", Json.Number 1.] ] in
        settle (Plugin_broker.dispatch broker session invocation (Set_ui_tree ("main", tree)))
      in
      if set_popover false <> Ok Ui_tree_updated || !probes <> 0 then
        failwith "closed popover must not probe hidden media";
      if set_popover true <> Error Invalid_request || !probes <> 1 then
        failwith "open popover must validate the media redirect";
      (match set_tree "https://cdn.example.com/video.mp4" with
       | Ok Ui_tree_updated -> ()
       | Error error -> failwith ("granted redirect chain rejected: " ^ error_name error)
       | Ok _ -> failwith "granted redirect chain unexpected reply");
      (match Plugin_broker.surface_tree broker session ~key:"main" with
       | Some node when media_url_of node = "https://cdn2.example.com/final.mp4" -> ()
       | Some _ -> failwith "media source not rewritten to validated final url"
       | None -> failwith "media tree missing after update");
      (match set_tree "https://cdn.example.com/relative.mp4" with
       | Ok Ui_tree_updated -> ()
       | _ -> failwith "relative redirect chain rejected");
      (match Plugin_broker.surface_tree broker session ~key:"main" with
       | Some node when media_url_of node = "https://cdn.example.com/media/final.mp4" -> ()
       | _ -> failwith "relative redirect not resolved against the media url");
      (match set_tree "https://cdn.example.com/query.mp4?x=1" with
       | Ok Ui_tree_updated -> ()
       | _ -> failwith "query-only redirect chain rejected");
      (match Plugin_broker.surface_tree broker session ~key:"main" with
       | Some node when media_url_of node = "https://cdn.example.com/query.mp4?v=2" -> ()
       | _ -> failwith "query-only redirect did not preserve the media path");
      (match set_tree "https://cdn.example.com/a/b/media.mp4" with
       | Ok Ui_tree_updated -> ()
       | _ -> failwith "dot-segment redirect chain rejected");
      (match Plugin_broker.surface_tree broker session ~key:"main" with
       | Some node when media_url_of node = "https://cdn.example.com/a/final.mp4" -> ()
       | _ -> failwith "dot-segment redirect not resolved by RFC 3986 rules");
      if set_tree "https://cdn.example.com/private.mp4" <> Error Invalid_request then
        failwith "redirect onto a private host accepted";
      if set_tree "https://cdn.example.com/offgrant.mp4" <> Error Invalid_request then
        failwith "redirect off the network grant accepted";
      (match set_tree "https://cdn.example.com/direct.mp4" with
       | Ok Ui_tree_updated -> ()
       | _ -> failwith "direct media rejected");
      (match Plugin_broker.surface_tree broker session ~key:"main" with
       | Some node when media_url_of node = "https://cdn.example.com/direct.mp4" -> ()
       | _ -> failwith "direct media source rewritten");
      Plugin_broker.close_session broker session;

      (* A reloaded plugin with a narrower grant must not inherit the earlier
         session's cached redirect target. The original URL remains granted,
         but its playback target no longer is. *)
      let narrowed_session =
        Plugin_broker.open_session broker plugin [Editor_command; network_grant [ "cdn.example.com" ]]
      in
      let narrowed_invocation = Plugin_broker.begin_invocation broker narrowed_session services in
      (match settle (Plugin_broker.dispatch broker narrowed_session narrowed_invocation (Register_surface descriptor)) with
       | Ok Surface_registered -> ()
       | _ -> failwith "narrowed surface registration failed");
      if Plugin_broker.activate_commands broker narrowed_session <> Ok () then
        failwith "narrowed activation failed";
      if settle (Plugin_broker.dispatch broker narrowed_session narrowed_invocation
                   (Set_ui_tree ("main", media_tree "https://cdn.example.com/video.mp4")))
         <> Error Invalid_request then
        failwith "narrowed network grant reused a cached off-grant playback url";
      Plugin_broker.close_session broker narrowed_session);
  Printf.printf "PASS media redirect resolution broker probe\n%!"

let macro_generation_lifecycle_probe () =
  let broker = Plugin_broker.create () in
  let plugin = get (plugin_id "macro-generation-probe") in
  let key = "macro-stale" in
  let media_url = "https://cdn.example.com/pending.mp4" in
  let services : Plugin_broker.services =
    { get_editing_context = (fun () -> Ui_task.resolve (Ok context)); current = (fun () -> true) }
  in
  let session =
    Plugin_broker.open_session ~renderers:[ "macro-probe" ] broker plugin
      [ Editor_command; Network { network_domains = [ "cdn.example.com" ]; network_private = false } ]
  in
  let invocation = Plugin_broker.begin_invocation broker session services in
  let settle task =
    let observed = observe task in
    flush ();
    Option.get !observed
  in
  if Plugin_broker.activate_commands broker session <> Ok () then failwith "macro activation failed";
  let pending_fetch, resolve_fetch, _ = Ui_task.pending () in
  let services_hook = !Plugin_broker.network_services_hook in
  Plugin_broker.network_services_hook :=
    (fun () ->
      Some
        { Plugin_broker.network_fetch =
            (fun ~allow_private:_ request ->
              if request.network_url <> media_url then failwith "unexpected macro media probe";
              pending_fetch)
        ; network_fetch_stream = (fun _plugin ~allow_private:_ _request -> Ui_task.resolve (Error Unsupported))
        ; network_cancel_stream = (fun _plugin _stream -> false)
        });
  Fun.protect
    ~finally:(fun () ->
      Plugin_broker.network_services_hook := services_hook;
      Plugin_broker.close_session broker session)
    (fun () ->
      Plugin_broker.retain_macro_slot plugin key;
      let media_tree =
        Json.Object
          [ "type", Json.String "media"; "kind", Json.String "video"; "url", Json.String media_url ]
      in
      let stale_result = observe (Plugin_broker.dispatch broker session invocation (Set_ui_tree (key, media_tree))) in
      flush ();
      if !stale_result <> None then failwith "pending media resolution settled early";
      Plugin_broker.release_macro_slot plugin key;
      Plugin_broker.retain_macro_slot plugin key;
      let text_tree = Json.Object [ "type", Json.String "text"; "content", Json.String "newer" ] in
      (match settle (Plugin_broker.dispatch broker session invocation (Set_ui_tree (key, text_tree))) with
       | Ok Ui_tree_updated -> ()
       | _ -> failwith "replacement macro tree rejected");
      resolve_fetch
        (Ok
           { network_status = 200
           ; network_response_headers = []
           ; network_response_body = ""
           });
      flush ();
      (match Plugin_broker.macro_tree_for plugin key with
       | Some (Plugin_ui.Text _) -> ()
       | Some _ -> failwith "stale media resolution overwrote the replacement macro tree"
       | None -> failwith "replacement macro tree missing");
      Plugin_broker.release_macro_slot plugin key);
  Printf.printf "PASS macro generation lifecycle broker probe\n%!"

let settings_upgrade_probe () =
  let module B = Plugin_broker in
  let broker = B.create () in
  let plugin = get (plugin_id "upgrade") in
  let session = B.open_session broker plugin [] in
  let invocation = B.begin_invocation broker session
    { current = (fun () -> true); get_editing_context = (fun () -> Ui_task.resolve (Error Unsupported)) } in
  let call request =
    let result = observe (B.dispatch broker session invocation request) in
    flush (); get (Option.get !result) in
  let schema = Json.(Array [|Array [|
    Object ["key", String "flag"; "type", String "boolean"; "default", Bool false];
    Object ["key", String "color"; "type", String "enum"; "choices", Array [|String "red"|];
            "default", String "red"];
    Object ["key", String "count"; "type", String "number"; "default", Number 0.];
    Object ["key", String "unset"; "type", String "string"]|]|]) in
  let previous = !B.settings_load_hook in
  Fun.protect ~finally:(fun () -> B.settings_load_hook := previous) (fun () ->
    B.settings_load_hook := (fun _ ->
      ["flag", Json.String "false"; "color", String "green"; "count", Number 7.;
       "unset", Bool true; "removed", String "old"]);
    ignore (call (get (decode_request ~operation:38 schema))));

  let expected = ["flag", Json.Bool false; "color", Json.String "red"; "count", Json.Number 7.] in
  if call Get_settings <> Settings (Json.Object expected) then failwith "incompatible stored settings";
  let snapshot = B.settings_snapshot broker session |> List.map (fun (entry,v) -> settings_key entry, v) in
  if snapshot <> expected @ ["unset", Json.Null] then failwith "manager disagrees with SDK";
  B.close_session broker session;
  print_endline "PASS settings upgrades retain compatible values and use declared defaults"

let context_menu_protocol_probe () =
  let op = host_method_operation "showContextMenu" in
  let decode descriptor = decode_request ~operation:op (Json.Array [| descriptor |]) in
  let action ?icon ?shortcut ?tone ?disabled id label =
    Json.Object
      ([ "id", Json.String id; "label", Json.String label ]
       @ Option.fold ~none:[] ~some:(fun v -> [ "icon", Json.String v ]) icon
       @ Option.fold ~none:[] ~some:(fun v -> [ "shortcut", Json.String v ]) shortcut
       @ Option.fold ~none:[] ~some:(fun v -> [ "tone", Json.String v ]) tone
       @ Option.fold ~none:[] ~some:(fun v -> [ "disabled", Json.Bool v ]) disabled)
  in
  let sep = Json.Object [ "type", Json.String "separator" ] in
  let menu ?(x = 120.5) ?(y = 240.) ?on_dismiss items =
    Json.Object
      ([ "x", Json.Number x; "y", Json.Number y
       ; "items", Json.Array (Array.of_list items)
       ; "onSelect", Json.Number 3. ]
       @ Option.fold ~none:[] ~some:(fun s -> [ "onDismiss", Json.Number s ]) on_dismiss)
  in
  (match decode (menu ~on_dismiss:4.
       [ action ~icon:"edit" ~shortcut:"Cmd+E" "edit" "Edit"
       ; sep
       ; action ~icon:"trash" ~tone:"destructive" ~disabled:true "delete" "Delete" ]) with
   | Ok (Show_context_menu req) ->
       if req.menu_x <> 120.5 || req.menu_y <> 240.
          || req.menu_on_select <> 3 || req.menu_on_dismiss <> Some 4
          || List.length req.menu_items <> 3 then
         failwith "context menu decoded fields mismatch"
   | Ok _ -> failwith "unexpected request variant"
   | Error err -> failwith ("valid context menu rejected: " ^ error_name err));
  (match decode (menu [ action "only" "Only" ]) with
   | Ok (Show_context_menu req) when req.menu_on_dismiss = None -> ()
   | _ -> failwith "context menu without onDismiss rejected");
  let expect_err name expected descriptor =
    if decode descriptor <> Error expected then
      failwith ("context menu " ^ name ^ " did not fail with " ^ error_name expected)
  in
  expect_err "empty items" Invalid_request (menu []);
  expect_err "separator-only items" Invalid_request (menu [ sep ]);
  expect_err "too many items" Resource_limit
    (menu (List.init (max_context_menu_items + 1) (fun i -> action ("id-" ^ string_of_int i) "Item")));
  expect_err "duplicate ids" Invalid_request (menu [ action "dup" "One"; action "dup" "Two" ]);
  expect_err "invalid icon" Invalid_request (menu [ action ~icon:"BAD_ICON!" "a" "A" ]);
  expect_err "invalid tone" Invalid_request (menu [ action ~tone:"danger" "a" "A" ]);
  expect_err "negative x" Invalid_request (menu ~x:(-1.) [ action "a" "A" ]);
  expect_err "out-of-range y" Invalid_request (menu ~y:50000. [ action "a" "A" ]);
  expect_err "nan coord" Invalid_request (menu ~x:Float.nan [ action "a" "A" ]);
  expect_err "infinity coord" Invalid_request (menu ~y:Float.infinity [ action "a" "A" ]);
  expect_err "separator with extra field" Invalid_request
    (menu [ action "a" "A"; Json.Object [ "type", Json.String "separator"; "id", Json.String "s" ] ]);
  expect_err "unknown top-level key" Invalid_request
    (Json.Object [ "x", Json.Number 10.; "y", Json.Number 20.; "items", Json.Array [| action "a" "A" |];
                   "onSelect", Json.Number 1.; "extra", Json.Bool true ]);
  expect_err "control char in label" Invalid_request (menu [ action "a" "Bad\nLabel" ]);
  (* End-to-end QuickJS -> broker hook dispatch with live callback slot *)
  let received = ref None in
  let previous_hook = !Plugin_broker.context_menu_hook in
  Plugin_broker.context_menu_hook := (fun plugin req ->
    received := Some (plugin_id_value plugin, req);
    Ok ());
  Fun.protect ~finally:(fun () -> Plugin_broker.context_menu_hook := previous_hook) (fun () ->
    let result =
      execute
        (case "context menu host hook dispatch"
           {|export async function run(host) {
             const {slot} = await host.allocateCallback(() => []);
             await host.showContextMenu({
               x: 42, y: 84,
               items: [
                 { id: "open", label: "Open", icon: "external-link", shortcut: "Enter" },
                 { type: "separator" },
                 { id: "delete", label: "Delete", tone: "destructive", disabled: false }
               ],
               onSelect: slot,
               onDismiss: slot
             });
             return [];
           }|} (Ok []))
    in
    if result <> Ok [] then failwith "context menu QuickJS dispatch failed";
    match !received with
    | Some ("bridge-test", req)
      when req.menu_x = 42. && req.menu_y = 84.
           && req.menu_on_select >= 1 && req.menu_on_dismiss = Some req.menu_on_select
           && List.length req.menu_items = 3 -> ()
    | _ -> failwith "context menu hook did not receive expected request");
  print_endline "PASS context menu protocol and bridge probe"


let plugin_info_workspace_operations_probe () =
  let module B = Plugin_broker in
  let previous = !B.workspace_hook in
  let operations_of json =
    match Json.get "workspace" json with
    | Some workspace -> (
        match Json.get "operations" workspace with
        | Some (Json.Array items) ->
            Array.to_list items
            |> List.map (function
                 | Json.String name -> name
                 | _ -> failwith "non-string workspace operation")
        | _ -> failwith "missing workspace.operations")
    | None -> failwith "missing workspace field in plugin info"
  in
  let fetch_plugin_info grants =
    let broker = B.create () in
    let plugin = get (plugin_id "workspace-cap-probe") in
    let session = B.open_session broker plugin grants in
    let services : B.services =
      { current = (fun () -> true)
      ; get_editing_context = (fun () -> Ui_task.resolve (Error Unsupported)) }
    in
    let invocation = B.begin_invocation broker session services in
    let observed = observe (B.dispatch broker session invocation Get_plugin_info) in
    flush ();
    let reply = get (Option.get !observed) in
    B.close_session broker session;
    reply_value reply
  in
  let fetch_via_quickjs grants =
    let broker = B.create () in
    let plugin = get (plugin_id "workspace-cap-qjs") in
    let session = B.open_session broker plugin grants in
    let runtime = get (Quickjs_runtime.create broker session) in
    let source =
      {|export async function run(host) {
          const info = await host.getPluginInfo();
          const has = info.workspace.operations.includes("Workspace.openPane");
          return [{ kind: "insertText", text: String(has) + ":" + String(info.workspace.granted) }];
        }|}
    in
    Fun.protect ~finally:(fun () -> Quickjs_runtime.close runtime; flush ()) (fun () ->
      let callback = get (Quickjs_runtime.load runtime ~source) in
      let services : B.services =
        { current = (fun () -> true)
        ; get_editing_context = (fun () -> Ui_task.resolve (Ok context)) }
      in
      let invocation = B.begin_invocation broker session services in
      let observed = observe (Quickjs_runtime.invoke_command runtime invocation callback) in
      until runtime (fun () -> Option.is_some !observed);
      match get (Option.get !observed) |> actions with
      | [Insert_text text] -> text
      | _ -> failwith "unexpected quickjs plugin info result")
  in
  Fun.protect ~finally:(fun () -> B.workspace_hook := previous) (fun () ->
    B.workspace_hook := None;
    let without_hook = fetch_plugin_info [Editor_command] in
    let ops_without = operations_of without_hook in
    if List.mem "Workspace.openPane" ops_without then
      failwith "Workspace.openPane must be omitted when workspace_hook is unavailable";
    if not (List.mem "UI.pane" ops_without && List.mem "Workspace.snapshot" ops_without) then
      failwith "existing workspace operations missing when workspace_hook is None";
    if fetch_via_quickjs [Editor_command] <> "false:true" then
      failwith "QuickJS getPluginInfo advertised Workspace.openPane without workspace_hook";

    B.workspace_hook := Some (fun ~titles:_ _ _ _ -> Ok Json.Null);
    let with_hook = fetch_plugin_info [Editor_command] in
    let ops_with = operations_of with_hook in
    if not (List.mem "Workspace.openPane" ops_with) then
      failwith "Workspace.openPane must be advertised when workspace_hook is installed";
    let with_hook_ungranted = fetch_plugin_info [] in
    if not (List.mem "Workspace.openPane" (operations_of with_hook_ungranted)) then
      failwith "Workspace.openPane support should be discoverable independently of grants";
    if fetch_via_quickjs [Editor_command] <> "true:true" then
      failwith "QuickJS getPluginInfo omitted Workspace.openPane when workspace_hook is installed");
  print_endline "PASS plugin info advertises Workspace.openPane iff workspace_hook is installed"

let ui_tree_budget_probe () =
  (* Protocol decoder decouples setUiTree (op 37) from generic validate_value
     while keeping surface-key validation and generic RPC depth enforcement. *)
  let rec nest_column depth leaf =
    if depth = 0 then leaf
    else Json.Object [ "type", Json.String "column"; "children", Json.Array [| nest_column (depth - 1) leaf |] ]
  in
  let deep_64 = nest_column 64 (Json.Object [ "type", Json.String "text"; "content", Json.String "leaf" ]) in
  (match decode_request ~operation:37 (Json.Array [| Json.String "board"; deep_64 |]) with
   | Ok (Set_ui_tree ("board", tree)) -> (
       match Plugin_ui.decode tree with
       | Ok _ -> ()
       | Error error -> failwith ("deep 64 UI tree failed Plugin_ui.decode: " ^ Plugin_ui.error_name error))
   | Ok _ -> failwith "unexpected decoded request for op 37"
   | Error error -> failwith ("op 37 rejected deep 64 UI tree: " ^ error_name error));
  (match decode_request ~operation:37 (Json.Array [| Json.String ":42"; deep_64 |]) with
   | Ok (Set_ui_tree (":42", _)) -> ()
   | _ -> failwith "op 37 rejected valid opening key");
  List.iter (fun bad_key ->
    if decode_request ~operation:37 (Json.Array [| Json.String bad_key; deep_64 |]) <> Error Invalid_request then
      failwith ("op 37 accepted invalid surface key: " ^ bad_key))
    [ ""; "bad/key"; ":0"; ":abc" ];
  (* Op 37 still enforces UI wire bounds for non-QuickJS callers (e.g. webview):
     >1 MiB total bytes, >256 JSON depth, >64 KiB string, Float.nan/infinity,
     and duplicate JSON object keys must all fail closed. *)
  let huge_ui_children =
    Array.init 20 (fun _ -> Json.Object [ "type", Json.String "text"; "content", Json.String (String.make 60000 'x') ])
  in
  if decode_request ~operation:37
       (Json.Array [| Json.String "board"; Json.Object [ "type", Json.String "column"; "children", Json.Array huge_ui_children ] |])
     <> Error Resource_limit then
    failwith "op 37 did not reject >1 MiB UI tree payload";
  let deep_over_wire = nest_column 130 (Json.Object [ "type", Json.String "text"; "content", Json.String "leaf" ]) in
  if decode_request ~operation:37 (Json.Array [| Json.String "board"; deep_over_wire |]) <> Error Resource_limit then
    failwith "op 37 did not reject >256 JSON depth UI tree payload";
  if decode_request ~operation:37
       (Json.Array [| Json.String "board"; Json.Object [ "type", Json.String "text"; "content", Json.String (String.make 65537 'x') ] |])
     <> Error Resource_limit then
    failwith "op 37 did not reject >64 KiB string in UI tree payload";
  if decode_request ~operation:37
       (Json.Array [| Json.String "board"; Json.Object [ "type", Json.String "text"; "content", Json.String "x"; "size", Json.Number Float.nan ] |])
     <> Error Invalid_request then
    failwith "op 37 did not reject Float.nan in UI tree payload";
  if decode_request ~operation:37
       (Json.Array [| Json.String "board"; Json.Object [ "type", Json.String "column"; "gap", Json.Number Float.infinity; "children", Json.Array [||] ] |])
     <> Error Invalid_request then
    failwith "op 37 did not reject Float.infinity in UI tree payload";
  if decode_request ~operation:37
       (Json.Array [| Json.String "board"; Json.Object [ "type", Json.String "text"; "content", Json.String "a"; "content", Json.String "b" ] |])
     <> Error Invalid_request then
    failwith "op 37 did not reject duplicate object keys in UI tree payload";
  let rec nest_generic depth =
    if depth = 0 then Json.String "leaf"
    else Json.Object [ "next", nest_generic (depth - 1) ]
  in
  if decode_request ~operation:40 (Json.Array [| Json.String "deep"; nest_generic 17 |]) <> Error Resource_limit then
    failwith "generic RPC did not enforce max_depth = 16 in decode_request";

  (* End-to-end QuickJS bridge probe on one live runtime:
     1. Realistic nested board tree (JSON depth >= 24) succeeds.
     2. Deep UI trees up to UI depth 60 (with callback) and 64 succeed.
     3. Large board tree exceeding generic max_nodes (4096) & max_message_bytes (64KiB)
        and string exceeding generic max_string_bytes (32KiB) succeed.
     4. Non-UI RPC still enforces generic max_depth = 16.
     5. Oversized / too-deep setUiTree payloads (both Plugin_ui and C wire limits)
        reject ONLY that request's Promise without crashing/closing the runtime.
     6. Deeply cyclic JS objects (both generic RPC and >16-deep setUiTree) reject
        cleanly, and failed callback-taking requests do not leak callback slots.
     7. Subsequent calls and a second invocation on the same runtime still succeed. *)
  let broker = Plugin_broker.create () in
  let plugin = get (plugin_id "ui-tree-budget-probe") in
  let session = Plugin_broker.open_session broker plugin [ Editor_command ] in
  let runtime = get (Quickjs_runtime.create broker session) in
  Fun.protect ~finally:(fun () -> Quickjs_runtime.close runtime; flush ()) (fun () ->
    let source =
      {|let invocation = 0;
        function jsonDepth(value) {
          if (value === null || typeof value !== "object") return 0;
          let deepest = 0;
          const items = Array.isArray(value) ? value : Object.values(value);
          for (const item of items) {
            const d = 1 + jsonDepth(item);
            if (d > deepest) deepest = d;
          }
          return deepest;
        }
        function wrapColumns(depth, leaf) {
          let node = leaf;
          for (let i = 0; i < depth; i++) node = { type: "column", children: [node] };
          return node;
        }
        async function expectReject(promise, expected, label) {
          let caught = null;
          try {
            await promise;
          } catch (error) {
            caught = error;
          }
          if (caught !== expected) {
            throw new Error(label + ": expected " + expected + ", got " + String(caught));
          }
        }
        export async function run(host) {
          invocation++;
          if (invocation === 1) {
            await host.registerSurface({ key: "board", title: "Board", kind: "pane" });
            const { slot } = await host.allocateCallback(() => []);

            // 1. Realistic nested board tree reaching JSON depth >= 24 (including [key, tree]).
            const cardLeaf = {
              type: "column",
              gap: 4,
              children: [
                {
                  type: "rich-text",
                  runs: [
                    { kind: "text", text: "Card title", bold: true },
                    { kind: "link", text: "Ref", target: { kind: "page", name: "Roadmap" } },
                  ],
                },
                {
                  type: "row",
                  gap: 6,
                  children: [
                    {
                      type: "column",
                      children: [
                        {
                          type: "row",
                          children: [
                            { type: "button", label: "Open", onPress: { slot } },
                          ],
                        },
                      ],
                    },
                  ],
                },
              ],
            };
            const card = {
              type: "drag-source",
              key: "card-1",
              group: "board",
              child: {
                type: "column",
                padding: 8,
                cornerRadius: 6,
                children: [
                  { type: "row", children: [cardLeaf] },
                ],
              },
            };
            const lane = {
              type: "column",
              width: 280,
              gap: 8,
              children: [
                { type: "text", content: "In Progress", weight: 600 },
                {
                  type: "drop-target",
                  key: "lane-1",
                  group: "board",
                  child: {
                    type: "column",
                    gap: 6,
                    children: [card],
                  },
                },
              ],
            };
            const boardTree = {
              type: "column",
              padding: 12,
              children: [
                {
                  type: "scroll",
                  orientation: "horizontal",
                  child: {
                    type: "row",
                    gap: 12,
                    children: [
                      { type: "column", children: [lane] },
                    ],
                  },
                },
              ],
            };
            const wireDepth = 1 + jsonDepth(boardTree);
            if (wireDepth < 24) throw new Error("expected board wire depth >= 24, got " + wireDepth);
            await host.setUiTree("board", boardTree);

            // 2. Deep UI trees up to UI depth 60 (with callback) and 64 (exact Plugin_ui cap).
            const tree60 = wrapColumns(60, { type: "button", label: "Deep", onPress: { slot } });
            await host.setUiTree("board", tree60);
            const tree64 = wrapColumns(64, { type: "text", content: "depth-64-ok" });
            await host.setUiTree("board", tree64);

            // 3. Large tree exceeding generic max_nodes (4096) and max_message_bytes (64KiB),
            //    plus string exceeding generic max_string_bytes (32KiB) within UI 64KiB cap.
            const bigColumns = [];
            for (let c = 0; c < 6; c++) {
              const cards = [];
              for (let r = 0; r < 100; r++) {
                cards.push({
                  type: "column",
                  gap: 4,
                  padding: 6,
                  children: [
                    { type: "text", content: "Board card " + c + "-" + r + " with enough payload to exceed 64KiB" },
                    { type: "divider" },
                  ],
                });
              }
              bigColumns.push({ type: "column", gap: 6, children: cards });
            }
            await host.setUiTree("board", { type: "row", gap: 12, children: bigColumns });
            await host.setUiTree("board", { type: "text", content: "a".repeat(40000) });

            // 4. Non-UI RPC still enforces generic max_depth = 16 and rejects recoverably.
            let deepSetting = "leaf";
            for (let i = 0; i < 16; i++) deepSetting = { next: deepSetting };
            await expectReject(host.updateSetting("deep", deepSetting), "Resource_limit", "generic rpc depth");

            // 5a. UI depth 65 passes wire cap, rejected by Plugin_ui.decode -> Invalid_request.
            await expectReject(
              host.setUiTree("board", wrapColumns(65, { type: "text", content: "too-deep-ui" })),
              "Invalid_request",
              "plugin_ui depth 65"
            );
            await host.setUiTree("board", { type: "text", content: "recovered-after-ui-depth" });

            // 5b. Wire depth > 256 (140 nested columns = wire depth 282) rejected in C to_json -> Resource_limit.
            await expectReject(
              host.setUiTree("board", wrapColumns(140, { type: "text", content: "too-deep-wire" })),
              "Resource_limit",
              "wire depth > 256"
            );
            await host.setUiTree("board", { type: "text", content: "recovered-after-wire-depth" });

            // 5c. Wire string > 64KiB rejected in C to_json -> Resource_limit, runtime survives.
            await expectReject(
              host.setUiTree("board", { type: "text", content: "x".repeat(65537) }),
              "Resource_limit",
              "wire string > 64KiB"
            );
            await host.setUiTree("board", { type: "text", content: "recovered-after-wire-string" });

            // 5d. Wire message > 1MiB rejected in C to_json -> Resource_limit, runtime survives.
            const hugeChildren = [];
            for (let i = 0; i < 20; i++) hugeChildren.push({ type: "text", content: "m".repeat(60000) });
            await expectReject(
              host.setUiTree("board", { type: "column", children: hugeChildren }),
              "Resource_limit",
              "wire bytes > 1MiB"
            );
            await host.setUiTree("board", { type: "text", content: "recovered-after-wire-bytes" });

            // 6a. Deeply cyclic JS object in generic RPC rejected cleanly.
            const rpcCycle = {};
            let rpcCursor = rpcCycle;
            for (let i = 0; i < 8; i++) { rpcCursor.next = {}; rpcCursor = rpcCursor.next; }
            rpcCursor.back = rpcCycle;
            await expectReject(host.updateSetting("cycle", rpcCycle), "Invalid_request", "generic rpc cycle");

            // 6b. Deeply cyclic JS object (>16 levels deep) in setUiTree rejected cleanly.
            const deepRoot = { type: "column", children: [] };
            let ancestor = null;
            let cur = deepRoot;
            for (let i = 0; i < 14; i++) {
              const next = { type: "column", children: [] };
              cur.children.push(next);
              cur = next;
              if (i === 2) ancestor = next;
            }
            cur.children.push(ancestor);
            await expectReject(host.setUiTree("board", deepRoot), "Invalid_request", "deep setUiTree cycle");

            // 6c. Callback-taking request failing to_json must not leak its callback slot.
            await expectReject(
              host.registerEditorCommand({ get key() { throw new Error("boom"); }, label: "Bad" }, () => []),
              "Invalid_request",
              "callback-taking accessor rejection"
            );

            await host.setUiTree("board", { type: "text", content: "first-invocation-ok" });
            return [];
          }
          // 7. Second invocation on the same live runtime still works cleanly.
          await host.setUiTree("board", { type: "text", content: "second-invocation-ok" });
          return [];
        }|}
    in
    match Quickjs_runtime.load runtime ~source with
    | Error error -> failwith ("ui_tree_budget_probe load: " ^ error_name error)
    | Ok callback ->
        let services : Plugin_broker.services =
          { get_editing_context = (fun () -> Ui_task.resolve (Ok context))
          ; current = (fun () -> true) }
        in
        let invoke () =
          let invocation = Plugin_broker.begin_invocation broker session services in
          let observed = observe (Quickjs_runtime.invoke_command runtime invocation callback) in
          until runtime (fun () -> Option.is_some !observed);
          Option.get !observed
        in
        (match invoke () with
         | Ok program when actions program = [] -> ()
         | Ok _ -> failwith "ui_tree_budget_probe first invocation unexpected actions"
         | Error error -> failwith ("ui_tree_budget_probe first invocation: " ^ error_name error));
        if Quickjs_runtime.callback_count runtime <> 1 then
          failwith
            (Printf.sprintf "expected exactly 1 live callback slot (no leak on rejected command), got %d"
               (Quickjs_runtime.callback_count runtime));
        (match Plugin_broker.surface_tree broker session ~key:"board" with
         | Some (Plugin_ui.Text text) when text.content = "first-invocation-ok" -> ()
         | _ -> failwith "board tree missing or unexpected after first invocation");
        (match invoke () with
         | Ok program when actions program = [] -> ()
         | Ok _ -> failwith "ui_tree_budget_probe second invocation unexpected actions"
         | Error error -> failwith ("ui_tree_budget_probe second invocation: " ^ error_name error));
        (match Plugin_broker.surface_tree broker session ~key:"board" with
         | Some (Plugin_ui.Text text) when text.content = "second-invocation-ok" -> ()
         | _ -> failwith "board tree missing or unexpected after second invocation");
        Printf.printf "PASS UI tree wire budget, deep trees, cycles, and recoverable rejections\n%!")

let () =
  plugin_info_workspace_operations_probe ();
  settings_upgrade_probe ();
  context_menu_protocol_probe ();
  invocation_survival_probe ();
  callback_slot_probe ();
  host_method_probe ();
  ui_tree_budget_probe ();
  channel_probe ();
  network_probe ();
  media_redirect_probe ();
  macro_generation_lifecycle_probe ();
  Plugin_broker.network_services_hook :=
    (fun () ->
      Some
        { Plugin_broker.network_fetch =
            (fun ~allow_private:_ _ ->
              Ui_task.resolve
                (Ok { network_status = 200
                    ; network_response_headers = [ "content-type", "application/json" ]
                    ; network_response_body = "{\"ok\":true}"
                    }))
        ; network_fetch_stream = (fun _plugin ~allow_private:_ _request -> Ui_task.resolve (Error Unsupported))
        ; network_cancel_stream = (fun _plugin _stream -> false)
        });
  List.iter (fun case ->
    let result = execute case in
    if result <> case.expected then
      failwith (case.name ^ ": " ^ (match result with
        | Ok _ -> "unexpected program" | Error error -> error_name error));
    Printf.printf "PASS %s\n%!" case.name) cases
