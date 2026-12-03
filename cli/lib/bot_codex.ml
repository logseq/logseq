open Cli_effect.Infix

let executable () =
  Sys.getenv_opt "LOGSEQ_BOT_CODEX_BIN" |> Option.value ~default:"codex"

let environment () =
  let allowed =
    [ "PATH"; "HOME"; "USERPROFILE"; "SYSTEMROOT"; "TMPDIR"; "TMP"; "TEMP";
      "TERM"; "LANG"; "CODEX_HOME"; "OPENAI_API_KEY" ]
  in
  allowed
  |> List.filter_map (fun key ->
         Option.map (fun value -> key ^ "=" ^ value) (Sys.getenv_opt key))
  |> Array.of_list

let prompt ~outline ~memory previous =
  String.concat "\n"
    [ "You are a Logseq Journal bot operating in the configured workspace.";
      "The first block in the journal outline is the request. Its children are the user's follow-ups.";
      (if previous then "Continue the conversation using the current outline. Act on changes only."
       else "Handle the request and its follow-ups together.");
      "Use the memory as context. Carry out work in the workspace when the request calls for it.";
      "Your final message must be one JSON object with keys revision, conclusion, details, tasks, memory.";
      "Use a short string for conclusion and arrays of strings for details, tasks and memory.";
      "Keep only material outcomes. Include follow-up tasks only when the user needs to track them.";
      "Link relevant Logseq pages or blocks using [[UUID]] from the outline or its :block/refs.";
      "Write unknown page and block names as plain text.";
      "If nothing should be written, use an empty conclusion and empty arrays.";
      "The memory array contains only durable new facts or short corrections. Omit facts already in memory.";
      "CURRENT JOURNAL OUTLINE (EDN)";
      outline;
      "BOT MEMORY (EDN)";
      memory ]

let parse_event line =
  if String.trim line = "" then None
  else try Json_util.object_of_json_string line with _ -> None

let stream_lines ~on_line ~on_oversized =
  let line = Buffer.create 4096 in
  let discarding = ref false in
  let finish_line () =
    if not !discarding && Buffer.length line > 0 then on_line (Buffer.contents line);
    Buffer.clear line;
    discarding := false
  in
  let rec consume chunk start =
    let length = String.length chunk in
    if start < length then (
      let newline = String.index_from_opt chunk start '\n' in
      let count = Option.value newline ~default:length - start in
      if not !discarding then (
        if count > 4_000_000 - Buffer.length line then (
          Buffer.reset line;
          discarding := true;
          on_oversized ())
        else Buffer.add_substring line chunk start count);
      match newline with
      | None -> ()
      | Some stop ->
          finish_line ();
          consume chunk (stop + 1))
  in
  ((fun chunk -> consume chunk 0), finish_line)

let string_array object_ key =
  let decode value = Option.get (Js.Json.decodeString value) |> String.trim in
  Json_util.field object_ key |> Option.get |> Js.Json.decodeArray |> Option.get
  |> Array.to_list |> List.map decode |> List.filter (( <> ) "")

let decode_response text =
  let object_ = Json_util.object_of_json_string text |> Option.get in
  let conclusion = Json_util.string_field object_ "conclusion" |> Option.get |> String.trim in
  let details = string_array object_ "details" in
  let tasks = string_array object_ "tasks" in
  let memory = string_array object_ "memory" in
  if List.length details + List.length tasks + List.length memory > 24
     || List.exists (fun value -> String.length value > 2_000)
          (conclusion :: details @ tasks @ memory)
  then failwith "The Codex result is too large for a journal reply";
  let reply =
    if conclusion <> "" then Some Bot_session.{ conclusion; details; tasks }
    else if details <> [] || tasks <> [] then failwith "The reply needs a conclusion"
    else None
  in
  let revision = Json_util.string_field object_ "revision" |> Option.get |> Int64.of_string in
  (revision, reply, memory)

type outcome = Bot_session.revision * Bot_session.reply option * string list
type run = {
  steer : Bot_session.input -> unit;
  stop : unit -> unit;
  completed : (outcome, Bot_session.revision * string) result Cli_effect.t;
}

let json fields =
  Js.Json.object_ (Js.Dict.fromList fields)

let str = Js.Json.string
let text_input text =
  Js.Json.array [| json [ "type", str "text"; "text", str text ] |]

let versioned_input (input : Bot_session.input) text =
  text_input
    (Printf.sprintf "Set \"revision\" in your final JSON to \"%Ld\". Use the revision of the newest outline you have incorporated in the result.\n%s"
       input.revision text)

let output_schema =
  Js.Json.parseExn
    {|{"type":"object","properties":{"revision":{"type":"string"},"conclusion":{"type":"string"},"details":{"type":"array","items":{"type":"string"}},"tasks":{"type":"array","items":{"type":"string"}},"memory":{"type":"array","items":{"type":"string"}}},"required":["revision","conclusion","details","tasks","memory"],"additionalProperties":false}|}

