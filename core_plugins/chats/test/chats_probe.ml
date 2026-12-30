open Probe_support
open Fixture

let chat_context_probe suffix =
  let sample text = text ^ suffix in
  let id = "040c13cc-2240-425b-8c71-f204940812ff" in
  let page = "[[" ^ id ^ "]]" in
  let prefix = String.make 8192 'x' ^ suffix ^ " `" ^ page ^ "` " in
  let lookup key = if key = id then Some (sample "Tasks") else None in
  check "native Chats resolves late references outside inline code"
    (Chats_graph.display ~lookup (prefix ^ page) = prefix ^ "[[" ^ sample "Tasks" ^ "]]");
  let module C = Chats_client in
  let module G = Chats_graph in
  let module P = Chats_context in
  let model : C.model = {provider=Anthropic; slug="tiny"; name=sample "Tiny"; window=4096; vision=false; pdf=false} in
  let contains s part = List.exists (String.starts_with ~prefix:part) (String.split_on_char '\n' s) in
  let calls = ref [] and events = ref [] in
  let worker : C.worker = {provider=Anthropic; pending=None; write=Option.iter (fun cmd ->
    calls := cmd :: !calls)} in
  Hashtbl.add C.workers Anthropic worker;
  let call () = List.hd !calls in
  let request () = Option.get worker.pending in
  let input () = C.field "input" (call ()) |> Js.Json.decodeArray |> Option.get |> Array.to_list
      |> List.map (C.str "content") in
  let reply id text =
    C.handle worker (Some (C.obj ["id", C.number id; "type", Js.Json.string "complete";
                                  "text", Js.Json.string text])) in
  let complete text = reply (request ()).id text in
  let t = P.create () in
  P.bind t model;
  let padded n c = String.make (n - String.length suffix) c ^ suffix in
  let pair i =
    let body prefix = prefix ^ string_of_int i ^ " " ^ padded 312 'x' in
    [{G.role=User; text=body "question"}; {G.role=Assistant; text=body "answer"}] in
  let history = List.init 10 pair |> List.concat in
  let send history =
    let run = Result.get_ok (P.prepare t ~model ~history ~grant:None ~files:[]
      [{G.role=User; text=sample "Live instructions"}]) in
    run (fun event -> events := event :: !events) in
  P.prefetch t model history;
  let first = request () in
  check "background compaction is tool-free and stays off the transcript"
    (first.background && Js.Json.decodeArray (C.field "tools" (call ())) = Some [||] &&
     Js.Json.decodeArray (C.field "files" (call ())) = Some [||] && !events = []);
  let cancel = send history in
  check "a foreground request preempts background work"
    ((request ()).id <> first.id && C.str "type" (List.nth !calls 1) = "cancel" &&
     List.length (input ()) = 21);
  reply first.id (sample "Stale");
  check "late summary cannot replace a live request" (t.covered = 0 && !events = []);
  cancel ();
  P.prefetch t model history;
  complete (sample "Original decisions");
  let covered = t.covered in
  check "summary replaces complete old pairs only" (covered > 0 && covered mod 2 = 0 &&
    List.drop 1 (P.project t history) = List.drop covered history && List.length history = 20);
  let more = history @ List.concat (List.init 12 (fun i -> pair (i+10))) in
  let cancel = send more in
  let prompt = List.hd (input ()) in
  check "incremental summary uses the previous summary and excludes live input"
    (contains prompt (sample "Original decisions") && not (contains prompt "question0 ") &&
     not (contains prompt (sample "Live instructions")) && !events = []);
  complete (sample "Updated decisions");
  if t.covered = covered then complete (sample "Updated decisions");
  check "only the actual request sees the summary, recent messages and current prompt"
    (t.covered > covered && List.hd (List.rev (input ())) = (sample "Live instructions") &&
     contains (List.hd (input ())) (sample "Updated decisions") &&
     List.nth (List.rev (input ())) 1 = (List.hd (List.rev more)).text && !events = []);
  cancel ();
  P.bind t {model with slug="other"};
  check "a model change drops the old summary" (P.project t history = history);
  let cancel = send more in
  let reject reason =
    C.handle worker (Some (C.obj ["id",C.number (request ()).id; "type", Js.Json.string "error";
                                   "reason",Js.Json.string reason])) in
  reject "network";
  check "a failed blocking summary never advances history"
    (t.covered = 0 && worker.pending = None && !events = [C.Error "network"]);
  cancel ();
  events := [];
  let run = Result.get_ok (P.prepare t ~model ~history ~grant:None ~files:[]
    [{G.role=User; text=sample "New prompt"}]) in
  let cancel = run (fun event -> events := event :: !events) in
  check "large cloud turns request a token count before inference"
    (Js.Json.decodeNumber (C.field "countLimit" (call ())) = Some (float (P.budget model)));
  reject "context-overflow";
  check "token overflow triggers compaction before retrying" (contains (List.hd (input ())) "User: question0");
  complete (sample "Summary");
  check "the retry is counted even if the estimate has fallen below the threshold"
    (Js.Json.decodeNumber (C.field "countLimit" (call ())) = Some (float (P.budget model)));
  reject "context-overflow";
  check "repeated provider overflow stops without replaying the turn"
    (worker.pending = None && !events = [C.Error "large"]);
  cancel ();
  P.reset t;
  P.bind t model;
  let long_pair = [{G.role=User; text=sample "Old"}; {role=Assistant; text=padded 6400 'a'}] in
  P.prefetch t model long_pair;
  complete (padded 750 's');
  let covered = t.covered in
  let follow_up = padded 8184 'x' in
  let prepared = P.prepare t ~model ~history:long_pair ~grant:None ~files:[]
    [{G.role=User; text=follow_up}] in
  check "a fully summarized thread can shrink its cached summary" (covered = 2 && Result.is_ok prepared);
  let cancel = Result.get_ok prepared (fun event -> events := event :: !events) in
  check "a shorter summary uses only the previous summary"
    (contains (List.hd (input ())) (padded 750 's') &&
     not (contains (List.hd (input ())) "User: Old"));
  complete (sample "Shorter");
  check "shortening preserves coverage and sends the current question"
    (t.covered = covered && contains (List.hd (input ())) (sample "Shorter") && List.nth (input ()) 1 = follow_up);
  cancel ();
  P.reset t;
  let draft = padded 9200 'x' in
  let run = Result.get_ok (P.prepare t ~model ~history:[] ~grant:None ~files:[]
    [{G.role=User; text=draft}]) in
  let cancel = run (fun event -> events := event :: !events) in
  check "an estimated overflow reaches provider counting with the original draft"
    (input () = [draft] && Js.Json.decodeNumber (C.field "countLimit" (call ())) = Some (float (P.budget model)));
  reject "context-overflow";
  check "an oversized current question cannot trigger an empty summary" (worker.pending = None);
  cancel ();
  P.reset t;
  Hashtbl.remove C.workers Anthropic

