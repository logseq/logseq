(* One private account process. A request belongs to its originating pane. *)
module J = Yojson.Safe
open J.Util

type model = { slug : string; name : string }
type event =
  | Connected | Signed_out | Reset | Delta of string | Complete of string | Error of string

type request = { id : int; kind : string; grant : Agent_host.session option; receive : event -> unit }
type worker = { write : string option -> unit; mutable pending : request option }

let worker = ref None
let models = ref []
let observers = ref []
let notify () = List.iter (fun f -> f ()) !observers
let observe scope f =
  observers := f :: !observers;
  Signal.on_dispose scope (fun () -> observers := List.filter ((!=) f) !observers)

let close w =
  worker := None;
  models := [];
  w.pending <- None;
  w.write None;
  notify ()

let shutdown () = Option.iter close !worker
let is_current w = match !worker with Some other -> w == other | None -> false
let registration = "chats.registration"

let send w data = w.write (Some (J.to_string (`Assoc data) ^ "\n"))

let handle w data =
  match w.pending with
  | None -> ()
  | Some req when data <> `Null && member "id" data <> `Int req.id -> ()
  | Some req ->
      let str k = member k data |> to_string in
      let finish event =
        w.pending <- None;
        req.receive event;
        notify () in
      let fail reason =
        if req.kind <> "ask" || reason = "auth" || data = `Null then close w;
        finish (Error reason) in
      if data = `Null then fail "node" else
      match str "type" with
      | "open" ->
          let url = str "url" in
          if String.starts_with ~prefix:"https://auth.openai.com/api/accounts/authorize?" url
          then Ui_services.env_open_url url
          else fail "auth"
      | "registration" ->
          let fields = List.map (fun k -> k, `String (str k)) ["client"; "subject"] in
          Platform.local_storage_set registration (J.to_string (`Assoc fields))
      | "connected" ->
          models := member "models" data |> to_list |> List.map (fun m ->
            { slug = member "slug" m |> to_string; name = member "name" m |> to_string });
          finish Connected
      | "reset" -> req.receive Reset
      | "tool" ->
          let valid () = is_current w && Option.fold ~none:false ~some:((==) req) w.pending in
          (match req.grant with
           | None -> fail "incomplete"
           | Some session ->
               let result = Agent_host.invoke ~valid session (str "name") (member "args" data) in
               ignore (Js.Promise.then_ (fun value ->
                 if valid () then send w ["type", `String "result"; "id", `Int req.id;
                   "step", member "step" data; "value", value];
                 Js.Promise.resolve ()) result))
      | "delta" -> req.receive (Delta (str "text"))
      | "complete" -> finish (Complete (str "text"))
      | "signedOut" -> close w; finish Signed_out
      | "error" -> fail (str "reason")
      | _ -> fail "network"

(* Preserve ask/cancel ordering without blocking the render thread on a full pipe. *)
let writer output =
  let queue = Queue.create () and lock = Mutex.create () and ready = Condition.create () in
  let rec loop () =
    let next = Mutex.protect lock (fun () ->
      while Queue.is_empty queue do Condition.wait ready lock done;
      Queue.take queue) in
    match next with
    | None -> ()
    | Some line -> output_string output line; flush output; loop () in
  ignore (Thread.create (fun () ->
    (try loop () with Sys_error _ -> ());
    close_out_noerr output) ());
  fun line -> Mutex.protect lock (fun () -> Queue.add line queue; Condition.signal ready)

let spawn () =
  let candidates =
    if Sys.win32 then [Filename.concat (Sys.getenv "ProgramFiles") "nodejs/node.exe"]
    else ["/opt/homebrew/bin/node"; "/usr/local/bin/node"; "/usr/bin/node"] in
  let node = List.find Sys.file_exists candidates in
  let input, output = Unix.pipe ~cloexec:true () in
  let reader, child = Unix.pipe ~cloexec:true () in
  let env = ["SystemRoot"; "TEMP"; "TMPDIR"; "LANG"] |> List.filter_map (fun key ->
    Option.map (fun v -> key ^ "=" ^ v) (Sys.getenv_opt key)) |> Array.of_list in
  let pid =
    try Unix.create_process_env node
      [|node; "--input-type=module"; "--eval"; Chats_worker.source; "--"; "--logseq-chats"|]
      env input child Unix.stderr
    with e -> List.iter Unix.close [input; output; reader; child]; raise e in
  Unix.close input;
  Unix.close child;
  let w = { write = writer (Unix.out_channel_of_descr output); pending = None } in
  worker := Some w;
  let channel = Unix.in_channel_of_descr reader in
  ignore (Thread.create (fun () ->
    (try
       while true do
         let data = J.from_string (input_line channel) in
         Host.enqueue (fun () -> if is_current w then (handle w data; Runtime.flush ()))
       done
     with End_of_file | Sys_error _ | Yojson.Json_error _ -> ());
    close_in_noerr channel;
    Host.enqueue (fun () ->
      if is_current w then begin
        if w.pending = None then close w else handle w `Null;
        Runtime.flush ()
      end);
    ignore (Unix.waitpid [] pid)) ());
  w

let serial = ref 0
let run ?grant kind fields receive =
  try
    let w = match !worker with Some w -> w | None -> spawn () in
    if w.pending <> None then (receive (Error "busy"); fun () -> ())
    else begin
      incr serial;
      let req = { id = !serial; kind; grant; receive } in
      w.pending <- Some req;
      send w (("type", `String kind) :: ("id", `Int req.id) :: fields);
      fun () -> match w.pending with
        | Some active when active == req ->
            w.pending <- None;
            if kind = "ask" then send w ["type", `String "cancel"; "id", `Int req.id]
            else close w
        | _ -> ()
    end
  with Not_found | Unix.Unix_error _ -> receive (Error "node"); fun () -> ()

let sign_in receive =
  let host = match Platform.local_storage_get "chats.host" with
    | Some id -> id
    | None ->
        let id = "urn:uuid:" ^ Ui_services.env_random_uuid () in
        Platform.local_storage_set "chats.host" id;
        id in
  let saved = match Platform.local_storage_get registration with
    | None -> []
    | Some raw -> J.from_string raw |> to_assoc in
  run "signin" (["host", `String host; "callbackText", `String (I18n.t "chats/return")] @ saved) receive

let ask ~grant ~model messages receive =
  let item (m : Chats_graph.message) =
    let role = match m.role with User -> "user" | Assistant -> "assistant" in
    `Assoc ["role", `String role; "content", `String m.text] in
  try
    let tools = match grant with None -> [] | Some g -> Agent_host.chat_tools g in
    run ?grant "ask" ["model", `String model; "tools", `List tools;
      "input", `List (List.map item messages)] receive
  with Agent_contract.Reject _ -> receive (Error "access-expired"); ignore
