open Herdr_client

let value json key = Yojson.Safe.Util.member key json
let check condition message = if not condition then failwith message

let fake_core () =
  check (Array.length Sys.argv = 2 && Sys.argv.(1) = "connect") "expected connect";
  let request = Yojson.Safe.from_string (input_line stdin) in
  check (value request "jsonrpc" = `String "2.0" && value request "id" = `Int 1)
    "bad JSON-RPC envelope";
  check (value request "params" = `Assoc []) "params must be empty";
  match value request "method" with
  | `String "terminal.list" ->
      print_endline
        ({|{"jsonrpc":"2.0","id":1,"result":{"terminals":[|}
         ^ {|{"address":"box/t2","parent":"t1","created_ms":7,"state":"live",|}
         ^ {|"die_with_parent":true,"name":"build","status":{"state":"blocked"}}],|}
         ^ {|"machines":[{"name":"box","id":"m1","state":"connected"}]}}|})
  | `String "invented.ping" ->
      print_endline
        {|{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"unknown method: invented.ping"}}|}
  | _ -> failwith "unexpected method"

let await job =
  let deadline = Unix.gettimeofday () +. 5.0 in
  let rec poll () =
    match Atomic.get job.result with
    | Some result -> result
    | None when Unix.gettimeofday () < deadline -> Unix.sleepf 0.01; poll ()
    | None -> cancel job; failwith "timed out waiting for fake core"
  in
  poll ()

let run () =
  let tmp = Filename.temp_dir "herdr-transport" "" in
  let local = Filename.concat tmp ".local" in
  let bin = Filename.concat local "bin" in
  let link = Filename.concat bin "herdr-core" in
  Fun.protect ~finally:(fun () ->
    (try Sys.remove link with Sys_error _ -> ());
    List.iter (fun path -> try Unix.rmdir path with Unix.Unix_error _ -> ())
      [bin; local; tmp]) (fun () ->
    Unix.mkdir local 0o700; Unix.mkdir bin 0o700;
    let exe = if Filename.is_relative Sys.executable_name then
      Filename.concat (Sys.getcwd ()) Sys.executable_name else Sys.executable_name in
    Unix.symlink exe link;
    Unix.putenv "HOME" tmp; Unix.putenv "PATH" "";
    match await (list ()) with
    | Error _ -> failwith "list did not return a snapshot"
    | Ok snapshot ->
        (match snapshot.terminals, snapshot.machines with
         | [t], [m] ->
             check (t = {address = "box/t2"; created = "7"; parent = Some "box/t1";
               dies = true; title = "build"; status = "blocked"}) "bad terminal";
             check (m = {name = "box"; id = "m1"; state = "connected"}) "bad machine"
         | _ -> failwith "expected one terminal and machine");
        (match await (request "invented.ping" []) with
         | Error (Rejection message) ->
             check (message = "unknown method: invented.ping") "bad rejection message"
         | _ -> failwith "expected rejection"))

let () = if Filename.basename Sys.argv.(0) = "herdr-core" then fake_core () else run ()
