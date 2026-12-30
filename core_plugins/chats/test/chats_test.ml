open Plugin_test
open Test_check

let test_chat_references suffix =
  let title = "Tasks" ^ suffix in
  let link = "[[" ^ title ^ "]]" in
  let id = "040c13cc-2240-425b-8c71-f204940812ff" in
  let page = "[[" ^ id ^ "]]" in
  let display = Chats_graph.display ~lookup:(fun key -> if key = id then Some title else None) in
  let long = String.make 8192 'x' ^ suffix ^ " " in
  check "Chats matches backticks only inside a paragraph"
    (display ("`open\n\n" ^ page ^ "\n\nclose`") = "`open\n\n" ^ link ^ "\n\nclose`");
  let other = "040c13cc-2240-425b-8c71-f204940812fe" in
  let ref2 = "[[" ^ other ^ "]]" in
  let lookup key = if key = id then Some title else if key = other then Some ("My " ^ page) else None in
  check "Chats keeps nested titles when both references occur in prose"
    (Chats_graph.display ~lookup (ref2 ^ page) = "[[My " ^ link ^ "]]" ^ link);
  check "Chats stops at cyclic titles"
    (Chats_graph.display ~lookup:(fun _ -> Some page) page = "[[" ^ page ^ "]]");
  check "Chats keeps unknown and escaped references literal"
    (display (ref2 ^ "\\" ^ page) = ref2 ^ "\\" ^ page);
  check "Chats resolves references throughout long replies"
    (display (long ^ page ^ long ^ page) = long ^ link ^ long ^ link);
  List.iter (fun code ->
    check ("Chats leaves code literal " ^ code)
      (display (code ^ "\n" ^ page) = code ^ "\n" ^ link))
    ["`" ^ page ^ "`"; "``a`" ^ page ^ "``"; "~~~\n" ^ page ^ "\n~~~"]

let test_chat_registration subject =
  let module C = Chats_client in
  let module J = Js.Json in
  let sent = ref None in
  let write cmd = sent := cmd in
  let worker : C.worker = {provider=ChatGPT; write; pending=None} in
  let login () =
    Hashtbl.add C.workers ChatGPT worker;
    let cancel = C.sign_in ChatGPT "" ignore in
    Option.get !sent, cancel in
  let register reconsent =
    let request, cancel = login () in
    C.handle worker (Some (C.obj ["type", J.string "registration"; "id", C.field "id" request;
      "client", J.string "client"; "subject", J.string subject; "reconsent", J.boolean reconsent]));
    cancel ();
    request in
  Platform.local_storage_set "chats.host" "test-host";
  let failed_exchange client =
    let request, _ = login () in
    let id = C.field "id" request in
    C.handle worker (Some (C.obj ["type", J.string "clientIssued"; "id", id;
      "client", J.string client]));
    C.handle worker (Some (C.obj ["type", J.string "error"; "id", id;
      "reason", J.string "sign-in-exchange"])) in
  failed_exchange "client";
  check "A rejected exchange leaves the verified registration untouched"
    (Plugin_api.Platform.local_storage_get C.registration = None);
  let resumed = register true in
  let fields = Option.get (J.decodeObject resumed) in
  check "Chat sign-in retries the issued client without claiming an unverified account"
    (C.str "host" resumed = "test-host" &&
     Js.Dict.get fields "client" = Some (J.string "client") &&
     Js.Dict.get fields "subject" = None);
  check "Verification clears the pending client"
    (Plugin_api.Platform.local_storage_get C.pending_client = None);
  failed_exchange "other-client";
  let retry = register false in
  check "Chat sign-in reuses the saved account and asks for missing consent"
    (C.str "client" retry = "client" && C.str "subject" retry = subject
     && J.decodeBoolean (C.field "reconsent" retry) = Some true);
  let granted, cancel = login () in
  check "Chat sign-in stops requesting consent after approval"
    (C.str "client" granted = "client" &&
     Js.Dict.get (Option.get (J.decodeObject granted)) "reconsent" = None);
  cancel ();
  Platform.local_storage_remove "chats.host";
  Platform.local_storage_remove C.registration

