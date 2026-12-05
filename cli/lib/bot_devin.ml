open Bot_agent_support
open Cli_effect.Infix

let executable () =
  Sys.getenv_opt "LOGSEQ_BOT_DEVIN_BIN" |> Option.value ~default:"devin"

let environment () =
  [ "PATH"; "HOME"; "USERPROFILE"; "SYSTEMROOT"; "TMPDIR"; "TMP"; "TEMP";
    "LANG"; "APPDATA"; "LOCALAPPDATA"; "XDG_CONFIG_HOME"; "XDG_DATA_HOME";
    "XDG_STATE_HOME"; "XDG_CACHE_HOME" ]
  |> List.filter_map (fun key ->
         Option.map (fun value -> key ^ "=" ^ value) (Sys.getenv_opt key))
  |> Array.of_list

let json fields = Js.Json.object_ (Js.Dict.fromList fields)
let str = Js.Json.string
let field = Json_util.field
let object_field = Json_util.object_field
let string_field = Json_util.string_field

type activity = Waiting | Active | Idle of string option

type turn = {
  revision : Bot_session.revision;
  attachment_prefix : string;
  mutable accepted : bool;
  mutable cancelling : bool;
  messages : (string, Buffer.t) Hashtbl.t;
  mutable latest_message : Buffer.t option;
  mutable reply_bytes : int;
}

let collect_message turn ~replace update =
  let text_of_content content =
    match Js.Json.decodeObject content with
    | Some item when string_field item "type" = Some "text" -> string_field item "text"
    | _ -> None
  in
  match string_field update "messageId", field update "content" with
  | Some id, Some content ->
      let parts =
        if replace then
          Js.Json.decodeArray content |> Option.map Array.to_list |> Option.value ~default:[]
        else [ content ]
      in
      let buffer =
        match Hashtbl.find_opt turn.messages id with
        | Some buffer -> buffer
        | None ->
            let buffer = Buffer.create 128 in
            Hashtbl.add turn.messages id buffer;
            turn.latest_message <- Some buffer;
            buffer
      in
      if replace then (
        turn.reply_bytes <- turn.reply_bytes - Buffer.length buffer;
        Buffer.clear buffer);
      List.iter (fun content ->
        Option.iter (fun text ->
          let length = String.length text in
          if length > 4_000_000 - turn.reply_bytes then
            failwith "Devin reply exceeded its size limit";
          Buffer.add_string buffer text;
          turn.reply_bytes <- turn.reply_bytes + length) (text_of_content content)) parts
  | _ -> ()

let decode_reply ~cloud text =
  let text = String.trim text in
  try decode_response ~cloud text with _ ->
    (* The cloud session can send progress before the final fenced response. *)
    let rec json_lines lines = function
      | [] -> failwith "Missing Journal reply"
      | line :: _ when String.trim line = "```json" ->
          decode_response ~cloud (String.concat "\n" lines)
      | line :: rest -> json_lines (line :: lines) rest
    in
    match List.rev (String.split_on_char '\n' text) with
    | "```" :: lines -> json_lines [] lines
    | _ -> failwith "Missing Journal reply"

let thread_prefix = "devin:"
let attachment_loader = Bot_devin_attachments.attachment_loader

let tool_progress update =
  match string_field update "status" with
  | Some ("completed" | "failed") -> None
  | _ ->
      match string_field update "kind" with
      | Some "read" -> Some "Reading files"
      | Some ("edit" | "delete" | "move") -> Some "Editing files"
      | Some "search" -> Some "Searching"
      | Some "execute" -> Some "Running a command"
      | Some "fetch" -> Some "Fetching information"
      | Some _ -> Some "Using a tool"
      | None -> None

