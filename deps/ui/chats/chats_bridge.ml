open Chats_core
module Http = Logseq_native_http.Http_server
module Ws = Httpun_ws
module Server = Ws.Server_connection

type t = {origin:string; secret:string}

let create origin =
  let uri = Uri.of_string origin in
  let scheme = Uri.scheme uri and host = Uri.host uri in
  if host = None || Uri.userinfo uri <> None || Uri.path uri <> "" ||
     Uri.verbatim_query uri <> None || Uri.fragment uri <> None ||
     not (scheme = Some "https" ||
       (scheme = Some "http" && List.mem host [Some "localhost";Some "127.0.0.1";Some "::1"]))
  then Error "LOGSEQ_CHATS_ORIGIN must be an exact HTTPS or loopback Logseq origin"
  else Ok {origin;secret=random 24}

let announce t port =
  Printf.printf "Logseq Chats · %s\nPairing code: %d.%s\n%!" t.origin port t.secret

let challenge_size = 36
let pairing_size = challenge_size + 1 + 44 (* UUID, colon and Base64 SHA-256 proof *)

let serve t fd =
  let nonce = random 24 and paired = ref false and started = ref false in
  let pending = Queue.create () and lock = Mutex.create () in
  let enqueue s = Mutex.protect lock (fun () -> Queue.add s pending) in
  let session = Chats_session.create ~desktop:false (fun msg -> enqueue (Yojson.Safe.to_string msg)) in
  let proof role challenge =
    Digestif.SHA256.(hmac_string ~key:t.secret (String.concat ":" [role;nonce;challenge])
      |> to_raw_string |> Base64.encode_string) in
  let receive s =
    if not !paired then (
      match String.split_on_char ':' s with
      | [challenge;response] when String.length challenge = challenge_size &&
          Eqaf.equal response (proof "client" challenge) ->
          enqueue (proof "server" challenge); paired := true
      | _ -> raise Exit)
    else (
      let cmd = Yojson.Safe.from_string s in
      let kind = str "type" cmd in
      if not (if !started then List.mem kind ["ask";"cancel";"signout"] else kind = "signin")
         || optional "tools" cmd <> [] || not (match get "id" cmd with `Int _ -> true | _ -> false)
      then raise Exit;
      started := true;
      Chats_session.handle session cmd)
  in
  let closed = ref false and socket = ref None and dispatched = ref false in
  let connection = Server.create_websocket (fun wsd ->
    socket := Some wsd;
    enqueue nonce;
    let message = Buffer.create 256 and fragmented = ref false in
    let frame ~opcode ~is_fin ~len payload =
      dispatched := true;
      if len < 0 then raise Exit;
      let buf = match opcode with
        | (`Text | `Continuation) when (opcode = `Continuation) = !fragmented ->
            let max_size = if !paired then 16 * limit else pairing_size in
            if len > max_size - Buffer.length message then raise Exit;
            message
        | (`Ping | `Pong | `Connection_close) when is_fin && len <= 125 -> Buffer.create len
        | _ -> raise Exit in
      let on_eof () =
        match opcode with
        | `Connection_close -> closed := true
        | `Ping ->
            let buffer = Bigstringaf.of_string ~off:0 ~len (Buffer.contents buf) in
            Ws.Wsd.send_pong ~application_data:{Ws.IOVec.buffer;off=0;len} wsd
        | `Pong -> ()
        | _ ->
            fragmented := not is_fin;
            if is_fin then (
              let data = Buffer.contents message in
              Buffer.reset message;
              if not (String.is_valid_utf_8 data) then raise Exit;
              receive data) in
      let rec read () =
        Ws.Payload.schedule_read payload ~on_eof ~on_read:(fun b ~off ~len ->
          Buffer.add_string buf (Bigstringaf.substring b ~off ~len);
          read ())
      in read () in
    {Ws.Websocket_connection.frame; eof=(fun ?error:_ () -> closed := true)}) in
  let deadline = Unix.gettimeofday () +. 5. in
  let incoming = Bigstringaf.create 65536 and buf = Bytes.create 65536 in
  let rec loop used =
    if !closed || (not !paired && Unix.gettimeofday () > deadline) then raise Exit;
    dispatched := false;
    match Server.next_read_operation connection with
    | `Close -> ()
    | `Read when !dispatched -> loop used
    | read_op ->
        let n = if used > 0 && read_op = `Read then Server.read connection incoming ~off:0 ~len:used else 0 in
        if n > 0 then (
          Bigstringaf.blit incoming ~src_off:n incoming ~dst_off:0 ~len:(used-n);
          loop (used-n))
        else (
          let wsd = Option.get !socket in
          Mutex.protect lock (fun () ->
            while not (Queue.is_empty pending) do
              let msg = Queue.take pending in
              Ws.Wsd.send_bytes wsd ~kind:`Text (Bytes.of_string msg) ~off:0 ~len:(String.length msg)
            done);
          let rec flush () = match Server.next_write_operation connection with
            | `Write ({Ws.IOVec.buffer;off;len}::_) ->
                let data = Bigstringaf.substring buffer ~off ~len in
                let written = Unix.write_substring fd data 0 len in
                if written = 0 then raise Exit;
                Server.report_write_result connection (`Ok written);
                flush ()
            | `Close _ -> raise Exit
            | _ -> () in
          flush ();
          match Unix.select [fd] [] [] 0.025 with
          | [],_,_ -> loop used
          | _ ->
              let n = Unix.read fd buf 0 (Bytes.length buf - used) in
              if n = 0 then raise Exit;
              Bigstringaf.blit_from_bytes buf ~src_off:0 incoming ~dst_off:used ~len:n;
              loop (used+n))
  in
  Fun.protect ~finally:(fun () -> Chats_session.stop session)
    (fun () -> try loop 0 with Exit | Unix.Unix_error _ | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ -> ())

let route t ~port req res =
  let headers = Http.req_headers req in
  let reject () =
    Http.write_head res ~status:403 ~headers:["Connection","close"];
    Http.res_end res in
  if Http.req_url req <> "/chats" || Http.req_method req <> "GET" ||
     Http.header_lookup headers "origin" <> Some t.origin ||
     Http.header_lookup headers "host" <> Some ("127.0.0.1:" ^ string_of_int port)
  then reject ()
  else
    let sha1 s = Digestif.SHA1.(to_raw_string (digest_string s)) in
    match Ws.Handshake.upgrade_headers ~sha1 ~request_method:`GET (Httpun.Headers.of_list headers) with
    | Error _ -> reject ()
    | Ok headers -> Http.upgrade res ~headers (serve t)
