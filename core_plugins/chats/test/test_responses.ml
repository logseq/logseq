module C = Chats_core
module R = Chats_responses
module J = Yojson.Safe

let fail name detail = failwith (name ^ ": " ^ detail)
let check name condition = if not condition then fail name "check failed"

let expect_problem reason name f =
  match (try `Ok (f ()) with C.Problem actual -> `Problem actual) with
  | `Problem actual when actual = reason -> ()
  | `Problem actual -> fail name ("expected " ^ reason ^ ", got " ^ actual)
  | `Ok _ -> fail name ("expected " ^ reason)

let expect_any_problem name f =
  match (try `Ok (f ()) with C.Problem _ -> `Problem) with
  | `Problem -> ()
  | `Ok _ -> fail name "expected cancellation"

let prepared ?(history=[]) ?(parts=[]) ?max_output ?count_limit text : C.prepared =
  let open C in
  { history; text; parts; max_output; count_limit }

let file pdf name mime data : C.file =
  let open C in
  { pdf; name; mime; data }

let packet event = "data: " ^ J.to_string event ^ "\r\n\r\n"

let delta_event text =
  packet (`Assoc ["type", `String "response.output_text.delta"; "delta", `String text])

let message ?phase ?status text =
  let fields = ["type", `String "message";
                "role", `String "assistant";
                "content", `List [`Assoc ["type", `String "output_text"; "text", `String text]]] in
  let fields = match phase with
    | None -> fields
    | Some value -> fields @ ["phase", `String value] in
  let fields = match status with
    | None -> fields
    | Some value -> fields @ ["status", `String value] in
  `Assoc fields

let completed ?usage output =
  let fields = ["status", `String "completed"; "output", `List output] in
  let fields = match usage with
    | None -> fields
    | Some tokens -> fields @ ["usage", `Assoc ["input_tokens", `Int tokens]] in
  packet (`Assoc ["type", `String "response.completed"; "response", `Assoc fields])

let queue_job responses =
  let job = C.job ~seconds:30. in
  let calls = ref [] in
  let remaining = ref responses in
  C.set_transport job (fun _ ~url ~headers ~body ~include_errors:_ emit ->
    calls := (url, headers, body) :: !calls;
    match !remaining with
    | [] -> 500
    | (status, chunks) :: rest ->
        remaining := rest;
        List.iter emit chunks;
        status);
  job, calls

let invoke_never ~step:_ ~name:_ ~args:_ = failwith "unexpected tool invocation"

let json_body name = function
  | Some body -> J.from_string body
  | None -> fail name "missing request body"

