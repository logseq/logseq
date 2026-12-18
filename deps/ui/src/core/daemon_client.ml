(* Electron renderer transport: the native OCaml db-worker daemon
   replaces the browser's JS worker. Graph lifecycle rides the
   electron-main IPC bridge (window.apis.doAction carries a transit
   frame on the 'main' channel); thread-api calls POST to
   {base-url}/v1/invoke and daemon pushes arrive on the SSE
   /v1/events stream. *)

open Promise_ext

let open_graph_folder _repo = ()

(* ---------- js surface ---------- *)

external window_ : Js.Json.t = "window" [@@mel.scope "globalThis"]
external getf : Js.Json.t -> string -> Js.Json.t = "" [@@mel.get_index]
external reflect_apply :
  Js.Json.t -> Js.Json.t -> Js.Json.t array -> Js.Json.t = "apply"
  [@@mel.scope "Reflect"]

external reflect_apply_promise :
  Js.Json.t -> Js.Json.t -> Js.Json.t array -> 'a Js.Promise.t = "apply"
  [@@mel.scope "Reflect"]

let meth o m args : Js.Json.t = reflect_apply (getf o m) o args
let meth_promise o m args = reflect_apply_promise (getf o m) o args
external json_parse : string -> Js.Json.t = "parse" [@@mel.scope "JSON"]

external json_stringify : Js.Json.t -> string = "stringify"
  [@@mel.scope "JSON"]

external fetch_ : string -> Js.Json.t -> Js.Json.t Js.Promise.t =
  "fetch" [@@mel.scope "window"]

external resp_json : Js.Json.t -> Js.Json.t Js.Promise.t = "json"
  [@@mel.send]

type event_source

external new_event_source : string -> event_source = "EventSource"
  [@@mel.new]

external es_set_onmessage :
  event_source -> (Js.Json.t -> unit) -> unit = "onmessage"
  [@@mel.set]

external es_close : event_source -> unit = "close" [@@mel.send]
external event_data : Js.Json.t -> string = "data" [@@mel.get]

let json_field (name : string) (j : Js.Json.t) : Js.Json.t option =
  match Js.Json.classify j with
  | Js.Json.JSONObject obj -> Js.Dict.get obj name
  | _ -> None

let jobj (kvs : (string * Js.Json.t) list) : Js.Json.t =
  let d = Js.Dict.empty () in
  List.iter (fun (k, v) -> Js.Dict.set d k v) kvs;
  Js.Json.object_ d

(* The preload bridge is the only window.apis that carries doAction —
   the web build's plugin-host shim is a bare event emitter. Guarded for
   the node test runner where window itself is absent. *)
let is_electron () : bool =
  match Js.typeof window_ with
  | "object" -> (
      match Js.typeof (getf window_ "apis") with
      | "object" ->
          Js.typeof (getf (getf window_ "apis") "doAction") = "function"
      | _ -> false)
  | _ -> false

(* ---------- ipc ---------- *)

(* apis.doAction(arg) -> ipcRenderer.invoke('main', arg). The handler
   decodes a transit string frame and answers a transit string. *)
let ipc (args : Wire.t list) : Wire.t Js.Promise.t =
  let apis = getf window_ "apis" in
  let* result =
    meth_promise apis "doAction"
      [| Js.Json.string (Transit.to_string (Wire.Array args)) |]
  in
  Js.Promise.resolve
    (match Js.Json.decodeString result with
     | Some s -> Transit.of_string s
     | None -> Wire.Nil)

external on_ipc : Js.Json.t -> string -> (Js.Json.t -> unit) -> unit =
  "on" [@@mel.send]

