type target = Process of { path : string; args : string list; stdout_tail : int option } | Websocket of string

(* Only the UI thread owns the handle table. The worker owns every OS
   descriptor and checks cancellation between bounded I/O operations. *)
type channel = {
  id : int;
  owner : string;
  target : target;
  stopped : bool Atomic.t;
  pending : int Atomic.t;
  lock : Mutex.t;
  outbound : (bool * string) Queue.t;
  mutable queued : int;
}

let emit_event = ref (fun (_ : string) (_ : Json.t) consumed -> consumed ())
let channels = Hashtbl.create 8
let next_id = ref 0
let live ch = not (Atomic.get ch.stopped)
let check ch = if not (live ch) then raise Exit
let deliver ch kind fields consumed =
  !emit_event ch.owner (Json.Object (("channelId", Json.Number (float_of_int ch.id)) ::
    ("type", Json.String kind) :: fields)) consumed

let emit ch kind data =
  check ch;
  (* Pause the single producer when the UI falls behind. The pipe or socket
     then supplies backpressure without dropping channel events. *)
  while Atomic.get ch.pending >= 32 do
    Thread.delay 0.01;
    check ch
  done;
  Atomic.incr ch.pending;
  Host.enqueue (fun () ->
    if live ch then deliver ch kind ["data", Json.String data] (fun () -> Atomic.decr ch.pending))

let take ch =
  Mutex.protect ch.lock (fun () ->
    let next = Queue.take_opt ch.outbound in
    Option.iter (fun (_, payload) -> ch.queued <- ch.queued - String.length payload) next;
    next)

let max_frame binary = if binary then 24576 else 32768

let write owner id ~binary data =
  match Hashtbl.find_opt channels id with
  | Some ch when ch.owner = owner && live ch ->
      Mutex.protect ch.lock (fun () ->
        if binary && (match ch.target with Process _ -> true | _ -> false) then Error Plugin_protocol.Invalid_request
        else if String.length data > max_frame binary then Error Plugin_protocol.Resource_limit
        else if Queue.length ch.outbound >= 64 || ch.queued + String.length data > 262144 then Error Plugin_protocol.Resource_limit
        else begin
          Queue.push (binary, data) ch.outbound;
          ch.queued <- ch.queued + String.length data;
          Ok ()
        end)
  | _ -> Error Plugin_protocol.Invalid_request

let close owner id =
  match Hashtbl.find_opt channels id with
  | Some ch when ch.owner = owner ->
      Atomic.set ch.stopped true;
      Hashtbl.remove channels id;
      true
  | _ -> false

let cancel_plugin owner =
  Hashtbl.to_seq_keys channels |> List.of_seq |> List.iter (fun id -> ignore (close owner id))

external protect_write : Unix.file_descr -> bool -> bool = "logseq_channel_prepare_write"

let prepare_write fd ~socket =
  if not (protect_write fd socket) then ignore (Thread.sigmask Unix.SIG_BLOCK [Sys.sigpipe]);
  Unix.set_nonblock fd

let close_fd fd = try Unix.close fd with Unix.Unix_error _ -> ()
let with_pipe f =
  let r, w = Unix.pipe ~cloexec:true () in
  let opened = ref [r;w] in
  let release fd =
    opened := List.filter ((<>) fd) !opened;
    close_fd fd in
  Fun.protect ~finally:(fun () -> List.iter close_fd !opened) (fun () -> f r w release)

(* stdout and stderr are separate UTF-8 byte streams. Preserve an incomplete
   final scalar until the next read and reject malformed text at this edge. *)
(* Snapshot commands can return an entire terminal history. Keep only the
   approved suffix in the worker so the UI never queues discarded output. *)
let output ch kind = function
  | None -> fun s _ -> if s <> "" then emit ch kind s
  | Some limit ->
      let chunks = Queue.create () and size = ref 0 in
      fun s eof ->
        if s <> "" then begin
          Queue.push s chunks;
          size := !size + String.length s;
          while !size - String.length (Queue.peek chunks) >= limit do
            size := !size - String.length (Queue.pop chunks)
          done
        end;
        if eof && !size > 0 then begin
          let buffer = Buffer.create !size in
          Queue.iter (Buffer.add_string buffer) chunks;
          let bytes = Buffer.contents buffer in
          let rec boundary pos =
            if pos < !size && Char.code bytes.[pos] land 0xc0 = 0x80 then boundary (pos + 1)
            else pos in
          let start = boundary (max 0 (!size - limit)) in
          emit ch kind (String.sub bytes start (!size - start))
        end

let reader ch fd kind tail =
  let push = output ch kind tail in
  let buf = Bytes.create 8192 and carry = ref "" in
  fun () ->
    let n = Unix.read fd buf 0 (Bytes.length buf) in
    let s = !carry ^ Bytes.sub_string buf 0 n in
    let len = String.length s in
    let rec scan pos =
      if pos = len then pos else
      let decoded = String.get_utf_8_uchar s pos in
      if Uchar.utf_decode_is_valid decoded then scan (pos + Uchar.utf_decode_length decoded)
      else if n > 0 && len - pos < 4 then pos
      else failwith "Invalid UTF-8 from local process"
    in
    let complete = scan 0 in
    carry := String.sub s complete (len - complete);
    push (String.sub s 0 complete) (n = 0);
    n > 0

