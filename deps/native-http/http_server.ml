(* Threaded HTTP/1.1 server adapted from the db-worker native daemon
   transport. Kept dependency-free so the desktop API server can run in
   the UI process without sharing daemon state. *)

let error_logger =
  Atomic.make (fun error -> prerr_endline ("http-server-handler-failed: " ^ error))
let set_error_logger logger = Atomic.set error_logger logger
let log_error exn = (Atomic.get error_logger) (Printexc.to_string exn)

type res =
  { res_conn : conn
  ; res_mu : Mutex.t
  ; mutable res_head_sent : bool
  ; mutable res_chunked : bool
  ; mutable res_ended : bool
  ; mutable res_close : bool
  }

and req =
  { req_method_ : string
  ; req_url_ : string
  ; req_headers_ : (string * string) list
  ; req_body_ : string
  ; req_conn : conn
  }

and conn =
  { conn_fd : Unix.file_descr
  ; conn_write_fd : Unix.file_descr
  ; conn_mu : Mutex.t
  ; mutable conn_closed : bool
  ; mutable conn_wake : Unix.file_descr option
  ; mutable conn_fd_closed : bool
  ; mutable conn_writers : int
  ; mutable conn_write_fd_closed : bool
  ; conn_on_close : (unit -> unit) list ref
  ; conn_server : server
  }

and server =
  { srv_handler : req -> res -> unit
  ; srv_max_body_bytes : int option
  ; srv_error_headers : (string * string) list
  ; srv_mu : Mutex.t
  ; mutable srv_listen : Unix.file_descr option
  ; srv_conns : conn list ref
  }

type reader =
  { fd : Unix.file_descr
  ; buf : Bytes.t
  ; mutable pos : int
  ; mutable len : int
  }

let reader_of_fd fd = { fd; buf = Bytes.create 65536; pos = 0; len = 0 }

let reader_fill (r : reader) : bool =
  if r.pos < r.len then true
  else begin
    r.pos <- 0;
    r.len <- 0;
    match
      (try Unix.read r.fd r.buf 0 (Bytes.length r.buf)
       with Unix.Unix_error _ -> -1)
    with
    | n when n <= 0 -> false
    | n ->
        r.len <- n;
        true
  end

let reader_line (r : reader) : string option =
  let out = Buffer.create 256 in
  let prev_cr = ref false in
  let rec go () =
    if not (reader_fill r) then
      if Buffer.length out = 0 then None else Some (Buffer.contents out)
    else begin
      let c = Bytes.get r.buf r.pos in
      r.pos <- r.pos + 1;
      if c = '\n' && !prev_cr then begin
        Buffer.truncate out (Buffer.length out - 1);
        Some (Buffer.contents out)
      end
      else begin
        prev_cr := c = '\r';
        Buffer.add_char out c;
        go ()
      end
    end
  in
  go ()

let reader_read (r : reader) (n : int) : string =
  let out = Buffer.create (min n 65536) in
  let remaining = ref n in
  while !remaining > 0 do
    if not (reader_fill r) then remaining := 0
    else begin
      let take = min !remaining (r.len - r.pos) in
      Buffer.add_subbytes out r.buf r.pos take;
      r.pos <- r.pos + take;
      remaining := !remaining - take
    end
  done;
  Buffer.contents out

let reader_discard (r : reader) (n : int) : unit =
  let remaining = ref n in
  while !remaining > 0 do
    if not (reader_fill r) then remaining := 0
    else begin
      let take = min !remaining (r.len - r.pos) in
      r.pos <- r.pos + take;
      remaining := !remaining - take
    end
  done

let header_lookup (headers : (string * string) list) (name : string) :
    string option =
  let name = String.lowercase_ascii name in
  let rec go = function
    | [] -> None
    | (k, v) :: rest ->
        if String.lowercase_ascii k = name then Some v else go rest
  in
  go headers

let header_present headers name = header_lookup headers name <> None

let parse_request_line (line : string) : (string * string) option =
  match String.split_on_char ' ' line with
  | meth :: url :: _ when meth <> "" && url <> "" -> Some (meth, url)
  | _ -> None

let parse_header_line (line : string) : (string * string) option =
  match String.index_opt line ':' with
  | Some i when i > 0 ->
      let name = String.sub line 0 i in
      let value = String.sub line (i + 1) (String.length line - i - 1) in
      Some (String.trim name, String.trim value)
  | _ -> None

let read_headers (r : reader) : (string * string) list option =
  let rec go acc =
    match reader_line r with
    | None -> None
    | Some "" -> Some (List.rev acc)
    | Some line -> (
        match parse_header_line line with
        | Some h -> go (h :: acc)
        | None -> go acc)
  in
  go []