let install_api_listener apis methods =
  on_ipc apis "invokeLogseqAPI" (fun request ->
    let id = getf request "syncId" |> Js.Json.decodeNumber |> Option.get |> int_of_float in
    let invoke () =
      let method_ = getf request "method" |> Js.Json.decodeString |> Option.get in
      let name = match String.split_on_char '@' method_ with
        | ["cli"; ("list_pages" | "get_page_data" | "list_properties" | "list_tags"
                  | "upsert_nodes" | "insert_block_tree" | "move_blocks" as name)] -> name
        | ["app"; "search"] -> "search"
        | _ -> invalid_arg ("Unknown desktop API method: " ^ method_) in
      let args = getf request "args" |> Js.Json.decodeArray |> Option.get in
      let arg i = if i < Array.length args then args.(i) else Js.Json.null in
      List.assoc name methods (arg 0) (arg 1) (arg 2) (arg 3) in
    let response =
      (let* () = Js.Promise.resolve () in invoke ())
      |> Js.Promise.catch (fun error ->
           Js.Promise.resolve (jobj ["error", Js.Json.string (Js.String.make error)])) in
    ignore (let* result = response in
      meth_promise apis "invoke"
        [| Js.Json.string ("electron.server/sync!" ^ string_of_int id)
         ; Js.Json.array [| result |] |]))

(* ---------- transport ---------- *)

type transport =
  { mutable base_url : string
  ; mutable repo : string
  ; mutable es : event_source option
  ; mutable sink : string -> Wire.t -> unit
  ; pending : (string * Wire.t list) Queue.t
  ; dead : string Js.Promise.t
  }

let post_invoke (base_url : string) (name : string) (args : Wire.t list)
    : Wire.t Js.Promise.t =
  let* resp =
    fetch_ (base_url ^ "/v1/invoke")
      (jobj
         [ "method", Js.Json.string "POST"
         ; "headers", jobj [ "Content-Type", Js.Json.string "application/json" ]
         ; ( "body"
           , Js.Json.string
               (json_stringify
                  (jobj
                     [ "method", Js.Json.string name
                     ; ( "argsTransit"
                       , Js.Json.string (Transit.to_string (Wire.Array args)) )
                     ])) )
         ])
  in
  let* j = resp_json resp in
  (match json_field "ok" j with
   | Some ok when Js.Json.decodeBoolean ok = Some true -> ()
   | _ ->
       let message =
         match json_field "error" j with
         | Some e -> (
             match json_field "message" e with
             | Some m -> Option.value (Js.Json.decodeString m) ~default:""
             | None -> "")
         | None -> ""
       in
       failwith ("db-worker daemon " ^ name ^ ": " ^ message));
  match json_field "resultTransit" j with
  | Some rt -> (
      match Js.Json.decodeString rt with
      | Some s -> Js.Promise.resolve (Transit.of_string s)
      | None -> Js.Promise.resolve Wire.Nil)
  | None -> Js.Promise.resolve Wire.Nil

(* SSE frames are {"type": "<kind>", "payload": "<transit>"} — payload
   carries the same [<kw> ...] transit frame the JS worker posts via
   postMessage, so decode it the way Worker_client.handle_frame does. *)
let sse_onmessage (t : transport) (ev : Js.Json.t) : unit =
  try
    let j = json_parse (event_data ev) in
    match
      Option.bind (json_field "payload" j) Js.Json.decodeString
    with
    | Some s -> (
        match (try Some (Transit.of_string s) with _ -> None) with
        | Some (Wire.Array (Wire.Keyword kind :: rest))
        | Some (Wire.List (Wire.Keyword kind :: rest)) ->
            let payload =
              match rest with
              | [ p ] -> p
              | _ -> Wire.Array rest
            in
            t.sink kind payload
        | _ -> ())
    | None -> ()
  with _ -> ()

let attach (t : transport) (repo : string) (base_url : string) : unit =
  (match t.es with
   | Some es -> es_close es
   | None -> ());
  let es = new_event_source (base_url ^ "/v1/events") in
  es_set_onmessage es (sse_onmessage t);
  t.es <- Some es;
  t.base_url <- base_url;
  t.repo <- repo