let start ~workspace ~thread ~on_thread ~on_progress ~memory (input : Bot_session.input) : Bot_session.agent_run =
  let on_event = ref ignore in
  let on_stdout, finish_stdout =
    stream_lines ~on_line:(fun line -> Option.iter !on_event (parse_event line))
      ~on_oversized:(fun () -> failwith "Devin ACP message exceeded its size limit")
  in
  let process =
    Cli_unix.start_process ~cwd:workspace ~env:(environment ()) ~on_stdout
      (executable ()) (Vec.of_list [ "acp"; "--cloud" ])
  in
  let send fields =
    process.write (Js.Json.stringify (json (("jsonrpc", str "2.0") :: fields)) ^ "\n")
  in
  let notify method_ params = send [ "method", str method_; "params", json params ] in
  let next_request = ref 0 in
  let pending = ref None in
  let request method_ params on_result =
    incr next_request;
    let id = Float.of_int !next_request in
    pending := Some (id, fun event ->
      match object_field event "result" with
      | Some result -> on_result result
      | None ->
          let reason =
            Json_util.nested_string_field event "error" "message"
            |> Option.value ~default:"Invalid response"
          in
          failwith (method_ ^ ": " ^ reason));
    send [ "id", Js.Json.number id; "method", str method_; "params", json params ]
  in
  let session = ref None in
  let latest = ref input in
  let applied = ref input.revision in
  let activity = ref (Idle None) in
  let turn = ref None in
  let preparing_resume = ref false in
  let stopped = ref false in
  let outcome = ref None in
  let report current summary =
    if not current.cancelling && current.revision = !latest.revision then
      on_progress Bot_session.{ input_revision = current.revision; summary }
  in
  let session_fields id = [ "sessionId", str id ] in
  let cancel id = notify "session/cancel" (session_fields id) in
  let rec start_prompt id ~resumed =
    let input = !latest in
    applied := input.revision;
    activity := Waiting;
    let current =
      { revision = input.revision; attachment_prefix = Add.generate_uuid () ^ "-";
        accepted = false; cancelling = false; messages = Hashtbl.create 4;
        latest_message = None; reply_bytes = 0 }
    in
    turn := Some current;
    let request_text =
      if resumed then
        "Continue using the current outline. Finish outstanding work and avoid repeating actions already completed."
      else "Handle the request and its follow-ups together."
    in
    let text =
      prompt ~workspace:"operating in the cloud session's workspace"
        ~request:request_text ~outline:input.outline_edn ~memory
      ^ Printf.sprintf
          "\nIf the user needs files, upload them as downloadable attachments in this session \
           before sending the final JSON. Use filenames beginning with %s. Include an optional \
           \"attachments\" array with at most %d objects. Each object has the exact uploaded \
           filename as \"name\" and an optional \"caption\". Leave it empty if no files were uploaded."
          current.attachment_prefix max_attachments
      ^ "\nPut the final JSON in a single ```json code block at the end of your response."
      |> versioned_prompt input
    in
    let content = Js.Json.array [| json [ "type", str "text"; "text", str text ] |] in
    (* ACP v2 acknowledges submission separately from foreground completion. *)
    request "session/prompt" (("prompt", content) :: session_fields id) (fun _ ->
      current.accepted <- true;
      advance id)
  and advance id =
    match !turn, !activity with
    | None, Idle _ when !preparing_resume ->
        preparing_resume := false;
        start_prompt id ~resumed:true
    | Some current, Idle reason when current.accepted ->
        turn := None;
        if !latest.revision > current.revision then start_prompt id ~resumed:true
        else (
          outcome := Some (match reason, current.latest_message with
            | (Some "end_turn" | None), Some reply ->
                (try
                   let cloud = (id, current.attachment_prefix) in
                   let ((revision, _, _) as result) = decode_reply ~cloud (Buffer.contents reply) in
                   if revision = current.revision then Ok result
                   else Error "Devin returned an unexpected input revision"
                 with _ -> Error "Devin did not return a valid final reply")
            | (Some "end_turn" | None), None -> Error "Devin did not send a final reply"
            | Some reason, _ -> Error ("Devin stopped before completing the turn: " ^ reason));
          process.close_input ())
    | Some current, Active when current.accepted && not current.cancelling
                                && !latest.revision > current.revision ->
        current.cancelling <- true;
        cancel id
    | _ -> ()
  in
  let on_update event =
    match !session, object_field event "params" with
    | Some id, Some params when string_field params "sessionId" = Some id ->
        (match object_field params "update" with
        | None -> ()
        | Some update ->
            match string_field update "sessionUpdate", !turn with
            | Some "state_update", current ->
                (match string_field update "state" with
                | Some ("running" | "requires_action") ->
                    if !activity = Waiting then
                      Option.iter (fun turn -> report turn "Working on the request") current;
                    activity := Active
                (* Session setup can emit an idle snapshot before the turn starts. *)
                | Some "idle" when !activity <> Waiting ->
                    activity := Idle (string_field update "stopReason")
                | _ -> ());
                advance id
            | Some ("tool_call" | "tool_call_update"), Some current when !activity = Active ->
                Option.iter (report current) (tool_progress update)
            | Some "plan", Some current when !activity = Active ->
                Option.bind (field update "entries")
                  (plan_progress ~field:"status" ~active:"in_progress")
                |> Option.iter (report current)
            | Some ("agent_message_chunk" | "agent_message" as kind), Some current
              when not current.cancelling && !activity = Active ->
                collect_message current ~replace:(kind = "agent_message") update
            | _ -> ())
    | _ -> ()
  in
  on_event := (fun event ->
    if not !stopped && !outcome = None then
      match string_field event "method", field event "id" with
      | Some "session/update", None -> on_update event
      | Some "session/request_permission", Some id ->
          send [ "id", id; "result", json [ "outcome", json [ "outcome", str "cancelled" ] ] ]
      | Some _, Some id ->
          send [ "id", id; "error", json [ "code", Js.Json.number (-32601.);
                                           "message", str "Unsupported by the Journal listener" ] ]
      | None, Some id ->
          (match !pending with
          | Some (expected, callback) when Js.Json.decodeNumber id = Some expected ->
              pending := None;
              callback event
          | _ -> ())
      | _ -> ());
  request "initialize"
    [ "protocolVersion", Js.Json.number 2.; "capabilities", json [];
      "info", json [ "name", str "logseq-journal"; "version", str "1" ] ]
    (fun result ->
      if Json_util.number_field result "protocolVersion" <> Some 2. then
        failwith "Devin did not negotiate ACP version 2";
      let base = [ "cwd", str workspace; "mcpServers", Js.Json.array [||] ] in
      let bind id =
        if id = "" then failwith "Devin returned an empty session ID";
        on_thread id;
        session := Some id
      in
      match thread with
      | None ->
          request "session/new" base (fun result ->
            match string_field result "sessionId" with
            | Some id ->
                bind id;
                start_prompt id ~resumed:false
            | None -> failwith "Devin did not return a session ID")
      | Some id ->
          session := Some id;
          request "session/resume" (session_fields id @ base) (fun _ ->
            bind id;
            match !activity with
            | Active ->
                preparing_resume := true;
                cancel id
            | _ -> start_prompt id ~resumed:true));
  let completed =
    Cli_effect.catch
      (process.finished >>= fun status ->
       finish_stdout ();
       match !outcome with
       | Some (Ok result) -> Cli_effect.pure (Ok result)
       | Some (Error reason) -> Cli_effect.pure (Error (!applied, reason))
       | None ->
           Cli_effect.pure (Error (!applied, Printf.sprintf
             "Devin ACP exited with status %d. Check that the CLI supports acp --cloud and run devin auth status" status)))
      (fun exn -> Cli_effect.pure (Error (!applied, Printexc.to_string exn)))
  in
  { steer = (fun input ->
      if not !stopped && !outcome = None && input.Bot_session.revision > !latest.revision then (
        latest := input;
        Option.iter advance !session));
    stop = (fun () -> stopped := true; process.stop ());
    completed }
