(* The optional local helper owns the OAuth session. Only a fixed operation
   is passed in argv. Graph content travels over a private pipe. *)
let helper =
  match Sys.getenv_opt "LOGSEQ_CHATGPT_HELPER" with
  | Some path -> Some path
  | None ->
      let dir = Filename.dirname (Unix.realpath Sys.executable_name) in
      let built base = Sys.file_exists (Filename.concat base "dist/sdk.mjs") in
      List.find_opt built [Filename.concat dir "chatgpt"; Filename.concat dir "../../../chatgpt"]
      |> Option.map (fun base -> Filename.concat base "helper.mjs")

let run operation input =
  (* Each request runs on a dedicated thread. A helper that exits early
     must fail the write locally instead of terminating the desktop host. *)
  if not Sys.win32 then ignore (Thread.sigmask Unix.SIG_BLOCK [Sys.sigpipe]);
  match helper with
  | Some path when not (Filename.is_relative path) ->
      let channels = Unix.open_process_args "node" [|"node"; path; operation|] in
      let stdout_channel, stdin_channel = channels in
      Fun.protect
        ~finally:(fun () -> ignore (Unix.close_process channels))
        (fun () ->
          output_string stdin_channel input;
          close_out stdin_channel;
          Sdk_json.of_js (Js.Json.parseExn (input_line stdout_channel)))
  | _ -> failwith "Missing ChatGPT helper"

let generate prompt =
  try
    let result = run "generate" prompt in
    match Json.get "text" result, Json.get "error" result with
    | Some (Json.String text), _ -> Ok text
    | _, Some (Json.String error) -> Error error
    | _ -> Error "request_failed"
  with _ -> Error "request_failed"

let account action finish =
  let operation = match action with
    | `Status -> "status" | `Login -> "login" | `Disconnect -> "disconnect"
  in
  ignore (Thread.create (fun () ->
    let status =
      try
        let value = run operation "" in
        match Json.get "connected" value, Json.get "sharing" value, Json.get "label" value with
        | Some (Json.Bool true), Some (Json.Bool sharing), Some (Json.String label) ->
            `Connected (label, sharing)
        | Some (Json.Bool false), _, _ -> `Disconnected
        | _ -> `Failed
      with _ -> `Failed
    in
    Host.enqueue (fun () -> finish status)) ())

let available = Option.is_some helper
