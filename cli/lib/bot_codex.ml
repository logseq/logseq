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

let output_schema name =
  Js.Json.parseExn
    (Printf.sprintf
       {|{"type":"object","additionalProperties":false,
          "required":["revision","conclusion","details","tasks","memory","markdown_asset","schedule"],
          "properties":{
            "revision":{"type":"string"},"conclusion":{"type":"string"},
            "details":{"type":"array","items":{"type":"string"}},
            "tasks":{"type":"array","items":{"type":"string"}},
            "memory":{"type":"array","items":{"type":"string"}},
            "markdown_asset":{"type":"string","enum":["","%s"]},
            "schedule":{"type":["object","null"],"additionalProperties":false,
              "required":["title","scheduled_ms","repeat"],
              "properties":{
                "title":{"type":"string"},"scheduled_ms":{"type":"integer"},
                "repeat":{"type":["object","null"],"additionalProperties":false,
                  "required":["unit","frequency","type"],
                  "properties":{
                    "unit":{"type":"string","enum":["minute","hour","day","week","month","year"]},
                    "frequency":{"type":"integer","minimum":1},
                    "type":{"type":"string","enum":["+","++",".+"]}
                  }}
              }}
          }}|}
       name)

let markdown_name uuid = "journal-reply-" ^ uuid ^ ".md"

let markdown_instructions report_path name =
  Printf.sprintf
    "The conclusion and each entry in details, tasks and memory are limited to %d UTF-16 units. \
     The three arrays together can contain at most %d nonempty entries. \
     If any of these limits would be exceeded, organize the full result as a UTF-8 Markdown report. \
     Write it to %s (create the directory if needed) and set markdown_asset to %S in the final JSON. \
     Use a short conclusion in the user's language that explains what the report contains. \
     Keep only short, essential details, tasks and memory that fit the limits. \
     Include any details, tasks or memory that would otherwise be lost in the report. \
     The listener imports the report into the graph and adds its link. \
     If no report is needed, set markdown_asset to an empty string."
    max_block_text_length max_reply_items (Js.Json.stringify (str report_path)) name

let decode_reply ~thread ~name ~repair text =
  let object_ = Json_util.object_of_json_string text |> Option.get in
  let revision, reply, memory = decode_response_object object_ in
  match Json_util.string_field object_ "markdown_asset", reply with
  | Some "", _ when not repair -> (revision, reply, memory)
  | Some file, Some reply when file = name ->
      (* Leave room for the space and the [[UUID]] reference added on import. *)
      if String.length reply.Bot_session.conclusion > max_block_text_length - 41
      then raise (Reply_too_large revision);
      let attachments = Some Bot_session.{
        session_id = thread;
        files = [ { name; title = "Full reply (Markdown)" } ];
      } in
      (revision, Some { reply with attachments }, memory)
  | _ -> failwith "Invalid Markdown asset in final reply"

let thread_prefix = ""

let valid_markdown_name name =
  let prefix = "journal-reply-" in
  String.length name = String.length prefix + 36 + 3
  && String.starts_with ~prefix name && String.ends_with ~suffix:".md" name
  && Cli_primitive.is_uuid_string (String.sub name (String.length prefix) 36)

let remove_report directory name =
  if valid_markdown_name name then (
    let path = Filename.concat directory name in
    if not (Cli_unix.is_directory path) then Cli_unix.remove_tree path)

let attachment_loader ~report_directory _ =
  let load ~limit name =
    let result =
      if not (valid_markdown_name name) then Error "invalid Markdown report filename"
      else
        let path = Filename.concat report_directory name in
        try
          let size = (Cli_unix.stat path).st_size in
          if size = 0 || Cli_unix.is_directory path then Error "Markdown report is empty or missing"
          else if size > limit then Error "Markdown report exceeds the attachment size limit"
          else
            let payload = Cli_unix.read_binary_file path in
            if String.length payload > limit then Error "Markdown report exceeds the attachment size limit"
            else Ok payload
        with _ -> Error "could not read the Markdown report"
    in
    Cli_effect.pure result
  in
  Cli_effect.pure (Ok load)