let test_sse_commit_and_usage sample =
  let delta = delta_event ("**" ^ sample "📚" ^ "**") in
  let wire = delta ^ completed ~usage:1200 [message ("**" ^ sample "Done" ^ "**")] in
  let split = String.index wire (Char.chr 0xf0) + 1 in
  let first = String.sub wire 0 split in
  let second = String.sub wire split (String.length wire - split) in
  let job, calls = queue_job [200, [first; second]] in
  let events = ref [] in
  let text, usage = R.turn job ~access:"token" ~model:"sample" ~tools:[]
    (prepared (sample "test")) (fun fields -> events := fields :: !events) invoke_never in
  check "SSE returns only committed final text" (text = ("**" ^ sample "Done" ^ "**") && usage = Some 1200);
  (match !events with
   | [fields] ->
       check "SSE emits one decoded preview delta"
         (C.get "type" (`Assoc fields) = `String "delta" &&
          C.get "text" (`Assoc fields) = `String ("**" ^ sample "📚" ^ "**"))
   | _ -> fail "SSE preview" "expected one delta");
  match !calls with
  | [url, headers, Some body] ->
      let request = J.from_string body in
      check "SSE posts the responses request"
        (url = "https://api.openai.com/v1/responses" &&
         List.mem ("Authorization", "Bearer token") headers &&
         List.mem ("Accept", "text/event-stream") headers &&
         C.get "stream" request = `Bool true && C.get "store" request = `Bool false)
  | _ -> fail "SSE request" "expected one streaming POST"

let test_incomplete_sse_never_commits sample =
  let tails = ["";
               packet (`Assoc ["type", `String "response.output_text.done"]);
               completed [message ~phase:"commentary" (sample "partial")];
               completed [message ~status:"incomplete" (sample "partial")]] in
  List.iteri (fun index tail ->
    let job, _ = queue_job [200, [delta_event (sample "preview") ^ tail]] in
    expect_problem "incomplete" ("incomplete SSE " ^ string_of_int index) (fun () ->
      R.turn job ~access:"token" ~model:"sample" ~tools:[]
        (prepared (sample "test")) ignore invoke_never)) tails

let test_models_and_openai_input sample =
  let body = J.to_string (`Assoc ["models", `List [
    `Assoc ["slug", `String "sample"; "visibility", `String "list"];
    `Assoc ["slug", `String "named"; "visibility", `String "list";
            "display_name", `String (sample "Sample Plus"); "context_window", `Int 64000];
    `Assoc ["slug", `String "hidden"]]]) in
  let job, calls = queue_job [200, [body]] in
  let result = R.models job ~access:"token" in
  check "OpenAI discovery filters and describes visible models"
    (result = [`Assoc ["slug", `String "sample"; "name", `String "sample";
                       "contextWindow", `Int 128000];
               `Assoc ["slug", `String "named"; "name", `String (sample "Sample Plus");
                       "contextWindow", `Int 64000]]);
  (match !calls with
   | [url, headers, None] ->
       check "OpenAI discovery uses a bearer GET"
         (url = "https://api.openai.com/v1/models" &&
          List.mem ("Authorization", "Bearer token") headers)
   | _ -> fail "OpenAI discovery request" "expected one GET");
  let image = file false (sample "湖" ^ ".png") "image/png" "aW1hZ2U=" in
  let pdf = file true (sample "map" ^ ".pdf") "application/pdf" "UERG" in
  let history = [`Assoc ["role", `String "assistant"; "content", `String (sample "Earlier")]] in
  let input = R.openai_input (prepared ~history ~parts:[image; pdf] (sample "Read this")) in
  let expected = history @ [`Assoc ["role", `String "user"; "content", `List [
    `Assoc ["type", `String "input_text"; "text", `String (sample "Read this")];
    `Assoc ["type", `String "input_image"; "image_url", `String "data:image/png;base64,aW1hZ2U="];
    `Assoc ["type", `String "input_file"; "filename", `String (sample "map" ^ ".pdf");
            "file_data", `String "data:application/pdf;base64,UERG"]]]] in
  check "openaiInput preserves history and encodes media parts" (input = expected)

let test_preflight_usage_and_overflow sample =
  let count = J.to_string (`Assoc ["input_tokens", `Int 1200]) in
  let job, calls = queue_job [200, [count]; 200, [completed ~usage:1200 [message (sample "Summary")]]] in
  let text, usage = R.turn job ~access:"token" ~model:"sample" ~tools:[]
    (prepared ~max_output:512 ~count_limit:1200 (sample "summarize")) ignore invoke_never in
  check "Responses turn returns text with measured input usage"
    (text = (sample "Summary") && usage = Some 1200);
  let ordered = List.rev !calls in
  (match ordered with
   | [count_url, _, Some count_body; responses_url, _, Some response_body] ->
       let count_request = J.from_string count_body and response_request = J.from_string response_body in
       check "preflight counts before generation without generation-only fields"
         (count_url = "https://api.openai.com/v1/responses/input_tokens" &&
          responses_url = "https://api.openai.com/v1/responses" &&
          C.get "stream" count_request = `Null &&
          C.get "store" count_request = `Null &&
          C.get "max_output_tokens" count_request = `Null &&
          C.get "input" count_request <> `Null &&
          C.get "instructions" count_request <> `Null &&
          C.get "max_output_tokens" response_request = `Int 512)
   | _ -> fail "preflight requests" "expected count and generation requests");
  let job, calls = queue_job [200, [count]] in
  expect_problem "context-overflow" "preflight overflow" (fun () ->
    R.turn job ~access:"token" ~model:"sample" ~tools:[]
      (prepared ~count_limit:1199 (sample "summarize")) ignore invoke_never);
  check "preflight overflow never starts generation" (List.length !calls = 1)

