open Plugin_api

let check condition fmt =
  Printf.ksprintf (fun message -> if not condition then failwith message) fmt

let pass name = Printf.printf "ok - %s\n%!" name

let test_chat_sign_in_across_windows () =
  let module C = Chats_client in
  let retry_after_write key value =
    let exe = Sys.executable_name in
    let pid = Unix.create_process exe [|exe; "--save-chat-preference"; key; value|]
      Unix.stdin Unix.stdout Unix.stderr in
    check (snd (Unix.waitpid [] pid) = Unix.WEXITED 0) "other window failed to save %s" key;
    let request = ref None in
    let worker : C.worker = {provider=ChatGPT; write=(fun cmd -> request := cmd); pending=None} in
    Hashtbl.add C.workers ChatGPT worker;
    let cancel = C.sign_in ChatGPT "" ignore in
    let cmd = Option.get !request in
    cancel ();
    check (C.str "host" cmd = "test-host") "retry changed the shared host";
    cmd in
  Platform.local_storage_set "chats.host" "test-host";
  let pending = retry_after_write C.pending_client "pending" in
  check (C.str "client" pending = "pending"
         && Js.Dict.get (Option.get (Js.Json.decodeObject pending)) "subject" = None)
    "retry missed the client issued in another window";
  let verified = retry_after_write C.registration
    {|{"client":"verified","subject":"user","reconsent":true}|} in
  check (C.str "client" verified = "verified" && C.str "subject" verified = "user"
         && C.field "reconsent" verified = Js.Json.boolean true)
    "retry missed the verified account in another window";
  let subject = "é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷" in
  let registration = Printf.sprintf {|{"client":"verified","subject":"%s","reconsent":true}|} subject in
  let retry = retry_after_write C.registration registration in
  check (C.str "subject" retry = subject) "retry changed the stored subject";
  pass "ChatGPT retries use the latest registration across windows"

let () =
  if Sys.getenv_opt "LOGSEQ_UI_STATE_DIR" = None then
    failwith "Run the chat sign-in tests with an isolated LOGSEQ_UI_STATE_DIR";
  (match Array.to_list Sys.argv with
   | [_; "--save-chat-preference"; key; value] ->
       Platform.local_storage_set key value; exit 0
   | _ -> ());
  test_chat_sign_in_across_windows ()
