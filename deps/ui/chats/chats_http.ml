(* One connection per request. Do not follow redirects or forward credentials
   outside the provider. A job can interrupt a blocked read with shutdown. *)
let () =
  Mirage_crypto_rng_unix.use_default ();
  if not Sys.win32 then Sys.set_signal Sys.sigpipe Sys.Signal_ignore

let connect host port =
  let rec try_address = function
    | [] -> failwith "Cannot connect to provider"
    | a :: rest ->
        let fd = Unix.socket ~cloexec:true a.Unix.ai_family Unix.SOCK_STREAM 0 in
        match Unix.connect fd a.ai_addr with
        | () -> fd
        | exception Unix.Unix_error _ -> Unix.close fd; try_address rest
  in
  Unix.getaddrinfo host (string_of_int port) [Unix.AI_SOCKTYPE Unix.SOCK_STREAM]
  |> try_address

let rec write_all fd data off =
  let remaining = String.length data - off in
  if remaining > 0 then
    let n = Unix.write_substring fd data off remaining in
    if n = 0 then raise End_of_file else write_all fd data (off+n)

let perform ~on_cancel ~url ~headers ~body ~include_errors consume =
  let module C = Httpun.Client_connection in
  let uri = Uri.of_string url in
  let secure = Uri.scheme uri = Some "https" in
  let host = Option.get (Uri.host uri) in
  let port = Option.value (Uri.port uri) ~default:(if secure then 443 else 80) in
  let fd = connect host port in
  let close = ref (fun () -> Unix.close fd) in
  let unregister = ref ignore in
  Fun.protect ~finally:(fun () -> !unregister (); !close ()) (fun () ->
    unregister := on_cancel (fun () ->
      try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ());
    let read, write =
      if secure then (
        let authenticator = Result.get_ok (Ca_certs_nss.authenticator ()) in
        let config = Result.get_ok (Tls.Config.client ~authenticator ()) in
        let name = Domain_name.host_exn (Domain_name.of_string_exn host) in
        let tls = Tls_unix.client_of_fd config ~host:name fd in
        close := (fun () -> Tls_unix.close tls);
        (fun buf len -> Tls_unix.read tls ~len buf), (fun s -> Tls_unix.write tls s))
      else
        (fun buf len -> Unix.read fd buf 0 len), (fun s -> write_all fd s 0)
    in
    let authority = (if String.contains host ':' then "["^host^"]" else host)
      ^ Option.fold ~none:"" ~some:(fun p -> ":"^string_of_int p) (Uri.port uri) in
    let headers = ("Host",authority) :: ("Connection","close") ::
      (match body with None -> headers | Some s -> ("Content-Length",string_of_int (String.length s))::headers) in
    List.iter (fun (_,s) ->
      if String.contains s '\r' || String.contains s '\n' then invalid_arg "Invalid header") headers;
    let req = Httpun.Request.create ~headers:(Httpun.Headers.of_list headers)
      (if Option.is_some body then `POST else `GET) (Uri.path_and_query uri) in
    let conn = C.create () and status = ref 0 and finished = ref false in
    let response_handler (response:Httpun.Response.t) reader =
      status := Httpun.Status.to_code response.status;
      let rec schedule () =
        Httpun.Body.Reader.schedule_read reader ~on_eof:(fun () -> finished := true)
          ~on_read:(fun buf ~off ~len ->
            if include_errors || (!status >= 200 && !status < 300) then
              consume (Bigstringaf.substring buf ~off ~len);
            schedule ())
      in schedule ()
    in
    let writer = C.request conn req ~response_handler
        ~error_handler:(function `Exn e -> raise e | _ -> failwith "Invalid HTTP response") in
    Option.iter (Httpun.Body.Writer.write_string writer) body;
    Httpun.Body.Writer.close writer;
    let rec flush () =
      match C.next_write_operation conn with
      | `Write chunks ->
          let total = List.fold_left (fun n {Httpun.IOVec.buffer; off; len} ->
            write (Bigstringaf.substring buffer ~off ~len); n+len) 0 chunks in
          C.report_write_result conn (`Ok total); flush ()
      | _ -> ()
    in
    flush ();
    let buf = Bytes.create 65536 and input = Bigstringaf.create 65536 in
    let rec loop used =
      if not !finished then (
        if used = Bytes.length buf then failwith "HTTP framing overflow";
        let n = read buf (Bytes.length buf - used) in
        Bigstringaf.blit_from_bytes buf ~src_off:0 input ~dst_off:used ~len:n;
        let len = n + used in
        let consumed = (if n = 0 then C.read_eof else C.read) conn input ~off:0 ~len in
        if n = 0 && not !finished then raise End_of_file;
        Bigstringaf.blit input ~src_off:consumed input ~dst_off:0 ~len:(len-consumed);
        loop (len-consumed))
    in
    loop 0;
    !status)
