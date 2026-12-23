open Daemon_client

let wait_for message ready =
  let deadline = Unix.gettimeofday () +. 4. in
  while not (ready ()) do
    if Unix.gettimeofday () > deadline then failwith message;
    Host.drain ();
    Unix.sleepf 0.002
  done

let await p =
  wait_for "invoke did not settle" (fun () -> p.Js.Promise.state <> Pending);
  match p.Js.Promise.state with
  | Resolved v -> v
  | Rejected exn -> raise exn
  | Pending -> assert false

let with_daemon test =
  let listener = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close listener) (fun () ->
    Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    Unix.listen listener 8;
    match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) ->
        test listener port ("http://127.0.0.1:" ^ string_of_int port)
    | _ -> assert false)

let readable fd =
  if Unix.select [fd] [] [] 4. = ([], [], []) then
    failwith "timed out waiting for a request or connection close"

let accept listener =
  readable listener;
  let fd, _ = Unix.accept listener in
  Unix.setsockopt_float fd Unix.SO_RCVTIMEO 4.;
  Unix.in_channel_of_descr fd, Unix.out_channel_of_descr fd

let request (ic, _) =
  let rec headers () = if input_line ic <> "\r" then headers () in
  let line = input_line ic in
  headers ();
  if really_input_string ic 2 <> "[]" then failwith "expected empty argument vector";
  line

let send (_, oc) body =
  Printf.fprintf oc "HTTP/1.1 200 OK\r\n%s%!" body

let check_closed (ic, _) =
  readable (Unix.descr_of_in_channel ic);
  match input_char ic with
  | exception End_of_file -> ()
  | _ -> failwith "unexpected replay"

let check_failure body =
  with_daemon (fun listener _ base ->
    let call = post_request base "thread-api/import-db-binary" [] in
    let ((ic, _) as socket) = accept listener in
    ignore (request socket);
    send socket body;
    Unix.shutdown (Unix.descr_of_in_channel ic) Unix.SHUTDOWN_SEND;
    wait_for "broken response left invoke pending" (fun () -> call.state <> Pending);
    (match call.state with
     | Rejected _ -> ()
     | _ -> failwith "broken response reported success");
    check_closed socket;
    close_in ic)

let check_asset_restore () =
  let root = Filename.temp_file "graph-assets" "" in
  Sys.remove root;
  let file = "中+😀.bin" and payload = "\000\128\255" in
  let paths = ["a/" ^ file; "b/" ^ file] in
  Fun.protect ~finally:(fun () ->
    List.iter (fun path -> Sys.remove (Filename.concat root path)) paths;
    List.iter (fun name -> Unix.rmdir (Filename.concat root name)) ["a"; "b"];
    Unix.rmdir root) (fun () ->
    assert (Graph_assets.backup root = []);
    List.iter (fun path -> Graph_assets.restore root path payload) paths;
    Graph_assets.validate_paths root paths;
    let case_insensitive = Sys.file_exists (Filename.concat root "A") in
    let rejected paths =
      try Graph_assets.validate_paths root paths; false
      with Unix.Unix_error (Unix.EEXIST, _, _) -> true in
    assert (rejected ["x/item"; "x/ITEM"] = case_insensitive);
    assert (rejected ["x"; "X/item"] = case_insensitive);
    assert (rejected ["x"; "x/item"]);
    (match Graph_assets.restore root (List.hd paths) "replacement" with
     | exception Sys_error _ -> ()
     | () -> failwith "restore overwrote a file");
    List.iter (fun path -> assert (Graph_assets.read root path = payload)) paths;
    assert (Graph_assets.backup root = List.map (fun path -> "assets/" ^ path, payload) paths);
    let empty = Filename.temp_file "graph-create-cleanup" "" in
    Sys.remove empty;
    Unix.mkdir empty 0o700;
    Unix.mkdir (Filename.concat empty "log") 0o700;
    Graph_assets.remove_unoccupied empty;
    assert (not (Sys.file_exists empty));
    let occupied = Filename.temp_file "graph-create-cleanup" "" in
    Sys.remove occupied;
    Unix.mkdir occupied 0o700;
    Out_channel.with_open_bin (Filename.concat occupied "db.sqlite")
      (fun output -> output_string output "foreign");
    Graph_assets.remove_unoccupied occupied;
    assert (Sys.file_exists (Filename.concat occupied "db.sqlite"));
    Sys.remove (Filename.concat occupied "db.sqlite");
    Unix.rmdir occupied)

let check_import_registration_gate () =
  let transport = create_transport () in
  let repo = "logseq_db_import-registration-check" in
  let options = Wire.Map [ Wire.kw "background?", Wire.Bool true ] in
  Hashtbl.replace transport.importing repo None;
  (match (invoke transport "thread-api/create-or-open-db" [ Wire.String repo; options ]).state with
   | Rejected _ -> ()
   | _ -> failwith "background create opened a target registered to another import");
  match (invoke transport "thread-api/unsafe-unlink-db" [ Wire.String repo; options ]).state with
  | Resolved Wire.Nil ->
      if Hashtbl.mem transport.importing repo then
        failwith "rollback without a worker base kept the import registration"
  | _ -> failwith "rollback without a worker base was not a no-op"

let () =
  check_asset_restore ();
  check_import_registration_gate ();
  check_failure "Transfer-Encoding: chunked\r\n\r\na\r\n[";
  check_failure "Transfer-Encoding: chunked\r\n\r\n4\r\nnull\r\n";
  check_failure "Content-Length: 1\r\n\r\n[";
  with_daemon (fun listener port base ->
    let repo = "logseq_db_pool_test" in
    Hashtbl.add attached (attachment_key repo) { pid = Unix.getpid (); port; base; lifetime = None };
    let query () = post_request base "thread-api/q" [] in
    let held = List.init invoke_worker_count (fun _ ->
      let call = query () in
      let socket = accept listener in
      ignore (request socket);
      socket, call)
    in
    let logout = post_request ~timeout:1. base "thread-api/db-sync-logout" [] in
    let control = accept listener in
    let line = request control in
    if not (String.starts_with ~prefix:"POST /v1/invoke?method=thread-api%2Fdb-sync-logout " line) then
      failwith "expected logout while queries were in flight";
    send control "Content-Length: 4\r\n\r\ntrue";
    if await logout <> Wire.Bool true then failwith "logout failed";
    check_closed control;
    close_in (fst control);
    let queued = query () in
    let release () =
      ignore (await (ipc [Wire.String "releaseDbWorkerRuntime"; Wire.String repo]))
    in
    release ();
    let first, first_call = List.hd held in
    send first "Transfer-Encoding: chunked\r\n\r\n4\r\nnull\r\n0\r\n\r\n";
    if await first_call <> Wire.Nil then failwith "valid nil failed";
    ignore (request first);
    List.iter (fun (socket, call) ->
      send socket "Content-Length: 4\r\n\r\ntrue";
      if await call <> Wire.Bool true then failwith "release lost an accepted request";
      check_closed socket;
      close_in (fst socket)) ((first, queued) :: List.tl held);
    Hashtbl.add attached (attachment_key repo) { pid = Unix.getpid (); port; base; lifetime = None };
    let next = query () in
    let fresh = accept listener in
    ignore (request fresh);
    send fresh "Content-Length: 4\r\n\r\ntrue";
    if await next <> Wire.Bool true then failwith "reopening a released endpoint failed";
    release ();
    check_closed fresh;
    close_in (fst fresh))
