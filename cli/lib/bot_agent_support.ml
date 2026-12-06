let progress_title title =
  let title = String.trim title in
  let plain c =
    c >= ' ' && c <> '\x7f' && not (String.contains "[]()#<>`" c)
  in
  if title <> "" && String.length title <= 120 && String.for_all plain title then Some title
  else None

let progress_open = "<progress>"
let progress_close = "</progress>"
let progress_message_limit = 120 + String.length progress_open + String.length progress_close

let progress_message text =
  let text = String.trim text in
  let start = String.length progress_open in
  let length = String.length text - start - String.length progress_close in
  if length > 0 && String.starts_with ~prefix:progress_open text
     && String.ends_with ~suffix:progress_close text
  then progress_title (String.sub text start length)
  else None

let plan_progress ~active ~title_field plan =
  Option.bind (Js.Json.decodeArray plan) (fun steps ->
    Array.find_map (fun step ->
      match Js.Json.decodeObject step with
      | Some step when Json_util.string_field step "status" = Some active ->
          Option.bind (Json_util.string_field step title_field) progress_title
      | _ -> None) steps)

let prompt ~workspace ~request ~outline ~memory =
  String.concat "\n"
    [ "You are a Logseq Journal bot " ^ workspace ^ ".";
      "The first block in the journal outline is the request. Its children are the user's follow-ups.";
      request;
      "Use the memory as context. Carry out work in the workspace when the request calls for it.";
      "For work that takes time, share short activity titles in the user's language, such as Inspecting creator assignment paths.";
      "Use a plan with short step titles and mark the current step in progress, if your plan is sent to the user.";
      "Otherwise send each title as a separate interim message: <progress>Inspecting creator assignment paths</progress>.";
      "Keep titles to one line of plain text. Describe the current goal without including commands, tool output, private reasoning, or sensitive data.";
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

let max_attachments = 6

let decode_attachments cloud object_ =
  match Json_util.field object_ "attachments" with
  | None -> None
  | Some field ->
      let entries = Option.get (Js.Json.decodeArray field) in
      match cloud with
      | _ when Array.length entries = 0 -> None
      | Some (session_id, prefix) when Array.length entries <= max_attachments ->
          let seen = Hashtbl.create (Array.length entries) in
          let decode entry =
            let entry = Option.get (Js.Json.decodeObject entry) in
            let name = Option.get (Json_util.string_field entry "name") in
            let prefix_length = String.length prefix in
            if String.length name <= prefix_length || String.length name > 240
               || not (String.starts_with ~prefix name)
               || not (String.for_all (fun c -> c >= ' ' && c <> '\x7f' && c <> '/' && c <> '\\') name)
               || Hashtbl.mem seen name
            then failwith "Invalid or repeated attachment filename";
            Hashtbl.add seen name ();
            let title =
              match Json_util.field entry "caption" with
              | None -> String.sub name prefix_length (String.length name - prefix_length)
              | Some caption -> Option.get (Js.Json.decodeString caption) |> String.trim
            in
            if title = "" || String.length title > 2_000 then
              failwith "Invalid attachment caption";
            Bot_session.{ name; title }
          in
          let files = Array.to_list entries |> List.map decode in
          Some Bot_session.{ session_id; files }
      | _ -> failwith "Attachments are unavailable or exceed the reply limit"

let decode_response ?cloud text =
  let object_ = Json_util.object_of_json_string text |> Option.get in
  let conclusion = Json_util.string_field object_ "conclusion" |> Option.get |> String.trim in
  let details = string_array object_ "details" in
  let tasks = string_array object_ "tasks" in
  let memory = string_array object_ "memory" in
  let attachments = decode_attachments cloud object_ in
  if List.length details + List.length tasks + List.length memory > 24
     || List.exists (fun value -> String.length value > 2_000)
          (conclusion :: details @ tasks @ memory)
  then failwith "The result is too large for a journal reply";
  let reply =
    if conclusion <> "" then Some Bot_session.{ conclusion; details; tasks; attachments }
    else if details <> [] || tasks <> [] || Option.is_some attachments then
      failwith "The reply needs a conclusion"
    else None
  in
  let revision = Json_util.string_field object_ "revision" |> Option.get |> Int64.of_string in
  (revision, reply, memory)

let versioned_prompt (input : Bot_session.input) text =
  Printf.sprintf "Set \"revision\" in your final JSON to \"%Ld\". Use the revision of the newest outline you have incorporated in the result.\n%s"
    input.revision text