type body_read =
  | Body of string
  | Body_too_large

let body_size_exceeded max_body_bytes size =
  match max_body_bytes with
  | Some max_bytes -> size > max_bytes
  | None -> false

let body_chunk_exceeded max_body_bytes current chunk_size =
  match max_body_bytes with
  | Some max_bytes -> chunk_size > max_bytes - current
  | None -> false

let read_chunked_body (r : reader) max_body_bytes : body_read =
  let out = Buffer.create 4096 in
  let total = ref 0 in
  let too_large = ref false in
  let rec go () =
    if not !too_large then
      match reader_line r with
      | None -> ()
      | Some line ->
          let size_str =
            match String.index_opt line ';' with
            | Some i -> String.sub line 0 i
            | None -> line
          in
          (match int_of_string_opt ("0x" ^ String.trim size_str) with
           | None | Some 0 -> ignore (read_headers r)
           | Some n ->
               if body_chunk_exceeded max_body_bytes !total n then too_large := true;
               if !too_large then reader_discard r n
               else begin
                 total := !total + n;
                 Buffer.add_string out (reader_read r n)
               end;
               ignore (reader_line r);
               go ())
  in
  go ();
  if !too_large then Body_too_large else Body (Buffer.contents out)

let read_body_of (r : reader) (headers : (string * string) list) max_body_bytes : body_read =
  match header_lookup headers "content-length" with
  | Some len_s -> (
      match int_of_string_opt (String.trim len_s) with
      | Some n when n > 0 ->
          if body_size_exceeded max_body_bytes n then begin
            reader_discard r n;
            Body_too_large
          end
          else Body (reader_read r n)
      | _ -> Body "")
  | None -> (
      match header_lookup headers "transfer-encoding" with
      | Some te when String.lowercase_ascii (String.trim te) = "chunked" ->
          read_chunked_body r max_body_bytes
      | _ -> Body "")

let write_all (fd : Unix.file_descr) (data : string) : unit =
  let bytes = Bytes.unsafe_of_string data in
  let rec go off =
    if off < String.length data then
      let n = Unix.write fd bytes off (String.length data - off) in
      go (off + n)
  in
  go 0

let status_reason = function
  | 101 -> "Switching Protocols"
  | 200 -> "OK"
  | 202 -> "Accepted"
  | 204 -> "No Content"
  | 400 -> "Bad Request"
  | 401 -> "Unauthorized"
  | 403 -> "Forbidden"
  | 404 -> "Not Found"
  | 405 -> "Method Not Allowed"
  | 410 -> "Gone"
  | 406 -> "Not Acceptable"
  | 409 -> "Conflict"
  | 413 -> "Content Too Large"
  | 415 -> "Unsupported Media Type"
  | 500 -> "Internal Server Error"
  | 503 -> "Service Unavailable"
  | code -> string_of_int code

let close_write_fd_locked (conn : conn) : unit =
  if conn.conn_closed && conn.conn_writers = 0 && not conn.conn_write_fd_closed then begin
    conn.conn_write_fd_closed <- true;
    try Unix.close conn.conn_write_fd with Unix.Unix_error _ -> ()
  end

let finish_write (conn : conn) : unit =
  Mutex.lock conn.conn_mu;
  conn.conn_writers <- conn.conn_writers - 1;
  close_write_fd_locked conn;
  Mutex.unlock conn.conn_mu

let shutdown_conn (conn : conn) : unit =
  Mutex.lock conn.conn_mu;
  if not conn.conn_fd_closed then
    (try Unix.shutdown conn.conn_fd Unix.SHUTDOWN_ALL
     with Unix.Unix_error _ -> ());
  Mutex.unlock conn.conn_mu

let write_conn (conn : conn) (data : string) : unit =
  if String.length data > 0 then begin
    Mutex.lock conn.conn_mu;
    let can_write = not conn.conn_closed && not conn.conn_write_fd_closed in
    if can_write then conn.conn_writers <- conn.conn_writers + 1;
    Mutex.unlock conn.conn_mu;
    if can_write then begin
      (try write_all conn.conn_write_fd data
       with exn ->
         (* A failed streaming write otherwise leaves the peer waiting on a
            connection that the server will never use again. *)
         shutdown_conn conn;
         finish_write conn;
         raise exn);
      finish_write conn
    end
  end

let conn_is_closed (conn : conn) : bool =
  Mutex.lock conn.conn_mu;
  let closed = conn.conn_closed in
  Mutex.unlock conn.conn_mu;
  closed

