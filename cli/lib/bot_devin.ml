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

let decode_reply text =
  let text = String.trim text in
  try decode_response text with _ ->
    (* The cloud session can send progress before the final fenced response. *)
    let rec json_lines lines = function
      | [] -> failwith "Missing Journal reply"
      | line :: _ when String.trim line = "```json" ->
          decode_response (String.concat "\n" lines)
      | line :: rest -> json_lines (line :: lines) rest
    in
    match List.rev (String.split_on_char '\n' text) with
    | "```" :: lines -> json_lines [] lines
    | _ -> failwith "Missing Journal reply"

let start ~workspace ~thread ~on_thread ~memory (input : Bot_session.input) : Bot_session.agent_run =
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
  let prompting = ref false in
  let cancelling = ref false in
  let stopped = ref false in
  let outcome = ref None in
  let reply = Buffer.create 4096 in
  let session_fields id = [ "sessionId", str id ] in
  let rec start_prompt id ~resumed =
    let input = !latest in
    applied := input.revision;
    prompting := true;
    cancelling := false;
    Buffer.clear reply;
    let request_text =
      if resumed then
        "Continue using the current outline. Finish outstanding work and avoid repeating actions already completed."
      else "Handle the request and its follow-ups together."
    in
    let text =
      prompt ~workspace:"operating in the cloud session's workspace"
        ~request:request_text ~outline:input.outline_edn ~memory
      ^ "\nPut the final JSON in a single ```json code block at the end of your response."
      |> versioned_prompt input
    in
    let content = Js.Json.array [| json [ "type", str "text"; "text", str text ] |] in
    request "session/prompt" (("prompt", content) :: session_fields id) (fun result ->
      prompting := false;
      if !latest.revision > input.revision then start_prompt id ~resumed:true
      else (
        outcome := Some (match string_field result "stopReason" with
          | Some "end_turn" ->
              (try
                 let ((revision, _, _) as result) = decode_reply (Buffer.contents reply) in
                 if revision = input.revision then Ok result
                 else Error "Devin returned an unexpected input revision"
               with _ -> Error "Devin did not return a valid final reply")
          | reason ->
              Error ("Devin stopped before completing the turn: "
                     ^ Option.value ~default:"unknown stop reason" reason));
        process.close_input ()))
  in
  let on_update event =
    match !session, object_field event "params" with
    | Some id, Some params when !prompting && not !cancelling
                                && string_field params "sessionId" = Some id ->
        (match object_field params "update" with
        | Some update when string_field update "sessionUpdate" = Some "agent_message_chunk" ->
            (match object_field update "content" with
            | Some content when string_field content "type" = Some "text" ->
                Option.iter (fun text ->
                  if String.length text > 4_000_000 - Buffer.length reply then
                    failwith "Devin reply exceeded its size limit";
                  Buffer.add_string reply text) (string_field content "text")
            | _ -> ())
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
    [ "protocolVersion", Js.Json.number 1.; "clientCapabilities", json [];
      "clientInfo", json [ "name", str "logseq-journal"; "version", str "1" ] ]
    (fun result ->
      if Json_util.number_field result "protocolVersion" <> Some 1. then
        failwith "Devin did not negotiate ACP version 1";
      let base = [ "cwd", str workspace; "mcpServers", Js.Json.array [||] ] in
      let ready ~resumed id =
        if id = "" then failwith "Devin returned an empty session ID";
        on_thread id;
        session := Some id;
        start_prompt id ~resumed
      in
      match thread with
      | None ->
          request "session/new" base (fun result ->
            match string_field result "sessionId" with
            | Some id -> ready ~resumed:false id
            | None -> failwith "Devin did not return a session ID")
      | Some id ->
          let method_ =
            match object_field result "agentCapabilities" with
            | Some caps when (match object_field caps "sessionCapabilities" with
                              | Some session_caps -> Option.is_some (object_field session_caps "resume")
                              | None -> false) -> "session/resume"
            | Some caps when Option.bind (field caps "loadSession") Js.Json.decodeBoolean = Some true ->
                "session/load"
            | _ -> failwith "This Devin cloud connection cannot resume sessions"
          in
          request method_ (session_fields id @ base) (fun _ -> ready ~resumed:true id));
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
      if input.Bot_session.revision > !latest.revision then (
        latest := input;
        match !session with
        | Some id when !prompting && not !cancelling && not !stopped ->
            cancelling := true;
            notify "session/cancel" (session_fields id)
        | _ -> ()));
    stop = (fun () -> stopped := true; process.stop ());
    completed }
