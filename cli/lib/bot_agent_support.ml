let prompt ~workspace ~request ~outline ~memory =
  String.concat "\n"
    [ "You are a Logseq Journal bot " ^ workspace ^ ".";
      "The first block in the journal outline is the request. Its children are the user's follow-ups.";
      request;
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
  then failwith "The result is too large for a journal reply";
  let reply =
    if conclusion <> "" then Some Bot_session.{ conclusion; details; tasks }
    else if details <> [] || tasks <> [] then failwith "The reply needs a conclusion"
    else None
  in
  let revision = Json_util.string_field object_ "revision" |> Option.get |> Int64.of_string in
  (revision, reply, memory)

let versioned_prompt (input : Bot_session.input) text =
  Printf.sprintf "Set \"revision\" in your final JSON to \"%Ld\". Use the revision of the newest outline you have incorporated in the result.\n%s"
    input.revision text
