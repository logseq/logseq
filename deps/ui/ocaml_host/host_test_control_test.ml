open Host_test_control

let () =
  let click fields =
    parse ({|{"v":1,"op":"click","target":{"id":7}|} ^ fields ^ "}") in
  if click "" <> Click ([Id 7], 1, [], 1) then failwith "Expected a single click";
  if click {|,"count":2|} <> Click ([Id 7], 1, [], 2) then failwith "Expected a double-click";
  List.iter (fun fields ->
    match click fields with
    | exception Request_error ("invalid_request", _) -> ()
    | _ -> failwith "Accepted an invalid click count")
    [{|,"count":0|}; {|,"count":3|}; {|,"count":"2"|}]

let () =
  let dir = Filename.temp_dir ~temp_dir:"/tmp" "test-control-" "" in
  let path = Filename.concat dir "control.sock" in
  let listener = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  let peer = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  let input = Unix.in_channel_of_descr peer in
  Fun.protect ~finally:(fun () ->
    close_in input;
    Unix.close listener;
    Unix.unlink path;
    Unix.rmdir dir) (fun () ->
    Unix.bind listener (Unix.ADDR_UNIX path);
    Unix.listen listener 1;
    Unix.set_nonblock listener;
    Unix.connect peer (Unix.ADDR_UNIX path);
    let server = { dir; listener; clients = []; input = Bytes.create 4096 } in
    accept_clients server 0.;
    (* Model a worker inheriting the accepted socket during graph switching. *)
    let inherited = Unix.dup (List.hd server.clients).fd in
    Fun.protect ~finally:(fun () -> Unix.close inherited) (fun () ->
      let request = "{\"v\":1,\"op\":\"wait\"}\n" in
      ignore (Unix.write_substring peer request 0 (String.length request));
      tick server ~now:0. ~run:(fun _ -> Some (`Int 42)) ~expire:(fun _ -> assert false);
      Unix.set_nonblock peer;
      if input_line input <> {|{"v":1,"ok":true,"result":42}|} then failwith "Incomplete control reply";
      match input_char input with
      | exception End_of_file -> ()
      | exception Sys_blocked_io -> failwith "Control reply waited for the worker to exit"
      | _ -> failwith "Unexpected data after control reply"))