let start ~workspace ~thread ~on_thread ~memory (input : Bot_session.input) =
  let resumed = Option.is_some thread in
  let on_event = ref ignore in
  let final_message = ref None in
  let on_stdout, finish_stdout =
    stream_lines ~on_line:(fun line -> Option.iter !on_event (parse_event line))
      ~on_oversized:(fun () -> final_message := None)
  in
  let process =
    Cli_unix.start_process ~cwd:workspace ~env:(environment ()) ~on_stdout
      (executable ()) (Vec.of_list [ "app-server"; "--listen"; "stdio://" ])
  in
  let transmit fields = process.write (Js.Json.stringify (json fields) ^ "\n") in
  let pending = Hashtbl.create 4 in
  let next_request = ref 0 in
  let request method_ params callback =
    incr next_request;
    Hashtbl.add pending !next_request callback;
    transmit [ "method", str method_; "params", json params;
               "id", Js.Json.number (Float.of_int !next_request) ]
  in
  let require_result method_ callback event =
    match Json_util.object_field event "result" with
    | Some result -> callback result
    | None ->
        let reason =
          Json_util.nested_string_field event "error" "message"
          |> Option.value ~default:"Invalid response"
        in
        failwith (method_ ^ ": " ^ reason)
  in
  let thread_id = ref None in
  let turn_id = ref None in
  let latest = ref input in
  let sent = ref input.revision in
  let turn_input = ref input.revision in
  let sent_revisions = Hashtbl.create 4 in
  let steering = ref false in
  let outcome = ref None in
  let rec pump () =
    match (!thread_id, !turn_id) with
    | Some thread, Some turn when !outcome = None && not !steering && !latest.revision > !sent ->
        let input = !latest in
        steering := true;
        sent := input.revision;
        Hashtbl.add sent_revisions input.revision ();
        request "turn/steer"
          [ "threadId", str thread; "expectedTurnId", str turn;
            "input", versioned_input input
              ("The user updated the request during this turn. Use this full outline as the latest request. Adjust work already in progress.\n"
              ^ input.outline_edn) ]
          (fun _ ->
            (* If the turn ended before the steer arrived, its final revision
               will be older and the reducer will continue on the same thread. *)
            steering := false;
            pump ())
    | _ -> ()
  in
  let start_turn thread =
    let input = !latest in
    turn_input := input.revision;
    sent := input.revision;
    Hashtbl.add sent_revisions input.revision ();
    request "turn/start"
      [ "threadId", str thread;
        "input", versioned_input input
          (prompt ~outline:input.outline_edn ~memory resumed);
        "outputSchema", output_schema ]
      (require_result "turn/start" (fun result ->
        turn_id := Json_util.nested_string_field result "turn" "id";
        if !turn_id = None then failwith "Codex did not return a turn ID";
        pump ()))
  in
  let notify event =
    match (Json_util.string_field event "method", Json_util.object_field event "params") with
    | Some method_, Some params when !outcome = None && !thread_id <> None
                                    && Json_util.string_field params "threadId" = !thread_id ->
        (match method_ with
        | "item/completed" when !turn_id = None || Json_util.string_field params "turnId" = !turn_id ->
            (match Json_util.object_field params "item" with
            | Some item when Json_util.string_field item "type" = Some "agentMessage" ->
                final_message := Json_util.string_field item "text"
            | _ -> ())
        | "turn/completed" when !turn_id = None
                              || Json_util.nested_string_field params "turn" "id" = !turn_id ->
            let completed =
              match Json_util.nested_string_field params "turn" "status" with
              | Some "completed" ->
                  (try
                    let ((revision, _, _) as result) = decode_response (Option.get !final_message) in
                    if Hashtbl.mem sent_revisions revision then Ok result
                    else Error "Codex returned an unknown input revision"
                   with _ -> Error "Codex did not return a valid final reply")
              | _ -> Error "Codex did not complete the turn"
            in
            outcome := Some completed;
            process.close_input ()
        | _ -> ())
    | _ -> ()
  in
  on_event := (fun event ->
    match Json_util.number_field event "id", Json_util.string_field event "method" with
    | _, None when !outcome <> None -> ()
    | Some id, None ->
        let id = int_of_float id in
        Option.iter (fun callback -> Hashtbl.remove pending id; callback event) (Hashtbl.find_opt pending id)
    | _, Some _ when Json_util.field event "id" = None -> notify event
    | _, Some _ ->
        transmit [ "id", Option.get (Json_util.field event "id");
                   "error", json [ "code", Js.Json.number (-32601.);
                                    "message", str "Unsupported by the Journal listener" ] ]
    | _ -> ());
  request "initialize" [ "clientInfo", json [ "name", str "logseq-journal"; "version", str "1" ] ]
    (require_result "initialize" (fun _ ->
      transmit [ "method", str "initialized" ];
      let base = [ "cwd", str workspace; "sandbox", str "workspace-write"; "approvalPolicy", str "never" ] in
      let method_, params =
        match thread with
        | None -> ("thread/start", base)
        | Some id -> ("thread/resume", ("threadId", str id) :: base)
      in
      request method_ params (require_result method_ (fun result ->
        let id =
          Json_util.nested_string_field result "thread" "id"
          |> Option.get
        in
        if Option.exists (( <> ) id) thread then failwith "Codex returned a different thread ID";
        on_thread id;
        thread_id := Some id;
        start_turn id))));
  let completed =
    Cli_effect.catch
      (process.finished >>= fun status ->
       finish_stdout ();
       match !outcome with
       | Some (Ok result) -> Cli_effect.pure (Ok result)
       | Some (Error reason) -> Cli_effect.pure (Error (!turn_input, reason))
       | None ->
           Cli_effect.pure (Error (!sent, Printf.sprintf
             "Codex App Server exited with status %d. Check the installed Codex version and sign-in" status)))
      (fun exn -> Cli_effect.pure (Error (!sent, Printexc.to_string exn)))
  in
  { steer = (fun input -> if input.Bot_session.revision > !latest.revision then (latest := input; pump ()));
    stop = process.stop; completed }