(* getGraphs returns bare repo names; thread-api/list-db callers expect
   [{:name repo}] *)
let list_graphs () : Wire.t Js.Promise.t =
  let* graphs = ipc [ Wire.String "getGraphs" ] in
  let names =
    match graphs with
    | Wire.Array xs | Wire.List xs -> xs
    | _ -> []
  in
  Js.Promise.resolve
    (Wire.Array
       (List.map (fun w -> Wire.Map [ (Wire.kw "name", w) ]) names))

(* invokes issued before the first graph daemon attaches (set-context,
   sync config, app state) are global state — replay them in order on
   the first runtime. *)
let flush_pending (t : transport) : unit Js.Promise.t =
  let rec loop () =
    if Queue.is_empty t.pending then Js.Promise.resolve ()
    else
      let name, args = Queue.take t.pending in
      let* _ = post_invoke t.base_url name args in
      loop ()
  in
  loop ()

let invoke (t : transport) (name : string) (args : Wire.t list) :
    Wire.t Js.Promise.t =
  match name with
  | "thread-api/init" ->
      (* a managed daemon inits itself on spawn *)
      Js.Promise.resolve Wire.Nil
  | "thread-api/list-db" -> list_graphs ()
  | "thread-api/ensure-id&access-token" ->
      if t.repo = "" then Js.Promise.reject (Failure "No attached desktop worker")
      else post_invoke t.base_url name (Wire.String t.repo :: args)
  | "thread-api/db-sync-list-remote-graphs" when t.repo = "" ->
      Js.Promise.reject (Failure "No attached desktop worker")
  | "thread-api/create-or-open-db" -> (
      match args with
      | Wire.String repo :: _ ->
          (* cljs persist_db/<new ran `ipc "createGraph"` before attaching
             the daemon: the daemon's admission refuses a repo whose
             lifecycle state is not phase=available, so a brand-new repo's
             graph dir must exist before db-worker-runtime. A create
             request carries `config` (graph.ml passes it); open passes an
             empty opts map and must not silently recreate a deleted
             graph. *)
          let creating =
            match args with
            | [ _; Wire.Map _ as opts ] -> Wire.get opts "config" <> None
            | _ -> false
          in
          let* generation =
            if creating then
              ipc [ Wire.String "createGraph"; Wire.String repo ]
            else Js.Promise.resolve Wire.Nil
          in
          let runtime_opts =
            match generation with
            | Wire.String _ -> Wire.Map [ (Wire.kw "generation", generation) ]
            | _ -> Wire.Map []
          in
          let* rt =
            ipc
              [ Wire.String "db-worker-runtime"
              ; Wire.String repo
              ; runtime_opts ]
          in
          (match Wire.map_get_string rt "base-url" with
           | Some base when base <> "" ->
               if base <> t.base_url then (
                 (if t.repo <> "" && t.repo <> repo then
                    ignore (ipc [ Wire.String "releaseDbWorkerRuntime"
                                ; Wire.String t.repo ]));
                 attach t repo base)
           | _ ->
               raise
                 (Failure
                    ("db-worker-runtime returned no base-url for " ^ repo)));
          let* _ = flush_pending t in
          post_invoke t.base_url name args
      | _ -> Js.Promise.reject (Failure "create-or-open-db: bad args"))
  | _ ->
      if t.base_url = "" then (
        Queue.add (name, args) t.pending;
        Js.Promise.resolve Wire.Nil)
      else post_invoke t.base_url name args

let create_transport () : transport =
  let kill = ref (fun (_ : exn) -> ()) in
  let dead : string Js.Promise.t =
    Js.Promise.make (fun ~resolve:_ ~reject ->
        kill := fun e -> reject e [@u])
  in
  { base_url = ""
  ; repo = ""
  ; es = None
  ; sink = (fun _ _ -> ())
  ; pending = Queue.create ()
  ; dead
  }