let write_simple_response conn status body =
  let extra_headers =
    String.concat ""
      (List.map
         (fun (name, value) -> name ^ ": " ^ value ^ "\r\n")
         conn.conn_server.srv_error_headers)
  in
  write_conn conn
    (Printf.sprintf
       "HTTP/1.1 %d %s\r\n%sContent-Type: text/plain; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
       status (status_reason status) extra_headers (String.length body) body)

let res_send_raw (res : res) (data : string) : unit =
  write_conn res.res_conn data

let write_head (res : res) ~status ~headers : unit =
  Mutex.lock res.res_mu;
  (try
     if res.res_ended || res.res_head_sent then invalid_arg "write_head after end"
     else begin
       res.res_head_sent <- true;
       res.res_chunked <- status <> 101 && not (header_present headers "Content-Length");
       let b = Buffer.create 512 in
       Buffer.add_string b
         (Printf.sprintf "HTTP/1.1 %d %s\r\n" status (status_reason status));
       List.iter
         (fun (k, v) -> Buffer.add_string b (k ^ ": " ^ v ^ "\r\n"))
         headers;
       (match header_lookup headers "Connection" with
        | Some v when String.lowercase_ascii (String.trim v) = "close" ->
            res.res_close <- true
        | _ -> ());
       if res.res_chunked then Buffer.add_string b "Transfer-Encoding: chunked\r\n";
       Buffer.add_string b "\r\n";
       res_send_raw res (Buffer.contents b)
     end
   with exn ->
     Mutex.unlock res.res_mu;
     raise exn);
  Mutex.unlock res.res_mu

let upgrade res ~headers handle =
  write_head res ~status:101 ~headers;
  res.res_ended <- true;
  res.res_close <- true;
  handle res.res_conn.conn_fd

let write (res : res) (data : string) : unit =
  Mutex.lock res.res_mu;
  (try
     if not res.res_ended then
       if res.res_chunked then begin
         let len = String.length data in
         if len <= 16384 then
           res_send_raw res (Printf.sprintf "%x\r\n%s\r\n" len data)
         else begin
           res_send_raw res (Printf.sprintf "%x\r\n" len);
           res_send_raw res data;
           res_send_raw res "\r\n"
         end
       end
       else res_send_raw res data
   with exn ->
     Mutex.unlock res.res_mu;
     raise exn);
  Mutex.unlock res.res_mu

(* Closing the write end wakes exactly one asynchronous response waiter.
   Synchronous handlers never allocate a channel. *)
let wake_locked conn =
  Option.iter (fun fd ->
    conn.conn_wake <- None;
    Unix.close fd) conn.conn_wake

let res_end (res : res) : unit =
  Mutex.protect res.res_mu (fun () ->
    if not res.res_ended then begin
      res.res_ended <- true;
      Fun.protect
        ~finally:(fun () -> Mutex.protect res.res_conn.conn_mu (fun () -> wake_locked res.res_conn))
        (fun () ->
          if res.res_chunked then res_send_raw res "0\r\n\r\n";
          if res.res_close then shutdown_conn res.res_conn)
    end)

let req_method (req : req) : string = req.req_method_
let req_url (req : req) : string = req.req_url_
let req_headers (req : req) : (string * string) list = req.req_headers_
let req_body (req : req) : string = req.req_body_
let read_body (req : req) : string = req.req_body_
let read_body_buffer (req : req) : string = req.req_body_

let on_close (req : req) (f : unit -> unit) : unit =
  req.req_conn.conn_on_close := f :: !(req.req_conn.conn_on_close)

let conn_fire_close (conn : conn) : unit =
  List.iter (fun f -> try f () with _ -> ()) (List.rev !(conn.conn_on_close));
  conn.conn_on_close := []

let conn_close (conn : conn) : unit =
  Mutex.lock conn.conn_mu;
  conn.conn_closed <- true;
  if not conn.conn_fd_closed then begin
    conn.conn_fd_closed <- true;
    (try Unix.shutdown conn.conn_fd Unix.SHUTDOWN_ALL
     with Unix.Unix_error _ -> ());
    try Unix.close conn.conn_fd with Unix.Unix_error _ -> ()
  end;
  close_write_fd_locked conn;
  Mutex.unlock conn.conn_mu;
  let srv = conn.conn_server in
  Mutex.lock srv.srv_mu;
  srv.srv_conns := List.filter (fun c -> not (c == conn)) !(srv.srv_conns);
  Mutex.unlock srv.srv_mu;
  conn_fire_close conn

