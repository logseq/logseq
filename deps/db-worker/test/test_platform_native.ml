let failures = ref 0

let check name condition =
  if condition then Printf.printf "ok - %s\n%!" name
  else (incr failures; Printf.printf "FAIL - %s\n%!" name)

let await task =
  let result = ref None in
  Db_worker_effect.on_any task
    (fun value -> result := Some (Ok value))
    (fun error -> result := Some (Error error));
  let deadline = Unix.gettimeofday () +. 10. in
  while !result = None && Unix.gettimeofday () < deadline do Thread.delay 0.001 done;
  match !result with
  | Some (Ok value) -> value
  | Some (Error error) -> raise error
  | None -> failwith "platform operation timed out"

let test name run =
  try run () with error -> check (name ^ ": " ^ Printexc.to_string error) false

let with_server ?(inspect_request = fun _ -> ()) ?(inspect_connection = fun _ -> ()) ~headers fragments run =
  let socket = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen socket 1;
  let port = match Unix.getsockname socket with Unix.ADDR_INET (_, port) -> port | _ -> assert false in
  let server = Thread.create (fun () ->
    try
      let ready, _, _ = Unix.select [socket] [] [] 2. in
      if ready <> [] then begin
        let client, _ = Unix.accept socket in
        Fun.protect ~finally:(fun () -> Unix.close client) (fun () ->
          let request = Bytes.create 4096 in
          let length = Unix.read client request 0 4096 in
          inspect_request (Bytes.sub_string request 0 length);
          inspect_connection client;
          let output = Unix.out_channel_of_descr (Unix.dup client) in
          Fun.protect ~finally:(fun () -> close_out_noerr output) (fun () ->
            output_string output ("HTTP/1.1 200 OK\r\nConnection: close\r\n" ^ headers ^ "\r\n");
            List.iter (fun (delay, fragment) -> Thread.delay delay; output_string output fragment; flush output) fragments))
      end
    with Unix.Unix_error _ | Sys_error _ -> ()) () in
  Fun.protect ~finally:(fun () -> Thread.join server; Unix.close socket)
    (fun () -> run ("http://127.0.0.1:" ^ string_of_int port ^ "/snapshot"))

