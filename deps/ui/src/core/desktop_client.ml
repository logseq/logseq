open Promise_ext

type transport = {
  mutable repo : string;
  mutable sink : string -> Wire.t -> unit;
  pending : (string * Wire.t list) Queue.t;
  dead : string Js.Promise.t;
  fail : exn -> unit;
  mutable stopped : bool;
}

(* The desktop shell lost its connection to the database worker. *)
exception Disconnected

let call command request =
  let* result = Lui_web_desktop.invoke command request in
  match result with
  | Ok value -> Js.Promise.resolve value
  | Error { Lui_command.code = Closed; _ } -> Js.Promise.reject Disconnected
  | Error error -> Js.Promise.reject (Failure error.Lui_command.message)

let json fields = Js.Json.stringify (Js.Json.object_ (Js.Dict.fromList fields))

let post ?repo t name args =
  (* the invoke wire speaks bare transit: a success body is exactly the
     result transit, and the daemon reports errors as a non-200 status
     that the desktop shell raises through the command bridge *)
  let repo = match repo with
    | Some repo -> repo
    | None -> t.repo in
  let* result = call Desktop_commands.invoke (json [
    "repo", Js.Json.string repo; "method", Js.Json.string name;
    "argsTransit", Js.Json.string (Transit.to_string (Wire.Array args))]) in
  Js.Promise.resolve (Transit.of_string result)

let open_graph ~repo ~creating ~importing =
  call Desktop_commands.open_graph
    (json ["repo", Js.Json.string repo; "create", Js.Json.boolean creating;
      "import", Js.Json.boolean importing])

let list_graphs () =
  let* result = call Desktop_commands.list_graphs () in
  match Js.Json.decodeArray (Js.Json.parseExn result) with
  | None -> Js.Promise.reject (Failure "Invalid native graph list")
  | Some names -> Js.Promise.resolve (Wire.Array (Array.to_list (Array.map (fun value ->
      match Js.Json.decodeString value with
      | Some name -> Wire.Map [Wire.kw "name", Wire.String name]
      | None -> failwith "Invalid native graph name") names)))

let invoke t name args =
  match name, args with
  | "thread-api/init", _ -> Js.Promise.resolve Wire.Nil
  | "thread-api/list-db", _ -> list_graphs ()
  | "thread-api/create-or-open-db", Wire.String repo :: options :: _ ->
      let creating =
        Wire.get options "config" <> None
        || Wire.get options "datoms" <> None
        || Wire.get options "debug-transit-raw" <> None
        || Wire.get options "import-type" <> None in
      let background = Wire.get options "background?" = Some (Wire.Bool true) in
      if background then
        let* () = open_graph ~repo ~creating ~importing:true in
        let created = post ~repo t name args in
        let* failed =
          created
          |> Js.Promise.then_ (fun result ->
                 Js.Promise.resolve (match result with
                   | Wire.Tagged (("error" | "js/Error"), _) -> true
                   | _ -> false))
          |> Js.Promise.catch (fun _ -> Js.Promise.resolve true) in
        (* The importer only rolls back after a successful creation, so a
           rejected one must release the host's reservation here. The storage
           may belong to an existing graph and is left alone. *)
        let* _ =
          if failed then
            post ~repo t "ui/finish-file-graph-import" [Wire.String repo]
            |> Js.Promise.catch (fun error ->
                   Ui_services.log_error ("import reservation release failed", error);
                   Js.Promise.resolve Wire.Nil)
          else Js.Promise.resolve Wire.Nil in
        created
      else
        let* () = open_graph ~repo ~creating ~importing:false in
        t.repo <- repo;
        let rec flush () =
          if Queue.is_empty t.pending then Js.Promise.resolve ()
          else let method_, arguments = Queue.take t.pending in
            let* _ = post t method_ arguments in flush () in
        let* () = flush () in
        post t name args
  | "thread-api/create-or-open-db", _ ->
      Js.Promise.reject (Failure "Invalid native graph open request")
  | "thread-api/import-graph", [Wire.String repo; Wire.Map _]
  | "thread-api/import-db-binary", [Wire.String repo; Wire.Binary _; Wire.Map _] ->
      let* () = open_graph ~repo ~creating:true ~importing:true in
      post ~repo t name args
  | "thread-api/import-db-binary", _ ->
      Js.Promise.reject (Failure "Invalid native SQLite import request")
  | ("thread-api/import-file-graph" | "thread-api/cancel-import-file-graph"
    | "ui/finish-file-graph-import" | "thread-api/unsafe-unlink-db"), Wire.String repo :: _ ->
      post ~repo t name args
  | ("thread-api/scan-file-graph" | "thread-api/discard-file-graph-scan"
    | "thread-api/validate-export"), _
  | ("thread-api/resolve-ui-request" | "thread-api/reject-ui-request"), _ ->
      post t name args
  | "thread-api/ensure-id&access-token", _ ->
      if t.repo = "" then Js.Promise.reject (Failure "No attached desktop worker")
      else post t name (Wire.String t.repo :: args)
  | "thread-api/db-sync-list-remote-graphs", _ when t.repo = "" ->
      Js.Promise.reject (Failure "No attached desktop worker")
  | _, _ when t.repo = "" -> Queue.add (name, args) t.pending; Js.Promise.resolve Wire.Nil
  | _, _ -> post t name args

let deliver t frame =
  match Transit.of_string frame with
  | Wire.Array (Wire.Keyword kind :: rest) | Wire.List (Wire.Keyword kind :: rest) ->
      t.sink kind (match rest with [payload] -> payload | values -> Wire.Array values)
  | _ -> failwith "Invalid native database event"

let start_events t ~on_failure =
  let rec poll () =
    let* encoded = call Desktop_commands.events () in
    (match Js.Json.decodeArray (Js.Json.parseExn encoded) with
     | Some frames -> Array.iter (fun value -> match Js.Json.decodeString value with
         | Some frame -> deliver t frame | None -> failwith "Invalid native event payload") frames
     | None -> failwith "Invalid native event batch");
    if t.stopped then Js.Promise.resolve () else poll () in
  ignore (poll () |> Js.Promise.catch (fun error ->
      t.stopped <- true;
      on_failure ();
      t.fail (Failure "Native database event stream stopped");
      Ui_services.log_error ("native database event stream", error);
      Js.Promise.resolve ()))

let create_transport () =
  let fail = ref (fun (_ : exn) -> ()) in
  let dead = Js.Promise.make (fun ~resolve:_ ~reject -> fail := (fun error -> reject error [@u])) in
  {repo = ""; sink = (fun _ _ -> ()); pending = Queue.create (); dead;
   fail = (fun error -> !fail error); stopped = false}