let close_after_response res r ~watch_disconnect =
  let conn = res.res_conn in
  let channel = Mutex.protect res.res_mu (fun () ->
    if res.res_ended then `Done res.res_close
    else Mutex.protect conn.conn_mu (fun () ->
      if conn.conn_closed then `Done true
      else
        let input, output =
          if Sys.win32 then Unix.socketpair ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0
          else Unix.pipe ~cloexec:true () in
        conn.conn_wake <- Some output;
        `Wait input)) in
  match channel with
  | `Done close -> close
  | `Wait wake ->
      let cleanup () =
        Mutex.protect conn.conn_mu (fun () -> wake_locked conn);
        Unix.close wake in
      (* A finite response can finish after the client half-closes a pipeline.
         Streams also need to observe disconnects behind buffered data. *)
      let rec wait () =
        let buffered = r.len - r.pos in
        let watch_peer = buffered = 0 || (watch_disconnect && buffered < Bytes.length r.buf) in
        let reads = if watch_peer then [wake; conn.conn_fd] else [wake] in
        match Unix.select reads [] [] (-1.) with
        | ready, _, _ when List.mem wake ready ->
            conn_is_closed conn || Mutex.protect res.res_mu (fun () -> res.res_close)
        | _ ->
            if r.pos > 0 then Bytes.blit r.buf r.pos r.buf 0 buffered;
            r.pos <- 0;
            r.len <- buffered;
            (match Unix.read conn.conn_fd r.buf buffered (Bytes.length r.buf - buffered) with
             | 0 -> true
             | n -> r.len <- buffered + n; wait ()
             | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ())
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
      in
      Fun.protect ~finally:cleanup wait

let serve_connection (conn : conn) : unit =
  if not Sys.win32 then ignore (Thread.sigmask Unix.SIG_BLOCK [ Sys.sigpipe ]);
  let r = reader_of_fd conn.conn_fd in
  let rec loop () =
    if conn_is_closed conn then conn_close conn
    else
    match reader_line r with
    | None -> conn_close conn
    | Some "" -> loop ()
    | Some request_line -> (
        match parse_request_line request_line with
        | None -> conn_close conn
        | Some (meth, url) -> (
            match read_headers r with
            | None -> conn_close conn
            | Some headers -> (
                match read_body_of r headers conn.conn_server.srv_max_body_bytes with
                | Body_too_large ->
                    write_simple_response conn 413 "Content Too Large";
                    conn_close conn
                | Body body ->
                    let req =
                      { req_method_ = meth
                      ; req_url_ = url
                      ; req_headers_ = headers
                      ; req_body_ = body
                      ; req_conn = conn
                      }
                    in
                    let res =
                      { res_conn = conn
                      ; res_mu = Mutex.create ()
                      ; res_head_sent = false
                      ; res_chunked = false
                      ; res_ended = false
                      ; res_close =
                          (match header_lookup headers "connection" with
                           | Some v when String.lowercase_ascii (String.trim v) = "close" ->
                               true
                           | _ -> false)
                      }
                    in
                    if conn_is_closed conn then conn_close conn
                    else begin
                      let callbacks = !(conn.conn_on_close) in
                      (try conn.conn_server.srv_handler req res
                       with exn ->
                         (try
                            if not (Mutex.protect res.res_mu (fun () -> res.res_head_sent)) then
                              write_head res ~status:500 ~headers:[]
                          with _ -> ());
                         (try res_end res with _ -> ());
                         log_error exn);
                      let watch_disconnect = callbacks != !(conn.conn_on_close) in
                      if close_after_response res r ~watch_disconnect then conn_close conn else loop ()
                    end)))
  in
  try loop () with _ -> conn_close conn

let create ?max_body_bytes ?(error_headers = []) (handler : req -> res -> unit) : server =
  (match max_body_bytes with
   | Some max_bytes when max_bytes <= 0 -> invalid_arg "max_body_bytes must be positive"
   | _ -> ());
  (* Streaming responses can be written by application threads. Report a
     disconnected peer as EPIPE instead of terminating the whole process. *)
  if not Sys.win32 then Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  { srv_handler = handler
  ; srv_max_body_bytes = max_body_bytes
  ; srv_error_headers = error_headers
  ; srv_mu = Mutex.create ()
  ; srv_listen = None
  ; srv_conns = ref []
  }

let disable_timeouts (_server : server) : unit = ()

let address_port (server : server) : int option =
  match server.srv_listen with
  | None -> None
  | Some fd -> (
      match Unix.getsockname fd with
      | Unix.ADDR_INET (_, port) -> Some port
      | _ -> None)

let accept_loop (server : server) (listen_fd : Unix.file_descr) : unit =
  let active () =
    Mutex.lock server.srv_mu;
    let active =
      match server.srv_listen with
      | Some fd when fd == listen_fd -> true
      | _ -> false
    in
    Mutex.unlock server.srv_mu;
    active
  in
  let accept_ready () =
    Mutex.lock server.srv_mu;
    let accepted =
      match server.srv_listen with
      | Some fd when fd == listen_fd -> (
          match
            (try Some (Unix.accept ~cloexec:true listen_fd) with Unix.Unix_error _ -> None)
          with
          | Some (client_fd, _addr) ->
              (try Unix.clear_nonblock client_fd with Unix.Unix_error _ -> ());
              (* small request/response writes over loopback otherwise
                 stall on Nagle holding a segment until the peer's
                 delayed ACK arrives; the daemon answers in chunked
                 pieces, so every response tail would pay up to one
                 delayed-ACK timeout on keep-alive connections *)
              (try Unix.setsockopt client_fd Unix.TCP_NODELAY true with Unix.Unix_error _ -> ());
              (match (try Some (Unix.dup ~cloexec:true client_fd) with Unix.Unix_error _ -> None) with
               | None ->
                   (try Unix.close client_fd with Unix.Unix_error _ -> ());
                   None
               | Some write_fd ->
                   (* Bound the time one stalled loopback client can pin a
                      streaming response writer. Slow consumers are dropped
                      so event clients can reconnect and resynchronize. *)
                   (try Unix.setsockopt_float write_fd Unix.SO_SNDTIMEO 5.0
                    with Unix.Unix_error _ -> ());
                   let conn =
                     { conn_fd = client_fd
                     ; conn_write_fd = write_fd
                     ; conn_mu = Mutex.create ()
                     ; conn_closed = false
                     ; conn_wake = None
                     ; conn_fd_closed = false
                     ; conn_writers = 0
                     ; conn_write_fd_closed = false
                     ; conn_on_close = ref []
                     ; conn_server = server
                     }
                   in
                   server.srv_conns := conn :: !(server.srv_conns);
                   Some conn)
          | None -> None)
      | _ -> None
    in
    Mutex.unlock server.srv_mu;
    accepted
  in
  let rec go () =
    if active () then begin
      match
        (try Unix.select [ listen_fd ] [] [] 0.1
         with Unix.Unix_error _ -> ([], [], []))
      with
      | [], _, _ -> go ()
      | _ ->
          (match accept_ready () with
           | Some conn -> ignore (Thread.create serve_connection conn)
           | None -> ());
          go ()
    end
  in
  go ()

let resolve_host host =
  match Unix.getaddrinfo host "" [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ] with
  | { Unix.ai_addr = Unix.ADDR_INET (addr, _) } :: _ ->
      Unix.domain_of_sockaddr (Unix.ADDR_INET (addr, 0)), addr
  | _ -> invalid_arg ("could not resolve host: " ^ host)

let listen (server : server) ~port ~host : (int, exn) result =
  try
    let domain, inet_addr = resolve_host host in
    let fd = Unix.socket ~cloexec:true domain Unix.SOCK_STREAM 0 in
    Unix.setsockopt fd Unix.SO_REUSEADDR true;
    Unix.set_nonblock fd;
    let addr = Unix.ADDR_INET (inet_addr, port) in
    Unix.bind fd addr;
    Unix.listen fd 128;
    server.srv_listen <- Some fd;
    ignore (Thread.create (fun () -> accept_loop server fd) ());
    Ok
      (match Unix.getsockname fd with
       | Unix.ADDR_INET (_, bound) -> bound
       | _ -> port)
  with exn -> Error exn

let close (server : server) : unit =
  Mutex.lock server.srv_mu;
  let listen_fd = server.srv_listen in
  server.srv_listen <- None;
  let conns = !(server.srv_conns) in
  (match listen_fd with
   | Some fd ->
       (try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ());
       (try Unix.close fd with Unix.Unix_error _ -> ())
   | None -> ());
  Mutex.unlock server.srv_mu;
  (* Only the connection thread closes the accepted read descriptor. The
     reserved write descriptor is reference-counted so close cannot reuse it
     while an application thread is writing a streaming response. *)
  List.iter
    (fun conn ->
      Mutex.lock conn.conn_mu;
      conn.conn_closed <- true;
      wake_locked conn;
      if not conn.conn_fd_closed then
        (try Unix.shutdown conn.conn_fd Unix.SHUTDOWN_ALL
         with Unix.Unix_error _ -> ());
      close_write_fd_locked conn;
      Mutex.unlock conn.conn_mu)
    conns
