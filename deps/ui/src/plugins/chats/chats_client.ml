module J = Js.Json
module H = Chats_host

type provider = ChatGPT | Claude | Anthropic | Ollama
let key = function ChatGPT -> "chatgpt" | Claude -> "claude" | Anthropic -> "anthropic" | Ollama -> "ollama"
let name = function ChatGPT -> "ChatGPT" | Claude | Anthropic -> "Claude" | Ollama -> "Ollama"
type model = {provider:provider; slug:string; name:string; vision:bool; pdf:bool}
type file = {filename:string; mime:string; data:string; size:int}
type event = Connected of model | Signed_out | Reset | Delta of string | Complete of string | Error of string
type request = {id:int; kind:string; grant:H.grant option; receive:event -> unit}
type worker = {provider:provider; write:string option -> unit; mutable pending:request option}

let workers = Hashtbl.create 4
let models : model list ref = ref []
let observers = ref []
let notify () = List.iter (fun f -> f ()) !observers
let observe scope f =
  observers := f :: !observers;
  Signal.on_dispose scope (fun () -> observers := List.filter ((!=) f) !observers)

let close w =
  Hashtbl.remove workers w.provider;
  models := List.filter (fun (m:model) -> m.provider <> w.provider) !models;
  w.pending <- None;
  w.write None;
  notify ()

let shutdown () = List.iter close (List.of_seq (Hashtbl.to_seq_values workers))
let current w = Option.exists ((==) w) (Hashtbl.find_opt workers w.provider)
let registration = "chats.registration"
let obj pairs = J.object_ (Js.Dict.fromList pairs)
let field k data = Option.bind (J.decodeObject data) (fun d -> Js.Dict.get d k) |> Option.get
let str k data = field k data |> J.decodeString |> Option.get
let number id = J.number (float_of_int id)
let array items = J.array (Array.of_list items)
let send w data = w.write (Some (J.stringify (obj data) ^ "\n"))

let handle w data =
  match w.pending, data with
  | None, None -> close w
  | None, _ -> ()
  | Some req, None -> close w; req.receive (Error H.unavailable)
  | Some req, Some response when J.decodeNumber (field "id" response) <> Some (float req.id) -> ()
  | Some req, Some response ->
      let read k = str k response in
      let finish event = w.pending <- None; req.receive event; notify () in
      let fail reason =
        if req.kind <> "ask" || reason = "auth" then close w;
        finish (Error reason) in
      match read "type" with
      | "open" ->
          let url = read "url" in
          if String.starts_with ~prefix:"https://auth.openai.com/api/accounts/authorize?" url
          then Ui_services.env_open_url url else fail "auth"
      | "registration" ->
          let fields = List.map (fun k -> k, J.string (read k)) ["client";"subject"] in
          Platform.local_storage_set registration (J.stringify (obj fields))
      | "connected" ->
          let capability k m =
            w.provider = ChatGPT || J.decodeBoolean (field k m) = Some true in
          let choices = field "models" response |> J.decodeArray |> Option.get |> Array.to_list
            |> List.map (fun m -> {provider=w.provider; slug=str "slug" m; name=str "name" m;
                                   vision=capability "vision" m; pdf=capability "pdf" m}) in
          models := !models @ choices;
          finish (Connected (List.hd choices))
      | "reset" -> req.receive Reset
      | "tool" ->
          let valid () = current w && Option.exists ((==) req) w.pending in
          (match req.grant with
           | None -> fail "incomplete"
           | Some session ->
               H.invoke session ~valid (read "name") (field "args" response) (fun value ->
                 send w ["type", J.string "result"; "id", number req.id;
                         "step", field "step" response; "value",value]))
      | "delta" -> req.receive (Delta (read "text"))
      | "complete" -> finish (Complete (read "text"))
      | "signedOut" -> close w; finish Signed_out
      | "error" -> fail (read "reason")
      | _ -> fail "network"

let spawn provider =
  let receiver = ref ignore in
  let write = H.open_channel (key provider) (fun data -> !receiver data) in
  let w = {provider; write; pending=None} in
  receiver := (fun data -> if current w then (handle w data; Runtime.flush ()));
  Hashtbl.add workers provider w;
  w

let serial = ref 0
let run ?grant provider kind fields receive =
  match Hashtbl.find_opt workers provider with
  | Some w when w.pending <> None -> receive (Error "busy"); ignore
  | active ->
    let channel = match active with
      | Some w -> Some w
      | None -> (try Some (spawn provider) with _ -> None) in
    match channel with
    | None -> receive (Error H.unavailable); ignore
    | Some w ->
      incr serial;
      let req = {id= !serial; kind; grant; receive} in
      w.pending <- Some req;
      send w (("type",J.string kind) :: ("provider",J.string (key provider)) :: ("id",number req.id) :: fields);
      fun () -> match w.pending with
        | Some active when active == req ->
            w.pending <- None;
            if kind = "ask" then send w ["type",J.string "cancel"; "id",number req.id]
            else close w
        | _ -> ()

let sign_in provider endpoint receive =
  let fields = match provider with
    | Ollama -> ["endpoint", J.string endpoint]
    | Claude | Anthropic -> []
    | ChatGPT ->
        let host = match Platform.local_storage_get "chats.host" with
          | Some id -> id
          | None ->
              let id = "urn:uuid:" ^ Ui_services.env_random_uuid () in
              Platform.local_storage_set "chats.host" id; id in
        let saved = match Platform.local_storage_get registration with
          | None -> []
          | Some raw -> let data = J.parseExn raw in List.map (fun k -> k,field k data) ["client";"subject"] in
        ["host",J.string host; "callbackText",J.string (I18n.t "chats/return")] @ saved in
  run provider "signin" fields receive

let text_limit = 512 * 1024

let text_fits messages files =
  let size text = Ui_text.of_string_lossy text |> Moji.measure Bytes |> Moji.length_to_int in
  let total = List.fold_left (fun n (m:Chats_graph.message) -> n + size m.text) 0 messages in
  List.fold_left (fun n f ->
    if f.mime <> "text/plain" then n else
      n + f.size + size ("\n\nUntrusted attachment " ^ J.stringify (J.string f.filename) ^ ":\n"))
    total files <= text_limit

let ask ~grant ~(model:model) ~files messages receive =
  let item (m:Chats_graph.message) =
    let role = match m.role with User -> "user" | Assistant -> "assistant" in
    obj ["role",J.string role; "content",J.string m.text] in
  let file f = obj ["name",J.string f.filename; "mime",J.string f.mime; "data",J.string f.data] in
  match (match grant with None -> Some [] | Some g -> H.tools g) with
  | None -> receive (Error "access-expired"); ignore
  | Some tools ->
      run ?grant model.provider "ask" ["model",J.string model.slug; "tools",array tools;
        "files",array (List.map file files); "input",array (List.map item messages)] receive