let test_chat_drafts mixed =
  let sample text = text ^ mixed in
  let padded n c = String.make (n - Chats_client.size mixed) c ^ mixed in
  let file : Chats_client.file =
    {filename=sample "log" ^ ".txt"; mime="text/plain"; data=""; size=600 * 1024} in
  let prompt_text = sample Unicode_samples.han_grin in
  let prompt = [{Chats_graph.role=User; text=prompt_text}] in
  let module D = Chats_draft in
  let module P = Chats_picker in
  let old = prompt_text ^ "[ suffix" in
  check "chat references preserve text after the cursor in a Unicode draft"
    (P.mention ~before:old Closed (prompt_text ^ "[[" ^ sample "notes" ^ " suffix")
     = Some (Mention {prefix=prompt_text;suffix=" suffix"}, sample "notes"));
  check "chat reference search ignores brackets after the edit"
    (List.for_all (fun suffix ->
       let prefix = sample "Compare " in
       let input fragment = prefix ^ fragment ^ suffix in
       let step before mode text = P.mention ~before:(input before) mode (input text) in
       let next mode before text = match step before mode text with
         | Some (updated, _) -> updated | None -> P.Closed in
       let one = next P.Closed "" "[" in
       let two = next one "[" "[[" in
       match step "[[" two (sample "[[page") with
       | Some (Mention m, query) -> query = sample "page" && m.prefix ^ m.suffix = prefix ^ suffix
       | _ -> false) [" with [figure]"; "[figure]"; Unicode_samples.han_grin ^ " [[other]]"]);
  check "only an open double bracket starts a chat reference"
    (List.for_all (fun s -> P.mention ~before:"" Closed s = None)
       [sample "@page"; sample "name@example.com"; sample "[one"; sample "[[closed" ^ "]]"; sample "[[first\nsecond"]);
  let paste_prefix = padded (32 * 1024 - 7) 'x' in
  check "chat paste threshold uses UTF-8 bytes including multibyte characters"
    (D.pasted (paste_prefix ^ "123456") = None &&
     Option.map (fun (f:Ui_services.file) -> f.file_size)
       (D.pasted (paste_prefix ^ Unicode_samples.han_grin)) = Some 32768.);
  let m : Chats_client.model =
    {provider=Ollama; slug="text"; name=sample "Text"; pdf=false; vision=false; window=4096} in
  let photo = {file with mime="image/jpeg"} in
  let note = D.citation None (sample "Page") (sample "Context") in
  let first = {D.text=" " ^ sample "Original" ^ " "; files=[photo]; notes=[note]} in
  let update = {D.text=sample "Detail"; files=[photo]; notes=[note]} in
  let combined = D.steer first update in
  let vision = {m with vision=true} in
  check "steering retains both sets of files and avoids duplicate references"
    (combined.text = sample "Original" ^ "\n\n" ^ sample "Detail" && combined.files = [photo;photo] && combined.notes = [note]);
  check "steering checks file and text budgets across both prompts"
    (D.validate vision (D.steer first {update with files=List.init 8 (fun _ -> photo)}) = Error "chats/file-large"
     && D.validate vision (D.steer first {update with files=[{photo with size=10 * 1024 * 1024}]}) = Error "chats/file-large"
     && D.validate vision {combined with text=padded Chats_client.text_limit 'a'} = Error "chats/text-large");
  check "model capabilities block incompatible attachments without losing the draft"
    (D.validate m {D.empty with text=sample "Question"; files=[photo]} = Error "chats/unsupported"
     && D.supports {m with vision=true} photo
     && not (D.supports {m with vision=true} {file with mime="application/pdf"}));
  let messages = prompt @ [{Chats_graph.role=Assistant; text=sample "reply"};{role=User; text=sample "More"}] in
  check "chat recall skips assistant messages"
    (D.recall messages 0 = Some (sample "More") && D.recall messages 1 = Some prompt_text &&
     D.recall messages 2 = None);
  check "Chats counts UTF-8 text against the prompt budget separately from images"
    (not (Chats_client.text_fits prompt [file])
     && Chats_client.text_fits prompt [{file with size=400 * 1024}]
     && Chats_client.text_fits prompt [{file with mime="image/png"}]
     && not (Chats_client.text_fits (prompt @ [{Chats_graph.role=User; text=padded (512 * 1024 - 6) 'x'}]) []));
  let module Context = Chats_context in
  let ctx = Context.create () in
  let large : Chats_graph.message list = [{role=User; text=padded (500 * 1024) 'x'}] in
  let history = List.concat (List.init 2 (fun _ ->
    [{Chats_graph.role=User; text=sample "Q"}; {role=Assistant; text=padded 15000 'y'}])) in
  let plan model history = Context.prepare ctx ~model ~history ~grant:None ~files:[] large in
  check "a small model rejects oversized current input before interrupting a turn"
    (plan m [] = Error "chats/large");
  check "two images can reach a small vision model even with an uncertain image cost"
    (Result.is_ok (Context.prepare ctx ~model:vision ~history:[] ~grant:None ~files:[photo;photo] prompt));
  let cloud = {m with provider=ChatGPT; window=128000} in
  check "a cloud estimate cannot veto a valid provider count"
    (Result.is_ok (Context.prepare ctx ~model:cloud ~history:[] ~grant:None
      ~files:[{file with size=380 * 1024}] prompt));
  check "a large cloud turn can first compact history to meet the byte limit"
    (Result.is_ok (plan cloud history));
  check "provider counting cannot bypass the current turn's byte limit"
    (Context.prepare ctx ~model:cloud ~history:[] ~grant:None ~files:[file] large = Error "chats/large");
  let big = {m with window=200000} in
  check "old history can be compacted to fit the transport budget"
    (not (Chats_client.text_fits (history @ large) []) && Result.is_ok (plan big history));
  Context.measure ctx 300 600;
  check "measured usage calibrates this model's UTF-8 estimate"
    (Context.tokens ctx 300 = 200);
  Context.bind ctx m;
  check "changing models resets usage estimates" (Context.tokens ctx 300 = 100);
  let transcript = String.concat "" (List.init 30 (fun _ -> sample Unicode_samples.han_grin_nfd)) in
  let chunks = Context.batches 32 [{Chats_graph.role=Assistant; text=transcript}] in
  let label = "\nAssistant: " in
  let body s = String.sub s (String.length label) (String.length s - String.length label) in
  check "oversize transcript chunks preserve Unicode scalars and speaker labels"
    (List.length chunks > 1 &&
     List.for_all (fun s -> String.starts_with ~prefix:label s && Chats_client.size s <= 32) chunks &&
     String.concat "" (List.map body chunks) = transcript);
  check "Chat history preserves Unicode text and provider separators"
    (Chats_graph.strip (Chats_graph.prefix "Claude") (sample ({js|Claude · |js} ^ Unicode_samples.han_grin)) = Some (sample Unicode_samples.han_grin));
  check "Chat drafts trim Unicode spaces without changing emoji"
    (Ui_unicode.trim_js_whitespace ({js|　|js} ^ sample Unicode_samples.woman_technologist ^ {js| |js}) = sample Unicode_samples.woman_technologist);
  check "Truncating a chat label keeps graphemes intact"
    (Ui_unicode.truncate_utf16 ~preserve_graphemes:true (sample Unicode_samples.chat_truncate) (Ui_unicode.utf16_budget 3) = "a")

let () = Plugin_test.run (fun ~finish ->
  List.iter (fun suffix ->
    test_chat_references suffix;
    test_chat_registration ("user" ^ suffix);
    test_chat_drafts suffix) [""; Unicode_samples.plugin_mixed];
  finish ())
