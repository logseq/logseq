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
      "Your final message must be one JSON object with keys conclusion, details, tasks, memory.";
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

let session_id event =
  match Json_util.string_field event "type" with
  | Some "thread.started" -> Json_util.string_field event "thread_id"
  | _ -> None

let message event =
  match (Json_util.string_field event "type", Json_util.object_field event "item") with
  | Some "item.completed", Some item
    when Json_util.string_field item "type" = Some "agent_message" ->
      Json_util.string_field item "text"
  | _ -> None

let parse_event line =
  if String.trim line = "" then None
  else try Json_util.object_of_json_string line with _ -> None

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
    if conclusion <> "" then Some Bot_state.{ conclusion; details; tasks }
    else if details <> [] || tasks <> [] then failwith "The reply needs a conclusion"
    else None
  in
  (reply, memory)

let run ~workspace ~session ~on_session ~outline ~memory =
  let args =
    [ "--sandbox"; "workspace-write"; "--ask-for-approval"; "never";
      "exec" ]
    @ (match session with None -> [] | Some _ -> [ "resume" ])
    @ [ "--json"; "--skip-git-repo-check" ]
    @ (match session with None -> [] | Some id -> [ id ])
    @ [ "-" ]
  in
  let started = ref None in
  let line = ref "" in
  let on_stdout chunk =
    if !started = None then (
      let lines = String.split_on_char '\n' (!line ^ chunk) |> List.rev in
      line := List.hd lines;
      List.rev (List.tl lines)
      |> List.filter_map parse_event
      |> List.find_map session_id
      |> Option.iter (fun id -> started := Some id; on_session id))
  in
  Cli_unix.run_process_with_input ~cwd:workspace
    ~input:(prompt ~outline ~memory (Option.is_some session)) ~env:(environment ())
    ~on_stdout (executable ()) (Vec.of_list args)
  >>= fun result ->
  if result.status <> 0 then
    failwith
      ("Codex exited with status " ^ string_of_int result.status
       ^ (if !started = None then ". Check that Codex CLI is installed and signed in" else ""))
  else
    let events =
      String.split_on_char '\n' result.stdout |> List.filter_map parse_event
    in
    let session =
      match (!started, session) with
      | Some id, (None | Some _) when Option.fold ~none:true ~some:(String.equal id) session -> id
      | None, _ -> failwith "Codex did not report a session ID"
      | _ -> failwith "Codex returned a different session ID"
    in
    let text =
      match List.find_map message (List.rev events) with
      | Some text -> text
      | None -> failwith "Codex did not return a final message"
    in
    let reply, memory = decode_response text in
    Cli_effect.pure (session, reply, memory)