let function_call name call_id args =
  `Assoc ["type", `String "function_call";
          "call_id", `String call_id;
          "name", `String name;
          "arguments", `String (J.to_string args)]

let test_tool_loop_and_usage sample =
  let reasoning = `Assoc ["type", `String "reasoning"; "encrypted_content", `String "private"] in
  let call = function_call "getAppContext" "1" (`Assoc ["context", `String (sample "one")]) in
  let job = C.job ~seconds:30. in
  let requests = ref [] in
  C.set_transport job (fun _ ~url:_ ~headers:_ ~body ~include_errors:_ emit ->
    let request = json_body "tool loop" body in
    requests := request :: !requests;
    if List.length !requests = 1 then
      emit (completed ~usage:42 [reasoning; call])
    else begin
      (match C.get "input" request with
       | `List [_; replayed_reasoning; _; output] ->
           check "tool loop replays reasoning and emits structured output"
             (C.get "encrypted_content" replayed_reasoning = `String "private" &&
              C.get "type" output = `String "function_call_output" &&
              C.get "call_id" output = `String "1" &&
              C.get "output" output = `String (J.to_string (`Assoc ["context", `String (sample "one")])))
       | _ -> fail "tool replay" "unexpected second input shape");
      emit (completed ~usage:999 [message ("**" ^ sample "Done" ^ "**")])
    end;
    200);
  let events = ref [] and invoked = ref [] in
  let invoke ~step ~name ~args =
    invoked := (step, name, args) :: !invoked;
    `Assoc ["context", `String (sample "one")] in
  let tools = [`Assoc ["type", `String "function"; "name", `String "getAppContext"]] in
  let text, usage = R.turn job ~access:"token" ~model:"sample" ~tools
    (prepared (sample "Make a study plan")) (fun fields -> events := fields :: !events) invoke in
  check "tool loop returns final text and first-input usage"
    (text = ("**" ^ sample "Done" ^ "**") && usage = Some 42);
  check "tool invocation receives step, name and parsed arguments"
    (!invoked = [0, "getAppContext", `Assoc ["context", `String (sample "one")]]);
  check "tool loop resets preview before invoking" (!events = [["type", `String "reset"]]);
  match !requests with
  | [second; first] ->
      check "tool requests disable parallel calls and persistence"
        (C.get "parallel_tool_calls" first = `Bool false &&
         C.get "store" first = `Bool false &&
         C.get "parallel_tool_calls" second = `Bool false)
  | _ -> fail "tool loop" "expected two model requests"

let test_tool_rejections_and_cancellation sample =
  let granted = function_call "getAppContext" "1" (`Assoc []) in
  let tools = [`Assoc ["type", `String "function"; "name", `String "getAppContext"]] in
  let reject name output =
    let job = C.job ~seconds:30. in
    C.set_transport job (fun _ ~url:_ ~headers:_ ~body:_ ~include_errors:_ emit ->
      emit (completed output); 200);
    let invoked = ref 0 in
    let invoke ~step:_ ~name:_ ~args:_ = incr invoked; `Null in
    expect_problem "incomplete" name (fun () ->
      R.turn job ~access:"token" ~model:"sample" ~tools (prepared (sample "test")) ignore invoke);
    check (name ^ " did not invoke") (!invoked = 0) in
  reject "ungranted tool" [function_call "rawQuery" "1" (`Assoc [])];
  reject "parallel tools" [granted; granted];
  let job, calls = queue_job [200, [completed [message (sample "unreachable")]]] in
  C.cancel job;
  expect_any_problem "cancellation before inference" (fun () ->
    R.turn job ~access:"token" ~model:"sample" ~tools:[] (prepared (sample "test")) ignore invoke_never);
  check "cancellation before inference makes no request" (!calls = []);
  let job = C.job ~seconds:30. in
  let requests = ref 0 in
  C.set_transport job (fun _ ~url:_ ~headers:_ ~body:_ ~include_errors:_ emit ->
    incr requests;
    emit (completed [granted]);
    200);
  let invoke ~step:_ ~name:_ ~args:_ = C.cancel job; `Null in
  expect_any_problem "cancellation during a tool" (fun () ->
    R.turn job ~access:"token" ~model:"sample" ~tools (prepared (sample "test")) ignore invoke);
  check "cancellation during a tool stops the loop" (!requests = 1)

let () =
  List.iter (fun suffix ->
    let sample text = text ^ suffix in
    test_sse_commit_and_usage sample;
    test_incomplete_sse_never_commits sample;
    test_models_and_openai_input sample;
    test_preflight_usage_and_overflow sample;
    test_tool_loop_and_usage sample;
    test_tool_rejections_and_cancellation sample)
    [""; "é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷"];
  print_endline "OpenAI Responses regression tests: OK"
