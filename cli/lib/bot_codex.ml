open Cli_effect.Infix
open Bot_agent_support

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

let json fields =
  Js.Json.object_ (Js.Dict.fromList fields)

let str = Js.Json.string
let text_input text =
  Js.Json.array [| json [ "type", str "text"; "text", str text ] |]

let versioned_input input text = text_input (versioned_prompt input text)

let output_schema =
  Js.Json.parseExn
    {|{"type":"object","properties":{"revision":{"type":"string"},"conclusion":{"type":"string"},"details":{"type":"array","items":{"type":"string"}},"tasks":{"type":"array","items":{"type":"string"}},"memory":{"type":"array","items":{"type":"string"}}},"required":["revision","conclusion","details","tasks","memory"],"additionalProperties":false}|}

let thread_prefix = ""
let attachment_loader _ = Cli_effect.pure (Error "this agent does not send attachments")

let start ~workspace ~thread ~on_thread ~on_progress ~memory (input : Bot_session.input) : Bot_session.agent_run =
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
  let processing = ref input.revision in
  let turn_input = ref input.revision in
  let sent_revisions = Hashtbl.create 4 in
  let steering = ref false in
  let outcome = ref None in
  let report summary =
    on_progress Bot_session.{ input_revision = !processing; content = Summary summary }
  in
  let current_turn params =
    !turn_id = None || Json_util.string_field params "turnId" = !turn_id
  in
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
          (fun event ->
            (* If the turn ended before the steer arrived, its final revision
               will be older and the reducer will continue on the same thread. *)
            if Option.is_some (Json_util.object_field event "result") then processing := input.revision;
            steering := false;
            pump ())
    | _ -> ()
  in
  let start_turn thread =
    let input = !latest in
    turn_input := input.revision;
    sent := input.revision;
    processing := input.revision;
    Hashtbl.add sent_revisions input.revision ();
    let request_text =
      if resumed then "Continue the conversation using the current outline. Act on changes only."
      else "Handle the request and its follow-ups together."
    in
    request "turn/start"
      [ "threadId", str thread;
        "input", versioned_input input
          (prompt ~workspace:"operating in the configured workspace" ~request:request_text
             ~progress_instructions:
               [ "For work that takes time, share short activity titles in the user's language, such as Inspecting creator assignment paths.";
                 "Use a plan with short step titles and mark the current step in progress, if your plan is sent to the user.";
                 "Otherwise send each title as a separate interim message: <progress>Inspecting creator assignment paths</progress>." ]
             ~outline:input.outline_edn ~memory);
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
        | "turn/plan/updated" when current_turn params ->
            Option.bind (Json_util.field params "plan")
              (plan_progress ~active:"inProgress" ~title_field:"step") |> Option.iter report
        | "item/completed" when current_turn params ->
            (match Json_util.object_field params "item" with
            | Some item when Json_util.string_field item "type" = Some "agentMessage" ->
                let text = Json_util.string_field item "text" in
                (match Option.bind text progress_message with
                | Some title -> report title
                | None -> final_message := text)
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