let test_websocket_close_without_peer_reply () =
  let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen listener 1;
  let port = match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) -> port
    | _ -> assert false in
  let release = Atomic.make false in
  let close_frame = Atomic.make false in
  let peer = Thread.create (fun () ->
      let readable, _, _ = Unix.select [ listener ] [] [] 4. in
      if readable <> [] then begin
        let socket, _ = Unix.accept listener in
        let input = Unix.in_channel_of_descr socket in
        let output = Unix.out_channel_of_descr (Unix.dup socket) in
        Fun.protect ~finally:(fun () -> close_in_noerr input; close_out_noerr output) (fun () ->
            let rec handshake key =
              let field = String.trim (input_line input) in
              if field = "" then Option.get key
              else match String.split_on_char ':' field with
              | [ name; value ] when String.lowercase_ascii name = "sec-websocket-key" ->
                  handshake (Some (String.trim value))
              | _ -> handshake key in
            let key = handshake None in
            let accept = Digestif.SHA1.digest_string (key ^ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                         |> Digestif.SHA1.to_raw_string |> Base64.encode_exn in
            Printf.fprintf output
              "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n%!"
              accept;
            let readable, _, _ = Unix.select [ socket ] [] [] 4. in
            if readable <> [] then begin
              match really_input_string input 8 with
              | frame ->
                  let status_hi = Char.code frame.[2] lxor Char.code frame.[6] in
                  let status_lo = Char.code frame.[3] lxor Char.code frame.[7] in
                  Atomic.set close_frame
                    (Char.code frame.[0] = 0x88 && Char.code frame.[1] = 0x82
                     && ((status_hi lsl 8) lor status_lo) = 1000)
              | exception End_of_file -> ()
            end;
            while not (Atomic.get release) do Thread.delay 0.01 done)
      end) () in
  Fun.protect ~finally:(fun () ->
      Atomic.set release true;
      Thread.join peer;
      Unix.close listener) (fun () ->
      let closed = Atomic.make false in
      let url = Printf.sprintf "ws://127.0.0.1:%d/rtc" port in
      let ws = await (Web_socket.connect ~url ~on_event:(function
          | Web_socket.Close _ -> Atomic.set closed true
          | _ -> ())) in
      ignore (await (Web_socket.close ws));
      let deadline = Unix.gettimeofday () +. 4. in
      while not (Atomic.get closed && Atomic.get close_frame) && Unix.gettimeofday () < deadline do
        Thread.delay 0.01
      done;
      check "WebSocket sends a normal close frame" (Atomic.get close_frame);
      check "WebSocket emits close even when the peer keeps the socket open"
        (Atomic.get closed && Web_socket.ready_state ws = 3))

let with_websocket_close_peer ?after_connect payload run =
  let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen listener 1;
  let port = match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) -> port
    | _ -> assert false in
  let echoed_code = Atomic.make None in
  let close_frame =
    Printf.sprintf "\x88%c%s" (Char.chr (String.length payload)) payload
  in
  let read_close_reply input =
    let header = really_input_string input 2 in
    let length = Char.code header.[1] land 0x7f in
    if Char.code header.[0] <> 0x88 || Char.code header.[1] land 0x80 = 0 then None
    else
      let masked = really_input_string input (4 + length) in
      if length <> 2 then None
      else
        let payload = String.init length (fun i ->
            Char.chr (Char.code masked.[4 + i] lxor Char.code masked.[i mod 4])) in
        Some (String.get_uint16_be payload 0)
  in
  let peer = Thread.create (fun () ->
      let readable, _, _ = Unix.select [ listener ] [] [] 4. in
      if readable <> [] then begin
        let socket, _ = Unix.accept listener in
        let input = Unix.in_channel_of_descr socket in
        let output = Unix.out_channel_of_descr (Unix.dup socket) in
        Fun.protect ~finally:(fun () -> close_in_noerr input; close_out_noerr output) (fun () ->
            let rec handshake key =
              let field = String.trim (input_line input) in
              if field = "" then Option.get key
              else match String.split_on_char ':' field with
              | [ name; value ] when String.lowercase_ascii name = "sec-websocket-key" ->
                  handshake (Some (String.trim value))
              | _ -> handshake key in
            let key = handshake None in
            let accept = Digestif.SHA1.digest_string (key ^ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                         |> Digestif.SHA1.to_raw_string |> Base64.encode_exn in
            Printf.fprintf output
              "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n%!"
              accept;
            Option.iter (fun connected ->
                let deadline = Unix.gettimeofday () +. 2. in
                while Atomic.get connected = None && Unix.gettimeofday () < deadline do
                  Thread.delay 0.001
                done) after_connect;
            output_string output close_frame;
            flush output;
            let readable, _, _ = Unix.select [ socket ] [] [] 2. in
            if readable <> [] then
              match read_close_reply input with
              | Some code -> Atomic.set echoed_code (Some code)
              | None -> ())
      end) () in
  Fun.protect ~finally:(fun () -> Thread.join peer; Unix.close listener) (fun () ->
      run (Printf.sprintf "ws://127.0.0.1:%d/rtc" port) echoed_code)

let close_status_payload code reason =
  Printf.sprintf "%c%c%s" (Char.chr (code lsr 8)) (Char.chr (code land 0xff)) reason

let test_websocket_close_frame_validation () =
  let connected = Atomic.make None in
  with_websocket_close_peer ~after_connect:connected "" (fun url _ ->
      let state_at_close = Atomic.make None in
      let ws = await (Web_socket.connect ~url ~on_event:(function
          | Web_socket.Close _ ->
              Atomic.set state_at_close (Option.map Web_socket.ready_state (Atomic.get connected))
          | _ -> ())) in
      Atomic.set connected (Some ws);
      let deadline = Unix.gettimeofday () +. 2. in
      while Atomic.get state_at_close = None && Unix.gettimeofday () < deadline do
        Thread.delay 0.01
      done;
      check "peer close callback observes a closed WebSocket"
        (Atomic.get state_at_close = Some 3));
  let run_case (name, payload, expected_code, expected_reason) =
    with_websocket_close_peer payload (fun url echoed_code ->
      let peer_close = Atomic.make None in
      let _ws = await (Web_socket.connect ~url ~on_event:(function
          | Web_socket.Close (code, reason) -> Atomic.set peer_close (Some (code, reason))
          | _ -> ())) in
      let deadline = Unix.gettimeofday () +. 2. in
      while (Atomic.get peer_close = None || Option.is_none (Atomic.get echoed_code))
            && Unix.gettimeofday () < deadline do
        Thread.delay 0.01
      done;
      check (name ^ " close event")
        (Atomic.get peer_close = Some (expected_code, expected_reason));
      check (name ^ " close reply")
        (Atomic.get echoed_code = Some expected_code))
  in
  List.iter run_case
    [ "peer close", close_status_payload 1001 "going away", 1001, "going away"
    ; "empty close", "", 1000, ""
    ; "application close", close_status_payload 3000 "bye 中", 3000, "bye 中"
    ; "one-byte close", "\x03", 1002, ""
    ; "reserved 1005", close_status_payload 1005 "", 1002, ""
    ; "reserved 1006", close_status_payload 1006 "", 1002, ""
    ; "reserved 1015", close_status_payload 1015 "", 1002, ""
    ; "unsupported 1016", close_status_payload 1016 "", 1002, ""
    ; "unsupported 5000", close_status_payload 5000 "", 1002, ""
    ; "invalid UTF-8 reason", close_status_payload 1001 "bad\xff", 1007, "" ]

let test_websocket_answers_ping preceding_frames expected_messages () =
  let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen listener 1;
  let port = match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) -> port
    | _ -> assert false in
  let release = Atomic.make false in
  let pong_payload = Atomic.make None in
  let messages = Atomic.make [] in
  let peer = Thread.create (fun () ->
      let readable, _, _ = Unix.select [ listener ] [] [] 4. in
      if readable <> [] then begin
        let socket, _ = Unix.accept listener in
        let input = Unix.in_channel_of_descr socket in
        let output = Unix.out_channel_of_descr (Unix.dup socket) in
        Fun.protect ~finally:(fun () -> close_in_noerr input; close_out_noerr output) (fun () ->
            let rec handshake key =
              let field = String.trim (input_line input) in
              if field = "" then Option.get key
              else match String.split_on_char ':' field with
              | [ name; value ] when String.lowercase_ascii name = "sec-websocket-key" ->
                  handshake (Some (String.trim value))
              | _ -> handshake key in
            let key = handshake None in
            let accept = Digestif.SHA1.digest_string (key ^ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                         |> Digestif.SHA1.to_raw_string |> Base64.encode_exn in
            let response = Printf.sprintf
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n"
                accept in
            output_string output (response ^ preceding_frames ^ "\x89\x03abc");
            flush output;
            let readable, _, _ = Unix.select [ socket ] [] [] 4. in
            if readable <> [] then begin
              let header = really_input_string input 6 in
              let payload_length = Char.code header.[1] land 0x7f in
              let mask = String.sub header 2 4 in
              let masked = really_input_string input payload_length in
              let payload = String.init payload_length (fun i ->
                  Char.chr (Char.code masked.[i] lxor Char.code mask.[i mod 4])) in
              if Char.code header.[0] = 0x8a && (Char.code header.[1] land 0x80) <> 0 then
                Atomic.set pong_payload (Some payload)
            end;
            while not (Atomic.get release) do Thread.delay 0.01 done)
      end) () in
  Fun.protect ~finally:(fun () ->
      Atomic.set release true;
      Thread.join peer;
      Unix.close listener) (fun () ->
      let url = Printf.sprintf "ws://127.0.0.1:%d/rtc" port in
      let ws = await (Web_socket.connect ~url ~on_event:(function
          | Web_socket.Message message -> Atomic.set messages (message :: Atomic.get messages)
          | _ -> ())) in
      let deadline = Unix.gettimeofday () +. 4. in
      while Atomic.get pong_payload = None && Unix.gettimeofday () < deadline do
        Thread.delay 0.01
      done;
      ignore (await (Web_socket.close ws));
      check "WebSocket delivers coalesced messages in order"
        (List.rev (Atomic.get messages) = expected_messages);
      check "WebSocket answers ping with a matching pong payload"
        (Atomic.get pong_payload = Some "abc"))

let stream url = { Http_bytes.url; method_ = "GET"; headers = []; body = None }

let collect read =
  let output = Buffer.create 16 in
  let rec next () = Db_worker_effect.bind (read ()) (function
    | None -> Db_worker_effect.pure (Buffer.contents output)
    | Some chunk -> Buffer.add_string output chunk; next ()) in
  next ()

let () =
  test "WebSocket close frame validation" test_websocket_close_frame_validation;
  test "WebSocket ping pong" (test_websocket_answers_ping "" []);
  test "WebSocket buffered ping pong"
    (test_websocket_answers_ping "\x81\x02hi\x81\x02yo" [ "hi"; "yo" ]);
  test "WebSocket close without peer reply" test_websocket_close_without_peer_reply;
  test "file metadata" (fun () ->
    let path = Filename.temp_file "worker-stat-" ".png" in
    Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
      Unix.utimes path 123. 456.;
      match await (File_sys.stat path) with
      | None -> check "native files expose metadata" false
      | Some metadata ->
          check "native file modification time preserves milliseconds"
            (Option.map Time.epoch_ms_to_int64 metadata.mtime_ms = Some 456000L);
          if Sys.os_type = "Win32" || Sys.file_exists "/System/Library/CoreServices/SystemVersion.plist" then
            check "native file creation time is available" (Option.is_some metadata.birthtime_ms));
    check "missing files have no metadata" (await (File_sys.stat path) = None));
  test "sqlite cached select width after alter table" (fun () ->
    let db = Sqlite.open_db ~path:":memory:" in
    Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () ->
      Sqlite.exec db ~sql:"create table cached_width (id integer primary key, c0 text)" ~bind:[||];
      Sqlite.exec db ~sql:"insert into cached_width values (1, 'zero')" ~bind:[||];
      let query () = Sqlite.query db ~sql:"select * from cached_width" ~bind:[||] in
      let bound () = Sqlite.query db ~sql:"select * from cached_width where id = ?"
          ~bind:[| Sqlite.Integer 1L |] in
      ignore (query ());
      ignore (bound ());
      Sqlite.exec db ~sql:"alter table cached_width add column c1 text" ~bind:[||];
      Sqlite.exec db ~sql:"update cached_width set c1 = 'one' where id = 1" ~bind:[||];
      let expected = [ [| Sqlite.Integer 1L; Sqlite.Text "zero"; Sqlite.Text "one" |] ] in
      check "unbound select includes the added column" (query () = expected);
      check "bound select includes the added column" (bound () = expected)));
  test "gzip" (fun () ->
    check "native gzip is supported" (Compression.supported ());
    List.iter (fun payload ->
      let encoded = await (Compression.gzip_encode payload) in
      check "gzip output has the standard header"
        (String.length encoded >= 18 && String.sub encoded 0 2 = "\x1f\x8b");
      check "gzip preserves binary content"
        (await (Compression.gzip_decode encoded) = payload);
      check "gzip rejects trailing garbage"
        (try ignore (await (Compression.gzip_decode (encoded ^ "garbage"))); false with _ -> true);
      let truncated = String.sub encoded 0 (String.length encoded - 1) in
      check "truncated gzip fails" (try ignore (await (Compression.gzip_decode truncated)); false with _ -> true))
      [ ""; String.init 262144 (fun i -> Char.chr (i mod 256)) ]);
  test "result transform regex split" (fun () ->
    List.iter (fun (expression, expected) ->
      let result = Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil)
          ("(fn [_] " ^ expression ^ ")") [] in
      check ("result transform " ^ expression)
        (result = Wire.Array (List.map (fun value -> Wire.String value) expected)))
      [ {expr|(clojure.string/split "a::b::" #"::")|expr}, [ "a"; "b" ]
      ; {expr|(clojure.string/split "a  b\tc" #"\s+")|expr}, [ "a"; "b"; "c" ]
      ; {expr|(clojure.string/split "a.b" #"\.")|expr}, [ "a"; "b" ]
      ; {expr|(clojure.string/split "a:b:c" #":" 2)|expr}, [ "a"; "b:c" ]
      ; {expr|(clojure.string/split "a::" #":" -1)|expr}, [ "a"; ""; "" ]
      ; {expr|(clojure.string/split "abc" #"")|expr}, [ ""; "a"; "b"; "c" ]
      ; {expr|(clojure.string/split "abc" #"" 2)|expr}, [""; "abc"]
      ; {expr|(clojure.string/split "abc" #"^." 3)|expr}, [""; ""; "c"]
      ; {expr|(clojure.string/split "中文" #"")|expr}, [""; "中"; "文"]
      ; {expr|(clojure.string/split "" #":")|expr}, [""]
      ; {expr|(clojure.string/split "a.b" ".")|expr}, ["a"; "b"]
      ; {expr|(clojure.string/split "😀x" #"x?" -1)|expr}, ["😀"; ""] ]);
  test "result transform sort and sort-by comparators" (fun () ->
    let eval expr rows =
      Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil) expr rows
    in
    let row name count =
      Wire.Map [ Wire.keyword "name", Wire.String name; Wire.keyword "count", Wire.Int count ]
    in
    let rows =
      [ row "anton" 1; row "bernd" 1; row "gunther" 2; row "kurt" 3; row "pferdinand" 3 ]
    in
    check "sort-by with > sorts descending and preserves tie order"
      (eval "(fn [rs] (map :name (sort-by :count > rs)))" rows
       = Wire.Array
           (List.map (fun s -> Wire.String s)
              [ "kurt"; "pferdinand"; "gunther"; "anton"; "bernd" ]));
    check "sort-by with < sorts ascending and preserves tie order"
      (eval "(fn [rs] (map :name (sort-by :count < rs)))" (List.rev rows)
       = Wire.Array
           (List.map (fun s -> Wire.String s)
              [ "bernd"; "anton"; "gunther"; "pferdinand"; "kurt" ]));
    check "sort with > sorts descending"
      (eval "(fn [xs] (sort > xs))" [ Wire.Int 1; Wire.Int 3; Wire.Int 2; Wire.Int 3 ]
       = Wire.Array [ Wire.Int 3; Wire.Int 3; Wire.Int 2; Wire.Int 1 ]);
    check "sort-by with fractional float comparator keeps sub-unit ordering"
      (eval "(fn [xs] (sort-by identity (fn [a b] (- b a)) xs))"
         [ Wire.Float 0.1; Wire.Float 0.5; Wire.Float 0.3 ]
       = Wire.Array [ Wire.Float 0.5; Wire.Float 0.3; Wire.Float 0.1 ]);
    check "sort with comparator preserves BMP Unicode characters on native"
      (eval "(fn [rows] (sort compare (first rows)))" [ Wire.String "Café" ]
       = Wire.Array
           (List.map (fun s -> Wire.String s) [ "C"; "a"; "f"; "é" ]));
    check "sort with reverse comparator preserves BMP Unicode characters on native"
      (eval "(fn [rows] (sort (fn [a b] (compare b a)) (first rows)))"
         [ Wire.String "Café" ]
       = Wire.Array
           (List.map (fun s -> Wire.String s) [ "é"; "f"; "a"; "C" ]));
    check "sort with comparator keeps astral surrogate pairs intact on native"
      (eval "(fn [rows] (sort compare (first rows)))" [ Wire.String "x😀A" ]
       = Wire.Array
           (List.map (fun s -> Wire.String s) [ "A"; "x"; "😀" ])));
  test "HTTP streaming" (fun () ->
    with_server ~headers:"Content-Length: 6\r\n" [0., "abc"; 0.4, "def"] (fun url ->
      let started = Unix.gettimeofday () in
      let output = await (Http_bytes.send_stream (stream url) (fun status _ read ->
        check "stream response status" (status = 200);
        Db_worker_effect.bind (read ()) (fun first ->
          check "first chunk arrives before the rest of the response"
            (first = Some "abc" && Unix.gettimeofday () -. started < 0.3);
          Db_worker_effect.map (fun rest -> Option.get first ^ rest) (collect read)))) in
      check "stream preserves all bytes" (output = "abcdef")));
  test "gzip HTTP streaming" (fun () ->
    let payload = String.init 262144 (fun i -> Char.chr (i mod 256)) in
    let encoded = await (Compression.gzip_encode payload) in
    let named = String.sub encoded 0 3 ^ "\x08" ^ String.sub encoded 4 6
                ^ "snapshot\x00" ^ String.sub encoded 10 (String.length encoded - 10) in
    let headers length = Printf.sprintf "Content-Encoding: gzip\r\nContent-Length: %d\r\n" length in
    let check_split encoded boundary =
      with_server ~headers:(headers (String.length encoded))
        [0., String.sub encoded 0 boundary
        ; 0.02, String.sub encoded boundary (String.length encoded - boundary)]
        (fun url ->
            check (Printf.sprintf "stream decodes gzip split at byte %d" boundary)
              (await (Http_bytes.send_stream (stream url) (fun _ _ read -> collect read)) = payload))
    in
    List.iter (check_split encoded) [1; 2; 10; String.length encoded - 7];
    List.iter (check_split named) [15; 19];
    let snapshot_request url =
      { (stream url) with headers = ["accept", "application/transit+json"] } in
    let chunk bytes = Printf.sprintf "%x\r\n%s\r\n" (String.length bytes) bytes in
    with_server ~headers:"Transfer-Encoding: chunked\r\n"
      ~inspect_request:(fun request ->
        check "snapshot advertises supported content encodings"
          (String.split_on_char '\n' (String.lowercase_ascii request)
           |> List.exists (fun line -> String.trim line = "accept-encoding: gzip, identity")))
      [0., chunk (String.sub encoded 0 1)
      ; 0.02, chunk (String.sub encoded 1 (String.length encoded - 1)) ^ "0\r\n\r\n"]
      (fun url ->
        check "snapshot decodes gzip when the content-encoding header is absent"
          (await (Http_bytes.send_stream (snapshot_request url) (fun _ _ read -> collect read)) = payload));
    with_server ~headers:(headers (String.length payload)) [0., payload] (fun url ->
        check "snapshot preserves decoded bytes with a stale gzip header"
          (await (Http_bytes.send_stream (snapshot_request url) (fun _ _ read -> collect read)) = payload));
    with_server ~headers:(headers 10) [0., String.sub encoded 0 10] (fun url ->
        let downloaded = Http_bytes.send_stream (stream url) (fun _ _ read -> collect read) in
        check "a gzip header without a body is truncated"
          (match await downloaded with _ -> false | exception Failure message -> message = "Truncated gzip stream")));
  test "HTTP connection survives asynchronous response preparation" (fun () ->
    let premature_eof = ref false in
    with_server ~inspect_connection:(fun client ->
      let readable, _, _ = Unix.select [client] [] [] 0.05 in
      if readable <> [] then
        premature_eof := Unix.recv client (Bytes.create 1) 0 1 [Unix.MSG_PEEK] = 0)
      ~headers:"Content-Length: 3\r\n" [0., "abc"] (fun url ->
        ignore (await (Http.send {Http.url; method_ = "GET"; headers = []; body = None}));
        check "HTTP request does not send FIN before the response" (not !premature_eof)));
  test "chunked HTTP response" (fun () ->
    with_server ~headers:"Transfer-Encoding: chunked\r\n" [0., "3\r\nabc\r\n0\r\n\r\n"] (fun url ->
      let response = await (Http.send {Http.url; method_ = "GET"; headers = []; body = None}) in
      check "buffered HTTP reads chunked transfer encoding" (response.Http.body = "abc")));
  test "split HTTP response framing" (fun () ->
    (* Control socket read boundaries without depending on TCP coalescing. *)
    let status_prefix = "HTTP" in
    let padded_headers = "/1.1 200 OK\r\nConnection: close\r\nX-Padding: " in
    let partial_header = "\r\nTransfer-Enc" in
    (* End the initial 16 KiB buffer inside a header after a consumed prefix. *)
    let padding = String.make
        (0x4000 - String.length status_prefix - String.length padded_headers
         - String.length partial_header) 'x' in
    let fragments = ref
        [ status_prefix
        ; padded_headers ^ padding ^ partial_header
        ; "oding: chunked\r\n\r\n2"
        ; "\r\n{}\r\n"
        ; "0\r"
        ; "\n\r\n" ] in
    let flow : Net_eio.io =
      { read = (fun destination ->
          match !fragments with
          | [] -> raise End_of_file
          | fragment :: rest ->
              let length = String.length fragment in
              Cstruct.blit_from_string fragment 0 destination 0 length;
              fragments := rest;
              length)
      ; write = ignore
      ; shutdown = ignore
      ; close = (fun () -> ()) } in
    let result = ref None in
    let body = Buffer.create 2 in
    let connection = Httpun.Client_connection.create () in
    let headers = Httpun.Headers.of_list [ "connection", "close" ] in
    let request = Httpun.Request.create ~headers `GET "/e2ee/user-keys" in
    let writer = Httpun.Client_connection.request connection request
        ~error_handler:(fun _ -> failwith "unexpected HTTP parser error")
        ~response_handler:(fun response reader ->
          let rec read () =
            Httpun.Body.Reader.schedule_read reader
              ~on_read:(fun chunk ~off ~len ->
                Buffer.add_string body (Bigstringaf.substring chunk ~off ~len);
                read ())
              ~on_eof:(fun () ->
                result := Some (Httpun.Status.to_code response.Httpun.Response.status,
                                Buffer.contents body))
          in
          read ()) in
    Httpun.Body.Writer.close writer;
    Eio_run.run (fun env ->
      Eio.Time.with_timeout_exn env#clock 1. (fun () ->
        Net_eio.pump (module Httpun.Client_connection) connection flow));
    check "split status, headers, and chunk framing preserve HTTP response"
      (!result = Some (200, "{}")));
  test "large buffered HTTP response" (fun () ->
    let payload = String.init 100000 (fun index -> Char.chr (index mod 256)) in
    with_server ~headers:(Printf.sprintf "Content-Length: %d\r\n" (String.length payload)) [0., payload]
      (fun url ->
        let response = await (Http.send {Http.url; method_ = "GET"; headers = []; body = None}) in
        check "buffered HTTP preserves bodies larger than its read buffer" (response.Http.body = payload)));
  test "HTTP Host authority" (fun () ->
    let request = ref "" in
    with_server ~inspect_request:(fun text -> request := text)
      ~headers:"Content-Length: 0\r\n" [] (fun url ->
        ignore (await (Http.send {Http.url; method_ = "GET"; headers = []; body = None}));
        let authority = List.nth (String.split_on_char '/' url) 2 in
        check "HTTP Host preserves non-default ports"
          (List.exists (fun line -> String.lowercase_ascii (String.trim line) = "host: " ^ authority)
            (String.split_on_char '\n' !request))));
  test "HTTP framing failure" (fun () ->
    with_server ~headers:"Content-Length: 6\r\n" [0., "abc"] (fun url ->
      check "incomplete HTTP response fails"
        (try ignore (await (Http.send {Http.url; method_ = "GET"; headers = []; body = None})); false with _ -> true)));
  test "stream early completion" (fun () ->
    with_server ~headers:"Content-Length: 6\r\n" [0., "abc"; 0.05, "def"] (fun url ->
      check "consumer can complete without draining the response"
        (await (Http_bytes.send_stream (stream url) (fun _ _ _ -> Db_worker_effect.pure "done")) = "done")));
  test "stream consumer error" (fun () ->
    with_server ~headers:"Content-Length: 3\r\n" [0., "abc"] (fun url ->
      check "stream preserves consumer errors"
        (try ignore (await (Http_bytes.send_stream (stream url) (fun _ _ _ -> Db_worker_effect.error (Failure "consumer")))); false
         with Failure message -> message = "consumer" | _ -> false)));
  test "stream reads from another thread" (fun () ->
    with_server ~headers:"Content-Length: 6\r\n" [0., "abc"; 0.03, "def"] (fun url ->
      let output = await (Http_bytes.send_stream (stream url) (fun _ _ read ->
        let task, resolver = Db_worker_effect.wait () in
        ignore (Thread.create (fun () ->
          try Db_worker_effect.wakeup resolver (await (collect read))
          with error -> Db_worker_effect.reject resolver error) ()); task)) in
      check "cross-thread pull preserves response bytes" (output = "abcdef")));
  test "already decoded HTTP stream" (fun () ->
    with_server ~headers:"Content-Encoding: gzip\r\nContent-Length: 3\r\n" [0., "abc"] (fun url ->
      check "raw body with stale gzip header passes through"
        (await (Http_bytes.send_stream (stream url) (fun _ _ read -> collect read)) = "abc")));
  test "native vector capability is unavailable" (fun () ->
    check "native embedding generation is disabled" (not (Embedding.enabled ()));
    check "no embedding model is advertised" (Embedding.model_id () = None);
    check "vector indexes are unavailable"
      (await (Vector_index.open_index ~path:"/unused" ~dimension:384) = None));
  test "native secrets fall back to kv without secret service" (fun () ->
    let directory = Filename.temp_file "worker-secret-boundary-" "" in
    Sys.remove directory;
    Unix.mkdir directory 0o700;
    let previous_kv = Sys.getenv_opt "LOGSEQ_WORKER_KV_DIR" in
    let previous_bus = Sys.getenv_opt "DBUS_SESSION_BUS_ADDRESS" in
    Unix.putenv "LOGSEQ_WORKER_KV_DIR" directory;
    Unix.putenv "DBUS_SESSION_BUS_ADDRESS" "";
    let kv_file = Filename.concat directory "kv-store.json" in
    Fun.protect ~finally:(fun () ->
      (match previous_kv with
       | Some value -> Unix.putenv "LOGSEQ_WORKER_KV_DIR" value
       | None -> Unix.putenv "LOGSEQ_WORKER_KV_DIR" "");
      (match previous_bus with
       | Some value -> Unix.putenv "DBUS_SESSION_BUS_ADDRESS" value
       | None -> Unix.putenv "DBUS_SESSION_BUS_ADDRESS" "");
      if Sys.file_exists kv_file then Sys.remove kv_file;
      let lock_file = Filename.concat directory ".kv-store-write.sqlite" in
      if Sys.file_exists lock_file then Sys.remove lock_file;
      Unix.rmdir directory) (fun () ->
      await (Secret_store.save ~key:"synthetic-key" "synthetic-value");
      check "fallback read returns the saved secret"
        (await (Secret_store.read ~key:"synthetic-key") = Some "synthetic-value");
      await (Secret_store.delete ~key:"synthetic-key");
      check "fallback delete removes the secret"
        (await (Secret_store.read ~key:"synthetic-key") = None)));
  if !failures <> 0 then exit 1
