module Http_server = Logseq_native_http.Http_server

let check condition fmt =
  Printf.ksprintf (fun message -> if not condition then failwith message) fmt

let pass name = Printf.printf "ok - %s\n%!" name

let write_all fd text =
  let payload = Bytes.unsafe_of_string text in
  let rec loop offset =
    if offset < String.length text then
      let written = Unix.write fd payload offset (String.length text - offset) in
      loop (offset + written)
  in
  loop 0

let substring_index text pattern start =
  let text_len = String.length text and pattern_len = String.length pattern in
  let rec loop index =
    if index + pattern_len > text_len then None
    else if String.sub text index pattern_len = pattern then Some index
    else loop (index + 1)
  in
  loop start

let read_until fd pattern timeout =
  let out = Buffer.create 1024 in
  let deadline = Unix.gettimeofday () +. timeout in
  let rec loop () =
    let current = Buffer.contents out in
    if substring_index current pattern 0 <> None then current
    else begin
      let remaining = deadline -. Unix.gettimeofday () in
      if remaining <= 0. then failwith ("timed out waiting for " ^ pattern);
      match Unix.select [ fd ] [] [] remaining with
      | [], _, _ -> failwith ("timed out waiting for " ^ pattern)
      | _ -> (
          let input = Bytes.create 8192 in
          match Unix.read fd input 0 (Bytes.length input) with
          | 0 -> failwith "connection closed before the expected response"
          | n ->
              Buffer.add_subbytes out input 0 n;
              loop ()
          | exception Unix.Unix_error _ ->
              failwith "connection failed before the expected response")
    end
  in
  loop ()

let with_server handler f =
  let server = Http_server.create handler in
  match Http_server.listen server ~port:0 ~host:"127.0.0.1" with
  | Error error -> failwith ("server failed to listen: " ^ Printexc.to_string error)
  | Ok port ->
      Fun.protect
        ~finally:(fun () -> Http_server.close server)
        (fun () -> f port)

let connect port =
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
  fd

let test_async_end_wakes_connection ~half_close =
  with_server
    (fun req res ->
      Http_server.write_head res ~status:200 ~headers:[];
      if Http_server.req_url req = "/async" then
        ignore (Thread.create (fun () ->
          Thread.delay 0.05;
          Http_server.write res "first";
          Http_server.res_end res) ())
      else begin
        Http_server.write res "second";
        Http_server.res_end res
      end)
    (fun port ->
      let fd = connect port in
      Fun.protect
        ~finally:(fun () -> Unix.close fd)
        (fun () ->
          write_all fd
            "GET /async HTTP/1.1\r\nHost: localhost\r\n\r\nGET /next HTTP/1.1\r\nHost: localhost\r\n\r\n";
          if half_close then Unix.shutdown fd Unix.SHUTDOWN_SEND;
          let replies = read_until fd "second\r\n0\r\n\r\n" 2.0 in
          check (substring_index replies "first\r\n0\r\n\r\nHTTP/1.1 200" 0 <> None)
            "pipelined responses were lost or reordered"));
  pass (if half_close then "pipelined responses survive a client half-close"
        else "asynchronous response end wakes buffered keep-alive request")

let test_pipelined_peer_close_is_detected () =
  let closed = Atomic.make false in
  with_server
    (fun req res ->
      Http_server.on_close req (fun () -> Atomic.set closed true);
      Http_server.write_head res ~status:200 ~headers:[])
    (fun port ->
      let fd = connect port in
      Fun.protect
        ~finally:(fun () -> Unix.close fd)
        (fun () ->
          write_all fd
            (Printf.sprintf
               "GET /stream HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\nGET /next HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n"
               port port);
          Unix.shutdown fd Unix.SHUTDOWN_SEND;
          let deadline = Unix.gettimeofday () +. 1.5 in
          while (not (Atomic.get closed)) && Unix.gettimeofday () < deadline do
            Thread.delay 0.005
          done;
          check (Atomic.get closed)
            "peer close was not detected while pipelined input remained buffered"));
  pass "pipelined input does not hide peer close"

let () =
  test_async_end_wakes_connection ~half_close:false;
  test_async_end_wakes_connection ~half_close:true;
  test_pipelined_peer_close_is_detected ()
