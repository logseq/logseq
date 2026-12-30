open Chats_core
module P = Chats_providers
module H = Logseq_native_http.Http_server

let prepare text = {history=[]; text; parts=[]; max_output=None; count_limit=None}
let expect reason f =
  match f () with
  | exception Problem actual when actual = reason -> ()
  | _ -> failwith ("Expected " ^ reason)

let ollama suffix =
  let prepared = prepare ("Hi" ^ suffix) in
  expect "endpoint" (fun () -> P.localhost_endpoint "https://example.org");
  expect "endpoint" (fun () -> P.localhost_endpoint "http://localhost:11434/path");
  let result = "Done" ^ suffix in
  let truncated = Atomic.make false in
  let server = H.create (fun req res ->
    let body = H.read_body req in
    let status = if H.req_url req = "/error" then 403 else 200 in
    H.write_head res ~status ~headers:["Connection","close"];
    (match H.req_url req with
     | "/error" -> H.write res "not JSON\n"
     | "/done" -> H.write res (Printf.sprintf "data: {\"text\":\"%s\"}\n\n" result)
     | "/api/tags" -> H.write res {|{"models":[{"name":"local"},{"name":"external"}]}|}
     | "/api/ps" -> H.write res {|{"models":[{"name":"local","context_length":8192}]}|}
     | "/api/show" when str "model" (Yojson.Safe.from_string body) = "external" ->
         H.write res {|{"remote_host":"external"}|}
     | "/api/show" ->
         H.write res {|{"capabilities":["vision"],"model_info":{"general.architecture":"x","x.context_length":4096}}|}
     | "/api/chat" ->
         let payload = Yojson.Safe.from_string body in
         assert (get "num_ctx" (get "options" payload) = `Int 4096);
         H.write res (Printf.sprintf "{\"message\":{\"content\":\"%s\"},\"done\":false}\n" prepared.text);
         if not (Atomic.get truncated) then
           H.write res {|{"message":{"content":"!"},"done":true,"prompt_eval_count":7}|}
     | _ -> assert false);
    H.res_end res) in
  let port = Result.get_ok (H.listen server ~host:"127.0.0.1" ~port:0) in
  Fun.protect ~finally:(fun () -> H.close server) (fun () ->
    let job = job ~seconds:5. in
    let endpoint = Printf.sprintf "http://127.0.0.1:%d" port in
    expect "auth" (fun () -> stream job ~ndjson:true (endpoint ^ "/error") `Null (fun _ -> assert false));
    assert (stream job (endpoint ^ "/done") `Null (fun data -> Some (str "text" data)) = result);
    let models,ask = P.connect job (`Assoc ["provider",`String "ollama"; "endpoint",`String endpoint]) in
    assert (List.map (str "slug") models = ["local"]);
    let model = List.hd models in
    assert (get "vision" model = `Bool true);
    assert (ask job model prepared ignore = (prepared.text ^ "!",Some 7));
    Atomic.set truncated true;
    expect "incomplete" (fun () -> ask job model prepared ignore))

let completed_stream suffix =
  let result = "Done" ^ suffix in
  List.iter (fun (ndjson, packet) ->
    let job = job ~seconds:5. in
    set_transport job (fun _ ~url:_ ~headers:_ ~body:_ ~include_errors:_ emit ->
      emit packet;
      raise (Problem "network"));
    let run handle = stream job ~ndjson "http://localhost" `Null handle in
    assert (run (fun data -> Some (str "text" data)) = result);
    expect "timeout" (fun () -> run (fun _ -> cancel job; Some result)))
    [false, Printf.sprintf "data: {\"text\":\"%s\"}\n\n" result;
     true, Printf.sprintf "{\"text\":\"%s\"}\n" result]

let anthropic suffix =
  let prepared = prepare ("Hi" ^ suffix) in
  Unix.putenv "ANTHROPIC_API_KEY" "fixture";
  let job = job ~seconds:5. and stopped = ref true in
  set_transport job (fun _ ~url ~headers ~body ~include_errors:_ emit ->
    assert (List.assoc "x-api-key" headers = "fixture");
    assert (List.mem_assoc "anthropic-version" headers);
    (match Uri.path (Uri.of_string url) with
     | "/v1/models" -> emit (Printf.sprintf {|{"data":[{"id":"test","display_name":"Test%s","max_input_tokens":32000}]}|} suffix)
     | "/v1/messages/count_tokens" -> emit {|{"input_tokens":123}|}
     | "/v1/messages" ->
         let payload = Yojson.Safe.from_string (Option.get body) in
         assert (get "stream" payload = `Bool true);
         let packet s = String.iter (fun c -> emit (String.make 1 c)) ("data: " ^ s ^ "\n\n") in
         packet {|{"type":"message_start","message":{"usage":{"input_tokens":23,"cache_read_input_tokens":80,"cache_creation_input_tokens":20}}}|};
         packet (Printf.sprintf {|{"type":"content_block_delta","delta":{"type":"text_delta","text":"🌱%s"}}|} suffix);
         packet {|{"type":"message_delta","delta":{"stop_reason":"end_turn"}}|};
         if !stopped then packet {|{"type":"message_stop"}|}
     | _ -> assert false);
    200);
  let models,ask = P.connect job (`Assoc ["provider",`String "anthropic"]) in
  assert (str "name" (List.hd models) = "Test" ^ suffix);
  let run limit = ask job (List.hd models) {prepared with count_limit=Some limit} ignore in
  expect "context-overflow" (fun () -> run 122);
  assert (run 123 = ("🌱" ^ suffix,Some 123));
  stopped := false;
  expect "incomplete" (fun () -> run 123)

let cancel_during_setup () =
  let job = job ~seconds:5. and resources = ref None in
  expect "timeout" (fun () ->
    Chats_cli.with_setup (fun cwd ((a,_),(b,_)) ((c,_),(d,_)) e ->
      resources := Some (cwd,[a;b;c;d;e]);
      cancel job;
      with_cancel job ignore (fun () -> assert false)));
  let cwd, fds = Option.get !resources in
  assert (not (Sys.file_exists cwd));
  List.iter (fun fd ->
    match Unix.fstat fd with
    | exception Unix.Unix_error (Unix.EBADF,_,_) -> ()
    | _ -> assert false) fds

let cli suffix =
  let prepared = prepare ("Hi" ^ suffix) in
  let path = Filename.temp_file "chats-test" ".sh" in
  Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
    Out_channel.with_open_text path (fun ch -> Printf.fprintf ch {|#!/bin/sh
set -eu
test -z "${ANTHROPIC_API_KEY:-}"
if [ "$1" = auth ]; then echo '{"loggedIn":true}'; exit; fi
case " $* " in *" --tools  --permission-mode dontAsk "*) ;; *) exit 1 ;; esac
read -r request
echo '{"type":"result","subtype":"success","result":"Done%s","usage":{"input_tokens":10}}'
|} suffix);
    Unix.chmod path 0o700;
    Unix.putenv "LOGSEQ_CLAUDE_BIN" path;
    cancel_during_setup ();
    let job = job ~seconds:5. in
    let models,ask = P.connect job (`Assoc ["provider",`String "claude"]) in
    assert (ask job (List.hd models) prepared ignore = ("Done" ^ suffix,Some 10)))

let () =
  List.iter (fun suffix ->
    ollama suffix;
    anthropic suffix;
    if not Sys.win32 then cli suffix;
    completed_stream suffix) [""; "é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷"];
  print_endline "Ollama HTTP, Anthropic streaming and isolated CLI tests passed"
