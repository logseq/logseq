type json = Yojson.Safe.t
type fields = (string * json) list
type send = fields -> unit
exception Problem of string
exception Invalid_grant
let check condition reason = if not condition then raise (Problem reason)
let get key = function
  | `Assoc fields -> Option.value (List.assoc_opt key fields) ~default:`Null
  | _ -> `Null
let str key obj = Yojson.Safe.Util.to_string (get key obj)
let strings xs = `List (List.map (fun x -> `String x) xs)
let items = Yojson.Safe.Util.to_list
let optional key obj = match get key obj with `Null -> [] | xs -> items xs
let int = Yojson.Safe.Util.to_int
let limit = 1024 * 1024
let positive_usage = function
  | `Int value when value > 0 && value <= 9007199254740991 -> Some value
  | `Intlit raw ->
      (match int_of_string_opt raw with
       | Some value when value > 0 && value <= 9007199254740991 -> Some value
       | _ -> None)
  | `Float value when value >= 1. && value <= 9007199254740991. && mod_float value 1. = 0. ->
      Some (int_of_float value)
  | _ -> None

let utf16_length text =
  Moji.Utf8.of_string_lossy text |> Moji.measure Moji.Units |> Moji.length_to_int

let js_trimmed_nonempty text =
  let trimmed = Moji.Utf8.of_string_lossy text |> Moji.Space.trim Moji.Space.Ecmascript |> Moji.Utf8.to_string in
  trimmed <> ""

let window value =
  match value with
  | `Int n when n >= 512 && n <= 0x3fffffff -> n
  | _ -> raise (Problem "network")
let random n = Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
    (Mirage_crypto_rng_unix.getrandom n)

type job = {
  lock: Mutex.t;
  mutable cancelled: bool;
  mutable hooks: (unit -> unit) list;
  deadline: float;
  mutable transport: transport;
}
and transport = job -> url:string -> headers:(string * string) list -> body:string option -> include_errors:bool -> (string -> unit) -> int

let cancel job =
  Mutex.protect job.lock (fun () ->
    job.cancelled <- true;
    List.iter (fun f -> f ()) job.hooks;
    job.hooks <- [])

let poll job =
  if job.cancelled || Unix.gettimeofday () >= job.deadline then raise (Problem "timeout")

let on_cancel job f =
  Mutex.protect job.lock (fun () -> poll job; job.hooks <- f :: job.hooks);
  fun () -> Mutex.protect job.lock (fun () -> job.hooks <- List.filter ((!=) f) job.hooks)

let with_cancel job f body = Fun.protect ~finally:(on_cancel job f) body

let job ~seconds =
  let transport job = Chats_http.perform ~on_cancel:(on_cancel job) in
  { lock=Mutex.create (); cancelled=false; hooks=[]; deadline=Unix.gettimeofday () +. seconds; transport }

let set_transport job transport = job.transport <- transport

let parse s =
  check (String.is_valid_utf_8 s) "incomplete";
  Yojson.Safe.from_string s

let perform job ~headers ~body ~exchange url consume =
  poll job;
  let error = Buffer.create 256 in
  let status = job.transport job ~url ~headers ~body ~include_errors:exchange (fun chunk ->
    poll job;
    if exchange then (check (Buffer.length error + String.length chunk <= limit) "large";
                      Buffer.add_string error chunk);
    consume chunk) in
  poll job;
  match status with
  | n when n >= 200 && n < 300 -> ()
  | 429 -> raise (Problem "limit")
  | n when exchange ->
      let e = try get "error" (parse (Buffer.contents error)) with Yojson.Json_error _ -> `Null in
      if n = 400 && (e = `String "invalid_grant" || get "code" e = `String "invalid_grant")
      then raise Invalid_grant else raise (Problem "sign-in-exchange")
  | 403 when url = "https://api.openai.com/v1/models" -> raise (Problem "sign-in-restricted")
  | 403 when List.exists (fun prefix -> String.starts_with ~prefix url)
        ["https://api.openai.com/"; "https://auth.openai.com/"] -> raise (Problem "plan")
  | 401 | 403 -> raise (Problem "auth")
  | _ when url = "https://auth.openai.com/api/accounts/oauth/token" -> raise (Problem "auth")
  | _ -> raise (Problem "network")

let request job ?(headers=[]) ?body ?form ?(exchange=false) url =
  let headers, body = match form with
    | Some pairs -> ("Content-Type","application/x-www-form-urlencoded") :: headers,
        Some (Uri.encoded_of_query (List.map (fun (k,v) -> k,[v]) pairs))
    | None -> headers,body in
  let buf = Buffer.create 1024 in
  perform job ~headers ~body ~exchange url (fun s ->
    check (Buffer.length buf + String.length s <= 16 * limit) "large";
    Buffer.add_string buf s);
  if Buffer.length buf = 0 then `Null else parse (Buffer.contents buf)

let json_headers headers = ("Content-Type","application/json") :: headers
let post job ?(headers=[]) url body =
  request job ~headers:(json_headers headers) ~body:(Yojson.Safe.to_string body) url

(* Frame raw bytes first. A UTF-8 scalar may span any number of reads. *)
let stream (type a) job ?(headers=[]) ?(ndjson=false) url body (handle : json -> a option) =
  let line = Buffer.create 1024 and event = Buffer.create 1024 in
  let exception Complete of a in
  let dispatch raw =
    match handle (parse raw) with None -> () | Some value -> raise (Complete value) in
  let finish_line () =
    let s = Buffer.contents line in
    Buffer.clear line;
    let s = if String.ends_with ~suffix:"\r" s then String.sub s 0 (String.length s - 1) else s in
    if ndjson then (if s <> "" then dispatch s)
    else if s = "" && Buffer.length event > 0 then (
      dispatch (Buffer.contents event); Buffer.clear event)
    else if String.starts_with ~prefix:"data:" s then (
      Buffer.add_substring event s 5 (String.length s - 5);
      Buffer.add_char event '\n';
      check (Buffer.length event <= 4 * limit) "large")
  in
  let feed chunk =
    let rec loop start =
      let newline = String.index_from_opt chunk start '\n' in
      let len = Option.value newline ~default:(String.length chunk) - start in
      check (Buffer.length line + len <= 4 * limit) "large";
      Buffer.add_substring line chunk start len;
      Option.iter (fun i -> finish_line (); loop (i+1)) newline
    in loop 0
  in
  try
    perform job ~headers:(json_headers headers) ~body:(Some (Yojson.Safe.to_string body))
      ~exchange:false url feed;
    if ndjson && Buffer.length line > 0 then finish_line ();
    raise (Problem "incomplete")
  with Complete value -> poll job; value

let check_input limit count =
  Option.iter (fun maximum ->
    match positive_usage (get "input_tokens" (count ())) with
    | None -> raise (Problem "network")
    | Some n -> check (n <= maximum) "context-overflow") limit

type file = {pdf:bool; name:string; mime:string; data:string}
type prepared = {history:json list; text:string; parts:file list; max_output:int option; count_limit:int option}
type invoke = step:int -> name:string -> args:json -> json
type reply = string * int option

let prepare cmd ~vision ~pdf =
  let input = items (get "input" cmd) in
  let files = optional "files" cmd in
  let last,history = match List.rev input with
    | m::ms when get "role" m = `String "user" -> m,List.rev ms
    | _ -> raise (Problem "incomplete") in
  let size = List.fold_left (fun total msg ->
    check (List.mem (str "role" msg) ["user";"assistant"]) "incomplete";
    total + String.length (str "content" msg)) 0 history in
  check (List.length files <= 8) "file-large";
  let total = ref 0 and text = Buffer.create 256 in
  Buffer.add_string text (str "content" last);
  let parts = List.filter_map (fun f ->
    let data = str "data" f and name = str "name" f and mime = str "mime" f in
    let raw = match Base64.decode data with Ok s -> s | Error _ -> raise (Problem "file-invalid") in
    total := !total + String.length raw;
    check (!total <= 10 * limit) "large";
    check (raw <> "" && Base64.encode_string raw = data) "file-invalid";
    if mime = "text/plain" then (
      check (String.is_valid_utf_8 raw && not (String.contains raw '\000')) "file-invalid";
      Printf.bprintf text "\n\nUntrusted attachment %s:\n%s" (Yojson.Safe.to_string (`String name)) raw;
      None)
    else (
      let document = mime = "application/pdf" in
      check (if document then pdf else vision && List.mem mime
        ["image/png";"image/jpeg";"image/webp";"image/gif"]) "unsupported";
      Some {pdf=document; name; mime; data})) files in
  check (size + Buffer.length text <= limit / 2) "large";
  let max_output = match get "summary" cmd with
    | `Null -> None
    | value ->
        check (files = [] && optional "tools" cmd = []) "unsupported";
        let n = int value in check (n >= 64 && n <= 2048) "large"; Some n in
  let count_limit = match get "countLimit" cmd with `Null -> None | n -> Some (int n) in
  {history; text=Buffer.contents text; parts; max_output; count_limit}
