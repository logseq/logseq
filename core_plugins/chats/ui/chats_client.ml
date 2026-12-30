open Plugin_api
module J = Js.Json
module H = Chats_host

type provider = ChatGPT | Claude | Anthropic | Ollama
let key = function ChatGPT -> "chatgpt" | Claude -> "claude" | Anthropic -> "anthropic" | Ollama -> "ollama"
let name = function ChatGPT -> "ChatGPT" | Claude | Anthropic -> "Claude" | Ollama -> "Ollama"
type model = {provider:provider; slug:string; name:string; vision:bool; pdf:bool; window:int}
type file = {filename:string; mime:string; data:string; size:int}
type event = Connected of model | Signed_out | Reset | Delta of string | Complete of string * int option | Error of string
type request = {id:int; kind:string; background:bool; grant:H.grant option; receive:event -> unit}
type worker = {provider:provider; write:J.t option -> unit; mutable pending:request option}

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
(* A late callback in another window must never overwrite a verified account. *)
let pending_client = "chats.pending-client"
let obj pairs = J.object_ (Js.Dict.fromList pairs)
let field k data = Option.bind (J.decodeObject data) (fun d -> Js.Dict.get d k) |> Option.get
let str k data = field k data |> J.decodeString |> Option.get
let number id = J.number (float_of_int id)
let array items = J.array (Array.of_list items)
let send w data = w.write (Some (obj data))

let registration_fields data =
  let account = List.map (fun k -> k, J.string (str k data)) ["client"; "subject"] in
  match Js.Dict.get (Option.get (J.decodeObject data)) "reconsent" with
  | Some value when J.decodeBoolean value = Some true -> ("reconsent", value) :: account
  | _ -> account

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
      | "clientIssued" ->
          Platform.local_storage_set pending_client (read "client")
      | "registration" ->
          Platform.local_storage_set registration (J.stringify (obj (registration_fields response)));
          if Platform.local_storage_get pending_client <> None then
            Platform.local_storage_remove pending_client
      | "connected" ->
          let capability k m =
            w.provider = ChatGPT || J.decodeBoolean (field k m) = Some true in
          let choices = field "models" response |> J.decodeArray |> Option.get |> Array.to_list
            |> List.map (fun m -> {provider=w.provider; slug=str "slug" m; name=str "name" m;
                                   vision=capability "vision" m; pdf=capability "pdf" m;
                                   window=field "contextWindow" m |> J.decodeNumber |> Option.get |> int_of_float}) in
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
      | "complete" ->
          let usage = Option.bind (J.decodeObject response) (fun obj -> Js.Dict.get obj "inputTokens")
            |> Fun.flip Option.bind J.decodeNumber |> Option.map int_of_float in
          finish (Complete (read "text", usage))
      | "signedOut" -> close w; finish Signed_out
      | "error" -> fail (read "reason")
      | _ -> fail "network"

let spawn provider =
  let receiver = ref ignore in
  let write = H.open_channel (fun data -> !receiver data) in
  let w = {provider; write; pending=None} in
  receiver := (fun data -> if current w then (handle w data; Runtime.flush ()));
  Hashtbl.add workers provider w;
  w

let serial = ref 0
let cancel w req =
  match w.pending with
  | Some active when active == req ->
      w.pending <- None;
      if req.kind = "ask" then begin
        send w ["type",J.string "cancel"; "id",number req.id];
        if req.background then req.receive (Error "cancelled")
      end
      else close w
  | _ -> ()

let run ?grant ?(background=false) provider kind fields receive =
  (* A speculative summary never owns the channel ahead of user input,
     including input from a different pane on this provider. *)
  (match Hashtbl.find_opt workers provider with
   | Some ({pending=Some req; _} as w) when req.background && not background -> cancel w req
   | _ -> ());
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
      let req = {id= !serial; kind; background; grant; receive} in
      w.pending <- Some req;
      send w (("type",J.string kind) :: ("provider",J.string (key provider)) :: ("id",number req.id) :: fields);
      fun () -> cancel w req

let sign_in provider endpoint receive =
  let fields = match provider with
    | Ollama -> ["endpoint", J.string endpoint]
    | Claude | Anthropic -> []
    | ChatGPT ->
        H.refresh_preferences ();
        let host = match Platform.local_storage_get "chats.host" with
          | Some id -> id
          | None ->
              let id = "urn:uuid:" ^ Ui_services.env_random_uuid () in
              Platform.local_storage_set "chats.host" id; id in
        let saved = match Platform.local_storage_get registration with
          | Some raw -> registration_fields (J.parseExn raw)
          | None ->
              match Platform.local_storage_get pending_client with
              | Some client -> ["client", J.string client]
              | None -> [] in
        ["host", J.string host; "callbackText", J.string (I18n.t "chats/return");
         "failureText", J.string (I18n.t "chats/auth"); "planText", J.string (I18n.t "chats/plan")] @ saved in
  run provider "signin" fields receive

let text_limit = 512 * 1024

let size text = Ui_unicode.of_string_lossy text |> Moji.measure Bytes |> Moji.length_to_int
let text_size messages files =
  let total = List.fold_left (fun n (m:Chats_graph.message) -> n + size m.text) 0 messages in
  List.fold_left (fun n f ->
    if f.mime <> "text/plain" then n else
      n + f.size + size ("\n\nUntrusted attachment " ^ J.stringify (J.string f.filename) ^ ":\n"))
    total files

let text_fits messages files = text_size messages files <= text_limit

let ask ?count_limit ?summary ?(background=false) ~grant ~(model:model) ~files messages receive =
  let item (m:Chats_graph.message) =
    let role = match m.role with User -> "user" | Assistant -> "assistant" in
    obj ["role",J.string role; "content",J.string m.text] in
  let file f = obj ["name",J.string f.filename; "mime",J.string f.mime; "data",J.string f.data] in
  match (match grant with None -> Some [] | Some g -> H.tools g) with
  | None -> receive (Error "access-expired"); ignore
  | Some tools ->
      let fields = ["model",J.string model.slug; "tools",array tools;
        "files",array (List.map file files); "input",array (List.map item messages)] in
      let fields = match summary with
        | None -> fields
        | Some limit -> ("summary", number limit) :: fields in
      let fields = match count_limit with
        | None -> fields
        | Some limit -> ("countLimit", number limit) :: fields in
      run ?grant ~background model.provider "ask" fields receive
