type request =
  { url : string
  ; method_ : string
  ; headers : (string * string) list
  ; body : string option
  }

type response =
  { status : int
  ; headers : (string * string) list
  ; body : string
  }

let req_to_hooks (r : request) : Native_test_hooks.http_req =
  { Native_test_hooks.url = r.url; method_ = r.method_
  ; headers = r.headers; body = r.body }

let resp_of_hooks (r : Native_test_hooks.http_resp) : response =
  { status = r.status; headers = r.headers; body = r.body }

let real_send (req : request) : response Db_worker_effect.t =
  Db_worker_effect.map
    (fun (resp : Http.response) ->
       { status = resp.status; headers = resp.headers; body = resp.body })
    (Http.send
       { url = req.url; method_ = req.method_; headers = req.headers; body = req.body })

(* Test driver: tests rebind this like the cljs js/fetch stub. *)
let send_impl = ref real_send

let send req = !send_impl req

let gzip_payload_offset prefix =
  let length = String.length prefix in
  if length < 10 then None
  else
    let flags = Char.code prefix.[3] in
    let skip_string offset flag =
      if flags land flag = 0 then Some offset
      else if offset >= length then None
      else Option.map succ (String.index_from_opt prefix offset '\x00')
    in
    let after_extra =
      if flags land 0x04 = 0 then Some 10
      else if length < 12 then None
      else Some (12 + String.get_uint16_le prefix 10)
    in
    let after_filename = Option.bind after_extra (fun offset -> skip_string offset 0x08) in
    Option.bind after_filename (fun offset -> skip_string offset 0x10)
    |> Option.map (fun offset -> if flags land 0x02 = 0 then offset else offset + 2)

let decoded_read read first =
  let output = Bigstringaf.create Gz.io_buffer_size in
  let input chunk = Bigstringaf.of_string ~off:0 ~len:(String.length chunk) chunk in
  let decoder = ref (Gz.Inf.src (Gz.Inf.decoder `Manual ~o:output) (input first) 0 (String.length first)) in
  let ended = ref false in
  let input_ended = ref false in
  let next () =
    let task, resolver = Db_worker_effect.wait () in
    let reject error = Db_worker_effect.reject resolver error in
    let rec verify_end chunk =
      if Gz.Inf.src_rem chunk <> 0 then reject (Failure "Unexpected data after gzip member")
      else Db_worker_effect.on_any (read ())
        (function
          | Some "" -> verify_end chunk
          | Some _ -> reject (Failure "Unexpected data after gzip member")
          | None ->
              ended := true;
              let length = Gz.io_buffer_size - Gz.Inf.dst_rem chunk in
              Db_worker_effect.wakeup resolver
                (if length = 0 then None else Some (Bigstringaf.substring output ~off:0 ~len:length))) reject
    and step () =
      if !ended then Db_worker_effect.wakeup resolver None
      else
        try match Gz.Inf.decode !decoder with
        | `End state -> verify_end state
        | `Flush state ->
            let length = Gz.io_buffer_size - Gz.Inf.dst_rem state in
            decoder := Gz.Inf.flush state;
            if length = 0 then step ()
            else Db_worker_effect.wakeup resolver (Some (Bigstringaf.substring output ~off:0 ~len:length))
        | `Malformed message -> reject (Failure ("Invalid gzip: " ^ message))
        | `Await state ->
            if !input_ended then reject (Failure "Truncated gzip stream")
            else Db_worker_effect.on_any (read ()) (fun chunk ->
              let chunk = match chunk with None -> input_ended := true; "" | Some chunk -> chunk in
              decoder := Gz.Inf.src state (input chunk) 0 (String.length chunk);
              step ()) reject
        with error -> reject error in
    step ();
    task in
  next

let send_stream (req : request) consume =
  let has_header headers name value =
    List.exists (fun (key, actual) ->
      String.lowercase_ascii key = name && String.lowercase_ascii actual = value) headers in
  let snapshot = has_header req.headers "accept" "application/transit+json" in
  let request_headers =
    if snapshot then ("accept-encoding", "gzip, identity") :: req.headers else req.headers in
  Http_transport.send_stream ~url:req.url ~method_:req.method_ ~headers:request_headers ~body:req.body
    (fun status headers read ->
      if not (snapshot || has_header headers "content-encoding" "gzip") then consume status headers read
      else
        let rec peek prefix =
          let length = String.length prefix in
          let has_magic = length >= 2 && String.sub prefix 0 2 = "\x1f\x8b" in
          if length >= 2 && not has_magic then passthrough prefix
          (* The inflater requires the header and at least one payload byte
             in its first input. A header alone looks like end of input. *)
          else if Option.exists (fun offset -> offset < length) (gzip_payload_offset prefix) then
            consume status headers (decoded_read read prefix)
          else Db_worker_effect.bind (read ()) (function
            | Some chunk -> peek (prefix ^ chunk)
            | None when has_magic -> Db_worker_effect.error (Failure "Truncated gzip stream")
            | None -> passthrough prefix)
        and passthrough prefix =
          let first = ref (if prefix = "" then None else Some prefix) in
          consume status headers (fun () -> match !first with
            | Some chunk -> first := None; Db_worker_effect.pure (Some chunk)
            | None -> read ()) in
        peek "")

let () =
  Native_test_hooks.install_http_bytes_fn := (fun sb ->
      send_impl := (fun req ->
        Db_worker_effect.bind (sb (req_to_hooks req)) (fun body ->
            Db_worker_effect.pure { status = 200; headers = []; body })));
  Native_test_hooks.restore_http_bytes_fn := (fun () ->
      send_impl := real_send)