let chat_save_probe suffix =
  let sample text = text ^ suffix in
  let open Lui_protocol in
  let turn = Chats_graph.turn None (sample "Follow up") (sample "Saved reply") in
  let saved : Chats_pane.conversation_state =
    { (Chats_pane.empty_conversation ()) with
      outgoing=Some {Chats_draft.empty with text=turn.question};
      save=Some (turn, Js.Promise.reject (Failure (sample "write failed"))) } in
  let refresh = Runtime.hooks.refresh_after_ops and models = !Chats_client.models in
  let flush = !Runtime.app_flush and source = !Runtime.model_source in
  let gate, release, _ = Ui_task.pending () and committed = ref false in
  let mount () =
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let app = Lui_app.create_with_extensions backend (Lui_extension.registry ()) !model
      (fun m () -> m) (fun _ ms _ ->
        Runtime.model_source := Some ms;
        Lui_elements.scoped (fun ctx ->
          Dialogs_state.ensure ctx;
          Chats_pane.view ~frame:(fun _ body -> body) 42 ())) in
    Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
    ignore (Lui_app.start app);
    Runtime.flush_now ();
    app, store in
  let fixture = {Chats_client.slug="fixture"; name=sample "Fixture"; provider=ChatGPT; vision=true; pdf=true; window=128000} in
  saved.model <- Some fixture;
  Chats_client.models := [fixture];
  Hashtbl.add Chats_pane.conversations (repo,42) saved;
  Runtime.hooks.refresh_after_ops <- (fun () -> committed := true; gate);
  let app, store = mount () in
  Chats_client.models := [];
  Chats_client.notify ();
  Runtime.flush_now ();
  check "a disconnected provider cannot hide local save recovery"
    (Option.is_some (Lui_store.find_identifier store "chats-42-retry") &&
     Option.is_some (Lui_store.find_identifier store "chats-42-discard"));
  let retry = Option.get (Lui_store.find_identifier store "chats-42-retry") in
  ignore (Lui_app.dispatch_event app (Press retry));
  Runtime.flush_now ();
  spin (fun () -> !committed);
  ignore (Lui_app.dispose app);
  let next, store = mount () in
  release ();
  Host.drain ();
  Runtime.flush_now ();
  check "remounted chat settles the committed turn"
    (Lui_store.find_identifier store "chats-42-retry" = None &&
     Option.is_some (Lui_store.find_identifier store "chats-42-copy"));
  ignore (Lui_app.dispose next);
  check "next prompt uses the committed thread"
    (saved.thread = Some turn.thread && saved.messages = promise (Chats_graph.messages repo turn.thread));
  let module C = Chats_client in
  let sent = ref [] and cancelled = ref [] in
  let worker : C.worker = { provider=ChatGPT; write=(fun command -> Option.iter (fun data ->
    match C.str "type" data with
    | "ask" -> sent := data :: !sent
    | "cancel" -> cancelled := C.field "id" data :: !cancelled
    | _ -> ()) command); pending=None } in
  Hashtbl.add C.workers ChatGPT worker;
  let writes = ref 0 in
  Runtime.hooks.refresh_after_ops <- (fun () -> incr writes; Ui_task.resolve ());
  C.models := [fixture];
  saved.model <- Some fixture;
  saved.editor <- {Chats_draft.empty with text=sample "Next question"};
  let app, store = mount () in
  let press action =
    let button = Option.get (Lui_store.find_identifier store ("chats-42-" ^ action)) in
    ignore (Lui_app.dispatch_event app (Press button));
    Runtime.flush_now () in
  let draft = Option.get (Lui_store.find_identifier store "chats-42-draft") in
  let type_text text =
    ignore (Lui_app.dispatch_event app (TextChanged (draft, text)));
    Runtime.flush_now () in
  let enter () =
    ignore (Lui_app.dispatch_event app (Submit draft));
    Runtime.flush_now () in
  let value () = Lui_store.string_prop store draft "text" in
  let complete answer =
    let request = Option.get worker.pending in
    C.handle worker (Some (C.obj ["id", C.number request.id; "type", Js.Json.string "complete";
                                  "text", Js.Json.string answer]));
    Runtime.flush_now () in
  let previous = saved.messages in
  let read () = promise (Chats_graph.messages repo turn.thread) in
  let emit event =
    (Option.get worker.pending).receive event;
    Runtime.flush_now () in
  press "send";
  emit (C.Delta (sample "Streaming"));
  let visible = ref false in
  Lui_store.iter_preorder store (fun id ->
    if Lui_store.string_prop store id "text" = Some (sample "Streaming") then visible := true);
  check "the first delta renders before completion" !visible;
  check "preview does not write message blocks" (read () = previous && !writes = 0);
  press "stop";
  check "cancel discards streamed output" (read () = previous && !writes = 0);
  check "stopping returns the interrupted question" (value () = Some (sample "Next question"));
  enter ();
  emit (C.Delta (sample "First "));
  emit (C.Delta (sample "second"));
  check "multiple deltas stay in memory" (read () = previous && !writes = 0);
  let original = C.field "id" (List.hd !sent) in
  type_text (sample "Follow up");
  enter ();
  let prompt () =
    let input = C.field "input" (List.hd !sent) |> Js.Json.decodeArray |> Option.get in
    C.str "content" input.(Array.length input - 1) in
  check "Enter cancels and immediately resends the combined question"
    (List.hd !cancelled = original && List.length !sent = 3 &&
     prompt () = sample "Next question" ^ "\n\n" ^ sample "Follow up" && value () = Some "" && !writes = 0);
  C.handle worker (Some (C.obj ["id",original; "type",Js.Json.string "complete";
                                "text",Js.Json.string (sample "Late reply")]));
  check "completion from a cancelled request is ignored"
    (worker.pending <> None && read () = previous && !writes = 0);
  type_text (sample "One more detail");
  press "steer";
  let question = String.concat "\n\n" (List.map sample ["Next question"; "Follow up"; "One more detail"]) in
  check "Steer immediately replaces the active request again"
    (List.length !sent = 4 && List.length !cancelled = 3 && prompt () = question);
  type_text (sample "Another draft");
  let write_gate, release_write, _ = Ui_task.pending () in
  Runtime.hooks.refresh_after_ops <- (fun () -> incr writes; write_gate);
  complete (sample "Final answer");
  spin (fun () -> !writes > 0);
  check "only the combined question and final answer are committed once"
    (read () = previous @ [{Chats_graph.role=User; text=question};
                           {Chats_graph.role=Assistant; text=sample "Final answer"}] && !writes = 1);
  enter ();
  check "saving cannot interrupt the graph write or schedule a follow-up"
    (worker.pending = None && value () = Some (sample "Another draft") && List.length !sent = 4);
  release_write ();
  spin (fun () -> Option.is_some (Lui_store.find_identifier store "chats-42-send"));
  Runtime.flush_now ();
  check "saving preserves the new draft without sending it"
    (value () = Some (sample "Another draft") && worker.pending = None && List.length !sent = 4);
  enter ();
  type_text (sample "Keep this draft");
  press "stop";
  check "stopping preserves both drafts"
    (value () = Some (sample "Keep this draft") && worker.pending = None &&
     Option.is_some (Lui_store.find_identifier store "chats-42-edit-held-0"));
  press "edit-held-0";
  check "the interrupted question can be restored" (value () = Some (sample "Another draft"));
  ignore (Lui_app.dispose app);
  Hashtbl.remove C.workers ChatGPT;
  C.models := [];
  saved.model <- None;
  let second, store = mount () in
  C.models := [fixture];
  C.notify ();
  Runtime.flush_now ();
  let signin = Option.get (Lui_store.find_identifier store "chats-42-signin") in
  let commands = ref [] in
  Hashtbl.add C.workers ChatGPT {worker with write=(fun v -> commands := v :: !commands); pending=None};
  ignore (Lui_app.dispatch_event second (Press signin));
  Runtime.flush_now ();
  check "a second pane can use an existing connection without a second login"
    (!commands = [] && Option.is_some (Lui_store.find_identifier store "chats-42-draft"));
  let file = Filename.temp_file ~temp_dir:(Sys.getenv "HOME") (sample "clipboard") ".md" in
  Out_channel.with_open_bin file (fun out -> output_string out (sample "Trip notes"));
  let opened = ref false in
  let open_file path = opened := true; Some (open_in_bin path) in
  Chats_host.confirm_paths 42 ~open_file [file];
  Runtime.flush_now ();
  check "pasted paths wait for confirmation" (not !opened);
  Dialogs_state.close_confirm ();
  Runtime.flush_now ();
  check "dismissed clipboard paths stay unread" (not !opened);
  Chats_host.confirm_paths 42 ~open_file [file];
  Runtime.flush_now ();
  Dialogs_state.confirm ();
  Host.drain ();
  Runtime.flush_now ();
  check "confirmed clipboard paths attach once" (!opened &&
    Option.is_some (Lui_store.find_identifier store "chats-42-remove-0"));
  Sys.remove file;
  ignore (Lui_app.dispose second);
  Hashtbl.remove C.workers ChatGPT;
  Hashtbl.remove Chats_pane.conversations (repo,42);
  Runtime.hooks.refresh_after_ops <- refresh;
  Runtime.app_flush := flush;
  Runtime.model_source := source;
  Chats_client.models := models