let start ~report_directory ~workspace ~thread ~on_thread ~on_progress ~memory
    (input : Bot_session.input) : Bot_session.agent_run =
  let resumed = Option.is_some thread in
  let name = markdown_name (Add.generate_uuid ()) in
  let markdown = markdown_instructions (Filename.concat report_directory name) name in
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
  let repair = ref false in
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
              ("The user updated the request during this turn. Use this full outline as the latest request. Update any Markdown report to match.\n"
              ^ input.outline_edn) ]
          (fun event ->
            (* If the turn ended before the steer arrived, its final revision
               will be older and the reducer will continue on the same thread. *)
            if !turn_id = Some turn then (
              if Option.is_some (Json_util.object_field event "result") then processing := input.revision;
              steering := false;
              pump ()))
    | _ -> ()
  in
  let start_turn thread =
    let input = !latest in
    final_message := None;
    turn_id := None;
    steering := false;
    turn_input := input.revision;
    sent := input.revision;
    processing := input.revision;
    Hashtbl.add sent_revisions input.revision ();
    let request_text =
      if !repair then
        "The previous final JSON exceeded the Journal reply limits. Reformat its full result \
         into the Markdown report and return a short conclusion pointing to it. \
         Only format the result. Do not repeat the work or its side effects."
      else if resumed then "Continue the conversation using the current outline. Act on changes only."
      else "Handle the request and its follow-ups together."
    in
    request "turn/start"
      [ "threadId", str thread;
        "input", versioned_input input
          (prompt ~workspace:"operating in the configured workspace" ~request:(request_text ^ "\n" ^ markdown)
             ~progress_instructions:
               [ "For work that takes time, use the update_plan tool with short step titles in the user's language, such as Inspecting creator assignment paths.";
                 "Keep the current plan step marked in progress." ]
             ~input ~memory);
        "outputSchema", output_schema name ]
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
                final_message := Json_util.string_field item "text"
            | _ -> ())
        | "turn/completed" when !turn_id = None
                              || Json_util.nested_string_field params "turn" "id" = !turn_id ->
            let finish completed =
              outcome := Some completed;
              process.close_input ()
            in
            if Json_util.nested_string_field params "turn" "status" <> Some "completed" then
              finish (Error "Codex did not complete the turn")
            else
              let thread = Option.get !thread_id in
              (try
                let ((revision, _, _) as result) =
                  decode_reply ~thread ~name ~repair:!repair (Option.get !final_message)
                in
                if Hashtbl.mem sent_revisions revision then finish (Ok result)
                else finish (Error "Codex returned an unknown input revision")
              with
              | Reply_too_large revision when not !repair && revision = !latest.revision
                                               && Hashtbl.mem sent_revisions revision ->
                  repair := true;
                  start_turn thread
              | Reply_too_large _ -> finish (Error "Codex exceeded the Journal reply limits")
              | _ -> finish (Error "Codex did not return a valid final reply"))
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
      let base =
        [ "cwd", str workspace;
          "sandbox", str "danger-full-access";
          "approvalPolicy", str "never";
          "config", json [ "tools", json [ "update_plan", json [ "enabled", Js.Json.boolean true ] ] ] ]
      in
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
  let discard_report () =
    try remove_report report_directory name
    with _ -> prerr_endline "Could not remove the unpublished Markdown report"
  in
  let completed =
    Cli_effect.catch
      (process.finished >>= fun status ->
       finish_stdout ();
       match !outcome with
       | Some (Ok ((revision, reply, _) as result)) ->
           if revision < !latest.revision
              || not (Option.exists (fun reply -> Option.is_some reply.Bot_session.attachments) reply)
           then discard_report ();
           Cli_effect.pure (Ok result)
       | Some (Error reason) ->
           discard_report ();
           Cli_effect.pure (Error (!turn_input, reason))
       | None ->
           discard_report ();
           Cli_effect.pure (Error (!sent, Printf.sprintf
             "Codex App Server exited with status %d. Check the installed Codex version and sign-in" status)))
      (fun exn -> discard_report (); Cli_effect.pure (Error (!sent, Printexc.to_string exn)))
  in
  { steer = (fun input -> if input.Bot_session.revision > !latest.revision then (latest := input; pump ()));
    stop = process.stop; completed }