let environment () =
  List.filter_map (fun key ->
    Option.map (fun value -> key ^ "=" ^ value) (Sys.getenv_opt key))
    ["HOME"; "USERPROFILE"; "PATH"; "LANG"; "LC_ALL"; "TMPDIR"; "XDG_CONFIG_HOME"; "XDG_RUNTIME_DIR"; "SystemRoot"]
  |> Array.of_list

let run_process ch ~once path args stdout_tail =
  with_pipe (fun stdin_r stdin_w close_in ->
  with_pipe (fun stdout_r stdout_w close_out ->
  with_pipe (fun stderr_r stderr_w close_err ->
    check ch;
    let pid = Unix.create_process_env path (Array.of_list (path :: args)) (environment ())
      stdin_r stdout_w stderr_w in
    let status = ref None in
    let poll () =
      if !status = None then match Unix.waitpid [Unix.WNOHANG] pid with
        | 0, _ -> ()
        | _, result -> status := Some result
    in
    let reap () =
      if !status = None then begin
        (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
        for _ = 1 to 20 do if !status = None then (poll (); Thread.delay 0.01) done;
        if !status = None then begin
          (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
          ignore (Unix.waitpid [] pid)
        end
      end
    in
    Fun.protect ~finally:reap (fun () ->
      close_in stdin_r; close_out stdout_w; close_err stderr_w;
      if once then close_in stdin_w else prepare_write stdin_w ~socket:false;
      let streams = ref [stdout_r, reader ch stdout_r "stdout" stdout_tail; stderr_r, reader ch stderr_r "stderr" None] in
      let pending = ref "" and offset = ref 0 in
      emit ch "open" "";
      while !streams <> [] || !status = None do
        check ch;
        if !offset = String.length !pending then
          Option.iter (fun (_, data) -> pending := data; offset := 0) (take ch);
        let writable = if !offset < String.length !pending then [stdin_w] else [] in
        let readable, ready, _ = Unix.select (List.map fst !streams) writable [] 0.025 in
        streams := List.filter (fun (fd, read) -> not (List.mem fd readable) || read ()) !streams;
        if ready <> [] then
          offset := !offset + Unix.single_write_substring stdin_w !pending !offset (String.length !pending - !offset);
        poll ()
      done;
      match Option.get !status with
      | Unix.WEXITED code -> code
      | Unix.WSIGNALED _ | Unix.WSTOPPED _ -> -1))))

let run_socket ch url =
  let module Client = Httpun_ws.Client_connection in
  let module Wsd = Httpun_ws.Wsd in
  let uri = Uri.of_string url in
  let port = Option.get (Uri.port uri) in
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> close_fd fd) (fun () ->
    prepare_write fd ~socket:true;
    let deadline = Unix.gettimeofday () +. 8. in
    let rec await_connect () =
      check ch;
      if Unix.gettimeofday () > deadline then failwith "Socket timeout";
      match Unix.select [] [fd] [] 0.05 with
      | _, [], _ -> await_connect ()
      | _ -> if Unix.getsockopt_error fd <> None then failwith "Socket unavailable"
    in
    (try Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port))
     with Unix.Unix_error (Unix.EINPROGRESS, _, _) -> await_connect ());
    let connection = ref None and ended = ref false and dispatched = ref false in
    let message = Buffer.create 256 and binary = ref false in
    let websocket_handler wsd =
      connection := Some wsd;
      emit ch "open" "";
      let frame ~opcode ~is_fin ~len:_ payload =
        dispatched := true;
        let control = Buffer.create 16 in
        let data = match opcode with
          | `Binary -> binary := true; message
          | `Text -> binary := false; message
          | `Continuation -> message
          | _ -> control in
        let on_eof () =
          if is_fin then begin
            let body = Buffer.contents data in
            Buffer.clear data;
            match opcode with
            | `Connection_close ->
                let code =
                  if body = "" then `Normal_closure
                  else if String.length body < 2 then `Protocol_error
                  else match String.get_uint16_be body 0 with
                    | n when (n >= 1000 && n <= 1003) || (n >= 1007 && n <= 1014)
                          || (n >= 3000 && n < 5000) -> `Other n
                    | _ -> `Protocol_error in
                Wsd.close ~code wsd;
                ended := true
            | `Ping ->
                let len = String.length body in
                let buffer = Bigstringaf.of_string ~off:0 ~len body in
                Wsd.send_pong ~application_data:{Httpun_ws.IOVec.buffer; off = 0; len} wsd
            | `Pong -> ()
            | `Other _ -> failwith "Unknown frame"
            | `Text | `Binary | `Continuation ->
                if !binary then emit ch "binary" (Base64.encode_exn body)
                else if Plugin_protocol.valid_utf8 body then emit ch "text" body
                else failwith "Invalid UTF-8 frame"
          end in
        let rec read () =
          Httpun_ws.Payload.schedule_read payload ~on_eof ~on_read:(fun b ~off ~len ->
            if Buffer.length data + len > max_frame !binary then failwith "Frame too large";
            Buffer.add_string data (Bigstringaf.substring b ~off ~len);
            read ())
        in read ()
      in
      {Httpun_ws.Websocket_connection.frame; eof = (fun ?error:_ () -> ended := true)}
    in
    let headers = Httpun.Headers.of_list ["host", "127.0.0.1:" ^ string_of_int port] in
    let conn = Client.connect ~nonce:(Mirage_crypto_rng_unix.getrandom 16) ~headers
      ~sha1:(fun s -> Digestif.SHA1.(to_raw_string (digest_string s)))
      ~error_handler:(fun _ -> failwith "Socket handshake failed") ~websocket_handler (Uri.path uri) in
    let buf = Bytes.create 65536 and incoming = Bigstringaf.create 65536 and used = ref 0 in
    let rec drain () =
      dispatched := false;
      match Client.next_read_operation conn with
      | `Close -> ended := true
      | `Read when !dispatched -> drain ()
      | `Read when !used > 0 ->
          let n = Client.read conn incoming ~off:0 ~len:!used in
          if n > 0 then begin
            used := !used - n;
            Bigstringaf.blit incoming ~src_off:n incoming ~dst_off:0 ~len:!used;
            drain ()
          end
      | _ -> ()
    in
    let write_item { Httpun_ws.IOVec.buffer; off; len } =
      let s = Bigstringaf.substring buffer ~off ~len in
      Client.report_write_result conn (`Ok (Unix.single_write_substring fd s 0 len))
    in
    let rec loop () =
      check ch;
      if !connection = None && Unix.gettimeofday () > deadline then failwith "Handshake timeout";
      drain ();
      if not !ended then begin
        (match !connection, Client.next_write_operation conn with
         | Some wsd, `Yield ->
             Option.iter (fun (is_binary, s) ->
               Wsd.send_bytes wsd ~kind:(if is_binary then `Binary else `Text)
                 ~off:0 ~len:(String.length s) (Bytes.of_string s)) (take ch)
         | _ -> ());
        let outgoing = match Client.next_write_operation conn with
          | `Write (item :: _) -> Some item
          | `Close _ -> ended := true; None
          | _ -> None in
        let reads, writes, _ = Unix.select [fd] (if outgoing = None then [] else [fd]) [] 0.025 in
        if writes <> [] then write_item (Option.get outgoing);
        if reads <> [] then begin
          if !used = Bytes.length buf then failwith "Socket framing overflow";
          let n = Unix.read fd buf 0 (Bytes.length buf - !used) in
          if n = 0 then ended := true else begin
            Bigstringaf.blit_from_bytes buf ~src_off:0 incoming ~dst_off:!used ~len:n;
            used := !used + n
          end
        end;
        loop ()
      end
    in
    (try loop () with Exit when not (live ch) -> ());
    let wsd = match !connection with
      | None -> failwith "Socket closed before upgrade"
      | Some wsd -> wsd in
    if not (live ch) && not (Wsd.is_closed wsd) then Wsd.close ~code:`Normal_closure wsd;
    (* Flush the close reply before releasing the descriptor. A peer that
       stops reading must not keep an unloaded plugin alive. *)
    let until = Unix.gettimeofday () +. 0.25 in
    let rec flush () =
      match Client.next_write_operation conn with
      | `Write (item :: _) when Unix.gettimeofday () < until ->
          let _, ready, _ = Unix.select [] [fd] [] 0.025 in
          if ready <> [] then write_item item;
          flush ()
      | _ -> ()
    in
    flush ();
    0)

let run ch once =
  let kind, fields =
    try
      let code = match ch.target with
        | Process { path; args; stdout_tail } -> run_process ch ~once path args stdout_tail
        | Websocket url -> run_socket ch url in
      "exit", ["code", Json.Number (float_of_int code)]
    with _ -> "error", ["data", Json.String "Local transport failed"]
  in
  Host.enqueue (fun () ->
    if close ch.owner ch.id then deliver ch kind fields ignore)

let open_channel ?(once = false) owner target =
  let count = Hashtbl.fold (fun _ ch n -> if ch.owner = owner then n + 1 else n) channels 0 in
  if Sys.win32 then Error Plugin_protocol.Unsupported
  else if count >= 12 || Hashtbl.length channels >= 64 || !next_id >= 2147483647 then Error Plugin_protocol.Resource_limit
  else begin
    incr next_id;
    let ch = { id = !next_id; owner; target; stopped = Atomic.make false; pending = Atomic.make 0;
               lock = Mutex.create (); outbound = Queue.create (); queued = 0 } in
    Hashtbl.add channels ch.id ch;
    let start () = if live ch then ignore (Thread.create (fun () -> run ch once) ()) in
    Ok (ch.id, start)
  end
