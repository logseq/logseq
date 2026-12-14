let progress_title title =
  let title = String.trim title in
  let plain c =
    c >= ' ' && c <> '\x7f' && not (String.contains "[]()#<>`" c)
  in
  if title <> "" && String.length title <= 120 && String.for_all plain title then Some title
  else None

let plan_progress ~active ~title_field plan =
  Option.bind (Js.Json.decodeArray plan) (fun steps ->
    Array.find_map (fun step ->
      match Js.Json.decodeObject step with
      | Some step when Json_util.string_field step "status" = Some active ->
          Option.bind (Json_util.string_field step title_field) progress_title
      | _ -> None) steps)

let schedule_instructions (input : Bot_session.input) =
  match input.origin with
  | Scheduled _ ->
      "Execute the existing scheduled task now. Use its children as instructions. \
       Return a nonempty conclusion. Set schedule to null, even for recurring tasks. \
       Logseq handles the next occurrence automatically."
  | Journal ->
      "Only when the user explicitly requests a new scheduled task for this bot, \
       return one schedule object. The listener creates a top-level #Task TODO on \
       this bot's [[<bot-name>/schedule]] page with native Scheduled and Repeat properties \
       and links it to your confirmation. Do not use a shell or access the graph to schedule it. \
       Use a self-contained one-line title that tells the bot what to do when it runs. \
       Use scheduled_ms for the first occurrence in Unix epoch milliseconds. Resolve relative \
       times in the listener's local timezone unless the user specifies another zone. \
       For a one-time task use repeat: null. For repeats use a positive integer frequency and \
       unit minute, hour, day, week, month or year. Type ++ skips missed occurrences, + advances \
       one interval from the scheduled time, and .+ advances from completion. \
       Example for a daily brief: \"schedule\":{\"title\":\"Summarize open issues\",\
       \"scheduled_ms\":1797300000000,\"repeat\":{\"unit\":\"day\",\"frequency\":1,\"type\":\"++\"}}. \
       Confirm the chosen local time and recurrence in conclusion. Do not execute the task now \
       or duplicate it in tasks. Set schedule to null otherwise, including follow-ups about an \
       existing task. If the timing is unclear, ask for clarification with schedule set to null."

let prompt ~workspace ~request ~progress_instructions ~input ~memory =
  String.concat "\n"
    ([ "You are a Logseq Journal bot " ^ workspace ^ ".";
      "The first block in the outline is the request. Include its children as context.";
      schedule_instructions input;
      request;
      "Use the memory as context. Carry out work in the workspace when the request calls for it." ]
    @ progress_instructions
    @ [ "Keep titles to one line of plain text. Describe the current goal without including commands, tool output, private reasoning, or sensitive data.";
      "Your final message must be one JSON object. Include revision, conclusion, details, tasks, schedule and memory.";
      "Use a short string for conclusion and arrays of strings for details, tasks and memory.";
      "Keep only material outcomes. Include follow-up tasks only when the user needs to track them.";
      "Link relevant Logseq pages or blocks using [[UUID]] from the outline or its :block/refs.";
      "Write unknown page and block names as plain text.";
      "If nothing should be written, use an empty conclusion and empty arrays.";
      "The memory array contains only durable new facts or short corrections. Omit facts already in memory.";
      "CURRENT OUTLINE (EDN)";
      input.outline_edn;
      "BOT MEMORY (EDN)";
      memory ])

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
let max_reply_items = 24
let max_block_text_length = 2_000

exception Reply_too_large of Bot_session.revision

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

let decode_response_object ?cloud object_ =
  let revision = Json_util.string_field object_ "revision" |> Option.get |> Int64.of_string in
  let conclusion = Json_util.string_field object_ "conclusion" |> Option.get |> String.trim in
  let details = string_array object_ "details" in
  let tasks = string_array object_ "tasks" in
  let memory = string_array object_ "memory" in
  let attachments = decode_attachments cloud object_ in
  let schedule = Option.bind (Json_util.field object_ "schedule") (fun json ->
    match Js.Json.classify json with
    | JSONNull -> None
    | _ -> Some (Bot_session.decode_schedule (Json_util.value_of_json json))) in
  if List.length details + List.length tasks + List.length memory > max_reply_items
     || List.exists (fun value -> String.length value > max_block_text_length)
          (conclusion :: details @ tasks @ memory)
  then raise (Reply_too_large revision);
  let reply =
    if conclusion <> "" then Some Bot_session.{ conclusion; details; tasks; attachments; schedule }
    else if details <> [] || tasks <> [] || Option.is_some attachments || Option.is_some schedule then
      failwith "The reply needs a conclusion"
    else None
  in
  (revision, reply, memory)

let decode_response ?cloud text =
  decode_response_object ?cloud (Json_util.object_of_json_string text |> Option.get)

let versioned_prompt (input : Bot_session.input) text =
  let now = Time.now () in
  Printf.sprintf "Set \"revision\" in your final JSON to \"%Ld\". Use the revision of the newest outline you have incorporated in the result.\nListener local time: %s (%Ld epoch ms).\n%s"
    input.revision (Js.Date.toString now) (Time.time_to_epoch_ms now) text