let chat_preview_probe suffix =
  let sample text = text ^ suffix in
  let module D = Chats_draft in
  let prefix = String.make (32 * 1024 - 7 - Chats_client.size suffix) 'x' ^ suffix in
  check "short text pastes inline and 32 KiB becomes a UTF-8 attachment"
    (D.pasted (prefix ^ "123456") = None &&
     Option.map (fun (f:Ui_services.file) -> f.file_size)
       (D.pasted (prefix ^ Unicode_samples.han_grin)) = Some 32768.);
  let left = sample {js|中|js} and right = sample {js|😀|js} in
  check "native chat brackets preserve Unicode on both sides"
    (Chats_picker.mention ~before:(left ^ "[" ^ right) Closed (left ^ "[[" ^ sample "page" ^ right)
     = Some (Mention {prefix=left; suffix=right}, sample "page"));
  check "Chat history preserves Unicode text and provider separators"
    (Chats_graph.strip (Chats_graph.prefix "Claude") (sample ({js|Claude · |js} ^ Unicode_samples.han_grin)) = Some (sample Unicode_samples.han_grin));
  check "Chat drafts trim Unicode spaces without changing emoji"
    (Ui_unicode.trim_js_whitespace ({js|　|js} ^ sample Unicode_samples.woman_technologist ^ {js| |js}) = sample Unicode_samples.woman_technologist);
  check "Truncating a chat label keeps graphemes intact"
    (Ui_unicode.truncate_utf16 ~preserve_graphemes:true (sample Unicode_samples.chat_truncate) (Ui_unicode.utf16_budget 3) = "a");
  let module S = Chats_stream in
  let stream = S.create () in
  check "publish the first text delta immediately" (S.append stream (sample "Hello"));
  ignore (S.snapshot stream);
  check "coalesce a burst of short deltas" (not (S.append stream (sample " world")));
  check "the next preview includes every delta" (S.snapshot stream = [sample "Hello" ^ sample " world"]);
  S.reset stream;
  let previous = ref [] and parsed = ref 0 in
  let publish () =
    let chunks = S.snapshot stream in
    List.iteri (fun i text ->
      if List.nth_opt !previous i <> Some text then parsed := !parsed + String.length text) chunks;
    previous := chunks in
  let delta = String.make 62 'a' ^ suffix ^ "\n\n" in
  for _ = 1 to 2048 do if S.append stream delta then publish () done;
  publish ();
  let answer = String.concat "" (List.init 2048 (fun _ -> delta)) in
  check "stream preserves all Markdown" (String.concat "" !previous = answer);
  check "stable paragraphs are not reparsed" (!parsed < 24 * String.length answer);
  S.reset stream;
  let fence = "```ocaml\n" ^ String.make 3000 'x' ^ suffix ^ "\n\nlet x = 1" in
  ignore (S.append stream fence);
  check "unfinished code fence stays together" (S.snapshot stream = [fence]);
  S.reset stream;
  check "stream reset removes all preview chunks" (S.snapshot stream = []);
  let turn = Chats_graph.turn None (sample "Question") (sample "Completed **answer**") in
  let interrupted =
    try promise (Chats_graph.save repo ~current:(fun () -> false) turn); false
    with Failure message -> message = "Chat pane closed" in
  check "unmount interrupts the save before commit" interrupted;
  for _ = 1 to 2 do promise (Chats_graph.save repo ~current:(fun () -> true) turn) done;
  check "replaying a recovered save writes one pair of message blocks"
    (promise (Chats_graph.messages repo turn.thread) =
       [{Chats_graph.role=User; text=turn.question}; {Chats_graph.role=Assistant; text=turn.answer}]);
  List.iter (fun question ->
    let item = Chats_graph.turn None question (sample "Reply") in
    promise (Chats_graph.save repo ~current:(fun () -> true) item)) [sample "second"; sample "third"; sample "fourth"];
  check "new chat threads precede older threads"
    (promise (Chats_graph.history repo) |> List.take 3
     |> List.map (fun (t : Chats_graph.thread) -> t.title) = [sample "fourth"; sample "third"; sample "second"])

let () =
  ignore (start_graph ());
  List.iter (fun suffix ->
    chat_preview_probe suffix;
    chat_context_probe suffix;
    chat_save_probe suffix)
    [""; Unicode_samples.plugin_mixed]
