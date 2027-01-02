open Test_support

let () = ignore Cli_parity_test_cases.touch
let tree_pipe = decode_uri_component "%E2%94%82"
let tree_corner = decode_uri_component "%E2%94%94%E2%94%80%E2%94%80"
let tree_middle = decode_uri_component "%E2%94%9C%E2%94%80%E2%94%80"

let unicode_text codepoints =
  Vec.string_concat ""
    (Vec.map Js.String.fromCodePoint (Vec.of_array codepoints))

let bot_key =
  Bot_session.{ graph = "test-graph"; bot_page = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    root = "11111111-1111-4111-8111-111111111111" }

let bot_input revision outline_edn =
  Bot_session.{ origin = Journal; revision; outline_edn; human_blocks = [bot_key.root];
    legacy_digest = Digest.to_hex (Digest.string outline_edn) }

let scheduled_bot_input revision outline_edn =
  let task = "55555555-5555-4555-8555-555555555555" in
  let open Bot_session in
  let origin = Scheduled { task; scheduled_ms = 1797300000000L; journal_day = 20261215 } in
  { (bot_input revision outline_edn) with origin; human_blocks = [ task ] }

let bot_thread = "22222222-2222-4222-8222-222222222222"

let bot_result =
  Bot_session.{ reply = None; memory = []; memory_revision = "memory";
    response_id = "33333333-3333-4333-8333-333333333333";
    memory_id = "44444444-4444-4444-8444-444444444444" }

let () =
  with_unicode test "Journal bot checkpoints missing startup sessions and runs only new input"
    (fun suffix ->
      let open Bot_session_manager in
      let original = bot_input 1L ("original" ^ suffix) in
      let startup = [ { root = bot_key.root; input = original } ] in
      let manager =
        initial { graph = bot_key.graph; bot_page = bot_key.bot_page; startup }
        |> Result.get_ok
      in
      let scanned = step manager (Journal_observed { sequence = 1; roots = startup }) in
      let session =
        match scanned.effects with
        | [ Open_session session ] -> session
        | _ -> failwith "Expected to look for the startup block's checkpoint"
      in
      let opened = step scanned.next (Session_opened { session; result = New }) in
      let checkpoint =
        match opened.effects with
        | [ Dispatch { checkpoint; effects = []; _ } ] -> checkpoint
        | _ -> failwith "Missing startup checkpoint should be saved without executing"
      in
      let follow_up_id = "55555555-5555-4555-8555-555555555555" in
      let follow_up =
        { (bot_input 2L ("original" ^ suffix ^ " with follow-up")) with
          human_blocks = [ bot_key.root; follow_up_id ] }
      in
      let new_root = "66666666-6666-4666-8666-666666666666" in
      let new_input = { (bot_input 2L ("new request" ^ suffix)) with human_blocks = [ new_root ] } in
      let roots = [ { root = bot_key.root; input = follow_up };
                    { root = new_root; input = new_input } ] in
      let reopened_scan = step manager (Journal_observed { sequence = 1; roots }) in
      let open_session s result =
        step reopened_scan.next (Session_opened { session = s; result })
      in
      let expect_start s result expected_input acknowledged =
        match (open_session s result).effects with
        | [ Dispatch { effects = [ Bot_session.Start { thread = None; input; _ };
                                 Bot_session.Acknowledge [ id ] ]; _ } ]
          when input = expected_input && id = acknowledged -> ()
        | _ -> fail_test "Expected one turn and a reaction only for the new block"
      in
      match reopened_scan.effects with
      | [ Open_session existing; Open_session added ] ->
          expect_start existing (Restored { snapshot = checkpoint; outcomes = [] })
            follow_up follow_up_id;
          expect_start added New new_input new_root
      | _ -> fail_test "Expected to open both Journal sessions");

  with_unicode test "Journal bot resumes edits after restarting without replaying a published turn"
    (fun suffix ->
      let directory = temp_dir "logseq-cli-bot-restart-" in
      Fun.protect ~finally:(fun () -> remove_tree directory) (fun () ->
          let store = Bot_store.{ directory } in
          let open Bot_session in
          let state = initial (empty bot_key) |> Result.get_ok in
          let started = step state (Observed (bot_input 1L ("original" ^ suffix))) in
          match started.effects with
          | Start { run; _ } :: _ ->
              let running = (step started.next (Thread_bound (run, bot_thread))).next in
              let ready = (step running (Finished { run; applied = 1L; result = bot_result })).next in
              let published = (step ready (Publication_finished (run, Committed 2L))).next in
              Bot_store.save store bot_key (snapshot published);
              let restored = Bot_store.load store bot_key |> Option.get |> initial |> Result.get_ok in
              (match ((step restored (Observed (bot_input 3L ("original" ^ suffix)))).effects,
                      (step restored (Observed (bot_input 4L ("edited" ^ suffix)))).effects) with
              | [], [ Start { thread = Some id; _ } ] when id = bot_thread -> ()
              | _ -> fail_test "Expected no replay and one resumed turn for the edit")
          | _ -> fail_test "Expected a new turn"));

  with_unicode test "Scheduled Bot publication survives restart and only human tasks resume its thread"
    (fun suffix ->
      let open Bot_session in
      let task = "55555555-5555-4555-8555-555555555555" in
      let origin = Scheduled { task; scheduled_ms = 1797300000000L; journal_day = 20261215 } in
      let request = { (bot_input 1L ("daily brief" ^ suffix)) with origin; human_blocks = [ task ] } in
      let started = step (initial (empty bot_key) |> Result.get_ok) (Observed request) in
      let run = match started.effects with
        | Start { run; _ } :: _ -> run
        | _ -> failwith "Expected the due task to start"
      in
      let running = (step started.next (Thread_bound (run, bot_thread))).next in
      let ready = step running (Finished { run; applied = 1L; result = bot_result }) in
      let saved = encode (snapshot ready.next) |> decode bot_key ~legacy_inputs:[] |> Result.get_ok in
      (match recovery saved with
      | [], Publish { expected; result; _ } :: _ when expected = request && result.response_id = bot_key.root -> ()
      | _ -> fail_test "Only publication should resume at the original result UUID");
      let restored = initial saved |> Result.get_ok in
      let committed = step restored (Publication_finished (run, Committed 2L)) in
      let output = { (bot_input 3L "brief") with human_blocks = [] } in
      let idle = step committed.next (Observed output) in
      if idle.effects <> [] then fail_test "The Bot's own output triggered work";
      let follow_up = { (bot_input 4L "expand brief") with human_blocks = [ bot_result.memory_id ] } in
      match (step idle.next (Observed follow_up)).effects with
      | Start { thread = Some id; _ } :: _ when id = bot_thread -> ()
      | _ -> fail_test "Expected the human follow-up to resume the same thread");

  with_unicode test "Bot scheduling requests reject invalid recurrence and survive publication recovery"
    (fun suffix ->
      let open Bot_session in
      let response frequency =
        Printf.sprintf
          {|{"revision":"1","conclusion":"Scheduled","details":[],"tasks":[],"memory":[],
             "schedule":{"title":"Check builds%s","scheduled_ms":1797300000000,
             "repeat":{"type":"++","unit":"hour","frequency":%d}}}|} suffix frequency
        |> Bot_agent_support.decode_response
      in
      (match response 0 with
      | exception Invalid_argument _ -> ()
      | _ -> fail_test "Expected a nonpositive repeat interval to be rejected");
      let applied, reply, _ = response 2 in
      let started = step (initial (empty bot_key) |> Result.get_ok) (Observed (bot_input 1L "schedule")) in
      let run = match started.effects with
        | Start { run; _ } :: _ -> run
        | _ -> failwith "Expected a new request"
      in
      let running = (step started.next (Thread_bound (run, bot_thread))).next in
      let result = { bot_result with reply } in
      let ready = step running (Finished { run; applied; result }) in
      let saved = encode (snapshot ready.next) |> decode bot_key ~legacy_inputs:[] |> Result.get_ok in
      match recovery saved with
      | [], Publish { result = restored; _ } :: _ when restored = result -> ()
      | _ -> fail_test "Expected to recover the entire scheduling request");

  with_unicode test "Bot snapshot rejects persisted input without a schedule key"
    (fun suffix ->
      let open Bot_session in
      let encoded = at_startup bot_key (bot_input 1L ("original" ^ suffix)) |> encode in
      let latest = Edn_util.get encoded "latest" |> Option.get in
      let malformed = Edn_util.assoc "latest" (Edn_util.remove "schedule" latest) encoded in
      match decode bot_key ~legacy_inputs:[] malformed with
      | Error Invalid_snapshot -> ()
      | Ok _ -> fail_test "Expected a missing schedule key to reject the snapshot");

  with_unicode test "Bot snapshot restores explicit nil schedule as Journal"
    (fun suffix ->
      let open Bot_session in
      let encoded = at_startup bot_key (bot_input 1L ("original" ^ suffix)) |> encode in
      let latest = Edn_util.get encoded "latest" |> Option.get in
      (match Edn_util.get latest "schedule" with
      | Some value when Edn_util.is_null value -> ()
      | _ -> fail_test "Expected Journal input to encode an explicit nil schedule");
      match decode bot_key ~legacy_inputs:[] encoded with
      | Ok decoded ->
          let latest = Edn_util.get (encode decoded) "latest" |> Option.get in
          (match Edn_util.get latest "schedule" with
          | Some value when Edn_util.is_null value -> ()
          | _ -> fail_test "Expected explicit nil schedule to restore Journal")
      | Error _ -> fail_test "Expected explicit nil schedule to restore");

  with_unicode test "Bot snapshot roundtrips a valid scheduled input"
    (fun suffix ->
      let open Bot_session in
      let input = scheduled_bot_input 1L ("daily brief" ^ suffix) in
      let encoded = at_startup bot_key input |> encode in
      match decode bot_key ~legacy_inputs:[] encoded with
      | Ok decoded ->
          let latest = Edn_util.get (encode decoded) "latest" |> Option.get in
          let schedule = Edn_util.get latest "schedule" |> Option.get in
          if Edn_util.is_null schedule
             || Edn_util.get_string schedule "task" <> Some "55555555-5555-4555-8555-555555555555"
             || Edn_util.get_int64 schedule "scheduled-ms" <> Some 1797300000000L
             || Edn_util.get_int schedule "journal-day" <> Some 20261215
          then fail_test "Expected the scheduled input to roundtrip"
      | Error _ -> fail_test "Expected the scheduled snapshot to decode");

  with_unicode test "Scheduled Bot retries the same due input after failure"
    (fun suffix ->
      let open Bot_session in
      let request = scheduled_bot_input 1L ("daily brief" ^ suffix) in
      let started = step (initial (empty bot_key) |> Result.get_ok) (Observed request) in
      let run = match started.effects with
        | Start { run; _ } :: _ -> run
        | _ -> failwith "Expected the due task to start"
      in
      let running = (step started.next (Thread_bound (run, bot_thread))).next in
      let failed = step running (Failed (run, 1L)) in
      if failed.effects <> [] then fail_test "Scheduled failure should not start immediately";
      let due = scheduled_bot_input 2L ("daily brief" ^ suffix) in
      match (step failed.next (Observed due)).effects with
      | Start { input; _ } :: _ when input = due -> ()
      | _ -> fail_test "Expected the same scheduled input to start again after failure");

  with_unicode test "Scheduled Bot keeps a newer revision when a failed run reports an older one"
    (fun suffix ->
      let open Bot_session in
      let request = scheduled_bot_input 1L ("daily brief" ^ suffix) in
      let started = step (initial (empty bot_key) |> Result.get_ok) (Observed request) in
      let run = match started.effects with
        | Start { run; _ } :: _ -> run
        | _ -> failwith "Expected the due task to start"
      in
      let running = (step started.next (Thread_bound (run, bot_thread))).next in
      let updated = scheduled_bot_input 2L ("updated brief" ^ suffix) in
      let steered = step running (Observed updated) in
      (match steered.effects with
      | [ Steer _ ] -> ()
      | _ -> fail_test "Expected the scheduled input edit to steer the active run");
      let failed = step steered.next (Failed (run, 1L)) in
      match failed.effects with
      | [ Start { input; _ } ] when input = updated -> ()
      | _ -> fail_test "Expected the newer scheduled revision to launch after failure");

  with_unicode test "Scheduled Bot retries after restoring a running checkpoint"
    (fun suffix ->
      let open Bot_session in
      let request = scheduled_bot_input 1L ("daily brief" ^ suffix) in
      let started = step (initial (empty bot_key) |> Result.get_ok) (Observed request) in
      let run = match started.effects with
        | Start { run; _ } :: _ -> run
        | _ -> failwith "Expected the due task to start"
      in
      let running = (step started.next (Thread_bound (run, bot_thread))).next in
      let directory = temp_dir "logseq-cli-bot-scheduled-restart-" in
      Fun.protect ~finally:(fun () -> remove_tree directory) (fun () ->
          let store = Bot_store.{ directory } in
          Bot_store.save store bot_key (snapshot running);
          let restored = Bot_store.load store bot_key |> Option.get |> initial |> Result.get_ok in
          let recovery_events, _ = recovery (snapshot restored) in
          (match recovery_events with
          | [ Failed (failed_run, _) ] when failed_run = run -> ()
          | _ -> fail_test "Expected recovery to fail the interrupted run without replay");
          let recovered =
            List.fold_left (fun state event -> (step state event).next) restored recovery_events
          in
          let due = scheduled_bot_input 2L ("daily brief" ^ suffix) in
          match (step recovered (Observed due)).effects with
          | Start { input; _ } :: _ when input = due -> ()
          | _ -> fail_test "Expected the restored scheduled input to retry"));

  with_unicode test "Journal Bot still deduplicates identical input after failure"
    (fun suffix ->
      let open Bot_session in
      let request = bot_input 1L ("original" ^ suffix) in
      let started = step (initial (empty bot_key) |> Result.get_ok) (Observed request) in
      let run = match started.effects with
        | Start { run; _ } :: _ -> run
        | _ -> failwith "Expected a new request"
      in
      let running = (step started.next (Thread_bound (run, bot_thread))).next in
      let failed = step running (Failed (run, 1L)) in
      if failed.effects <> [] then fail_test "Journal failure should not start immediately";
      let identical = bot_input 2L ("original" ^ suffix) in
      if (step failed.next (Observed identical)).effects <> [] then
        fail_test "Journal failure should ignore identical input";
      let edited = bot_input 3L ("edited" ^ suffix) in
      match (step failed.next (Observed edited)).effects with
      | Start { input; _ } :: _ when input = edited -> ()
      | _ -> fail_test "Expected edited Journal input to start after failure");

  with_unicode test "Journal bot steers an active run and discards an older result"
    (fun suffix ->
      let open Bot_session in
      let state = initial (empty bot_key) |> Result.get_ok in
      let started = step state (Observed (bot_input 1L ("original" ^ suffix))) in
      match started.effects with
      | Start { run; turn; _ } :: _ ->
          let running = (step started.next (Thread_bound (run, bot_thread))).next in
          let updated = bot_input 2L ("original" ^ suffix ^ " with follow-up") in
          let steered = step running (Observed updated) in
          (match steered.effects with
          | [ Steer { run = active_run; input } ] when active_run = run && input = updated ->
              let finished = step steered.next (Finished { run; applied = 1L; result = bot_result }) in
              (match finished.effects with
              | [ Start { thread = Some id; turn = continued; input; _ } ]
                when id = bot_thread && continued = turn && input = updated -> ()
              | _ -> fail_test "Expected the original turn to continue before publishing")
          | _ -> fail_test "Expected the new input to steer the active run")
      | _ -> fail_test "Expected a new turn")

let () =
  test "json output renders transit quoted uuid as string" (fun () ->
      let uuid = "11111111-1111-4111-8111-111111111111" in
      let value =
        Edn_util.any
          (Melange_edn_melange.tagged "transit/quote" (Edn_util.uuid uuid))
      in
      let output =
        Format_types.to_json
          (Cli_result.ok Output.Mode.Json (Cli_result.Query_result value))
      in
      expect_named_contains "quoted uuid string" output uuid;
      expect_named_not_contains "quoted uuid tag" output "transit/quote";
      expect_named_not_contains "uuid tag object" output "\"tag\"");

  with_unicode test "json error output includes hint" (fun suffix ->
      let err =
        Error.make ~hint:("Run logseq sync start --graph demo" ^ suffix ^ ".")
          Error.Sync_not_started ("sync is not started for this graph" ^ suffix)
      in
      let output =
        Format_types.to_json (Cli_result.error Output.Mode.Json err)
      in
      expect_named_contains "json error code" output
        "\"code\":\"sync-not-started\"";
      expect_named_contains "json error hint" output
        ("\"hint\":\"Run logseq sync start --graph demo" ^ suffix ^ ".\""))

let () =
  test "completion accepts --shell bash" (fun () ->
      let output = run_cli [| "completion"; "--shell"; "bash" |] in
      expect_named_contains "bash completion" output
        "Auto-generated by `logseq completion bash`";
      expect_named_contains "bash completion function" output
        "_logseq_json_names_bash");

  test "skill show ignores structured output mode" (fun () ->
      mkdir_p ".agents/skills/logseq-cli";
      write_file ".agents/skills/logseq-cli/SKILL.md"
        "---\nname: logseq-cli\n---\n\n# Logseq CLI\n";
      let output = run_cli [| "--output"; "json"; "skill"; "show" |] in
      expect_named_contains "skill markdown name" output "name: logseq-cli";
      expect_named_contains "skill markdown title" output "# Logseq CLI";
      expect_named_not_contains "skill markdown status wrapper" output
        "\"status\"";
      expect_named_not_contains "skill markdown data wrapper" output "\"data\"")

let test_sqlite_staging ~interrupt name =
  with_unicode test_promise name (fun suffix ->
      let root = temp_dir "logseq-cli-import-stage-root-" in
      let relative_dir =
        "logseq-cli-import-cwd-" ^ unicode_text [| 0x56fe |] ^ "-"
        ^ Add.generate_uuid ()
      in
      let work_dir = Node.Path.join [| Sys.getcwd (); relative_dir |] in
      let file_name =
        unicode_text [| 0x5bfc; 0x5165; 0x20; 0x1f600 |] ^ ".sqlite"
      in
      let input = Node.Path.join [| relative_dir; file_name |] in
      let absolute_input = Node.Path.join [| work_dir; file_name |] in
      let payload = ("sqlite fixture payload" ^ suffix) in
      let seen_staging_path = ref None in
      let staged_contents = ref None in
      let child = ref None in
      let server =
        invoke_server_with_response (fun res method_ body ->
            if method_ = "thread-api/import-db-file" then (
              let args =
                Transit_melange.Transit.Json.(of_string body |> to_edn)
              in
              match Edn_util.as_seq args with
              | Some args when Vec.length args >= 2 -> (
                  match Edn_util.as_string (Vec.nth args 1) with
                  | Some staging_id ->
                      let path =
                        Node.Path.join
                          [|
                            root;
                            "graphs";
                            "demo";
                            ".sqlite-import-" ^ staging_id;
                            "db.sqlite";
                          |]
                      in
                      seen_staging_path := Some path;
                      staged_contents :=
                        if Node.Fs.existsSync path then (
                          let data = read_file path in
                          write_file path data;
                          Some data)
                        else None
                  | None -> ())
              | _ -> ());
            match method_, !child with
            | "thread-api/import-db-file", Some proc -> child_kill proc "SIGINT"
            | "thread-api/import-db-file", None -> write_transit res 200 "[\"^ \",\"~:ok\",true]"
            | _ -> write_transit res 200 "null")
      in
      with_server server (fun base_url ->
          mkdir_p work_dir;
          write_file absolute_input payload;
          Cli_unix.chmod absolute_input 0o400;
          let env = [| ("HOME", root); ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let args =
            [| "--root-dir"; root; "--graph"; "logseq_db_demo"; "--output"; "json";
               "graph"; "import"; "--type"; "sqlite"; "--input"; input |]
          in
          let* code =
            if interrupt then (
              let proc = spawn_cli_async ~env args in
              child := Some proc;
              Js.Promise.make (fun ~resolve ~reject ->
                  child_on_error proc "error" (fun[@u] exn -> (reject exn [@u]));
                  child_on_close proc "close" (fun[@u] code -> (resolve code [@u]))))
            else
              let* output = run_cli_p ~env args in
              ignore (expect_cli_exit_zero "sqlite file import" output);
              Js.Promise.resolve output.code
          in
          let cleaned = Option.exists (fun path ->
              not (Node.Fs.existsSync (Filename.dirname path))) !seen_staging_path in
          remove_tree root;
          remove_tree work_dir;
          if interrupt then assert_true "interrupted import exit" (code = 130) "expected exit code 130";
          assert_true "staging copy preserved the file bytes"
            (!staged_contents = Some payload) "staging copy missing or corrupt";
          assert_true "private staging directory removed after import" cleaned
            "temporary import directory was retained";
          Js.Promise.resolve pass))

let () =
  test_sqlite_staging ~interrupt:false
    "graph import stages a relative unicode SQLite file under the normalized name";
  test_sqlite_staging ~interrupt:true
    "graph import removes its staged SQLite copy on interrupt"

let () =
  let run_import_case name ~import_type ~reply ~output_mode ~error_message =
    with_unicode test_promise ("graph import worker result: " ^ name) (fun suffix ->
        let root = temp_dir "logseq-cli-import-result-" in
        let input = Node.Path.join [| root; ("seed" ^ suffix) |] in
        write_file input "{:pages-and-blocks []}";
        let imported = ref false in
        let server =
          invoke_server (fun method_ _body ->
              let expected =
                if import_type = "edn" then "thread-api/import-edn"
                else "thread-api/import-db-file"
              in
              if method_ = expected
              then (
                imported := true;
                reply)
              else "null")
        in
        with_server server (fun base_url ->
            let* output =
              run_cli_p
                ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                [|
                  "--root-dir";
                  root;
                  "--graph";
                  "demo";
                  "--output";
                  output_mode;
                  "graph";
                  "import";
                  "--type";
                  import_type;
                  "--input";
                  input;
                |]
            in
            remove_tree root;
            assert_true "worker received import" !imported
              "worker did not receive import";
            (match error_message with
            | Some message ->
                assert_true "rejected import exit" (output.code = 1)
                  (Printf.sprintf "expected exit 1, got %d: %s %s" output.code
                     output.stdout output.stderr);
                expect_named_contains "worker rejection message"
                  (output.stdout ^ output.stderr)
                  message;
                expect_named_not_contains "no false success" output.stdout
                  ("Imported " ^ import_type ^ " from");
                if output_mode = "json" then (
                  ignore (expect_valid_json "import error JSON" output.stdout);
                  expect_named_contains "error status" output.stdout
                    "\"status\":\"error\"";
                  expect_named_contains "validation error code" output.stdout
                    "\"code\":\"graph-validation-failed\"";
                  expect_named_contains "unwrapped original message"
                    output.stdout
                    ("\"message\":" ^ Js.Json.stringify (Js.Json.string message)))
                else if output_mode = "edn" then (
                  expect_named_contains "error status" output.stdout
                    ":status :error";
                  expect_named_contains "validation error code" output.stdout
                    "graph-validation-failed")
            | None ->
                assert_true "successful import exit" (output.code = 0)
                  (Printf.sprintf "expected exit 0, got %d: %s %s" output.code
                     output.stdout output.stderr);
                expect_named_contains "success message" output.stdout
                  ("Imported " ^ import_type));
            Js.Promise.resolve pass))
  in
  Array.iter
    (fun mode ->
      run_import_case
        ("EDN validation rejection in " ^ mode)
        ~import_type:"edn"
        ~reply:
          "[\"^ \",\"~:error\",\"The Imported EDN has 1 validation error(s)\"]"
        ~output_mode:mode
        ~error_message:(Some "The Imported EDN has 1 validation error(s)"))
    [| "human"; "json"; "edn" |];
  run_import_case "unexpected invalid EDN" ~import_type:"edn"
    ~reply:
      "[\"^ \",\"~:error\",\"The Imported EDN is unexpectedly invalid: \
       Expected number or lookup ref\"]"
    ~output_mode:"json"
    ~error_message:
      (Some
         "The Imported EDN is unexpectedly invalid: Expected number or lookup \
          ref");
  run_import_case "structured worker rejection" ~import_type:"edn"
    ~reply:"[\"^ \",\"~:error\",[\"^ \",\"~:invalid-entity\",42]]"
    ~output_mode:"human" ~error_message:(Some "{:invalid-entity 42}");
  Array.iter
    (fun import_type ->
      Array.iter
        (fun tag ->
          let message = "SQLITE_CORRUPT: malformed imported database" in
          run_import_case
            (import_type ^ " " ^ tag ^ " rejection")
            ~import_type
            ~reply:
              ("[\"~#" ^ tag ^ "\",[\"^ \",\"~:message\",\"" ^ message ^ "\""
              ^ (if tag = "error" then
                   ",\"~:data\",[\"^ \",\"~:reason\",\"~:invalid-db\"]"
                 else "")
              ^ "]]")
            ~output_mode:"json" ~error_message:(Some message))
        [| "error"; "js/Error" |])
    [| "edn"; "sqlite" |];
  run_import_case "map containing js/Error preserves message" ~import_type:"edn"
    ~reply:
      "[\"^ \",\"~:error\",[\"~#js/Error\",[\"^ \",\"~:message\",\"Import \
       transaction failed: invalid lookup ref\"]]]"
    ~output_mode:"json"
    ~error_message:(Some "Import transaction failed: invalid lookup ref");
  run_import_case "successful EDN transaction count" ~import_type:"edn"
    ~reply:"[\"^ \",\"~:tx-count\",11]" ~output_mode:"json" ~error_message:None;
  run_import_case "nil error is not a rejection" ~import_type:"edn"
    ~reply:"[\"^ \",\"~:error\",null,\"~:tx-count\",11]" ~output_mode:"edn"
    ~error_message:None;
  run_import_case "successful SQLite nil reply" ~import_type:"sqlite"
    ~reply:"null" ~output_mode:"human" ~error_message:None

let () =
  match
    Js.Dict.get Node.Process.process##env "LOGSEQ_DB_WORKER_NODE_SCRIPT"
  with
  | None -> ()
  | Some worker_script ->
      Array.iter
        (fun import_type ->
          with_unicode test_promise ("graph import survives worker restart: " ^ import_type)
            (fun suffix ->
              let root = temp_dir "logseq-cli-import-restart-" in
              let input = Node.Path.join [| root; "export" |] in
              let env = [| ("LOGSEQ_DB_WORKER_NODE_SCRIPT", worker_script) |] in
              let run graph args =
                run_cli_p ~env
                  (Array.append
                     [|
                       "--root-dir"; root; "--graph"; graph; "--output"; "json";
                     |]
                     args)
              in
              let cleanup () =
                let* _ = run "source" [| "server"; "stop" |] in
                let* _ = run "destination" [| "server"; "stop" |] in
                remove_tree root;
                Js.Promise.resolve ()
              in
              let scenario () =
                let* created = run "source" [| "graph"; "create" |] in
                ignore (expect_cli_exit_zero "create import source" created);
                let* seeded =
                  run "source"
                    [| "upsert"; "page"; "--page"; ("Imported lifecycle page" ^ suffix) |]
                in
                ignore (expect_cli_exit_zero "seed import source" seeded);
                let* exported =
                  run "source"
                    [|
                      "graph"; "export"; "--type"; import_type; "--file"; input;
                    |]
                in
                ignore (expect_cli_exit_zero "export import source" exported);
                let* imported =
                  run "destination"
                    [|
                      "graph"; "import"; "--type"; import_type; "--input"; input;
                    |]
                in
                ignore (expect_cli_exit_zero "import destination" imported);
                let* before = run "destination" [| "list"; "page" |] in
                ignore (expect_cli_exit_zero "read imported graph" before);
                expect_named_contains "imported page before restart"
                  before.stdout ("Imported lifecycle page" ^ suffix);
                let* restarted = run "destination" [| "server"; "restart" |] in
                ignore (expect_cli_exit_zero "restart imported graph" restarted);
                let* after = run "destination" [| "list"; "page" |] in
                ignore (expect_cli_exit_zero "reopen imported graph" after);
                expect_named_contains "imported page after restart" after.stdout
                  ("Imported lifecycle page" ^ suffix);
                Js.Promise.resolve ()
              in
              scenario () |> Js.Promise.then_ cleanup
              |> Js.Promise.catch (fun error ->
                  let* () = cleanup () in
                  fail_promise
                    (Option.value
                       (promise_error_message error)
                       ~default:"import restart scenario failed"))))
        [| "edn"; "sqlite" |]

let write_cli_wrapper path =
  write_file path
    ("require("
    ^ Js.Json.stringify (Js.Json.string (Node.Path.resolve "." entrypoint))
    ^ ");\n")

let spawn_cli_from entrypoint ?(env = [||]) args =
  spawn_sync Node.Process.argv.(0)
    (Array.append [| entrypoint |] args)
    [%obj { encoding = "utf8"; env = clone_env env }]

external spawn_sync_in :
  string ->
  string array ->
  < encoding : string ; env : string Js.Dict.t ; cwd : string > Js.t ->
  spawn_result = "spawnSync"
[@@mel.module "child_process"]

let () =
  with_unicode test "skill show finds SKILL.md packaged beside app.asar" (fun suffix ->
      (* electron-builder extraResources puts the skill in Resources/, the
         desktop CLI runs from Resources/app.asar/js/ *)
      let resources = temp_dir "logseq-cli-skill-resources-" in
      let elsewhere = temp_dir "logseq-cli-skill-cwd-" in
      let cli_path =
        Node.Path.join [| resources; "app.asar"; "js"; "logseq-cli.js" |]
      in
      try
        mkdir_p (Filename.dirname cli_path);
        write_cli_wrapper cli_path;
        let skill_dir =
          Node.Path.join [| resources; ".agents"; "skills"; "logseq-cli" |]
        in
        mkdir_p skill_dir;
        write_file
          (Node.Path.join [| skill_dir; "SKILL.md" |])
          ("---\nname: logseq-cli\n---\n\n# Packaged skill" ^ suffix ^ "\n");
        let result =
          spawn_sync_in Node.Process.argv.(0)
            [| cli_path; "skill"; "show" |]
            [%obj
              {
                encoding = "utf8";
                env = clone_env [| ("HOME", elsewhere) |];
                cwd = elsewhere;
              }]
        in
        remove_tree resources;
        remove_tree elsewhere;
        ignore (expect_exit_zero "skill show beside app.asar" result);
        expect_named_contains "packaged skill" result##stdout
          ("# Packaged skill" ^ suffix)
      with exn ->
        remove_tree resources;
        remove_tree elsewhere;
        fail_test (Printexc.to_string exn))

let with_password_fixture suffix scenario run =
  let root = temp_dir "logseq-cli-password-" in
  let config_path = Node.Path.join [| root; "cli.edn" |] in
  let auth_path = Node.Path.join [| root; "private"; "auth.json" |] in
  let calls_path = Node.Path.join [| root; "calls" |] in
  let preload = Node.Path.join [| root; "fixture.cjs" |] in
  mkdir_p (Filename.dirname auth_path);
  write_file auth_path "existing-auth-file";
  write_file config_path
    (Printf.sprintf
       "{:auth-path %S :oauth-client-id \"fixture-client\" :http-base \
        \"https://sync.invalid\" :login-timeout-ms 1}"
       auth_path);
  write_file preload
    ("const scenario = "
    ^ Js.Json.stringify (Js.Json.string scenario)
    ^ ";\n" ^ "const callsPath = "
    ^ Js.Json.stringify (Js.Json.string calls_path)
    ^ ";\n"
    ^ "const suffix = " ^ Js.Json.stringify (Js.Json.string suffix) ^ ";\n"
    ^ {fixture|
const fs = require('node:fs');
const assert = require('node:assert/strict');
const record = text => fs.appendFileSync(callsPath, text + '\n');
const forbidden = () => { record('forbidden-side-effect'); throw Error('forbidden'); };
require('node:http').createServer = forbidden;
for (const name of ['spawn', 'spawnSync', 'exec', 'execSync']) {
  require('node:child_process')[name] = forbidden;
}
globalThis.fetch = async (url, init) => {
  record('request');
  assert.equal(url, 'https://cognito-idp.us-east-1.amazonaws.com/');
  assert.equal(init.method, 'POST');
  const headers = new Headers(init.headers);
  assert.equal(headers.get('Content-Type'), 'application/x-amz-json-1.1');
  assert.equal(headers.get('X-Amz-Target'), 'AWSCognitoIdentityProviderService.InitiateAuth');
  assert.deepEqual(JSON.parse(init.body), {
    ClientId: 'fixture-client', AuthFlow: 'USER_PASSWORD_AUTH',
    AuthParameters: {USERNAME: 'private-user' + suffix, PASSWORD: '  secret-password' + suffix + '  '}
  });
  record('validated');
  if (scenario === 'transport') throw Error('secret-password secret-access secret-refresh');
  if (scenario === 'timeout') return new Promise((resolve, reject) => {
    init.signal.addEventListener('abort', () => reject(new DOMException('secret-password', 'AbortError')));
  });
  if (scenario === 'rejected') return new Response(JSON.stringify({
    __type: 'NotAuthorizedException', message: 'secret-password secret-access'
  }), {status: 400});
  if (scenario === 'disabled') return new Response(JSON.stringify({
    __type: 'InvalidParameterException', message: 'USER_PASSWORD_AUTH flow not enabled for this client secret-password'
  }), {status: 400});
  if (scenario === 'server-error') return new Response('secret-password secret-refresh', {status: 503});
  if (scenario.startsWith('challenge:')) return Response.json({
    ChallengeName: scenario.slice(10), Session: 'secret-session',
    ChallengeParameters: {secret: 'secret-password'}
  });
  if (scenario === 'invalid-json') return new Response('secret-password {');
  if (scenario === 'null') return Response.json(null);
  if (scenario === 'empty') return Response.json({});
  const claims = {sub: 'fixture-sub', email: 'fixture@example.com', exp: 4102444800};
  if (scenario === 'missing-sub') delete claims.sub;
  if (scenario === 'empty-sub') claims.sub = '';
  if (scenario === 'wrong-sub') claims.sub = 123;
  if (scenario === 'missing-exp') delete claims.exp;
  if (scenario === 'string-exp') claims.exp = '4102444800';
  if (scenario === 'fraction-exp') claims.exp = 4102444800.5;
  if (scenario === 'expired') claims.exp = 1;
  if (scenario === 'overflow-exp') claims.exp = 9007199254740991;
  if (scenario === 'no-email') delete claims.email;
  const jwt = 'header.' + Buffer.from(JSON.stringify(claims)).toString('base64url') + '.signature';
  const result = {IdToken: jwt, AccessToken: 'secret-access', RefreshToken: 'secret-refresh'};
  if (scenario === 'invalid-jwt') result.IdToken = 'secret-id-token';
  if (scenario === 'invalid-payload') result.IdToken = 'header.c2VjcmV0LWlkLXRva2Vu.signature';
  for (const field of ['IdToken', 'AccessToken', 'RefreshToken']) {
    if (scenario === 'missing-' + field) delete result[field];
    if (scenario === 'empty-' + field) result[field] = '';
    if (scenario === 'wrong-' + field) result[field] = 42;
  }
  return Response.json({AuthenticationResult: result});
};
|fixture}
    );
  let spawn args =
    spawn_sync Node.Process.argv.(0)
      (Array.concat
         [
           [|
             "--require";
             preload;
             entrypoint;
             "--root-dir";
             root;
             "--config";
             config_path;
             "--timeout-ms";
             "20";
             "--verbose";
           |];
           args;
         ])
      [%obj { encoding = "utf8"; env = clone_env [||] }]
  in
  try
    let result = run spawn auth_path calls_path in
    remove_tree root;
    result
  with exn ->
    remove_tree root;
    raise exn

let password_login_args suffix output =
  [|
    "--output";
    output;
    "login";
    "--username";
    "private-user" ^ suffix;
    "--password";
    "  secret-password" ^ suffix ^ "  ";
  |]

let expect_no_login_secrets result =
  Array.iter
    (fun secret ->
      expect_named_not_contains "stdout secret" result##stdout secret;
      expect_named_not_contains "stderr secret" result##stderr secret)
    [|
      "private-user";
      "secret-password";
      "secret-access";
      "secret-refresh";
      "secret-session";
      "secret-id-token";
      "header.";
    |]

let () =
  test "password login help exposes login-only options" (fun () ->
      let login = run_cli [| "login"; "--help" |] in
      expect_named_contains "username help" login "--username";
      expect_named_contains "password help" login "--password";
      Array.iter
        (fun command ->
          let help = run_cli [| command; "--help" |] in
          expect_named_not_contains "login-only username" help "--username";
          expect_named_not_contains "login-only password" help "--password")
        [| "logout"; "graph" |]);

  Array.iter
    (fun output ->
      with_unicode test
        ("password login persists private auth and safe " ^ output ^ " output")
        (fun suffix ->
          with_password_fixture suffix "success" (fun spawn auth_path calls_path ->
              let result = spawn (password_login_args suffix output) in
              expect_exit_zero "password login" result;
              expect_no_login_secrets result;
              expect_named_contains "identity" result##stdout
                "fixture@example.com";
              expect_named_contains "auth path" result##stdout auth_path;
              expect_named_not_contains "no browser url" result##stdout
                "authorize-url";
              expect_named_not_contains "no opened placeholder" result##stdout
                "opened";
              expect_named_contains "one validated request"
                (read_file calls_path) "request\nvalidated\n";
              assert_true "one request"
                (read_file calls_path = "request\nvalidated\n")
                "unexpected external side effects";
              let saved = read_file auth_path in
              expect_named_contains "stored refresh token" saved
                "secret-refresh";
              expect_named_contains "stored id token" saved "header.";
              expect_named_contains "stored expiry" saved "4102444800000";
              expect_named_not_contains "no saved username" saved "private-user";
              expect_named_not_contains "no saved password" saved
                "secret-password";
              let check =
                spawn_sync Node.Process.argv.(0)
                  [|
                    "-e";
                    "if ((require('fs').statSync(process.argv[1]).mode & \
                     0o777) !== 0o600) process.exit(1)";
                    auth_path;
                  |]
                  [%obj { encoding = "utf8"; env = clone_env [||] }]
              in
              expect_exit_zero "private permissions" check)))
    [| "human"; "json"; "edn" |];

  with_unicode test "password login accepts ID claims without optional email" (fun suffix ->
      with_password_fixture suffix "no-email" (fun spawn _ _ ->
          let result = spawn (password_login_args suffix "json") in
          expect_exit_zero "optional email" result;
          expect_named_contains "subject" result##stdout "fixture-sub"));

  Array.iter
    (fun (scenario, code) ->
      with_unicode test
        ("password login rejects " ^ scenario ^ " without replacing auth")
        (fun suffix ->
          with_password_fixture suffix scenario (fun spawn auth_path calls_path ->
              let result = spawn (password_login_args suffix "json") in
              expect_exit_non_zero scenario result;
              expect_named_contains "structured error" result##stdout code;
              expect_no_login_secrets result;
              assert_true "auth preserved"
                (read_file auth_path = "existing-auth-file")
                "authentication failure replaced auth";
              assert_true "one request"
                (read_file calls_path = "request\nvalidated\n")
                "unexpected external side effects")))
    (Array.concat
       [
         [|
           ("rejected", "password-auth-rejected");
           ("disabled", "password-auth-disabled");
           ("transport", "password-auth-failed");
           ("timeout", "login-timeout");
           ("server-error", "password-auth-failed");
           ("challenge:SMS_MFA", "SMS_MFA");
           ("challenge:NEW_PASSWORD_REQUIRED", "NEW_PASSWORD_REQUIRED");
           ("challenge:SOFTWARE_TOKEN_MFA", "SOFTWARE_TOKEN_MFA");
           ("challenge:secret-password", "invalid-auth-response");
         |];
         Array.map
           (fun scenario -> (scenario, "invalid-auth-response"))
           [|
             "invalid-json";
             "null";
             "empty";
             "invalid-jwt";
             "invalid-payload";
             "missing-sub";
             "empty-sub";
             "wrong-sub";
             "missing-exp";
             "string-exp";
             "fraction-exp";
             "expired";
             "overflow-exp";
             "missing-IdToken";
             "empty-IdToken";
             "wrong-IdToken";
             "missing-AccessToken";
             "empty-AccessToken";
             "wrong-AccessToken";
             "missing-RefreshToken";
             "empty-RefreshToken";
             "wrong-RefreshToken";
           |];
       ]);

  with_unicode test "password login invalid pairs fail before external side effects"
    (fun suffix ->
      Array.iter
        (fun args ->
          with_password_fixture suffix "success" (fun spawn auth_path calls_path ->
              let args = Array.map (function
                | "private-user" -> "private-user" ^ suffix
                | "secret-password" -> "secret-password" ^ suffix
                | other -> other) args in
              let result = spawn args in
              expect_exit_non_zero "invalid pair" result;
              expect_named_contains "invalid options"
                (result##stdout ^ result##stderr)
                "invalid-options";
              expect_no_login_secrets result;
              assert_false "no network or browser"
                (Cli_unix.file_exists calls_path)
                "invalid credentials caused external side effects";
              assert_true "auth preserved"
                (read_file auth_path = "existing-auth-file")
                "invalid pair replaced auth"))
        [|
          [|
            "login";
            "--username";
            "private-user";
            "--password";
            "-secret-password";
          |];
          [|
            "login";
            "--username=private-user";
            "--password=secret-password";
            "private-user";
          |];
          [|
            "login";
            "--username";
            "--username";
            "private-user";
            "--password";
            "  secret-password  ";
          |];
          [|
            "login";
            "--username";
            "private-user";
            "--password";
            "  secret-password  ";
            "--password=";
          |];
          [| "login"; "--username"; "private-user" |];
          [| "login"; "--password"; "secret-password" |];
          [| "login"; "--username"; "--password" |];
          [| "login"; "--username"; "private-user"; "--password" |];
          [| "login"; "--username="; "--password=secret-password" |];
          [| "login"; "--username=private-user"; "--password=" |];
          [|
            "logout";
            "--username";
            "private-user";
            "--password";
            "secret-password";
          |];
          [| "login"; "--user"; "private-user"; "--pass"; "secret-password" |];
        |])

let doctor_args root = [| "--root-dir"; root; "--output"; "json"; "doctor" |]

let () =
  with_unicode test "doctor resolves db-worker-node beside CLI entrypoint" (fun suffix ->
      let root = temp_dir ("logseq-cli-doctor-entrypoint-root-" ^ suffix) in
      let app_dir = temp_dir ("logseq-cli-doctor-app-" ^ suffix) in
      let cli_dir = Node.Path.join [| app_dir; "bin" |] in
      let cli_path = Node.Path.join [| cli_dir; "logseq-cli.js" |] in
      let worker_path = Node.Path.join [| cli_dir; "db-worker-node.js" |] in
      try
        mkdir_p cli_dir;
        write_cli_wrapper cli_path;
        write_file worker_path "console.log('db-worker');\n";
        let result = spawn_cli_from cli_path (doctor_args root) in
        remove_tree root;
        remove_tree app_dir;
        ignore (expect_exit_zero "doctor entrypoint worker" result);
        expect_named_contains "doctor entrypoint path" result##stdout
          worker_path
      with exn ->
        remove_tree root;
        remove_tree app_dir;
        fail_test (Printexc.to_string exn));

  with_unicode test "doctor resolves db-worker-node beside CLI inside app.asar" (fun suffix ->
      let root = temp_dir ("logseq-cli-doctor-asar-root-" ^ suffix) in
      let app_dir = temp_dir ("logseq-cli-doctor-app-" ^ suffix) in
      let asar_dir = Node.Path.join [| app_dir; "Logseq.app.asar" |] in
      let cli_path = Node.Path.join [| asar_dir; "logseq-cli.js" |] in
      let worker_path = Node.Path.join [| asar_dir; "db-worker-node.js" |] in
      try
        mkdir_p asar_dir;
        write_cli_wrapper cli_path;
        write_file worker_path "console.log('db-worker');\n";
        let result = spawn_cli_from cli_path (doctor_args root) in
        remove_tree root;
        remove_tree app_dir;
        ignore (expect_exit_zero "doctor asar worker" result);
        expect_named_contains "doctor asar path" result##stdout worker_path
      with exn ->
        remove_tree root;
        remove_tree app_dir;
        fail_test (Printexc.to_string exn));

  with_unicode test "doctor resolves db-worker-node under js beside CLI entrypoint"
    (fun suffix ->
      let root = temp_dir ("logseq-cli-doctor-entrypoint-js-root-" ^ suffix) in
      let app_dir = temp_dir ("logseq-cli-doctor-app-" ^ suffix) in
      let cli_dir = Node.Path.join [| app_dir; "bin" |] in
      let cli_js_dir = Node.Path.join [| cli_dir; "js" |] in
      let cli_path = Node.Path.join [| cli_dir; "logseq-cli.js" |] in
      let worker_path = Node.Path.join [| cli_js_dir; "db-worker-node.js" |] in
      try
        mkdir_p cli_js_dir;
        write_cli_wrapper cli_path;
        write_file worker_path "console.log('db-worker');\n";
        let result = spawn_cli_from cli_path (doctor_args root) in
        remove_tree root;
        remove_tree app_dir;
        ignore (expect_exit_zero "doctor entrypoint js worker" result);
        expect_named_contains "doctor entrypoint js path" result##stdout
          worker_path
      with exn ->
        remove_tree root;
        remove_tree app_dir;
        fail_test (Printexc.to_string exn));

  with_unicode test "doctor keeps LOGSEQ_DB_WORKER_NODE_SCRIPT before app.asar worker"
    (fun suffix ->
      let root = temp_dir ("logseq-cli-doctor-asar-env-root-" ^ suffix) in
      let app_dir = temp_dir ("logseq-cli-doctor-app-" ^ suffix) in
      let asar_js_dir = Node.Path.join [| app_dir; "Logseq.app.asar"; "js" |] in
      let cli_path = Node.Path.join [| asar_js_dir; "logseq-cli.js" |] in
      let asar_worker_path =
        Node.Path.join [| asar_js_dir; "db-worker-node.js" |]
      in
      let env_worker_path = Node.Path.join [| app_dir; "env-worker.js" |] in
      try
        mkdir_p asar_js_dir;
        write_cli_wrapper cli_path;
        write_file asar_worker_path "console.log('asar db-worker');\n";
        write_file env_worker_path "console.log('env db-worker');\n";
        let result =
          spawn_cli_from cli_path
            ~env:[| ("LOGSEQ_DB_WORKER_NODE_SCRIPT", env_worker_path) |]
            (doctor_args root)
        in
        remove_tree root;
        remove_tree app_dir;
        ignore (expect_exit_zero "doctor env worker" result);
        expect_named_contains "doctor env path" result##stdout env_worker_path;
        expect_named_not_contains "doctor env excludes asar path" result##stdout
          asar_worker_path
      with exn ->
        remove_tree root;
        remove_tree app_dir;
        fail_test (Printexc.to_string exn))

let () =
  with_unicode test "sync download requires an explicit graph" (fun suffix ->
      let root = temp_dir "logseq-cli-sync-download-graph-" in
      try
        write_file
          (Node.Path.join [| root; "cli.edn" |])
          ("{:graph \"fallback-file" ^ suffix ^ "\"}\n");
        let result =
          spawn_cli
            ~env:[| ("LOGSEQ_CLI_GRAPH", ("fallback-env" ^ suffix)) |]
            [| "--root-dir"; root; "sync"; "download" |]
        in
        remove_tree root;
        ignore (expect_exit_non_zero "sync download without --graph" result);
        expect_named_contains "sync download missing graph" result##stdout
          "graph name is required"
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  Array.iter
    (fun (name, argv) ->
      with_unicode test ("repeated graph options preserve graphs: " ^ name) (fun suffix ->
          let argv = graph_arguments suffix argv in
          let root = temp_dir "logseq-cli-repeated-graph-" in
          let graph_file graph =
            Node.Path.join [| root; "graphs"; Graph_dir.encode_graph_dir_name graph; "db.sqlite" |]
          in
          try
            Array.iter
              (fun graph ->
                mkdir_p (Filename.dirname (graph_file graph));
                write_file (graph_file graph) ("data-" ^ graph))
              [| "a" ^ suffix; "b" ^ suffix |];
            let result =
              spawn_cli
                (Array.append [| "--root-dir"; root; "--output"; "json" |] argv)
            in
            ignore (expect_exit_non_zero name result);
            expect_named_contains "error code" result##stdout "invalid-options";
            expect_named_contains "option name" result##stdout "--graph";
            expect_named_contains "error message" result##stdout
              "only be specified once";
            Array.iter
              (fun graph ->
                if not (Node.Fs.existsSync (graph_file graph)) then
                  fail_test (name ^ ": removed graph " ^ graph);
                if read_file (graph_file graph) <> "data-" ^ graph then
                  fail_test (name ^ ": modified graph " ^ graph))
              [| "a" ^ suffix; "b" ^ suffix |];
            remove_tree root
          with exn ->
            remove_tree root;
            fail_test (Printexc.to_string exn)))
    [|
      ("short", [| "-g"; "a"; "graph"; "remove"; "-g"; "b" |]);
      ("same value", [| "-g"; "a"; "graph"; "remove"; "-g"; "a" |]);
      ("mixed aliases", [| "-g"; "a"; "graph"; "remove"; "--graph"; "b" |]);
      ("equals", [| "--graph=a"; "graph"; "remove"; "--graph=b" |]);
      ("missing value", [| "-g"; "--graph=a"; "graph"; "remove" |]);
      ( "import",
        [|
          "-g=a";
          "graph";
          "import";
          "--graph=b";
          "--type";
          "edn";
          "--input";
          "missing.edn";
        |] );
      ("read command", [| "-g=a"; "graph"; "list"; "--graph=b" |]);
      ("version", [| "-g=a"; "--graph=a"; "--version" |]);
      ("help", [| "-g=a"; "--graph=a"; "graph"; "remove"; "--help" |]);
    |];

  with_unicode test "graph commands require explicit unicode graph names" (fun suffix ->
      let root = temp_dir "logseq-cli-graph-unicode-" in
      let graph = decode_uri_component "%E5%95%8A%E5%95%8A%E5%95%8A%E5%95%8A" in
      let fallback_graph = "fallback-env" ^ suffix in
      let fallback_dir = Graph_dir.encode_graph_dir_name fallback_graph in
      let encoded_graph_dir = "~E5~95~8A~E5~95~8A~E5~95~8A~E5~95~8A" in
      let run ?(env = [||]) args =
        spawn_cli ~env (Array.append [| "--root-dir"; root |] args)
      in
      try
        mkdir_p root;
        write_file
          (Node.Path.join [| root; "cli.edn" |])
          ("{:graph \"fallback-file" ^ suffix ^ "\"}\n");
        let create_without_graph =
          run
            ~env:[| ("LOGSEQ_CLI_GRAPH", fallback_graph) |]
            [| "graph"; "create" |]
        in
        ignore
          (expect_exit_non_zero "graph create without -g" create_without_graph);
        ignore
          (expect_named_contains "graph create without -g"
             create_without_graph##stdout
             "graph name is required");
        if
          Node.Fs.existsSync
            (Node.Path.join [| root; "graphs"; fallback_dir |])
        then fail_test "graph create without -g created fallback graph";
        let create_fallback =
          run [| "graph"; "create"; "-g"; fallback_graph |]
        in
        ignore (expect_exit_zero "fallback graph create" create_fallback);
        if Node.Fs.existsSync (Node.Path.join [| root; "current-graph" |]) then
          fail_test "graph create wrote current-graph";
        let switch_without_graph =
          run
            ~env:[| ("LOGSEQ_CLI_GRAPH", fallback_graph) |]
            [| "graph"; "switch" |]
        in
        ignore
          (expect_exit_non_zero "graph switch without -g" switch_without_graph);
        ignore
          (expect_named_contains "graph switch without -g"
             switch_without_graph##stdout
             "graph name is required");
        let remove_without_graph =
          run
            ~env:[| ("LOGSEQ_CLI_GRAPH", fallback_graph) |]
            [| "graph"; "remove" |]
        in
        ignore
          (expect_exit_non_zero "graph remove without -g" remove_without_graph);
        ignore
          (expect_named_contains "graph remove without -g"
             remove_without_graph##stdout
             "graph name is required");
        if
          not
            (Node.Fs.existsSync
               (Node.Path.join [| root; "graphs"; fallback_dir |]))
        then fail_test "graph remove without -g removed fallback graph";
        let create = run [| "graph"; "create"; "-g"; graph |] in
        ignore (expect_exit_zero "graph create" create);
        if Node.Fs.existsSync (Node.Path.join [| root; "current-graph" |]) then
          fail_test "graph create wrote current-graph";
        ignore (expect_named_contains "graph create" create##stdout graph);
        let graph_dirs =
          Node.Fs.readdirSync (Node.Path.join [| root; "graphs" |])
        in
        if not (Array.exists (( = ) encoded_graph_dir) graph_dirs) then
          fail_test
            (Printf.sprintf "graph dir: expected %s, got [%s]" encoded_graph_dir
               (graph_dirs |> Vec.of_array |> Vec.string_concat ", "));
        let human_list = run [| "graph"; "list" |] in
        ignore (expect_exit_zero "human graph list" human_list);
        ignore
          (expect_named_contains "human graph list" human_list##stdout graph);
        let json_list = run [| "--output"; "json"; "graph"; "list" |] in
        ignore (expect_exit_zero "json graph list" json_list);
        remove_tree root;
        expect_graph_in_json_list json_list##stdout graph
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  with_unicode test "graph list ignores current-graph file" (fun suffix ->
      let root = temp_dir "logseq-cli-graph-list-current-file-" in
      let run args = spawn_cli (Array.append [| "--root-dir"; root |] args) in
      try
        mkdir_p root;
        ignore
          (expect_exit_zero "create alpha"
             (run [| "graph"; "create"; "-g"; ("alpha" ^ suffix) |]));
        ignore
          (expect_exit_zero "create beta"
             (run [| "graph"; "create"; "-g"; ("beta" ^ suffix) |]));
        write_file (Node.Path.join [| root; "current-graph" |]) ("alpha" ^ suffix);
        let result = run [| "graph"; "list" |] in
        remove_tree root;
        ignore (expect_exit_zero "graph list" result);
        expect_named_not_contains "graph list current file marker"
          result##stdout ("* alpha" ^ suffix)
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  with_unicode test "graph switch updates cli.edn graph" (fun suffix ->
      let root = temp_dir "logseq-cli-graph-switch-config-" in
      let run args = spawn_cli (Array.append [| "--root-dir"; root |] args) in
      try
        mkdir_p root;
        ignore
          (expect_exit_zero "create alpha"
             (run [| "graph"; "create"; "-g"; ("alpha" ^ suffix) |]));
        ignore
          (expect_exit_zero "create beta"
             (run [| "graph"; "create"; "-g"; ("beta" ^ suffix) |]));
        write_file
          (Node.Path.join [| root; "cli.edn" |])
          "{:http-base \"http://127.0.0.1:65535\"}\n";
        let switch =
          spawn_cli
            ~env:[| ("LOGSEQ_CLI_BASE_URL", "http://127.0.0.1:65535") |]
            [|
              "--root-dir";
              root;
              "--output";
              "json";
              "--graph";
              ("beta" ^ suffix);
              "graph";
              "switch";
            |]
        in
        ignore (expect_exit_zero "graph switch" switch);
        ignore
          (expect_named_contains "graph switch message" switch##stdout
             ("\"message\":\"switched to beta" ^ suffix ^ "\""));
        let config = read_file (Node.Path.join [| root; "cli.edn" |]) in
        ignore
          (expect_named_contains "graph switch config graph" config
             (":graph \"beta" ^ suffix ^ "\""));
        ignore
          (expect_named_contains "graph switch config preserves http-base"
             config ":http-base \"http://127.0.0.1:65535\"");
        let list = run [| "graph"; "list" |] in
        remove_tree root;
        ignore (expect_exit_zero "graph list" list);
        expect_named_contains "graph list selected graph" list##stdout ("* beta" ^ suffix)
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  with_unicode test "json output escapes control characters" (fun suffix ->
      let root = temp_dir "logseq-cli-json-output-" in
      let graph = "json" ^ control_char ^ "graph" ^ suffix in
      try
        let result =
          spawn_cli
            [|
              "--root-dir";
              root;
              "--output";
              "json";
              "graph";
              "create";
              "--graph";
              graph;
            |]
        in
        remove_tree root;
        ignore (assert_exit_zero "json output graph create" result);
        expect_valid_json "json output graph create" result##stdout
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  with_unicode test "verbose parsed options line is valid edn" (fun suffix ->
      let root = temp_dir "logseq-cli verbose root-" in
      try
        let result =
          spawn_cli
            [|
              "--verbose";
              "--root-dir";
              root;
              "--graph";
              ("alpha" ^ suffix);
              "graph";
              "list";
            |]
        in
        remove_tree root;
        ignore (assert_exit_zero "verbose graph list" result);
        match Vec.peek_front_opt (Vec.split_on_char '\n' result##stderr) with
        | Some line when String.trim line <> "" ->
            expect_valid_edn "verbose parsed options line" line
        | _ -> fail_test ("missing verbose stderr line: " ^ result##stderr)
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  with_unicode test "login times out without socket fallback" (fun suffix ->
      let root = temp_dir ("logseq-cli-login-" ^ suffix) in
      let config_path = Node.Path.join [| root; "cli.edn" |] in
      try
        write_file config_path "{:open-browser false :login-timeout-ms 1}\n";
        let result =
          spawn_cli [| "--root-dir"; root; "--config"; config_path; "login" |]
        in
        remove_tree root;
        ignore (expect_exit_non_zero "login without callback" result);
        ignore
          (expect_named_not_contains "login stdout socket fallback"
             result##stdout "sockets are unavailable");
        ignore
          (expect_named_not_contains "login stderr socket fallback"
             result##stderr "sockets are unavailable");
        if
          String.contains result##stdout 'l'
          && Js.String.includes ~search:"login callback timed out"
               result##stdout
          || String.contains result##stderr 'l'
             && Js.String.includes ~search:"login callback timed out"
                  result##stderr
        then pass
        else
          fail_test
            (Printf.sprintf "expected login callback timeout\n%s\n%s"
               result##stdout result##stderr)
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  with_unicode test_promise "login generates fresh PKCE challenge across CLI processes"
    (fun suffix ->
      let login_once base_url index =
        let root =
          temp_dir ("logseq-cli-login-pkce-" ^ suffix ^ string_of_int index ^ "-")
        in
        let config_path = Node.Path.join [| root; "cli.edn" |] in
        let auth_path = Node.Path.join [| root; "auth.json" |] in
        let state, encoded_state =
          if index = 1 then (unicode_text [| 0x4e2d |], "%E4%B8%AD")
          else ("fixed-test-state", "fixed-test-state")
        in
        let code = "auth-code-" ^ string_of_int index in
        write_file config_path
          ("{:open-browser false\n :login-timeout-ms 5000\n :auth-path "
          ^ quoted_edn auth_path
          ^ "\n :oauth-authorize-endpoint "
          ^ Printf.sprintf "%S" (base_url ^ "/authorize")
          ^ "\n :oauth-token-endpoint "
          ^ Printf.sprintf "%S" (base_url ^ "/oauth2/token")
          ^ "\n :oauth-client-id \"test-client\"\n :oauth-state \"" ^ state
          ^ "\"}\n");
        let login =
          run_cli_p
            [|
              "--root-dir";
              root;
              "--config";
              config_path;
              "--output";
              "json";
              "login";
            |]
        in
        let callback_url =
          Printf.sprintf "http://localhost:8765/auth/callback?state=%s&code=%s"
            encoded_state code
        in
        let* () = fetch_with_retry 100 callback_url in
        let* result = login in
        remove_tree root;
        ignore (expect_cli_exit_zero "login pkce" result);
        let authorize_url = json_data_string result.stdout "authorize-url" in
        if query_param authorize_url "state" <> Some encoded_state then
          fail_promise ("unexpected state: " ^ authorize_url)
        else
          match query_param authorize_url "code_challenge" with
          | Some challenge -> Js.Promise.resolve challenge
          | None -> fail_promise ("missing code_challenge: " ^ authorize_url)
      in
      with_server (oauth_server ()) (fun base_url ->
          let* first = login_once base_url 1 in
          let* second = login_once base_url 2 in
          if first <> second then Js.Promise.resolve pass
          else
            fail_promise
              ("expected fresh PKCE challenge across logins, got " ^ first)));

  with_unicode test_promise "logout deletes auth and exits without callback" (fun suffix ->
      let root = temp_dir ("logseq-cli-logout-flow-" ^ suffix) in
      let config_path = Node.Path.join [| root; "cli.edn" |] in
      let auth_path = Node.Path.join [| root; "auth.json" |] in
      let state = "fixed-logout-state" in
      let write_auth () =
        write_file auth_path
          "{\"provider\":\"cognito\",\"refresh-token\":\"refresh-token\"}\n"
      in
      let logout_once base_url =
        write_auth ();
        write_file config_path
          (Printf.sprintf
             "{:open-browser false\n\
             \ :logout-timeout-ms 5000\n\
             \ :auth-path %s\n\
             \ :http-base %S\n\
             \ :oauth-client-id \"test-client\"\n\
             \ :oauth-logout-state %S}\n"
             (quoted_edn auth_path) base_url state);
        let logout =
          run_cli_p
            [|
              "--root-dir";
              root;
              "--config";
              config_path;
              "--output";
              "json";
              "logout";
            |]
        in
        let* result = logout in
        ignore (expect_cli_exit_zero "logout" result);
        if Node.Fs.existsSync auth_path then
          fail_promise "logout did not delete auth file"
        else
          let logout_url = json_data_string result.stdout "logout-url" in
          let deleted = json_data_bool result.stdout "deleted" in
          let opened = json_data_bool result.stdout "opened" in
          let completed = json_data_bool result.stdout "logout-completed" in
          if not deleted then
            fail_promise ("expected deleted=true: " ^ result.stdout)
          else if opened then
            fail_promise ("expected opened=false: " ^ result.stdout)
          else if not completed then
            fail_promise ("expected logout-completed=true: " ^ result.stdout)
          else if
            not
              (Js.String.startsWith ~prefix:(base_url ^ "/logout?") logout_url)
          then fail_promise ("unexpected logout-url: " ^ logout_url)
          else if query_param logout_url "client_id" <> Some "test-client" then
            fail_promise ("missing client_id: " ^ logout_url)
          else if query_param logout_url "response_type" <> Some "code" then
            fail_promise ("missing response_type: " ^ logout_url)
          else if
            query_param logout_url "scope" <> Some "email%20openid%20phone"
          then fail_promise ("missing scope: " ^ logout_url)
          else if query_param logout_url "state" <> Some state then
            fail_promise ("missing state: " ^ logout_url)
          else
            match query_param logout_url "redirect_uri" with
            | Some uri
              when uri = "http%3A%2F%2Flocalhost%3A8765%2Fauth%2Fcallback" ->
                Js.Promise.resolve pass
            | _ -> fail_promise ("missing redirect_uri: " ^ logout_url)
      in
      with_server (oauth_server ()) (fun base_url ->
          let* result = logout_once base_url in
          remove_tree root;
          Js.Promise.resolve result));

  test "example without selector returns all examples as json" (fun () ->
      let result = spawn_cli [| "--output"; "json"; "example" |] in
      ignore (expect_exit_zero "example all json" result);
      ignore
        (expect_named_contains "example all json status" result##stdout
           "\"status\":\"ok\"");
      ignore
        (expect_named_contains "example all json selector" result##stdout
           "\"selector\":\"all\"");
      ignore
        (expect_named_contains "example all json graph example" result##stdout
           "logseq graph list");
      ignore
        (expect_named_contains "example all json sync example" result##stdout
           "logseq sync config unset sync-enabled");
      ignore
        (expect_named_not_contains "example all json old sync flag"
           result##stdout "--key sync-enabled");
      pass);

  test "example human output uses readable command and example lists" (fun () ->
      let result = spawn_cli [| "example" |] in
      ignore (expect_exit_zero "example all human" result);
      ignore
        (expect_named_contains "example human selector" result##stdout
           "Selector: all");
      ignore
        (expect_named_contains "example human commands heading" result##stdout
           "Matched commands:");
      ignore
        (expect_named_contains "example human command bullet" result##stdout
           "  - graph list");
      ignore
        (expect_named_contains "example human sync command bullet"
           result##stdout "  - sync config unset");
      ignore
        (expect_named_contains "example human examples heading" result##stdout
           "Examples:");
      ignore
        (expect_named_contains "example human example bullet" result##stdout
           "  - logseq graph list");
      expect_named_contains "example human sync example bullet" result##stdout
        "  - logseq sync config unset sync-enabled";
      expect_named_not_contains "example human old sync flag" result##stdout
        "--key sync-enabled")

let () =
  with_unicode test_promise "graph info formats kv metadata" (fun suffix ->
      let root = temp_dir "logseq-cli-graph-info-" in
      let request_count = ref 0 in
      let result_transit =
        ("[\"~#set\",[[\"~:logseq.kv/graph-created-at\",1700000000],[\"~:logseq.kv/schema-version\",77],[\"~:logseq.kv/custom\",\"demo" ^ suffix ^ "\"]]]")
      in
      let server =
        invoke_server (fun method_ body ->
            incr request_count;
            if not (method_ = "thread-api/q") then
              fail_test ("unexpected invoke method: " ^ body);
            if not (Js.String.includes ~search:("logseq_db_alpha" ^ suffix) body) then
              fail_test ("missing repo in request: " ^ body);
            if not (Js.String.includes ~search:"logseq.kv" body) then
              fail_test ("missing graph info query namespace: " ^ body);
            result_transit)
      in
      with_server server (fun base_url ->
          let env = [| ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let* human =
            run_cli_p ~env
              [| "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "graph"; "info" |]
          in
          ignore (expect_cli_exit_zero "human graph info" human);
          ignore (expect_named_contains "human graph" human.stdout "graph");
          ignore
            (expect_named_contains "human schema" human.stdout
               "logseq.kv/schema-version    77");
          ignore (expect_named_contains "human created" human.stdout "ago");
          ignore
            (expect_line_starts_with "human custom kv row" human.stdout
               "logseq.kv/custom");
          ignore
            (expect_named_not_contains "human created fallback" human.stdout
               "ms ago");
          ignore
            (expect_named_not_contains "human unreasonable created seconds"
               human.stdout "56 years");
          ignore
            (expect_named_not_contains "human no field header" human.stdout
               "Field");
          ignore
            (expect_named_not_contains "human no value header" human.stdout
               "Value");
          ignore
            (expect_named_not_contains "human no kv aggregate" human.stdout
               "kv     {");
          ignore
            (expect_named_not_contains "human missing created" human.stdout
               "logseq.kv/graph-created-at  -");
          ignore
            (expect_named_not_contains "human empty kv" human.stdout "kv     {}");
          let* json =
            run_cli_p ~env
              [|
                "--root-dir";
                root;
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "graph";
                "info";
              |]
          in
          ignore (expect_cli_exit_zero "json graph info" json);
          ignore
            (expect_named_contains "json created" json.stdout
               "\"logseq.kv/graph-created-at\":1700000000");
          ignore
            (expect_named_contains "json schema" json.stdout
               "\"logseq.kv/schema-version\":77");
          ignore
            (expect_named_contains "json kv" json.stdout
               ("\"logseq.kv/custom\":\"demo" ^ suffix ^ "\""));
          remove_tree root;
          if !request_count = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two graph info requests, got %d"
                 !request_count)));

  with_unicode test_promise "graph info rejects an unverified published endpoint" (fun suffix ->
      let root = temp_dir "logseq-cli-graph-info-existing-server-" in
      let request_count = ref 0 in
      let result_transit =
        "[\"~#set\",[[\"~:logseq.kv/schema-version\",77]]]"
      in
      let port_of_base_url base_url =
        let colon = String.rindex base_url ':' in
        String.sub base_url (colon + 1) (String.length base_url - colon - 1)
      in
      let server =
        create_server (fun[@u] req res ->
            let body = ref "" in
            req_set_encoding req "utf8";
            req_on_data req "data" (fun[@u] chunk -> body := !body ^ chunk);
            req_on_end req "end" (fun[@u] () ->
                match (req_method req, req_url req) with
                | "GET", "/healthz" ->
                    write_json res 200
                      ("{\"repo\":\"logseq_db_alpha" ^ suffix ^ "\",\"status\":\"ready\",\"host\":\"127.0.0.1\",\"pid\":1,\"owner-source\":\"cli\",\"root-dir\":\"/tmp/logseq-cli\",\"revision\":\"test-revision\"}")
                | "POST", url when invoke_url url ->
                    incr request_count;
                    let method_ =
                      match query_param url "method" with
                      | Some m -> Js.Global.decodeURIComponent m
                      | None -> ""
                    in
                    if method_ <> "thread-api/q" then
                      fail_test ("unexpected invoke method: " ^ method_);
                    if not (Js.String.includes ~search:("logseq_db_alpha" ^ suffix) !body)
                    then fail_test ("missing repo in request: " ^ !body);
                    write_transit res 200 result_transit
                | _ -> write_json res 404 (error_response "not found")))
      in
      with_server server (fun base_url ->
          let port = port_of_base_url base_url in
          write_file
            (Node.Path.join [| root; "server-list" |])
            (string_of_int process_pid ^ " " ^ port ^ "\n");
          let* result =
            run_cli_p
              ~env:
                [|
                  ( "LOGSEQ_DB_WORKER_NODE_SCRIPT",
                    Node.Path.join [| root; "missing-db-worker-node.js" |] );
                |]
              [| "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "graph"; "info" |]
          in
          remove_tree root;
          if result.code <> 1 then
            fail_test "unverified server must be rejected";
          if !request_count = 0 then Js.Promise.resolve pass
          else fail_promise "unverified endpoint received graph requests"));

  with_unicode test_promise "list page human output formats timestamps for large result sets"
    (fun suffix ->
      let request_count = ref 0 in
      let row index =
        Printf.sprintf
          "{\"~:db/id\":%d,\"~:block/title\":%s,\"~:db/ident\":%s,\"~:logseq.property/type\":\"node\",\"~:block/created-at\":%d,\"~:block/updated-at\":%d}"
          (index + 1)
          (Js.Json.stringify
             (Js.Json.string
                (Printf.sprintf "Page %d with enough text for table formatting"
                   (index + 1) ^ suffix)))
          (Js.Json.stringify
             (Js.Json.string
                (Printf.sprintf "~:user.property/Page-%d-performance-check"
                   (index + 1))))
          (1700000000000 + index) (1780411164893 + index)
      in
      let result_transit =
        "[" ^ Vec.string_concat "," (Vec.init 700 row) ^ "]"
      in
      let server =
        invoke_server (fun method_ body ->
            incr request_count;
            if not (method_ = "thread-api/cli-list-pages")
            then fail_test ("unexpected invoke method: " ^ body);
            result_transit)
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--graph"; ("alpha" ^ suffix); "list"; "page" |]
          in
          ignore (expect_cli_exit_zero "list page human" output);
          if !request_count <> 1 then
            fail_promise
              (Printf.sprintf "expected one request, got %d" !request_count)
          else (
            ignore
              (expect_named_not_contains "created timestamp raw" output.stdout
                 "1700000000000");
            ignore
              (expect_named_not_contains "updated timestamp raw" output.stdout
                 "1780411164893");
            ignore
              (expect_named_not_contains "zero years output" output.stdout
                 "zero years");
            ignore
              (expect_named_contains "count footer" output.stdout "Count: 700");
            Js.Promise.resolve pass)));

  with_unicode test_promise "list asset human output keeps asset columns stable" (fun suffix ->
      let request_count = ref 0 in
      let result_transit =
        ("[{\"~:block/updated-at\":1779715760691,\"~:logseq.property.asset/checksum\":\"abc123\",\"~:logseq.property.asset/size\":4096,\"~:block/title\":\"logo" ^ suffix ^ ".png\",\"~:block/created-at\":1777063533827,\"~:db/id\":10,\"~:logseq.property.asset/type\":\"png\"}]")
      in
      let server =
        invoke_server (fun method_ body ->
            incr request_count;
            match !request_count with
            | 1
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:"logseq.class/Asset" body ->
                "[\"^ \",\"~:db/id\",77]"
            | 2 -> result_transit
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request %d: %s" !request_count
                     body);
                "")
      in
      let root = temp_dir "logseq-cli-list-asset-" in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "list"; "asset" |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "list asset" output);
          if !request_count <> 2 then
            fail_promise
              (Printf.sprintf "expected two requests, got %d" !request_count)
          else
            let headers = headers_from output.stdout in
            let expected_prefix = [| "id"; "title"; "size"; "type" |] in
            let expected_suffix = [| "created-at"; "updated-at" |] in
            if
              not
                (string_array_equal
                   (array_prefix headers (Array.length expected_prefix))
                   expected_prefix)
            then
              fail_promise
                ("unexpected asset header prefix: "
                ^ (headers |> Vec.of_array |> Vec.string_concat ","))
            else if
              not
                (string_array_equal
                   (array_suffix headers (Array.length expected_suffix))
                   expected_suffix)
            then
              fail_promise
                ("unexpected asset header suffix: "
                ^ (headers |> Vec.of_array |> Vec.string_concat ","))
            else if not (Array.exists (( = ) "checksum") headers) then
              fail_promise ("missing middle asset column:\n" ^ output.stdout)
            else if Js.String.includes ~search:"node/type" output.stdout then
              fail_promise
                ("asset output must not render node/type:\n" ^ output.stdout)
            else Js.Promise.resolve pass));

  with_unicode test_promise "list task human output uses registry header order" (fun suffix ->
      let result_transit =
        ("[{\"~:logseq.property/priority\":\"~:logseq.property/priority.high\",\"~:block/title\":\"Ship" ^ suffix ^ "\",\"~:logseq.property/status\":\"~:logseq.property/status.todo\",\"~:block/created-at\":40000,\"~:block/updated-at\":90000,\"~:db/id\":12,\"~:block/uuid\":\"u1\"}]")
      in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/cli-list-tasks" then
              result_transit
            else (
              fail_test ("unexpected request: " ^ body);
              "null"))
      in
      let root = temp_dir "logseq-cli-list-task-order-" in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "list"; "task" |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "list task" output);
          let headers =
            headers_from output.stdout |> Vec.of_array |> Vec.string_concat ","
          in
          if headers <> "id,title,status,priority,created-at,updated-at" then
            fail_promise ("unexpected task headers: " ^ headers)
          else if
            Js.String.includes ~search:"logseq.property/status.todo"
              output.stdout
          then
            fail_promise ("task status value kept namespace:\n" ^ output.stdout)
          else if
            Js.String.includes ~search:"logseq.property/priority.high"
              output.stdout
          then
            fail_promise
              ("task priority value kept namespace:\n" ^ output.stdout)
          else (
            ignore
              (expect_named_contains "task status value" output.stdout
                 "status.todo");
            ignore
              (expect_named_contains "task priority value" output.stdout
                 "priority.high");
            Js.Promise.resolve pass)));

  with_unicode test_promise "list task and show format built-in dates only in human output"
    (fun suffix ->
      (* Ship uses UTC midnight. Imported uses midnight in Asia/Shanghai. *)
      let tasks =
        ({|{"~:db/id":2,"~:block/title":"Ship|} ^ suffix ^ {|",
           "~:logseq.property/scheduled":1797638400000,
           "~:logseq.property/deadline":1825804800000,
           "~:user.property/deadline":42},
          {"~:db/id":3,"~:block/title":"Imported",
           "~:logseq.property/scheduled":1797523200000,
           "~:logseq.property/deadline":1825689600000}|})
      in
      let server =
        invoke_server (fun method_ body ->
            match method_ with
            | "thread-api/cli-list-tasks" -> "[" ^ tasks ^ "]"
            | "thread-api/get-page-blocks-tree" ->
                {|{"~:block/children":[|} ^ tasks ^ "]}"
            | "thread-api/pull" ->
                if Js.String.includes ~search:"user.property/deadline" body then
                  {|{"~:block/title":"Days","~:logseq.property/type":"~:number"}|}
                else if
                  Js.String.includes ~search:"logseq.property/deadline" body
                then
                  {|{"~:block/title":"Deadline","~:logseq.property/type":"~:datetime"}|}
                else if
                  Js.String.includes ~search:"logseq.property/scheduled" body
                then
                  {|{"~:block/title":"Scheduled","~:logseq.property/type":"~:datetime"}|}
                else ({|{"~:db/id":1,"~:block/title":"Plan|} ^ suffix ^ {|","~:block/name":"plan|} ^ suffix ^ {|"}|})
            | _ ->
                fail_test ("unexpected request: " ^ body);
                "null")
      in
      with_server server (fun base_url ->
          let run ?(tz = "America/Los_Angeles") mode args =
            run_cli_p
              ~env:
                [|
                  ("LOGSEQ_CLI_BASE_URL", base_url);
                  ("TZ", tz);
                |]
              (Array.append [| "--graph"; ("alpha" ^ suffix); "-o"; mode |] args)
          in
          let list = [| "list"; "task" |] in
          let show =
            [| "show"; "--page"; ("Plan" ^ suffix); "--linked-references=false" |]
          in
          let* table = run "human" list in
          let* tree = run "human" show in
          let* local_table = run ~tz:"Asia/Shanghai" "human" list in
          let* local_tree = run ~tz:"Asia/Shanghai" "human" show in
          let on_day tz scheduled deadline =
            run ~tz "json" [| "list"; "task"; "--scheduled-from"; scheduled;
              "--scheduled-to"; scheduled; "--deadline-from"; deadline;
              "--deadline-to"; deadline |] in
          let* shanghai = on_day "Asia/Shanghai" "2026-12-18" "2027-11-09" in
          let* pacific = on_day "America/Los_Angeles" "2026-12-17" "2027-11-08" in
          let* date_only = on_day "America/Los_Angeles" "2026-12-19" "2027-11-10" in
          let* previous = on_day "Asia/Shanghai" "2026-12-17" "2027-11-08" in
          let* json = run "json" list in
          let* edn = run "edn" show in
          Array.iter
            (fun output -> ignore (expect_cli_exit_zero "task dates" output))
            [| table; tree; local_table; local_tree; json; edn;
               shanghai; pacific; date_only; previous |];
          expect_named_contains "Shanghai imported day" shanghai.stdout "Imported";
          expect_named_contains "Pacific imported day" pacific.stdout "Imported";
          expect_named_contains "Pacific date-only day" date_only.stdout ("Ship" ^ suffix);
          expect_named_not_contains "previous day" previous.stdout "Imported";
          expect_named_contains "filtered raw milliseconds" shanghai.stdout "1797523200000";
          expect_named_contains "task dates" table.stdout
            "2026-12-19  2027-11-10";
          expect_named_contains "scheduled" tree.stdout "Scheduled: 2026-12-19";
          expect_named_contains "deadline" tree.stdout "Deadline: 2027-11-10";
          expect_named_contains "imported dates" local_table.stdout
            "2026-12-18  2027-11-09";
          expect_named_contains "imported scheduled" local_tree.stdout
            "Scheduled: 2026-12-18";
          expect_named_contains "imported deadline" local_tree.stdout
            "Deadline: 2027-11-09";
          expect_named_contains "custom property" tree.stdout "Days: 42";
          expect_named_contains "JSON milliseconds" json.stdout
            {|"logseq.property/scheduled":1797638400000|};
          expect_named_contains "EDN milliseconds" edn.stdout
            ":logseq.property/deadline 1825804800000";
          Js.Promise.resolve pass));

  test "CLI exits quietly on stdout EPIPE" (fun () ->
      let root = temp_dir "logseq-cli-stdout-epipe-" in
      let script_path = Node.Path.join [| root; "emit-stdout-epipe.js" |] in
      let entrypoint_path = Node.Path.resolve "." entrypoint in
      try
        write_file script_path
          ("process.argv = [process.argv[0], "
          ^ Js.Json.stringify (Js.Json.string entrypoint_path)
          ^ ", '--version'];\nrequire("
          ^ Js.Json.stringify (Js.Json.string entrypoint_path)
          ^ ");\n\
             const err = new Error('write EPIPE');\n\
             err.code = 'EPIPE';\n\
             process.stdout.emit('error', err);\n");
        let output = spawn_cli_from script_path [||] in
        remove_tree root;
        ignore (expect_exit_zero "stdout EPIPE" output);
        expect_named_not_contains "stdout EPIPE stderr" output##stderr "EPIPE";
        expect_named_not_contains "stdout EPIPE unhandled" output##stderr
          "Unhandled 'error' event"
      with exn ->
        remove_tree root;
        fail_test (Printexc.to_string exn));

  with_unicode test_promise "list page human output aligns ragged property rows" (fun suffix ->
      let request_count = ref 0 in
      let title =
        decode_uri_component "%E4%B8%AD%E6%96%87%E5%9B%BE%E8%B0%B1Alpha" ^ suffix
      in
      let truncated_title =
        decode_uri_component "%E4%B8%AD%E6%96%87%E2%80%A6"
      in
      let result_transit =
        "["
        ^ String.concat ","
            [
              Printf.sprintf
                "{\"~:db/id\":1,\"~:block/title\":\"Plain\",\"~:block/created-at\":1777063533827,\"~:block/updated-at\":1779715760691}";
              "{\"~:db/id\":2,\"~:block/title\":\"Property\",\"~:block/created-at\":1733130109047,\"~:block/updated-at\":1779543495725,\"~:db/ident\":\"~:user.property/Assignee-Xf-emnkZ\",\"~:logseq.property/type\":\"node\"}";
              Printf.sprintf
                "{\"~:db/id\":3,\"~:block/title\":%s,\"~:block/created-at\":1700000000000,\"~:block/updated-at\":1700000000000}"
                (Js.Json.stringify (Js.Json.string title));
            ]
        ^ "]"
      in
      let server =
        invoke_server (fun _method_ _body ->
            incr request_count;
            result_transit)
      in
      let root = temp_dir "logseq-cli-ragged-" in
      write_file
        (Node.Path.join [| root; "cli.edn" |])
        "{:list-title-max-display-width 6}";
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "list"; "page" |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "list page ragged" output);
          if !request_count <> 1 then
            fail_promise
              (Printf.sprintf "expected one request, got %d" !request_count)
          else (
            ignore
              (expect_named_contains "db ident" output.stdout
                 "user.property/Assignee-Xf-emnkZ");
            ignore
              (expect_named_not_contains "property type column" output.stdout
                 "logseq.property/type");
            ignore
              (expect_named_not_contains "node type value" output.stdout "node");
            ignore
              (expect_named_contains "display-width truncation" output.stdout
                 truncated_title);
            ignore (expect_named_not_contains "full title" output.stdout title);
            ignore (expect_created_at_column_aligned output.stdout);
            ignore
              (expect_named_contains "ragged placeholder" output.stdout "-");
            Js.Promise.resolve pass)));

  with_unicode test_promise "upsert task creates a tagged task with custom properties in one write"
    (fun suffix ->
      let writes = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            let contains search =
              Js.String.includes ~search (String.lowercase_ascii body)
            in
            match method_ with
            | "thread-api/pull" when contains "logseq.class/task" ->
                {|["^ ","~:db/id",77]|}
            | "thread-api/pull" when contains "user.property/estimate" ->
                {|["^ ","~:db/id",88,"~:db/ident","~:user.property/estimate","~:logseq.property/type","~:number"]|}
            | "thread-api/lookup-named" when contains "project" ->
                ({|[["^ ","~:db/id",201,"~:block/title","Project|} ^ suffix ^ {|","~:block/tags",[["^ ","~:db/ident","~:logseq.class/Tag"]]]]|})
            | "thread-api/lookup-named" when contains "home" ->
                {|[["^ ","~:db/id",42,"~:block/uuid","11111111-1111-1111-1111-111111111111","~:block/name","home"]]|}
            | "thread-api/apply-outliner-ops" ->
                incr writes;
                let ops =
                  Transit_melange.Transit.Json.(of_string body |> to_edn)
                  |> Melange_edn_melange.to_edn_string
                in
                expect_named_contains "insert" ops "logseq.outliner/insert-blocks-input";
                expect_named_contains "task tag" ops ":block/tags 77";
                expect_named_contains "additional tag" ops ":block/tags 201";
                expect_named_contains "task priority" ops "logseq.property/priority.high";
                expect_named_contains "estimate" ops ":user.property/estimate 60";
                {|["^ ","~:cli/created-block-ids",[10]]|}
            | _ ->
                fail_test ("unexpected request: " ^ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "-g"; ("alpha" ^ suffix); "-o"; "json"; "upsert"; "task";
                 "--target-page"; ("Home" ^ suffix); "--content"; ("Review" ^ suffix);
                 "--priority"; "high"; "--update-tags"; ({|["Project|} ^ suffix ^ {|"]|});
                 "--update-properties"; "{:user.property/estimate 60}" |]
          in
          expect_cli_exit_zero "create task" output;
          expect_named_contains "created id" output.stdout {|"result":[10]|};
          if !writes = 1 then Js.Promise.resolve pass
          else fail_promise "expected one write for task creation"));

  with_unicode test_promise "upsert task removes tags and properties while keeping the Task tag"
    (fun suffix ->
      let writes = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            match method_ with
            | "thread-api/pull" when Js.String.includes ~search:"logseq.class/Task" body ->
                {|["^ ","~:db/id",77]|}
            | "thread-api/pull" when Js.String.includes ~search:"user.property/estimate" body ->
                {|["^ ","~:db/id",88,"~:db/ident","~:user.property/estimate","~:logseq.property/type","~:number"]|}
            | "thread-api/pull" ->
                {|["^ ","~:db/id",42,"~:block/uuid","11111111-1111-1111-1111-111111111111","~:block/page",["^ ","~:db/id",1]]|}
            | "thread-api/lookup-named" ->
                ({|[["^ ","~:db/id",201,"~:block/title","Project|} ^ suffix ^ {|","~:block/tags",[["^ ","~:db/ident","~:logseq.class/Tag"]]]]|})
            | "thread-api/apply-outliner-ops" ->
                incr writes;
                let ops =
                  Transit_melange.Transit.Json.(of_string body |> to_edn)
                  |> Melange_edn_melange.to_edn_string
                in
                expect_named_contains "remove tag" ops "batch-delete-property-value";
                expect_named_contains "project id" ops ":block/tags 201";
                expect_named_contains "remove property" ops "batch-remove-property";
                expect_named_contains "estimate" ops "user.property/estimate";
                expect_named_contains "task tag" ops ":block/tags 77";
                "[]"
            | _ ->
                fail_test ("unexpected request: " ^ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "-g"; ("alpha" ^ suffix); "-o"; "json"; "upsert"; "task"; "--id"; "42";
                 "--remove-tags"; ({|["Project|} ^ suffix ^ {|"]|});
                 "--remove-properties"; "[:user.property/estimate]" |]
          in
          expect_cli_exit_zero "update task" output;
          if !writes = 1 then Js.Promise.resolve pass
          else fail_promise "expected one write for task update"));

  with_unicode test_promise "upsert task preserves the Task tag when clearing status by name"
    (fun suffix ->
      let server =
        invoke_server (fun method_ body ->
            match method_ with
            | "thread-api/pull" when Js.String.includes ~search:"logseq.class/Task" body ->
                {|["^ ","~:db/id",77]|}
            | "thread-api/lookup-named" ->
                {|[["^ ","~:db/id",75,"~:db/ident","~:logseq.property/status","~:logseq.property/type","~:default"]]|}
            | "thread-api/pull" ->
                {|["^ ","~:db/id",42,"~:block/uuid","11111111-1111-1111-1111-111111111111","~:block/page",["^ ","~:db/id",1]]|}
            | "thread-api/apply-outliner-ops" ->
                let ops =
                  Transit_melange.Transit.Json.(of_string body |> to_edn)
                  |> Melange_edn_melange.to_edn_string
                in
                expect_named_contains "task tag" ops ":block/tags 77";
                expect_named_contains "clear status" ops
                  ":logseq.property/status nil {:preserve-task-tag? true}";
                "[]"
            | _ ->
                fail_test ("unexpected request: " ^ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "-g"; ("alpha" ^ suffix); "-o"; "json"; "upsert"; "task"; "--id"; "42";
                 "--update-properties"; {|{"Status" nil}|} |]
          in
          Js.Promise.resolve (expect_cli_exit_zero "clear task status" output)));

  test_promise "upsert block and task reject property-history entities" (fun () ->
      let applies = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            match method_ with
            | "thread-api/q" ->
                "[\"~#list\",[\"~:logseq.property/status.todo\",\"~:logseq.property/status.doing\"]]"
            | "thread-api/pull" when Js.String.includes ~search:"logseq.class/Task" body ->
                {|["^ ","~:db/id",77]|}
            | "thread-api/pull" when Js.String.includes ~search:"logseq.property/priority" body ->
                {|["^ ","~:db/id",82,"~:db/ident","~:logseq.property/priority","~:logseq.property/type","~:default"]|}
            | "thread-api/get-property-closed-values" ->
                {|[["^ ","~:db/id",83,"~:db/ident","~:logseq.property/priority.low","~:block/title","low"]]|}
            | "thread-api/pull" when Js.String.includes ~search:"198" body ->
                {|["^ ","~:db/id",198,"~:block/uuid","~u66666666-6666-4666-8666-666666666198","~:logseq.property.history/block",["^ ","~:db/id",194]]|}
            | "thread-api/apply-outliner-ops" ->
                incr applies;
                "[]"
            | _ ->
                fail_test ("unexpected request: " ^ body);
                "")
      in
      with_server server (fun base_url ->
          let env = [| ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let* task_output =
            run_cli_p ~env
              [| "-g"; "alpha"; "-o"; "json"; "upsert"; "task"; "--id"; "198";
                 "--status"; "doing"; "--priority"; "low" |]
          in
          let* block_output =
            run_cli_p ~env
              [| "-g"; "alpha"; "-o"; "json"; "upsert"; "block"; "--id"; "198";
                 "--content"; "corrupt history" |]
          in
          if task_output.code = 0 then
            fail_test "task update must reject a property-history entity";
          if block_output.code = 0 then
            fail_test "block update must reject a property-history entity";
          ignore
            (expect_named_contains "task invalid-source" task_output.stdout
               {|"code":"invalid-source"|});
          ignore
            (expect_named_contains "block invalid-source" block_output.stdout
               {|"code":"invalid-source"|});
          if !applies = 0 then Js.Promise.resolve pass
          else fail_promise "property-history entity was mutated"));

  List.iter
    (fun (label, args, code) ->
      with_unicode test_promise ("upsert task rejects " ^ label ^ " before creating a page")
        (fun suffix ->
          let server =
            invoke_server (fun method_ body ->
                match method_ with
                | "thread-api/pull" when Js.String.includes ~search:"user.property/typo" body ->
                    "null"
                | "thread-api/pull" when Js.String.includes ~search:"logseq.property/priority" body ->
                    {|["^ ","~:db/id",82,"~:db/ident","~:logseq.property/priority","~:logseq.property/type","~:default"]|}
                | "thread-api/pull" when Js.String.includes ~search:"logseq.property/status" body ->
                    {|["^ ","~:db/id",75,"~:db/ident","~:logseq.property/status","~:logseq.property/type","~:default"]|}
                | "thread-api/pull" when Js.String.includes ~search:"~:block/tags" body ->
                    {|["^ ","~:db/id",23,"~:db/ident","~:block/tags","~:logseq.property/type","~:class"]|}
                | "thread-api/pull" -> {|["^ ","~:db/id",77]|}
                | "thread-api/lookup-named"
                  when Js.String.includes ~search:"missing" (String.lowercase_ascii body) -> "[]"
                | "thread-api/lookup-named"
                  when Js.String.includes ~search:"project" (String.lowercase_ascii body) ->
                    {|[["^ ","~:db/id",201,"~:block/title","Project","~:block/tags",[["^ ","~:db/ident","~:logseq.class/Tag"]]]]|}
                | "thread-api/lookup-named"
                  when Js.String.includes ~search:"task" (String.lowercase_ascii body) ->
                    {|[["^ ","~:db/id",77,"~:block/title","Task","~:block/tags",[["^ ","~:db/ident","~:logseq.class/Tag"]]]]|}
                | _ ->
                    fail_test ("unexpected request: " ^ body);
                    "")
          in
          with_server server (fun base_url ->
              let* output =
                run_cli_p ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                  (Array.append
                     [| "-g"; ("alpha" ^ suffix); "-o"; "json"; "upsert"; "task";
                        "--page"; ("New page" ^ suffix) |] args)
              in
              if output.code = 0 then fail_promise "expected a rejected task"
              else Js.Promise.resolve (expect_named_contains label output.stdout code))))
    [
      ("missing tag", [| "--update-tags"; {|["Missing"]|} |], "tag-not-found");
      ("Task removal", [| "--remove-tags"; {|["Task"]|} |], "invalid-options");
      ("tag replacement", [| "--update-properties"; "{:block/tags [201]}" |], "invalid-options");
      ("unknown property removal",
       [| "--remove-properties"; "[:user.property/typo]" |], "property-not-found");
      ("conflicting status clear",
       [| "--no-status"; "--update-properties"; "{:logseq.property/status nil}" |],
       "invalid-options");
      ("conflicting priority",
       [| "--priority"; "high"; "--remove-properties"; "[:logseq.property/priority]" |],
       "invalid-options");
      ("overlapping tag options",
       [| "--update-tags"; {|["Project"]|}; "--remove-tags"; {|["#Project"]|} |],
       "invalid-options");
      ("unknown property clear",
       [| "--update-properties"; "{:user.property/typo nil}" |], "property-not-found");
      ("overlapping property options",
       [| "--update-properties"; "{:logseq.property/priority nil}";
          "--remove-properties"; "[:logseq.property/priority]" |], "invalid-options");
      ("malformed updates", [| "--update-properties"; "[]" |], "invalid-options");
    ];

  with_unicode test_promise "upsert task sends scheduled and deadline as epoch millis"
    (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1 when method_ = "thread-api/q" ->
                "[\"~#list\",[\"~:logseq.property/status.todo\"]]"
            | 2
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:"logseq.class/Task" body ->
                "[\"^ \",\"~:db/id\",77]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:("taskhome" ^ suffix) (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\"]]"
            | 4
              when method_ = "thread-api/apply-outliner-ops" ->
                expect_named_contains "batch transaction label" body "~:apply-outliner-ops";
                if
                  Js.String.includes ~search:"2026-02-10T08:00:00.000Z" body
                  || Js.String.includes ~search:"2026-02-12T18:00:00.000Z" body
                then
                  fail_test
                    ("datetime task values must not be ISO strings: " ^ body);
                if
                  Js.String.includes ~search:"\\\"1770710400000\\\"" body
                  || Js.String.includes ~search:"\\\"1770919200000\\\"" body
                then
                  fail_test
                    ("datetime task values must be JSON numbers: " ^ body);
                if
                  not
                    (Js.String.includes ~search:"1770710400000" body
                    && Js.String.includes ~search:"1770919200000" body)
                then fail_test ("missing epoch millis task values: " ^ body);
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "task";
                "--page";
                ("TaskHome" ^ suffix);
                "--status";
                "todo";
                "--priority";
                "high";
                "--scheduled";
                "2026-02-10T08:00:00.000Z";
                "--deadline";
                "2026-02-12T18:00:00.000Z";
              |]
          in
          ignore (expect_cli_exit_zero "upsert task datetime" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise "upsert page reports missing update property name" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/pull"
                   && not (Js.String.includes ~search:("missing-prop" ^ suffix) body) ->
                "[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"atomicpage\"]"
            | 2
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:("missing-prop" ^ suffix) body ->
                "null"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:("missing-prop" ^ suffix) (String.lowercase_ascii body) ->
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "page";
                "--id";
                "42";
                "--update-properties";
                ("{:missing-prop" ^ suffix ^ " \"value\"}");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected missing update property to fail\n" ^ output.stdout)
          else if
            not (Js.String.includes ~search:"property-not-found" output.stdout)
          then
            fail_promise
              ("missing property code\nstdout:\n" ^ output.stdout
             ^ "\nstderr:\n" ^ output.stderr)
          else if not (Js.String.includes ~search:("missing-prop" ^ suffix) output.stdout)
          then
            fail_promise
              ("missing property name\nstdout:\n" ^ output.stdout
             ^ "\nstderr:\n" ^ output.stderr)
          else if
            not
              (Js.String.includes ~search:"\"option\":\"--update-properties\""
                 output.stdout)
          then
            fail_promise
              ("missing property option context\nstdout:\n" ^ output.stdout
             ^ "\nstderr:\n" ^ output.stderr)
          else if
            not
              (Js.String.includes ~search:"\"phase\":\"resolve-options\""
                 output.stdout)
          then
            fail_promise
              ("missing property phase context\nstdout:\n" ^ output.stdout
             ^ "\nstderr:\n" ^ output.stderr)
          else Js.Promise.resolve pass));

  with_unicode test_promise "upsert tag applies schema property outliner ops" (fun suffix ->
      let step = ref 0 in
      let add_ident = "user.property/status" in
      let remove_ident = "user.property/owner" in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project" (String.lowercase_ascii body) ->
                "[]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"status" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/status\",\"~:logseq.property/type\",\"default\"]]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"owner" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",78,\"~:db/ident\",\"~:user.property/owner\",\"~:logseq.property/type\",\"default\"]]"
            | 4
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"create-page" body) then
                  fail_test ("missing tag create op: " ^ body);
                if not (Js.String.includes ~search:"class-add-property" body)
                then fail_test ("missing class-add-property op: " ^ body);
                if not (Js.String.includes ~search:"class-remove-property" body)
                then fail_test ("missing class-remove-property op: " ^ body);
                if not (Js.String.includes ~search:add_ident body) then
                  fail_test ("missing add property ident: " ^ body);
                if not (Js.String.includes ~search:remove_ident body) then
                  fail_test ("missing remove property ident: " ^ body);
                "[]"
            | 5
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u22222222-2222-4222-8222-222222222222\",\"~:block/name\",\"project\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--add-properties";
                "[\"status\"]";
                "--remove-properties";
                "[\"owner\"]";
              |]
          in
          ignore (expect_cli_exit_zero "upsert tag schema properties" output);
          if !step = 5 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected five invoke requests, got %d" !step)));

  with_unicode test_promise "upsert tag resolves extends and remove-extends by tag name"
    (fun suffix ->
      let step = ref 0 in
      let tag_uuid = "33333333-3333-4333-8333-333333333333" in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u33333333-3333-4333-8333-333333333333\",\"~:block/name\",\"project\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"parent"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",81,\"~:block/name\",\"parent\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"legacy"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",82,\"~:block/name\",\"legacy\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 4 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"batch-set-property" body)
                then fail_test ("missing batch-set-property op: " ^ body);
                if
                  not
                    (Js.String.includes ~search:"batch-delete-property-value"
                       body)
                then
                  fail_test
                    ("missing batch-delete-property-value op: " ^ body);
                if
                  not
                    (Js.String.includes
                       ~search:"logseq.property.class/extends" body)
                then fail_test ("missing class/extends attr: " ^ body);
                if not (Js.String.includes ~search:tag_uuid body) then
                  fail_test ("missing tag uuid: " ^ body);
                if not (Js.String.includes ~search:"81" body) then
                  fail_test ("missing resolved parent id 81: " ^ body);
                if not (Js.String.includes ~search:"82" body) then
                  fail_test ("missing resolved removed parent id 82: " ^ body);
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--extends";
                ("[\"Parent" ^ suffix ^ "\"]");
                "--remove-extends";
                ("[\"Legacy" ^ suffix ^ "\"]");
              |]
          in
          ignore (expect_cli_exit_zero "upsert tag extends" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise "upsert tag reports missing extends tag name" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u33333333-3333-4333-8333-333333333333\",\"~:block/name\",\"project\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:("missing-parent" ^ suffix)
                        (String.lowercase_ascii body) ->
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--extends";
                ("[\"missing-parent" ^ suffix ^ "\"]");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected missing extends tag to fail\n" ^ output.stdout)
          else if not (Js.String.includes ~search:"tag-not-found" output.stdout)
          then fail_promise ("missing tag-not-found code\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"\"option\":\"--extends\""
                 output.stdout)
          then
            fail_promise ("missing --extends context\n" ^ output.stdout)
          else if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  Array.iter
    (fun (label, args, expected) ->
      with_unicode test_promise ("upsert property " ^ label) (fun suffix ->
          let written = ref false in
          let server =
            invoke_server (fun method_ body ->
                match method_ with
                | "thread-api/lookup-named" -> "[]"
                | "thread-api/pull" ->
                    "[\"^ \",\"~:db/id\",42,\"~:db/ident\",\"~:user.property/score\",\"~:logseq.property/type\",\"~:number\"]"
                | "thread-api/apply-outliner-ops" ->
                    written := true;
                    (match expected with
                    | Some position ->
                        expect_named_contains label body
                          ("\"~:logseq.property/ui-position\",\"~:" ^ position ^ "\"")
                    | None ->
                        if Js.String.includes ~search:"logseq.property/ui-position" body
                        then fail_test ("unexpected position update: " ^ body));
                    "[\"^ \",\"~:result\",[\"^ \",\"~:db/id\",42]]"
                | _ ->
                    fail_test ("unexpected request: " ^ method_);
                    "")
          in
          with_server server (fun base_url ->
              let* output =
                run_cli_p
                  ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                  (Array.append [| "-g"; ("alpha" ^ suffix); "upsert"; "property" |] args)
              in
              ignore (expect_cli_exit_zero label output);
              if !written then Js.Promise.resolve pass
              else fail_promise "missing property write")))
    [|
      ( "sets position on creation",
        [| "--name"; "Score"; "--type"; "number"; "--ui-position"; "block-right" |],
        Some "block-right" );
      ( "updates position alone",
        [| "--id"; "42"; "--ui-position"; "block-left" |], Some "block-left" );
      ( "moves the property below the block",
        [| "--id"; "42"; "--ui-position"; "block-below" |], Some "block-below" );
      ( "restores the default position",
        [| "--id"; "42"; "--ui-position"; "properties" |], Some "properties" );
      ( "leaves an omitted position alone",
        [| "--id"; "42"; "--hide"; "true" |], None );
    |];

  with_unicode test_promise "upsert property resolves classes by tag name" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"owner"
                        (String.lowercase_ascii body) ->
                "[]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"person"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",91,\"~:block/name\",\"person\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 3 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"upsert-property" body) then
                  fail_test ("missing upsert-property op: " ^ body);
                if
                  not (Js.String.includes ~search:"logseq.property/classes" body)
                then fail_test ("missing property/classes attr: " ^ body);
                if not (Js.String.includes ~search:"\"~:node\"" body) then
                  fail_test ("missing node property type: " ^ body);
                if not (Js.String.includes ~search:"91" body) then
                  fail_test ("missing resolved class id 91: " ^ body);
                "[\"^ \",\"~:result\",[\"^ \",\"~:db/id\",99]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--name";
                "owner";
                "--type";
                "node";
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          ignore (expect_cli_exit_zero "upsert property classes" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert tag resolves extends and remove-extends UUID selectors via lookup \
     ref" (fun suffix ->
      let step = ref 0 in
      let tag_uuid = "33333333-3333-4333-8333-333333333333" in
      let parent_uuid = "44444444-4444-4444-8444-444444444444" in
      let legacy_uuid = "55555555-5555-4555-8555-555555555555" in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u33333333-3333-4333-8333-333333333333\",\"~:block/name\",\"project\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 2 when method_ = "thread-api/pull" ->
                let args =
                  Transit_melange.Transit.Json.(of_string body |> to_edn)
                in
                let lookup =
                  Option.bind (Edn_util.as_seq args) (fun v ->
                      if Vec.length v >= 3 then Some (Vec.nth v 2) else None)
                in
                let lookup_ok =
                  match Option.bind lookup Edn_util.as_seq with
                  | Some pair when Vec.length pair = 2 ->
                      Option.bind (Edn_util.as_keyword_t (Vec.nth pair 0))
                        (fun k -> Some (Edn_util.keyword_to_string k))
                      = Some "block/uuid"
                      && Edn_util.as_string_like (Vec.nth pair 1)
                         = Some parent_uuid
                  | _ -> false
                in
                if not lookup_ok then
                  fail_test ("missing block/uuid lookup ref for extends: " ^ body);
                "[\"^ \",\"~:db/id\",81,\"~:block/name\",\"parent\",\"~:block/tags\",[[\"^ \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]"
            | 3 when method_ = "thread-api/pull" ->
                let args =
                  Transit_melange.Transit.Json.(of_string body |> to_edn)
                in
                let lookup =
                  Option.bind (Edn_util.as_seq args) (fun v ->
                      if Vec.length v >= 3 then Some (Vec.nth v 2) else None)
                in
                let lookup_ok =
                  match Option.bind lookup Edn_util.as_seq with
                  | Some pair when Vec.length pair = 2 ->
                      Option.bind (Edn_util.as_keyword_t (Vec.nth pair 0))
                        (fun k -> Some (Edn_util.keyword_to_string k))
                      = Some "block/uuid"
                      && Edn_util.as_string_like (Vec.nth pair 1)
                         = Some legacy_uuid
                  | _ -> false
                in
                if not lookup_ok then
                  fail_test
                    ("missing block/uuid lookup ref for remove-extends: " ^ body);
                "[\"^ \",\"~:db/id\",82,\"~:block/name\",\"legacy\",\"~:block/tags\",[[\"^ \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]"
            | 4 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:tag_uuid body) then
                  fail_test ("missing tag uuid: " ^ body);
                if not (Js.String.includes ~search:"81" body) then
                  fail_test ("missing resolved parent id 81: " ^ body);
                if not (Js.String.includes ~search:"82" body) then
                  fail_test ("missing resolved legacy id 82: " ^ body);
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--extends";
                "[\"" ^ parent_uuid ^ "\"]";
                "--remove-extends";
                "[#uuid \"" ^ legacy_uuid ^ "\"]";
              |]
          in
          ignore (expect_cli_exit_zero "upsert tag extends uuid" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise "upsert property resolves classes UUID selectors via lookup ref"
    (fun suffix ->
      let step = ref 0 in
      let person_uuid = "66666666-6666-4666-8666-666666666666" in
      let team_uuid = "77777777-7777-4777-8777-777777777777" in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"owner"
                        (String.lowercase_ascii body) ->
                "[]"
            | 2 when method_ = "thread-api/pull" ->
                let args =
                  Transit_melange.Transit.Json.(of_string body |> to_edn)
                in
                let lookup =
                  Option.bind (Edn_util.as_seq args) (fun v ->
                      if Vec.length v >= 3 then Some (Vec.nth v 2) else None)
                in
                let lookup_ok =
                  match Option.bind lookup Edn_util.as_seq with
                  | Some pair when Vec.length pair = 2 ->
                      Option.bind (Edn_util.as_keyword_t (Vec.nth pair 0))
                        (fun k -> Some (Edn_util.keyword_to_string k))
                      = Some "block/uuid"
                      && Edn_util.as_string_like (Vec.nth pair 1)
                         = Some person_uuid
                  | _ -> false
                in
                if not lookup_ok then
                  fail_test ("missing block/uuid lookup ref for class 1: " ^ body);
                "[\"^ \",\"~:db/id\",91,\"~:block/name\",\"person\",\"~:block/tags\",[[\"^ \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]"
            | 3 when method_ = "thread-api/pull" ->
                let args =
                  Transit_melange.Transit.Json.(of_string body |> to_edn)
                in
                let lookup =
                  Option.bind (Edn_util.as_seq args) (fun v ->
                      if Vec.length v >= 3 then Some (Vec.nth v 2) else None)
                in
                let lookup_ok =
                  match Option.bind lookup Edn_util.as_seq with
                  | Some pair when Vec.length pair = 2 ->
                      Option.bind (Edn_util.as_keyword_t (Vec.nth pair 0))
                        (fun k -> Some (Edn_util.keyword_to_string k))
                      = Some "block/uuid"
                      && Edn_util.as_string_like (Vec.nth pair 1)
                         = Some team_uuid
                  | _ -> false
                in
                if not lookup_ok then
                  fail_test ("missing block/uuid lookup ref for class 2: " ^ body);
                "[\"^ \",\"~:db/id\",92,\"~:block/name\",\"team\",\"~:block/tags\",[[\"^ \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]"
            | 4 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"91" body) then
                  fail_test ("missing resolved class id 91: " ^ body);
                if not (Js.String.includes ~search:"92" body) then
                  fail_test ("missing resolved class id 92: " ^ body);
                "[\"^ \",\"~:result\",[\"^ \",\"~:db/id\",99]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--name";
                "owner";
                "--type";
                "node";
                "--classes";
                "[\"" ^ person_uuid ^ "\" #uuid \"" ^ team_uuid ^ "\"]";
              |]
          in
          ignore (expect_cli_exit_zero "upsert property classes uuid" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert tag create with missing extends does not create the tag" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project"
                        (String.lowercase_ascii body) ->
                "[]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"missing parent"
                        (String.lowercase_ascii body) ->
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--extends";
                ("[\"Missing Parent" ^ suffix ^ "\"]");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected missing extends on create to fail\n" ^ output.stdout)
          else if not (Js.String.includes ~search:"tag-not-found" output.stdout)
          then fail_promise ("missing tag-not-found code\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"\"option\":\"--extends\""
                 output.stdout)
          then fail_promise ("missing --extends context\n" ^ output.stdout)
          else if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert tag rename with missing extends does not rename the tag" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1 when method_ = "thread-api/pull" ->
                "[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u33333333-3333-4333-8333-333333333333\",\"~:block/name\",\"old-tag\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"new-tag"
                        (String.lowercase_ascii body) ->
                "[]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"missing parent"
                        (String.lowercase_ascii body) ->
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--id";
                "42";
                "--name";
                ("New-Tag" ^ suffix);
                "--extends";
                ("[\"Missing Parent" ^ suffix ^ "\"]");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected missing extends on rename to fail\n" ^ output.stdout)
          else if not (Js.String.includes ~search:"tag-not-found" output.stdout)
          then fail_promise ("missing tag-not-found code\n" ^ output.stdout)
          else if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise "upsert property rejects non-tag page id in --classes" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"owner"
                        (String.lowercase_ascii body) ->
                "[]"
            | 2 when method_ = "thread-api/pull" ->
                "[\"^ \",\"~:db/id\",55,\"~:block/name\",\"ordinary-page\"]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--name";
                "owner";
                "--type";
                "node";
                "--classes";
                "[55]";
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected non-tag page id in --classes to fail\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"upsert-id-type-mismatch"
                 output.stdout)
          then
            fail_promise
              ("missing upsert-id-type-mismatch code\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"\"option\":\"--classes\""
                 output.stdout)
          then fail_promise ("missing --classes context\n" ^ output.stdout)
          else if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert property with --classes without --type defaults new property to \
     node" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:("rel" ^ suffix)
                        (String.lowercase_ascii body) ->
                "[]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"person"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",91,\"~:block/name\",\"person\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 3 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"upsert-property" body) then
                  fail_test ("missing upsert-property op: " ^ body);
                if not (Js.String.includes ~search:"logseq.property/type" body)
                then fail_test ("missing property/type attr: " ^ body);
                if not (Js.String.includes ~search:"\"~:node\"" body) then
                  fail_test ("expected default node property type: " ^ body);
                if
                  not (Js.String.includes ~search:"logseq.property/classes" body)
                then fail_test ("missing property/classes attr: " ^ body);
                if not (Js.String.includes ~search:"91" body) then
                  fail_test ("missing resolved class id 91: " ^ body);
                "[\"^ \",\"~:result\",[\"^ \",\"~:db/id\",101]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--name";
                ("rel" ^ suffix);
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          ignore (expect_cli_exit_zero "upsert property classes default node" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise "upsert property rejects --classes with explicit non-node --type"
    (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            fail_test
              (Printf.sprintf "unexpected request at step %d: %s %s" !step
                 method_ body);
            "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--name";
                ("rel" ^ suffix);
                "--type";
                "number";
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected non-node --type with --classes to fail\n" ^ output.stdout)
          else if
            not (Js.String.includes ~search:"invalid-options" output.stdout)
          then fail_promise ("missing invalid-options code\n" ^ output.stdout)
          else if
            not
              (Js.String.includes
                 ~search:"--classes is only valid for node properties"
                 output.stdout)
          then
            fail_promise ("missing node-only error message\n" ^ output.stdout)
          else if !step = 0 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected zero invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert property rejects --classes when updating existing non-node \
     property by id" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1 when method_ = "thread-api/pull" ->
                "[\"^ \
                 \",\"~:db/id\",42,\"~:db/ident\",\"~:user.property/score\",\"~:logseq.property/type\",\"~:number\"]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--id";
                "42";
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected updating non-node property by id with --classes to \
                fail\n" ^ output.stdout)
          else if
            not (Js.String.includes ~search:"invalid-options" output.stdout)
          then fail_promise ("missing invalid-options code\n" ^ output.stdout)
          else if
            not
              (Js.String.includes
                 ~search:"--classes is only valid for node properties"
                 output.stdout)
          then
            fail_promise ("missing node-only error message\n" ^ output.stdout)
          else if !step = 1 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected one invoke request, got %d" !step)));

  with_unicode test_promise
    "upsert property rejects --classes when updating existing non-node \
     property by name" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:("score" ^ suffix)
                        (String.lowercase_ascii body) ->
                ("[[\"^ \
                 \",\"~:db/id\",42,\"~:db/ident\",\"~:user.property/score" ^ suffix ^ "\",\"~:logseq.property/type\",\"~:number\"]]")
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--name";
                ("score" ^ suffix);
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected updating non-node property by name with --classes to \
                fail\n" ^ output.stdout)
          else if
            not (Js.String.includes ~search:"invalid-options" output.stdout)
          then fail_promise ("missing invalid-options code\n" ^ output.stdout)
          else if
            not
              (Js.String.includes
                 ~search:"--classes is only valid for node properties"
                 output.stdout)
          then
            fail_promise ("missing node-only error message\n" ^ output.stdout)
          else if !step = 1 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected one invoke request, got %d" !step)));

  with_unicode test_promise
    "upsert property updates existing node property classes by id without \
     --type" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1 when method_ = "thread-api/pull" ->
                "[\"^ \
                 \",\"~:db/id\",42,\"~:db/ident\",\"~:user.property/owner\",\"~:logseq.property/type\",\"~:node\"]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"person"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",91,\"~:block/name\",\"person\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 3 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"upsert-property" body) then
                  fail_test ("missing upsert-property op: " ^ body);
                if
                  not (Js.String.includes ~search:"user.property/owner" body)
                then fail_test ("missing existing property ident: " ^ body);
                if
                  not (Js.String.includes ~search:"logseq.property/classes" body)
                then fail_test ("missing property/classes attr: " ^ body);
                if not (Js.String.includes ~search:"91" body) then
                  fail_test ("missing resolved class id 91: " ^ body);
                "[\"^ \",\"~:result\",[\"^ \",\"~:db/id\",42]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--id";
                "42";
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert node property classes by id" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert property updates existing node property classes by name without \
     --type" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"owner"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:db/ident\",\"~:user.property/owner\",\"~:logseq.property/type\",\"~:node\"]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"person"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",91,\"~:block/name\",\"person\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 3 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"upsert-property" body) then
                  fail_test ("missing upsert-property op: " ^ body);
                if
                  not (Js.String.includes ~search:"user.property/owner" body)
                then fail_test ("missing existing property ident: " ^ body);
                if
                  not (Js.String.includes ~search:"logseq.property/classes" body)
                then fail_test ("missing property/classes attr: " ^ body);
                if not (Js.String.includes ~search:"91" body) then
                  fail_test ("missing resolved class id 91: " ^ body);
                "[\"^ \",\"~:result\",[\"^ \",\"~:db/id\",42]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--name";
                "owner";
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert node property classes by name" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert property allows converting existing non-node property to node with \
     --type node and --classes" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1 when method_ = "thread-api/pull" ->
                "[\"^ \
                 \",\"~:db/id\",42,\"~:db/ident\",\"~:user.property/score\",\"~:logseq.property/type\",\"~:number\"]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"person"
                        (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",91,\"~:block/name\",\"person\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 3 when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"upsert-property" body) then
                  fail_test ("missing upsert-property op: " ^ body);
                if not (Js.String.includes ~search:"\"~:node\"" body) then
                  fail_test ("missing node property type: " ^ body);
                if
                  not (Js.String.includes ~search:"logseq.property/classes" body)
                then fail_test ("missing property/classes attr: " ^ body);
                if not (Js.String.includes ~search:"91" body) then
                  fail_test ("missing resolved class id 91: " ^ body);
                "[\"^ \",\"~:result\",[\"^ \",\"~:db/id\",42]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "property";
                "--id";
                "42";
                "--type";
                "node";
                "--classes";
                ("[\"Person" ^ suffix ^ "\"]");
              |]
          in
          ignore
            (expect_cli_exit_zero "convert property to node with classes" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise "upsert tag rejects non-tag page id in --extends" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project"
                        (String.lowercase_ascii body) ->
                "[]"
            | 2 when method_ = "thread-api/pull" ->
                "[\"^ \",\"~:db/id\",55,\"~:block/name\",\"ordinary-page\"]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s %s" !step
                     method_ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--extends";
                "[55]";
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected non-tag page id in --extends to fail\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"upsert-id-type-mismatch"
                 output.stdout)
          then
            fail_promise
              ("missing upsert-id-type-mismatch code\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"\"option\":\"--extends\""
                 output.stdout)
          then fail_promise ("missing --extends context\n" ^ output.stdout)
          else if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  with_unicode test_promise "upsert tag reports missing schema property name" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u22222222-2222-4222-8222-222222222222\",\"~:block/name\",\"project\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:("missing-prop" ^ suffix) (String.lowercase_ascii body) ->
                "[]"
            | 3
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:("missing-prop" ^ suffix) body ->
                "null"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--add-properties";
                ("[\"missing-prop" ^ suffix ^ "\"]");
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected missing tag schema property to fail\n" ^ output.stdout)
          else if
            not (Js.String.includes ~search:"property-not-found" output.stdout)
          then fail_promise ("missing property code\nstdout:\n" ^ output.stdout)
          else if not (Js.String.includes ~search:("missing-prop" ^ suffix) output.stdout)
          then fail_promise ("missing property name\nstdout:\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"\"option\":\"--add-properties\""
                 output.stdout)
          then
            fail_promise
              ("missing add-properties context\nstdout:\n" ^ output.stdout)
          else if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise "upsert tag reports missing schema property ident" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"project" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u22222222-2222-4222-8222-222222222222\",\"~:block/name\",\"project\",\"~:block/tags\",[[\"^ \
                 \",\"~:db/ident\",\"~:logseq.class/Tag\"]]]]"
            | 2
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:"user.property/missing-prop"
                        body ->
                "null"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "tag";
                "--name";
                ("Project" ^ suffix);
                "--add-properties";
                "[:user.property/missing-prop]";
              |]
          in
          if output.code = 0 then
            fail_promise
              ("expected missing tag schema property to fail\n" ^ output.stdout)
          else if
            not (Js.String.includes ~search:"property-not-found" output.stdout)
          then fail_promise ("missing property code\nstdout:\n" ^ output.stdout)
          else if not (Js.String.includes ~search:"missing-prop" output.stdout)
          then fail_promise ("missing property ident\nstdout:\n" ^ output.stdout)
          else if
            not
              (Js.String.includes ~search:"\"option\":\"--add-properties\""
                 output.stdout)
          then
            fail_promise
              ("missing add-properties context\nstdout:\n" ^ output.stdout)
          else if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert page resolves unqualified update property keywords by name"
    (fun suffix ->
      let step = ref 0 in
      let property_ident = "user.property/node-prop" in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/pull"
                   && not (Js.String.includes ~search:"node-prop" body) ->
                "[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"nodehome\"]"
            | 2
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:"node-prop" body ->
                "null"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"node-prop" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/node-prop\",\"~:logseq.property/type\",\"default\"]]"
            | 4
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing resolved property ident: " ^ body);
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "page";
                "--id";
                "42";
                "--update-properties";
                "{:node-prop \"v\"}";
              |]
          in
          ignore (expect_cli_exit_zero "upsert page property by name" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert page resolves node property string and bracketed page names to page id"
    (fun suffix ->
      let run_case raw_value =
        let apply_body = ref None in
        let server =
          invoke_server (fun method_ body ->
              if
                method_ = "thread-api/pull"
                && Js.String.includes ~search:"user.property/owner" body
              then
                "[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/owner\",\"~:logseq.property/type\",\"~:node\"]"
              else if method_ = "thread-api/pull" then
                "[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"a\"]"
              else if
                method_ = "thread-api/lookup-named"
                && Js.String.includes ~search:("\"B" ^ suffix ^ "\"") body
              then
                ("[[\"^ \
                 \",\"~:db/id\",193,\"~:block/uuid\",\"22222222-2222-4222-8222-222222222222\",\"~:block/name\",\"b\",\"~:block/title\",\"B" ^ suffix ^ "\"]]")
              else if method_ = "thread-api/apply-outliner-ops" then (
                apply_body := Some body;
                "[]")
              else (
                fail_test ("unexpected request: " ^ method_ ^ " " ^ body);
                ""))
        in
        with_server server (fun base_url ->
            let* output =
              run_cli_p
                ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                [|
                  "--graph";
                  ("alpha" ^ suffix);
                  "--output";
                  "json";
                  "upsert";
                  "page";
                  "--id";
                  "42";
                  "--update-properties";
                  "{:user.property/owner " ^ quoted_edn raw_value ^ "}";
                |]
            in
            ignore (expect_cli_exit_zero ("node property " ^ raw_value) output);
            match !apply_body with
            | None -> fail_promise "missing apply-outliner-ops call"
            | Some body ->
                expect_named_contains "property ident" body
                  "user.property/owner";
                expect_named_contains "resolved page id" body "193";
                expect_named_not_contains "raw page name leaked" body
                  (quoted_edn raw_value);
                Js.Promise.resolve pass)
      in
      let* _ = run_case ("B" ^ suffix) in
      run_case ("[[B" ^ suffix ^ "]]"));

  with_unicode test_promise
    "upsert page rejects missing or recycled page for node property"
    (fun suffix ->
      let run_missing_case lookup_response =
        let apply_called = ref false in
        let server =
          invoke_server (fun method_ body ->
              if
                method_ = "thread-api/pull"
                && Js.String.includes ~search:"user.property/owner" body
              then
                "[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/owner\",\"~:logseq.property/type\",\"~:node\"]"
              else if method_ = "thread-api/pull" then
                "[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"a\"]"
              else if method_ = "thread-api/lookup-named" then lookup_response
              else if method_ = "thread-api/apply-outliner-ops" then (
                apply_called := true;
                "[]")
              else (
                fail_test ("unexpected request: " ^ method_ ^ " " ^ body);
                ""))
        in
        with_server server (fun base_url ->
            let* output =
              run_cli_p
                ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                [|
                  "--graph";
                  ("alpha" ^ suffix);
                  "--output";
                  "json";
                  "upsert";
                  "page";
                  "--id";
                  "42";
                  "--update-properties";
                  ("{:user.property/owner \"Missing" ^ suffix ^ "\"}");
                |]
            in
            if output.code = 0 then
              fail_promise ("expected page-not-found error\n" ^ output.stdout)
            else if !apply_called then
              fail_promise "apply-outliner-ops must not run when page is missing"
            else (
              expect_named_contains "page-not-found error code" output.stdout
                "\"code\":\"page-not-found\"";
              Js.Promise.resolve pass))
      in
      let* _ = run_missing_case "[]" in
      run_missing_case
        "[[\"^ \
         \",\"~:db/id\",193,\"~:block/name\",\"missing\",\"~:logseq.property/deleted-at\",1700000000000]]");

  with_unicode test_promise
    "update block resolves many-valued node property list of page names"
    (fun suffix ->
      let apply_body = ref None in
      let server =
        invoke_server (fun method_ body ->
            if
              method_ = "thread-api/pull"
              && Js.String.includes ~search:"user.property/owners" body
            then
              "[\"^ \
               \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/owners\",\"~:logseq.property/type\",\"~:node\"]"
            else if method_ = "thread-api/pull" then
              "[\"^ \
               \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/title\",\"Task\",\"~:block/page\",[\"^ \",\"~:db/id\",1]]"
            else if
              method_ = "thread-api/lookup-named"
              && Js.String.includes ~search:("\"B" ^ suffix ^ "\"") body
            then
              "[[\"^ \
               \",\"~:db/id\",193,\"~:block/uuid\",\"22222222-2222-4222-8222-222222222222\",\"~:block/name\",\"b\"]]"
            else if
              method_ = "thread-api/lookup-named"
              && Js.String.includes ~search:("\"C" ^ suffix ^ "\"") body
            then
              "[[\"^ \
               \",\"~:db/id\",194,\"~:block/uuid\",\"33333333-3333-4333-8333-333333333333\",\"~:block/name\",\"c\"]]"
            else if method_ = "thread-api/apply-outliner-ops" then (
              apply_body := Some body;
              "[]")
            else (
              fail_test ("unexpected request: " ^ method_ ^ " " ^ body);
              ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--id";
                "42";
                "--update-properties";
                ("{:user.property/owners [\"B" ^ suffix ^ "\" \"[[C" ^ suffix ^ "]]\"]}");
              |]
          in
          ignore (expect_cli_exit_zero "update block many node property" output);
          match !apply_body with
          | None -> fail_promise "missing apply-outliner-ops call"
          | Some body ->
              expect_named_contains "owners ident" body "user.property/owners";
              expect_named_contains "resolved page ids" body "[193,194]";
              Js.Promise.resolve pass));

  with_unicode test_promise
    "upsert block create resolves inline node property page name to page id"
    (fun suffix ->
      let apply_body = ref None in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Owned item|} ^ suffix ^ {|","~:properties",[["owner","[[B|} ^ suffix ^ {|]]"]],"~:children",[]]]|})
            else if
              method_ = "thread-api/lookup-named"
              && Js.String.includes ~search:"\"property\"" body
            then
              "[[\"^ \
               \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/owner\",\"~:logseq.property/type\",\"~:node\"]]"
            else if
              method_ = "thread-api/lookup-named"
              && Js.String.includes ~search:("\"B" ^ suffix ^ "\"") body
            then
              "[[\"^ \
               \",\"~:db/id\",193,\"~:block/uuid\",\"22222222-2222-4222-8222-222222222222\",\"~:block/name\",\"b\"]]"
            else if
              method_ = "thread-api/lookup-named"
              && Js.String.includes ~search:("\"Home" ^ suffix ^ "\"") body
            then
              "[[\"^ \
               \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            else if method_ = "thread-api/apply-outliner-ops" then (
              apply_body := Some body;
              "[\"^ \",\"~:cli/created-block-ids\",[10]]")
            else (
              fail_test ("unexpected request: " ^ method_ ^ " " ^ body);
              ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Owned item" ^ suffix ^ "\n  owner:: [[B" ^ suffix ^ "]]");
              |]
          in
          ignore (expect_cli_exit_zero "upsert block inline node page" output);
          match !apply_body with
          | None -> fail_promise "missing apply-outliner-ops call"
          | Some body ->
              expect_named_contains "owner ident" body "user.property/owner";
              expect_named_contains "resolved page id" body "193";
              expect_named_not_contains "bracketed page leaked" body ("[[B" ^ suffix ^ "]]");
              Js.Promise.resolve pass));

  with_unicode test_promise
    "upsert page strips wiki brackets for page-typed property values"
    (fun suffix ->
      let apply_body = ref None in
      let server =
        invoke_server (fun method_ body ->
            if
              method_ = "thread-api/pull"
              && Js.String.includes ~search:"user.property/target-page" body
            then
              "[\"^ \
               \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/target-page\",\"~:logseq.property/type\",\"~:page\"]"
            else if method_ = "thread-api/pull" then
              "[\"^ \
               \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"a\"]"
            else if method_ = "thread-api/apply-outliner-ops" then (
              apply_body := Some body;
              "[]")
            else (
              fail_test ("unexpected request: " ^ method_ ^ " " ^ body);
              ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "page";
                "--id";
                "42";
                "--update-properties";
                ("{:user.property/target-page \"[[B" ^ suffix ^ "]]\"}");
              |]
          in
          ignore (expect_cli_exit_zero "page property brackets" output);
          match !apply_body with
          | None -> fail_promise "missing apply-outliner-ops call"
          | Some body ->
              expect_named_contains "stripped page name" body ("\"B" ^ suffix ^ "\"");
              expect_named_not_contains "brackets leaked" body ("[[B" ^ suffix ^ "]]");
              Js.Promise.resolve pass));

  with_unicode test_promise
    "upsert block preserves literal two-string vectors on text properties"
    (fun suffix ->
      let run_case first_item =
        let apply_body = ref None in
        let server =
          invoke_server (fun method_ body ->
              if
                method_ = "thread-api/pull"
                && Js.String.includes ~search:"user.property/labels" body
              then
                "[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/labels\",\"~:logseq.property/type\",\"~:default\"]"
              else if
                method_ = "thread-api/pull"
                && Js.String.includes ~search:"42" body
              then
                "[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/title\",\"Item\",\"~:block/page\",[\"^ \",\"~:db/id\",1]]"
              else if method_ = "thread-api/apply-outliner-ops" then (
                apply_body := Some body;
                "[]")
              else (
                fail_test ("unexpected request: " ^ method_ ^ " " ^ body);
                ""))
        in
        with_server server (fun base_url ->
            let* output =
              run_cli_p
                ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                [|
                  "--graph";
                  ("alpha" ^ suffix);
                  "--output";
                  "json";
                  "upsert";
                  "block";
                  "--id";
                  "42";
                  "--update-properties";
                  Printf.sprintf "{:user.property/labels [%S \"Example%s\"]}"
                    first_item suffix;
                |]
            in
            ignore
              (expect_cli_exit_zero ("literal vector " ^ first_item) output);
            match !apply_body with
            | None -> fail_promise "missing apply-outliner-ops call"
            | Some body ->
                expect_named_contains "first literal string" body
                  (Printf.sprintf "%S" first_item);
                expect_named_contains "second literal string" body ("\"Example" ^ suffix ^ "\"");
                Js.Promise.resolve pass)
      in
      let* _ = run_case "block/uuid" in
      run_case "block/name");

  with_unicode test_promise
    "upsert page resolves namespace node property via live-page lookup"
    (fun suffix ->
      let apply_body = ref None in
      let server =
        invoke_server (fun method_ body ->
            if
              method_ = "thread-api/pull"
              && Js.String.includes ~search:"user.property/owner" body
            then
              "[\"^ \
               \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/owner\",\"~:logseq.property/type\",\"~:node\"]"
            else if method_ = "thread-api/pull" then
              "[\"^ \
               \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"a\"]"
            else if
              method_ = "thread-api/lookup-named"
              && Js.String.includes ~search:"\"live-page\"" body
              && Js.String.includes ~search:("\"Projects/Alpha" ^ suffix ^ "\"") body
            then
              "[[\"^ \
               \",\"~:db/id\",193,\"~:block/uuid\",\"22222222-2222-4222-8222-222222222222\",\"~:block/name\",\"alpha\",\"~:block/title\",\"Alpha\"]]"
            else if method_ = "thread-api/apply-outliner-ops" then (
              apply_body := Some body;
              "[]")
            else (
              fail_test ("unexpected request: " ^ method_ ^ " " ^ body);
              ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                "alpha";
                "--output";
                "json";
                "upsert";
                "page";
                "--id";
                "42";
                "--update-properties";
                ("{:user.property/owner \"[[Projects/Alpha" ^ suffix ^ "]]\"}");
              |]
          in
          ignore (expect_cli_exit_zero "namespace node property" output);
          match !apply_body with
          | None -> fail_promise "missing apply-outliner-ops call"
          | Some body ->
              expect_named_contains "owner ident" body "user.property/owner";
              expect_named_contains "resolved namespace page id" body "193";
              expect_named_not_contains "raw namespace path leaked" body
                ("Projects/Alpha" ^ suffix);
              Js.Promise.resolve pass));

  with_unicode test_promise "upsert block create resolves inline property names per block"
    (fun suffix ->
      let step = ref 0 in
      let property_ident = "user.property/inline-note" in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","First inline|} ^ suffix ^ {|","~:properties",[["inline-note","First note|} ^ suffix ^ {|"]],"~:children",[]]]|})
            else (
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"inline-note" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/inline-note\",\"~:logseq.property/type\",\"default\"]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | 3
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"insert-blocks" body) then
                  fail_test ("missing insert-blocks op: " ^ body);
                if not (Js.String.includes ~search:"batch-set-property" body)
                then
                  fail_test ("missing inline property op: " ^ body);
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing inline property ident: " ^ body);
                if not (Js.String.includes ~search:("First note" ^ suffix) body) then
                  fail_test ("missing inline property value: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- First inline" ^ suffix ^ "\n  inline-note:: First note" ^ suffix);
              |]
          in
          ignore (expect_cli_exit_zero "upsert block inline property" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert block --blocks resolves closed default property values" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Task one|} ^ suffix ^ {|","~:properties",[["status","todo"]],"~:children",[]]]|})
            else (
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"status" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",70,\"~:db/ident\",\"~:logseq.property/status\",\"~:logseq.property/type\",\"~:default\",\"~:db/valueType\",\"~:db.type/ref\"]]"
            | 2
              when method_ = "thread-api/get-property-closed-values" ->
                "[[\"^ \
                 \",\"~:db/id\",76,\"~:db/ident\",\"~:logseq.property/status.todo\",\"~:block/title\",\"todo\"]]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | 4
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"batch-set-property" body)
                then fail_test ("missing batch-set-property op: " ^ body);
                if not (Js.String.includes ~search:"logseq.property/status" body)
                then fail_test ("missing status property ident: " ^ body);
                (* The closed value must arrive as its entity id — a bare
                   word or lookup vec fails worker-side validation. *)
                if not (Js.String.includes ~search:"76" body) then
                  fail_test ("missing closed value entity id: " ^ body);
                if Js.String.includes ~search:"block/name" body then
                  fail_test ("unresolved name lookup leaked: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Task one" ^ suffix ^ "\n  status:: todo");
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert block closed default property" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert block --blocks sends open default property values as strings"
    (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Note block|} ^ suffix ^ {|","~:properties",[["note","answer|} ^ suffix ^ {|"]],"~:children",[]]]|})
            else (
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"note" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",70,\"~:db/ident\",\"~:user.property/note\",\"~:logseq.property/type\",\"~:default\",\"~:db/valueType\",\"~:db.type/ref\"]]"
            | 2
              when method_ = "thread-api/get-property-closed-values" ->
                "[]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | 4
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"batch-set-property" body)
                then fail_test ("missing batch-set-property op: " ^ body);
                (* Open default values must stay raw strings — the worker
                   creates the text block itself; a [:block/name] lookup
                   trips its 'should be a text block' check. *)
                if not (Js.String.includes ~search:("answer" ^ suffix) body) then
                  fail_test ("missing raw property value: " ^ body);
                if Js.String.includes ~search:"block/name" body then
                  fail_test ("name lookup leaked into op: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Note block" ^ suffix ^ "\n  note:: answer" ^ suffix);
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert block open default property" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise "upsert block --blocks accepts tab-separated markdown" (fun suffix ->
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Parent|} ^ suffix ^ {|","~:properties",[],"~:children",[["^ ","~:title","Child|} ^ suffix ^ {|","~:properties",[],"~:children",[]]]]]|})
            else (
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | 2
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:"insert-blocks" body) then
                  fail_test ("missing insert-blocks op: " ^ body);
                (* The parsed titles prove the outline became two blocks —
                   a positional-content fallback would send the raw
                   "-\tParent\n\t- Child" text as a single title. *)
                if not (Js.String.includes ~search:("Parent" ^ suffix) body) then
                  fail_test ("missing Parent block title: " ^ body);
                if not (Js.String.includes ~search:("Child" ^ suffix) body) then
                  fail_test ("missing Child block title: " ^ body);
                if Js.String.includes ~search:"-\\tParent" body then
                  fail_test ("markdown leaked as literal title: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10,11]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("-\tParent" ^ suffix ^ "\n\t- Child" ^ suffix);
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert block tab-separated markdown" output);
          if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  with_unicode test_promise "upsert block create delegates page ref parsing to worker" (fun suffix ->
      let step = ref 0 in
      let captured_apply_body = ref None in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                ("[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\",\"~:block/title\",\"Home" ^ suffix ^ "\"]]")
            | 2
              when method_ = "thread-api/apply-outliner-ops" ->
                captured_apply_body := Some body;
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--content";
                ("Foo" ^ suffix ^ " links to [[bar_page" ^ suffix ^ "]]");
              |]
          in
          ignore (expect_cli_exit_zero "upsert block title page refs" output);
          let body =
            match !captured_apply_body with
            | Some body -> body
            | None ->
                fail_test "missing captured apply body";
                failwith "missing captured apply body"
          in
          expect_named_contains "raw editor operation" body "logseq.outliner/insert-blocks-input";
          expect_named_contains "page ref title" body ("bar_page" ^ suffix);
          if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  List.iter
    (fun (selector, message, expected_code) ->
      with_unicode test_promise
        ("upsert block " ^ selector ^ " reports worker failure: " ^ message)
        (fun suffix ->
          let requests = ref 0 in
          let server =
            create_server (fun[@u] req res ->
                let body = ref "" in
                req_set_encoding req "utf8";
                req_on_data req "data" (fun[@u] chunk -> body := !body ^ chunk);
                req_on_end req "end" (fun[@u] () ->
                    incr requests;
                    let method_ =
                      match query_param (req_url req) "method" with
                      | Some m -> Js.Global.decodeURIComponent m
                      | None -> ""
                    in
                    if method_ = "thread-api/pull" then
                      write_transit res 200
                        "[\"^ \
                         \",\"~:db/id\",233,\"~:block/uuid\",\"~u00000000-0000-4000-8000-000000000233\",\"~:block/page\",[\"^ \",\"~:db/id\",1]]"
                    else if method_ = "thread-api/apply-outliner-ops" then
                      write_transit res 500
                        ("[\"^ \",\"~:message\","
                         ^ Js.Json.stringify (Js.Json.string message) ^ "]")
                    else write_transit res 400 "\"~bad-request\""))
          in
          with_server server (fun base_url ->
              let* output =
                run_cli_p
                  ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                  [|
                    "--graph";
                    ("alpha" ^ suffix);
                    "--output";
                    "json";
                    "upsert";
                    "block";
                    selector;
                    "233";
                    "--content";
                    ("updated after concurrent delete" ^ suffix);
                  |]
              in
              if output.code = 0 then
                fail_test "worker failure must fail update";
              if expected_code <> "" then (
                expect_named_contains "concurrent deletion error code"
                  output.stdout
                  ("\"code\":\"" ^ expected_code ^ "\"");
                expect_named_contains "concurrent deletion reason" output.stdout
                  message)
              else (
                expect_named_contains "unrelated worker failure" output.stderr
                  message;
                expect_named_not_contains "not a deletion race" output.stdout
                  "source-not-found");
              if !requests <> 2 then
                fail_test "update must not retry worker failure";
              Js.Promise.resolve pass)))
    [
      ("--id", "Block source does not exist", "source-not-found");
      ("--id", "unexpected storage failure", "");
      ("--target-id", "Block target does not exist", "target-not-found");
      ("--target-id", "unexpected storage failure", "");
    ];

  with_unicode test_promise "upsert block update resolves tag names through the worker" (fun suffix ->
      let step = ref 0 in
      let captured_apply_body = ref None in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:"233" body ->
                "[\"^ \
                 \",\"~:db/id\",233,\"~:block/uuid\",\"~u00000000-0000-4000-8000-000000000233\",\"~:block/page\",[\"^ \",\"~:db/id\",1]]"
            | 2 when method_ = "thread-api/lookup-named"
              ->
                ({|[["^ ","~:db/id",200,"~:block/title","Tag A|} ^ suffix ^ {|","~:block/tags",[["^ ","~:db/ident","~:logseq.class/Tag"]]]]|})
            | 3
              when method_ = "thread-api/apply-outliner-ops" ->
                captured_apply_body := Some body;
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                "alpha";
                "--output";
                "json";
                "upsert";
                "block";
                "--id";
                "233";
                "--content";
                ("Updated" ^ suffix ^ " [[Alpha" ^ suffix ^ "]]");
                "--update-tags";
                ("[\"Tag A" ^ suffix ^ "\"]");
              |]
          in
          ignore (expect_cli_exit_zero "upsert block tag name" output);
          let body =
            match !captured_apply_body with
            | Some body -> body
            | None ->
                fail_test "missing captured apply body";
                failwith "missing captured apply body"
          in
          expect_named_contains "batch tag set op" body "batch-set-property";
          expect_named_contains "raw title operation" body "logseq.outliner/save-block-input";
          expect_named_contains "batch transaction label" body "~:apply-outliner-ops";
          expect_named_contains "resolved tag id" body "200";
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise "upsert block create resolves inline block uuid property refs"
    (fun suffix ->
      let step = ref 0 in
      let ref_uuid = "22222222-2222-4222-8222-222222222222" in
      let property_ident = "user.property/related" in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Comment area|} ^ suffix ^ {|","~:properties",[["related","22222222-2222-4222-8222-222222222222"]],"~:children",[]]]|})
            else (
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"related" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/related\",\"~:logseq.property/type\",\"~:node\"]]"
            | 2
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:ref_uuid body ->
                "[\"^ \
                 \",\"~:db/id\",88,\"~:block/uuid\",\"22222222-2222-4222-8222-222222222222\"]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | 4
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing related property ident: " ^ body);
                if not (Js.String.includes ~search:"88" body) then
                  fail_test ("missing resolved block ref id: " ^ body);
                if Js.String.includes ~search:ref_uuid body then
                  fail_test
                    ("unresolved block uuid leaked into property op: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Comment area" ^ suffix ^ "\n  related:: \
                 22222222-2222-4222-8222-222222222222");
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert block inline ref property" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise
    "upsert block create resolves inline tags and uuid property refs" (fun suffix ->
      let step = ref 0 in
      let ref_uuid = "22222222-2222-4222-8222-222222222222" in
      let property_ident = "user.property/related" in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Comment area|} ^ suffix ^ {| #Comments","~:properties",[["related","22222222-2222-4222-8222-222222222222"]],"~:children",[]]]|})
            else (
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"related" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/related\",\"~:logseq.property/type\",\"~:node\"]]"
            | 2
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:ref_uuid body ->
                "[\"^ \
                 \",\"~:db/id\",88,\"~:block/uuid\",\"22222222-2222-4222-8222-222222222222\"]"
            | 3
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | 4
              when method_ = "thread-api/apply-outliner-ops" ->
                expect_named_contains "raw editor operation" body "logseq.outliner/insert-blocks-input";
                expect_named_contains "inline tag text" body "#Comments";
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing related property ident: " ^ body);
                if not (Js.String.includes ~search:"88" body) then
                  fail_test ("missing resolved block ref id: " ^ body);
                if Js.String.includes ~search:ref_uuid body then
                  fail_test
                    ("unresolved block uuid leaked into property op: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Comment area" ^ suffix ^ " #Comments\n  related:: \
                 22222222-2222-4222-8222-222222222222");
              |]
          in
          ignore (expect_cli_exit_zero "upsert block inline ref tags" output);
          if !step = 4 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected four invoke requests, got %d" !step)));

  with_unicode test_promise "upsert block create resolves date property values by page name"
    (fun suffix ->
      (* Resolution effects run concurrently, so the mock routes by request
         content instead of a fixed sequence. *)
      let seen = Hashtbl.create 5 in
      let property_ident = "user.property/duedate" in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Ship it|} ^ suffix ^ {|","~:properties",[["duedate","[[2026-09-23]]"]],"~:children",[]]]|})
            else (
            let mark key = Hashtbl.replace seen key () in
            match () with
            | _
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"duedate" (String.lowercase_ascii body) ->
                mark "prop";
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/duedate\",\"~:logseq.property/type\",\"~:date\"]]"
            | _
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                mark "home";
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | _
              when method_ = "thread-api/apply-outliner-ops" ->
                mark "apply";
                expect_named_contains "batch transaction label" body "~:apply-outliner-ops";
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing duedate property ident: " ^ body);
                expect_named_contains "journal lookup" body "2026-09-23";
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test ("unexpected request: " ^ body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Ship it" ^ suffix ^ "\n  duedate:: [[2026-09-23]]");
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert block date property" output);
          if Hashtbl.length seen = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d"
                 (Hashtbl.length seen))));

  with_unicode test_promise "upsert block create coerces datetime property values to epoch ms"
    (fun suffix ->
      let step = ref 0 in
      let property_ident = "user.property/meeting" in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Ship it|} ^ suffix ^ {|","~:properties",[["meeting","2026-09-23T10:00:00Z"]],"~:children",[]]]|})
            else (
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"meeting" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/meeting\",\"~:logseq.property/type\",\"~:datetime\"]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | 3
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing meeting property ident: " ^ body);
                if not (Js.String.includes ~search:"1790157600000" body) then
                  fail_test ("missing epoch-ms datetime value: " ^ body);
                if Js.String.includes ~search:"2026-09-23" body then
                  fail_test
                    ("unparsed datetime string leaked into property op: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Ship it" ^ suffix ^ "\n  meeting:: 2026-09-23T10:00:00Z");
              |]
          in
          ignore
            (expect_cli_exit_zero "upsert block datetime property" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise "upsert block create rejects invalid datetime property values"
    (fun suffix ->
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","Ship it|} ^ suffix ^ {|","~:properties",[["meeting","not-a-date"]],"~:children",[]]]|})
            else (
            if
              method_ = "thread-api/lookup-named"
              && Js.String.includes ~search:"meeting" (String.lowercase_ascii body)
            then
              "[[\"^ \
               \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/meeting\",\"~:logseq.property/type\",\"~:datetime\"]]"
            else if
              method_ = "thread-api/apply-outliner-ops"
            then (
              fail_test ("apply-outliner-ops should not run: " ^ body);
              "")
            else "[]"))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- Ship it" ^ suffix ^ "\n  meeting:: not-a-date");
              |]
          in
          if output.code <> 0 then Js.Promise.resolve pass
          else
            fail_promise
              ("expected non-zero exit for invalid datetime: " ^ output.stdout
             ^ output.stderr)));

  with_unicode test_promise "a rejected insert leaves page creation to the worker" (fun suffix ->
      let writes = ref 0 in
      let server = invoke_server (fun method_ body ->
          if method_ = "thread-api/lookup-named" then "[]"
          else (
            incr writes;
            expect_named_contains "target case" body ("MissingNamespace/Child" ^ suffix);
            failwith "unsupported input operation")) in
      with_server server (fun base_url ->
          let* output = run_cli_p ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--graph"; ("alpha" ^ suffix); "--output"; "json"; "upsert"; "block";
                 "--target-page"; ("MissingNamespace/Child" ^ suffix); "--content"; ("[[Fresh" ^ suffix ^ "]]") |] in
          ignore (assert_true "worker rejected" (output.code <> 0) "expected failure");
          ignore (assert_true "one atomic write" (!writes = 1) "unexpected write count");
          Js.Promise.resolve pass));

  with_unicode test_promise "upsert block prefers a live page over a recycled twin"
    (fun suffix ->
      let seen = Hashtbl.create 4 in
      let live_uuid = "aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa" in
      let dead_uuid = "bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb" in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/parse-markdown-blocks" then
              ({|[["^ ","~:title","note|} ^ suffix ^ {|","~:properties",[],"~:children",[]]]|})
            else (
            let mark key = Hashtbl.replace seen key () in
            match () with
            | _
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                mark "name-query";
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"~u" ^ live_uuid
                ^ "\",\"~:block/name\",\"home\"],[\"^ \
                     \",\"~:db/id\",43,\"~:block/uuid\",\"~u" ^ dead_uuid
                ^ "\",\"~:block/name\",\"home\",\"~:logseq.property/deleted-at\",1]]"
            | _
              when method_ = "thread-api/apply-outliner-ops" ->
                mark "apply";
                if Js.String.includes ~search:"create-page" body then
                  fail_test ("unexpected create-page for live name: " ^ body);
                if not (Js.String.includes ~search:live_uuid body) then
                  fail_test ("insert target is not the live page: " ^ body);
                if Js.String.includes ~search:dead_uuid body then
                  fail_test ("recycled page uuid leaked into ops: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test ("unexpected request: " ^ body);
                ""))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--blocks";
                ("- note" ^ suffix);
              |]
          in
          ignore (expect_cli_exit_zero "upsert block live over recycled" output);
          if Hashtbl.length seen = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d"
                 (Hashtbl.length seen))));

  with_unicode test_promise "upsert block --content delegates hashtag parsing to worker" (fun suffix ->
      let seen = Hashtbl.create 4 in
      let server =
        invoke_server (fun method_ body ->
            let mark key = Hashtbl.replace seen key () in
            match () with
            | _ when Js.String.includes ~search:"cli-list-tags" body ->
                fail_test ("unexpected tag resolution for --content: " ^ body);
                ""
            | _
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                mark "home";
                "[[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]"
            | _
              when method_ = "thread-api/apply-outliner-ops" ->
                mark "apply";
                expect_named_contains "raw editor operation" body "logseq.outliner/insert-blocks-input";
                if not (Js.String.includes ~search:("#RealTag" ^ suffix) body) then
                  fail_test ("literal hashtag dropped from title: " ^ body);
                if Js.String.includes ~search:"block/tags" body then
                  fail_test ("--content gained tag metadata: " ^ body);
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test ("unexpected request: " ^ body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--target-page";
                ("Home" ^ suffix);
                "--content";
                ("note" ^ suffix ^ " #RealTag" ^ suffix);
              |]
          in
          ignore (expect_cli_exit_zero "upsert block literal hashtag" output);
          if Hashtbl.length seen = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d"
                 (Hashtbl.length seen))));

  with_unicode test_promise "update block resolves string update property names by title"
    (fun suffix ->
      let step = ref 0 in
      let property_ident = "user.property/reproducible-steps" in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/pull"
                   && not (Js.String.includes ~search:"reproducible" body) ->
                "[\"^ \
                 \",\"~:db/id\",42,\"~:block/uuid\",\"11111111-1111-1111-1111-111111111111\",\"~:block/title\",\"Alpha \
                 block\",\"~:block/page\",[\"^ \",\"~:db/id\",1]]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"reproducible steps" (String.lowercase_ascii body) ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/reproducible-steps\",\"~:logseq.property/type\",\"default\"]]"
            | 3
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing update property ident: " ^ body);
                if not (Js.String.includes ~search:("Step 1" ^ suffix) body) then
                  fail_test ("missing update property value: " ^ body);
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "upsert";
                "block";
                "--id";
                "42";
                "--update-properties";
                ("{\"Reproducible steps\" [\"Step 1" ^ suffix ^ "\"]}");
              |]
          in
          ignore (expect_cli_exit_zero "update block property by title" output);
          if !step = 3 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected three invoke requests, got %d" !step)));

  with_unicode test_promise "list node resolves unqualified property filters by name"
    (fun suffix ->
      let step = ref 0 in
      let property_ident = "user.property/node-prop" in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/q"
                   && Js.String.includes ~search:"node-prop" body ->
                "[[\"^ \
                 \",\"~:db/id\",77,\"~:db/ident\",\"~:user.property/node-prop\",\"~:logseq.property/type\",\"default\"]]"
            | 2 when method_ = "thread-api/cli-list-nodes"
              ->
                if not (Js.String.includes ~search:property_ident body) then
                  fail_test ("missing list property ident: " ^ body);
                "[]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "list";
                "node";
                "--properties";
                "node-prop";
              |]
          in
          ignore (expect_cli_exit_zero "list node property by name" output);
          if !step = 2 then Js.Promise.resolve pass
          else
            fail_promise
              (Printf.sprintf "expected two invoke requests, got %d" !step)));

  with_unicode test_promise "upsert asset copies file and sends asset metadata" (fun suffix ->
      let root = temp_dir "logseq-cli-upsert-asset-" in
      let source_path = Node.Path.join [| root; ("logo" ^ suffix ^ ".png") |] in
      let expected_checksum =
        "d59386e0ae435e292fbe0ebcdb954b75ed5fb3922091277cb19f798fc5d50718"
      in
      write_file source_path "asset";
      let step = ref 0 in
      let server =
        invoke_server (fun method_ body ->
            incr step;
            match !step with
            | 1
              when method_ = "thread-api/pull"
                   && Js.String.includes ~search:"logseq.class/Asset" body ->
                "[\"^ \",\"~:db/id\",77]"
            | 2
              when method_ = "thread-api/lookup-named"
                   && Js.String.includes ~search:"home" (String.lowercase_ascii body) ->
                "[\"~#list\",[[\"^ \
                 \",\"~:db/id\",1,\"~:block/uuid\",\"~u11111111-1111-1111-1111-111111111111\",\"~:block/name\",\"home\"]]]"
            | 3
              when method_ = "thread-api/apply-outliner-ops" ->
                if not (Js.String.includes ~search:expected_checksum body) then
                  fail_test "missing asset checksum";
                if
                  not
                    (Js.String.includes ~search:"logseq.property.asset/type"
                       body
                    && Js.String.includes ~search:"png" body)
                then fail_test "missing asset type metadata";
                "[\"^ \",\"~:cli/created-block-ids\",[10]]"
            | _ ->
                fail_test
                  (Printf.sprintf "unexpected request at step %d: %s" !step body);
                "")
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--root-dir";
                root;
                "--graph";
                "alpha";
                "--output";
                "json";
                "upsert";
                "asset";
                "--path";
                source_path;
                "--target-page";
                ("Home" ^ suffix);
                "--content";
                ("Logo" ^ suffix);
              |]
          in
          let finish_with_error message =
            remove_tree root;
            fail_promise message
          in
          if output.code <> 0 then
            finish_with_error
              (Printf.sprintf
                 "expected CLI upsert asset to exit 0, got %d\n%s\n%s"
                 output.code output.stdout output.stderr)
          else if !step <> 3 then
            finish_with_error
              (Printf.sprintf "expected three invoke requests, got %d" !step)
          else if
            not
              (Js.String.includes
                 ~search:"{\"status\":\"ok\",\"data\":{\"result\":[10]}}"
                 output.stdout)
          then
            finish_with_error ("expected success json output\n" ^ output.stdout)
          else
            let assets_dir =
              Node.Path.join [| root; "graphs"; "alpha"; "assets" |]
            in
            let copied =
              if Node.Fs.existsSync assets_dir then
                Node.Fs.readdirSync assets_dir
              else [||]
            in
            if Array.length copied <> 1 then
              finish_with_error
                (Printf.sprintf "expected one copied asset, got %d"
                   (Array.length copied))
            else if
              read_file (Node.Path.join [| assets_dir; copied.(0) |]) <> "asset"
            then finish_with_error "expected copied asset content"
            else (
              remove_tree root;
              Js.Promise.resolve pass)));

  let tag_server count =
    invoke_server (fun method_ _ ->
        match method_ with
        | "thread-api/pull" ->
            {|["^ ","~:db/id",193,"~:block/title","Q2","~:block/name","q2","~:block/tags",[["^ ","~:db/ident","~:logseq.class/Tag","~:block/title","Tag"]]]|}
        | "thread-api/get-page-blocks-tree" ->
            {|["^ ","~:block/children",[]]|}
        | "thread-api/get-view-data" ->
            Printf.sprintf {|["^ ","~:count",%d,"~:data",[]]|} count
        | "thread-api/get-block-refs" | "thread-api/q" -> "[]"
        | _ -> failwith ("unexpected method: " ^ method_))
  in
  with_unicode test_promise "show reports tag instances separately from linked references"
    (fun suffix ->
      with_server (tag_server 2) (fun base_url ->
          let run = run_cli_p ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let* human =
            run
              [| "-g"; ("alpha" ^ suffix); "show"; "--page"; ("Q2" ^ suffix);
                 "--linked-references=false" |]
          in
          ignore (expect_cli_exit_zero "show tag by name" human);
          expect_named_contains "tag instances" human.stdout "Instances: 2";
          let* json =
            run [| "-g"; ("alpha" ^ suffix); "show"; "--id"; "193"; "-o"; "json" |]
          in
          ignore (expect_cli_exit_zero "show tag by id" json);
          let data = json_data_object json.stdout in
          let count fields key =
            Option.bind (Js.Dict.get fields key) Js.Json.decodeNumber
          in
          assert_true "tag instance count"
            (count data "tag-instance-count" = Some 2.) json.stdout;
          let refs =
            Option.bind (Js.Dict.get data "linked-references") Js.Json.decodeObject
          in
          assert_true "linked reference count"
            (Option.bind refs (fun refs -> count refs "count") = Some 0.)
            json.stdout;
          expect_named_not_contains "internal annotation" json.stdout "show/";
          Js.Promise.resolve pass));

  with_unicode test_promise "show includes a zero instance count for an empty tag"
    (fun suffix ->
      with_server (tag_server 0) (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "-g"; ("alpha" ^ suffix); "show"; "--id"; "193"; "-o"; "edn";
                 "--linked-references=false" |]
          in
          ignore (expect_cli_exit_zero "show empty tag" output);
          expect_named_contains "empty tag" output.stdout ":tag-instance-count 0";
          expect_named_not_contains "disabled references" output.stdout
            ":linked-references";
          Js.Promise.resolve pass));

  with_unicode test_promise
    "show human tree preserves multiline guides and linked references"
    (fun suffix ->
      let responses =
        [|
          ( "thread-api/pull",
            ("[\"^ \",\"~:db/id\",16764,\"~:block/title\",\"type system to \
             strengthen codebase examples" ^ suffix ^ "\",\"~:block/name\",\"type system to \
             strengthen codebase examples" ^ suffix ^ "\"]") );
          ( "thread-api/get-page-blocks-tree",
            {|["^ ","~:block/children",[["^ ","~:db/id",16766,"~:block/title","use type system to ensure block validated, graph-name validated, etc..","~:block/order","a","~:block/parent",["^ ","~:db/id",16764],"~:block/children",[["^ ","~:db/id",16767,"~:block/title","module type Block : sig\ntype raw\ntype validated\n\ntype _ t\n\nval of_edn : Edn.t -> raw t\nval validate : raw t -> (validated t, string list) result\n\nval uuid : validated t -> Uuidm.t\nval db_id : validated t -> Db_id.t\nval title : validated t -> string option\nval journal_day : validated t -> Journal_day.t option\nend #Code","~:block/order","b","~:block/parent",["^ ","~:db/id",16766]]]],["^ ","~:db/id",16768,"~:block/title","split block into raw & validated 2 types, all fns need to operate on blocks only accept `validated block`","~:block/order","c","~:block/parent",["^ ","~:db/id",16764]],["^ ","~:db/id",16769,"~:block/title","-","~:block/order","d","~:block/parent",["^ ","~:db/id",16764]]]]|} );
          ("thread-api/get-block-refs", "[[\"^ \",\"~:db/id\",16763]]");
          ( "thread-api/pull",
            ("[\"^ \",\"~:db/id\",16763,\"~:block/title\",\"[[type system to \
             strengthen codebase examples" ^ suffix ^ "]]\",\"~:block/page\",[\"^ \
             \",\"~:db/id\",16760,\"~:block/title\",\"May 31st, \
             2026\",\"~:block/name\",\"may 31st, 2026\"]]") );
        |]
      in
      let index = ref 0 in
      let server =
        invoke_server (fun actual_method body ->
            if !index >= Array.length responses then
              fail_test ("unexpected extra request: " ^ body);
            let method_, transit = responses.(!index) in
            incr index;
            if actual_method <> method_ then
              fail_test (Printf.sprintf "expected %s, got %s" method_ actual_method);
            transit)
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--graph"; ("alpha" ^ suffix); "show"; "--id"; "16764" |]
          in
          ignore (expect_cli_exit_zero "show human tree" output);
          if !index <> Array.length responses then
            fail_promise
              (Printf.sprintf "handled %d requests, expected %d" !index
                 (Array.length responses))
          else (
            ignore
              (expect_named_not_contains "multiline raw prefix" output.stdout
                 "\ntype raw\n");
            ignore
              (expect_named_contains "multiline tree context" output.stdout
                 ("\n      " ^ tree_pipe ^ "       type raw\n"));
            ignore
              (expect_named_contains "blank multiline tree guide" output.stdout
                 ("\n      " ^ tree_pipe ^ "\n      " ^ tree_pipe
                ^ "       type _ t\n"));
            ignore
              (expect_named_contains "linked reference page context"
                 output.stdout
                 ("Linked References (1)\n16760 May 31st, 2026\n16763 "
                ^ tree_corner
                ^ (" [[type system to strengthen codebase examples" ^ suffix ^ "]]")));
            Js.Promise.resolve pass)));

  with_unicode test_promise "show human tree aligns guides when ids have different widths"
    (fun suffix ->
      let responses =
        [|
          ( "thread-api/pull",
            "[\"^ \",\"~:db/id\",1,\"~:block/title\",\"Root\"]" );
          ( "thread-api/get-page-blocks-tree",
            ({|["^ ","~:block/children",[["^ ","~:db/id",9,"~:block/title","Short|} ^ suffix ^ {|","~:block/order","a","~:block/parent",["^ ","~:db/id",1],"~:block/children",[["^ ","~:db/id",4395,"~:block/title","Nested|} ^ suffix ^ {|","~:block/order","a","~:block/parent",["^ ","~:db/id",9]]]],["^ ","~:db/id",12345,"~:block/title","Wide|} ^ suffix ^ {|","~:block/order","b","~:block/parent",["^ ","~:db/id",1]]]]|}) );
        |]
      in
      let index = ref 0 in
      let server =
        invoke_server (fun actual_method body ->
            if !index >= Array.length responses then
              fail_test ("unexpected extra request: " ^ body);
            let method_, transit = responses.(!index) in
            incr index;
            if actual_method <> method_ then
              fail_test (Printf.sprintf "expected %s, got %s" method_ actual_method);
            transit)
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "show";
                "--id";
                "1";
                "--linked-references=false";
              |]
          in
          ignore (expect_cli_exit_zero "show human tree aligned ids" output);
          if !index <> Array.length responses then
            fail_promise
              (Printf.sprintf "handled %d requests, expected %d" !index
                 (Array.length responses))
          else (
            ignore
              (expect_named_contains "aligned root" output.stdout "1     Root");
            ignore
              (expect_named_contains "aligned short id branch" output.stdout
                 ("9     " ^ tree_middle ^ (" Short" ^ suffix)));
            ignore
              (expect_named_contains "aligned nested guide" output.stdout
                 ("\n4395  " ^ tree_pipe ^ "   " ^ tree_corner ^ (" Nested" ^ suffix ^ "\n")));
            ignore
              (expect_named_contains "aligned wide id branch" output.stdout
                 ("12345 " ^ tree_corner ^ (" Wide" ^ suffix)));
            Js.Promise.resolve pass)));

  with_unicode test_promise "show human output writes unicode text from worker strings"
    (fun suffix ->
      let responses =
        [|
          ( "thread-api/pull",
            "[\"^ \",\"~:db/id\",1,\"~:block/title\",\"\\u4e2d\\u6587" ^ suffix ^ "\"]" );
          ("thread-api/get-page-blocks-tree", {|["^ ","~:block/children",[]]|});
        |]
      in
      let index = ref 0 in
      let server =
        invoke_server (fun actual_method body ->
            if !index >= Array.length responses then
              fail_test ("unexpected extra request: " ^ body);
            let method_, transit = responses.(!index) in
            incr index;
            if actual_method <> method_ then
              fail_test (Printf.sprintf "expected %s, got %s" method_ actual_method);
            transit)
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "show";
                "--id";
                "1";
                "--linked-references=false";
              |]
          in
          ignore (expect_cli_exit_zero "show human unicode output" output);
          if !index <> Array.length responses then
            fail_promise
              (Printf.sprintf "handled %d requests, expected %d" !index
                 (Array.length responses))
          else (
            ignore
              (expect_named_contains "unicode stdout" output.stdout
                 (unicode_text [| 0x4e2d; 0x6587 |] ^ suffix));
            ignore
              (expect_named_not_contains "mojibake stdout" output.stdout
                 "\195\164\194\184\194\173");
            Js.Promise.resolve pass)));

  with_unicode test_promise "show human properties renders task status and property values"
    (fun suffix ->
      let saw_status_selector = ref false in
      let saw_wildcard_selector = ref false in
      let index = ref 0 in
      let static_transits =
        [|
          ("[\"^ \
           \",\"~:db/id\",1,\"~:block/title\",\"Home" ^ suffix ^ "\",\"~:block/name\",\"home" ^ suffix ^ "\"]");
          "";
          "[\"^ \
           \",\"~:db/id\",7,\"~:db/ident\",\"~:user.property/owner\",\"~:block/title\",\"Owner\",\"~:logseq.property/type\",\"~:default\"]";
          "[\"^ \
           \",\"~:db/id\",8,\"~:db/ident\",\"~:user.property/agent-skills\",\"~:block/title\",\"agent-skills\",\"~:logseq.property/type\",\"~:default\"]";
          "[\"^ \
           \",\"~:db/id\",16,\"~:db/ident\",\"~:user.property/reproducible-steps\",\"~:block/title\",\"Reproducible \
           steps\",\"~:logseq.property/type\",\"~:default\"]";
          "[\"^ \
           \",\"~:db/id\",17,\"~:db/ident\",\"~:user.property/empty-list\",\"~:block/title\",\"empty-list\",\"~:logseq.property/type\",\"~:default\"]";
          "[\"^ \
           \",\"~:db/id\",15,\"~:db/ident\",\"~:logseq.property/assignee\",\"~:block/title\",\"Assignee\",\"~:logseq.property/type\",\"~:default\"]";
          "[\"^ \
           \",\"~:db/id\",19,\"~:db/ident\",\"~:logseq.property/reviewer\",\"~:block/title\",\"Reviewer\",\"~:logseq.property/type\",\"~:default\"]";
          "[\"^ \",\"~:db/id\",9,\"~:block/title\",\"Alice\"]";
          "[\"^ \",\"~:db/id\",10,\"~:block/title\",\"logseq-answer-machine\"]";
          "[\"^ \",\"~:db/id\",11,\"~:logseq.property/value\",\"Type `[[assig` \
           and only see [[Assignee(legacy)]]\"]";
          "[\"^ \",\"~:db/id\",12,\"~:logseq.property/value\",\"Expect to see \
           two entries\"]";
          "[\"^ \",\"~:db/id\",13,\"~:logseq.property/value\",\"Expected to \
           see the built-in property\"]";
          "[\"^ \",\"~:db/id\",14,\"~:block/title\",\"czys-Mac-Studio.local\"]";
          "[\"^ \",\"~:db/id\",18,\"~:block/title\",\"general-reviewer.local\"]";
        |]
      in
      let expected_methods =
        [|
          "thread-api/pull";
          "thread-api/get-page-blocks-tree";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
        |]
      in
      let q_transit body =
        saw_status_selector :=
          Js.String.includes ~search:"~:logseq.property/status" body;
        saw_wildcard_selector := Js.String.includes ~search:"~$*" body;
        let child_fields =
          ref
            (Vec.of_array
               [|
                 "\"~:db/id\",2";
                 ("\"~:block/title\",\"Ship CLI" ^ suffix ^ "\"");
                 "\"~:block/order\",\"a\"";
                 "\"~:block/parent\",[\"^ \",\"~:db/id\",1]";
                 "\"~:block/tags\",[[\"^ \
                  \",\"~:db/ident\",\"~:logseq.class/Task\",\"~:block/title\",\"Task\"]]";
               |])
        in
        if !saw_status_selector then
          child_fields :=
            Vec.append !child_fields
              (Vec.of_array
                 [|
                   "\"~:logseq.property/status\",[\"^ \
                    \",\"~:db/ident\",\"~:logseq.property/status.todo\",\"~:block/title\",\"Todo\"]";
                 |]);
        if !saw_wildcard_selector then
          child_fields :=
            Vec.append !child_fields
              (Vec.of_array
                 [|
                   "\"~:user.property/owner\",[\"~:db/id\",9]";
                   "\"~:user.property/agent-skills\",[[ \"~:db/id\",10 ]]";
                   "\"~:user.property/reproducible-steps\",[\"~:db/id\",11,[\"~:db/id\",12],[\"~:db/id\",13]]";
                   "\"~:user.property/empty-list\",[]";
                   "\"~:logseq.property/assignee\",[[\"~:db/id\",14]]";
                   "\"~:logseq.property/reviewer\",[[\"~:db/id\",18]]";
                 |]);
        {|["^ ","~:block/children",|} ^ "[[\"^ \"," ^ Vec.string_concat "," !child_fields ^ "]]]"
      in
      let server =
        invoke_server (fun actual_method body ->
            if !index >= Array.length expected_methods then
              fail_test ("unexpected extra request: " ^ body);
            let expected_method = expected_methods.(!index) in
            if actual_method <> expected_method then
              fail_test
                (Printf.sprintf "expected %s, got %s" expected_method actual_method);
            let current = !index in
            incr index;
            if current = 1 then q_transit body else static_transits.(current))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "show";
                "--page";
                ("home" ^ suffix);
                "--linked-references=false";
              |]
          in
          ignore (expect_cli_exit_zero "show human properties" output);
          if not !saw_status_selector then
            fail_promise "show tree selector did not request task status"
          else if not !saw_wildcard_selector then
            fail_promise "show tree selector did not request custom properties"
          else if !index <> Array.length expected_methods then
            fail_promise
              (Printf.sprintf "handled %d requests, expected %d" !index
                 (Array.length expected_methods))
          else (
            ignore
              (expect_named_contains "task status" output.stdout
                 ("2 " ^ tree_corner ^ (" Todo Ship CLI" ^ suffix ^ " #Task")));
            ignore
              (expect_named_contains "owner property" output.stdout
                 "  Owner: Alice");
            ignore
              (expect_named_contains "single cardinality-many property"
                 output.stdout "agent-skills: logseq-answer-machine");
            ignore
              (expect_named_contains "multi-value property bullets"
                 output.stdout
                 "Reproducible steps:\n\
                 \        - Type `[[assig` and only see [[Assignee(legacy)]]\n\
                 \        - Expect to see two entries\n\
                 \        - Expected to see the built-in property");
            ignore
              (expect_named_not_contains "empty list property" output.stdout
                 "empty-list");
            ignore
              (expect_named_contains "assignee property" output.stdout
                 "Assignee: czys-Mac-Studio.local");
            ignore
              (expect_named_contains "reviewer property" output.stdout
                 "Reviewer: general-reviewer.local");
            ignore
              (expect_named_not_contains "db id leak" output.stdout ":db/id");
            Js.Promise.resolve pass)));

  with_unicode test_promise
    "show human properties renders number, boolean, and alias properties"
    (fun suffix ->
      let index = ref 0 in
      let static_transits =
        [|
          "[\"^ \",\"~:db/id\",1,\"~:block/title\",\"Page A\",\"~:block/name\",\"page a\",\
           \"~:block/alias\",[[\"~:db/id\",20],[\"~:db/id\",21]],\
           \"~:user.property/qty\",[\"~:db/id\",22],\
           \"~:user.property/weight\",[\"~:db/id\",23],\
           \"~:user.property/active\",[\"~:db/id\",24]]";
          "[\"^ \",\"~:block/children\",[]]";
          "[\"^ \",\"~:db/id\",10,\"~:db/ident\",\"~:block/alias\",\"~:block/title\",\"Alias\",\"~:logseq.property/type\",\"~:page\"]";
          "[\"^ \",\"~:db/id\",11,\"~:db/ident\",\"~:user.property/qty\",\"~:block/title\",\"qty\",\"~:logseq.property/type\",\"~:number\"]";
          "[\"^ \",\"~:db/id\",12,\"~:db/ident\",\"~:user.property/weight\",\"~:block/title\",\"weight\",\"~:logseq.property/type\",\"~:number\"]";
          "[\"^ \",\"~:db/id\",13,\"~:db/ident\",\"~:user.property/active\",\"~:block/title\",\"active\",\"~:logseq.property/type\",\"~:checkbox\"]";
          ("[\"^ \",\"~:db/id\",20,\"~:block/title\",\"Home Alias" ^ suffix ^ "\"]");
          ("[\"^ \",\"~:db/id\",21,\"~:block/title\",\"Start Page" ^ suffix ^ "\"]");
          "[\"^ \",\"~:db/id\",22,\"~:logseq.property/value\",5]";
          "[\"^ \",\"~:db/id\",23,\"~:logseq.property/value\",3.5]";
          "[\"^ \",\"~:db/id\",24,\"~:logseq.property/value\",true]";
        |]
      in
      let expected_methods =
        [|
          "thread-api/pull";
          "thread-api/get-page-blocks-tree";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
        |]
      in
      let server =
        invoke_server (fun actual_method body ->
            if !index >= Array.length expected_methods then
              fail_test ("unexpected extra request: " ^ body);
            let expected_method = expected_methods.(!index) in
            if actual_method <> expected_method then
              fail_test
                (Printf.sprintf "expected %s, got %s" expected_method
                   actual_method);
            let current = !index in
            incr index;
            static_transits.(current))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "show";
                "--page";
                "page a";
                "--linked-references=false";
              |]
          in
          ignore (expect_cli_exit_zero "show number boolean alias" output);
          if !index <> Array.length expected_methods then
            fail_promise
              (Printf.sprintf "handled %d requests, expected %d" !index
                 (Array.length expected_methods))
          else (
            ignore
              (expect_named_contains "alias property" output.stdout
                 ("  Alias:\n    - Home Alias" ^ suffix ^ "\n    - Start Page" ^ suffix));
            ignore
              (expect_named_contains "int number property" output.stdout
                 "  qty: 5");
            ignore
              (expect_named_contains "float number property" output.stdout
                 "  weight: 3.5");
            ignore
              (expect_named_contains "boolean property" output.stdout
                 "  active: true");
            Js.Promise.resolve pass)));

  with_unicode test_promise "show human properties preserves float precision" (fun suffix ->
      let index = ref 0 in
      let static_transits =
        [|
          "[\"^ \",\"~:db/id\",1,\"~:block/title\",\"Page B\",\"~:block/name\",\"page b\",\
           \"~:user.property/precise\",[\"~:db/id\",20],\
           \"~:user.property/scalar-precise\",1234567890.123]";
          "[\"^ \",\"~:block/children\",[]]";
          "[\"^ \",\"~:db/id\",10,\"~:db/ident\",\"~:user.property/precise\",\"~:block/title\",\"precise\",\"~:logseq.property/type\",\"~:number\"]";
          "[\"^ \",\"~:db/id\",11,\"~:db/ident\",\"~:user.property/scalar-precise\",\"~:block/title\",\"scalar-precise\",\"~:logseq.property/type\",\"~:number\"]";
          "[\"^ \",\"~:db/id\",20,\"~:logseq.property/value\",1234567890.123]";
        |]
      in
      let expected_methods =
        [|
          "thread-api/pull";
          "thread-api/get-page-blocks-tree";
          "thread-api/pull";
          "thread-api/pull";
          "thread-api/pull";
        |]
      in
      let server =
        invoke_server (fun actual_method body ->
            if !index >= Array.length expected_methods then
              fail_test ("unexpected extra request: " ^ body);
            let expected_method = expected_methods.(!index) in
            if actual_method <> expected_method then
              fail_test
                (Printf.sprintf "expected %s, got %s" expected_method
                   actual_method);
            let current = !index in
            incr index;
            static_transits.(current))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--graph";
                ("alpha" ^ suffix);
                "show";
                "--page";
                "page b";
                "--linked-references=false";
              |]
          in
          ignore (expect_cli_exit_zero "show float precision" output);
          if !index <> Array.length expected_methods then
            fail_promise
              (Printf.sprintf "handled %d requests, expected %d" !index
                 (Array.length expected_methods))
          else (
            ignore
              (expect_named_contains "entity float precision" output.stdout
                 "  precise: 1234567890.123");
            ignore
              (expect_named_contains "scalar float precision" output.stdout
                 "  scalar-precise: 1234567890.123");
            Js.Promise.resolve pass)));

  let sync_graph_id = "11111111-1111-1111-1111-111111111111" in
  Array.iter
    (fun (label, response, options, exit_code, expected) ->
      with_unicode test_promise ("sync grant-access " ^ label) (fun suffix ->
          let root = temp_dir "logseq-cli-grant-" in
          let server =
            invoke_server (fun method_ _body ->
                if method_ = "thread-api/db-sync-grant-graph-access"
                then response
                else "null")
          in
          with_server server (fun base_url ->
              let* output =
                run_cli_p
                  ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                  (Array.append options
                     [|
                       "--root-dir";
                       root;
                       "--graph";
                       ("alpha" ^ suffix);
                       "sync";
                       "grant-access";
                       "--graph-id";
                       sync_graph_id;
                       "--email";
                       "user@example.com";
                     |])
              in
              remove_tree root;
              assert_true "grant exit" (output.code = exit_code)
                (Printf.sprintf "expected exit %d, got %d: %s %s" exit_code
                   output.code output.stdout output.stderr);
              Array.iter (expect_named_contains label output.stdout) expected;
              Js.Promise.resolve pass)))
    [|
      ( "reports error in human output",
        {|["~#error",["^ ","~:message","Missing public key"]]|},
        [||],
        1,
        [| "Missing public key" |] );
      ( "reports js/Error in JSON",
        {|["~#js/Error",["^ ","~:message","Graph encryption key grant incomplete"]]|},
        [| "--output"; "json" |],
        1,
        [| "\"status\":\"error\""; "Graph encryption key grant incomplete" |] );
      ( "succeeds on nil",
        "null",
        [| "--output"; "json" |],
        0,
        [| "\"status\":\"ok\"" |] );
    |];
  let sync_remote_graph_transit suffix graph_id =
    "[\"^ \",\"~:graph-name\",\"alpha" ^ suffix ^ "\",\"~:graph-id\",\"~u" ^ graph_id
    ^ "\",\"~:graph-e2ee?\",false,\"~:schema-version\",\"65.40\"]"
  in
  let invoke_args body =
    Transit_melange.Transit.Json.(of_string body |> to_edn)
  in
  let sync_invoke_response suffix ?(graph_ids = [ sync_graph_id ]) download_requests
      method_ body =
    if method_ = "thread-api/set-db-sync-config" then
      Some "true"
    else if
      method_ = "thread-api/db-sync-list-remote-graphs"
    then
      Some
        ("[" ^ String.concat "," (List.map (sync_remote_graph_transit suffix) graph_ids)
       ^ "]")
    else if method_ = "thread-api/q" then Some "0"
    else if
      method_ = "thread-api/db-sync-download-graph-by-id"
    then (
      incr download_requests;
      Some "true")
    else (
      fail_test ("unexpected invoke body: " ^ body);
      None)
  in
  with_unicode test_promise "sync download rejects an ambiguous remote graph name" (fun suffix ->
      let root = temp_dir "logseq-cli-download-ambiguous-" in
      let download_requests = ref 0 in
      let graph_ids =
        [ sync_graph_id; "22222222-2222-2222-2222-222222222222" ]
      in
      let server =
        invoke_server (fun method_ body ->
            Option.get (sync_invoke_response suffix ~graph_ids download_requests method_ body))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "--output"; "json";
                "sync"; "download";
              |]
          in
          remove_tree root;
          assert_true "download exit" (output.code = 1) output.stdout;
          expect_named_contains "ambiguous name" output.stdout "ambiguous";
          assert_true "no download" (!download_requests = 0)
            "download started for an ambiguous graph";
          Js.Promise.resolve pass));
  with_unicode test_promise "sync download sends the remote schema version" (fun suffix ->
      let root = temp_dir "logseq-cli-download-schema-" in
      let download_requests = ref 0 in
      let download_body = ref None in
      let server =
        invoke_server (fun method_ body ->
            if
              method_ = "thread-api/db-sync-download-graph-by-id"
            then download_body := Some body;
            Option.get (sync_invoke_response suffix download_requests method_ body))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [|
                "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "--output"; "json";
                "sync"; "download";
              |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "sync download" output);
          match !download_body with
          | None ->
              fail_test "missing download request";
              Js.Promise.resolve pass
          | Some body ->
              let args_option = Edn_util.as_seq (invoke_args body) in
              assert_true "invoke args vector" (Option.is_some args_option)
                "download invoke arguments must be a vector";
              let args = Option.get args_option in
              assert_true "download arg count" (Vec.length args = 5)
                "download must include the schema-version argument";
              assert_true "fresh download flag"
                (Edn_util.as_bool (Vec.nth args 3) = Some false)
                "download must pass fresh=false before the schema version";
              assert_true "remote schema version"
                (Edn_util.as_string (Vec.nth args 4) = Some "65.40")
                "download must pass the remote schema version";
              Js.Promise.resolve pass));
  Array.iter
    (fun tag ->
      with_unicode test_promise ("sync download rejects async " ^ tag) (fun suffix ->
          let root = temp_dir "logseq-cli-download-error-" in
          let download_requests = ref 0 in
          let message = ("Download failed: snapshot checksum mismatch" ^ suffix) in
          let server =
            invoke_server (fun method_ body ->
                let response =
                  sync_invoke_response suffix download_requests method_ body
                in
                if
                  method_ = "thread-api/db-sync-download-graph-by-id"
                then
                  "[\"~#" ^ tag ^ "\",[\"^ \",\"~:message\",\"" ^ message ^ "\""
                  ^ (if tag = "error" then
                       ",\"~:data\",[\"^ \",\"~:graph-id\",\"~u" ^ sync_graph_id
                       ^ "\"]"
                     else "")
                  ^ "]]"
                else Option.get response)
          in
          with_server server (fun base_url ->
              let* output =
                run_cli_p
                  ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                  [|
                    "--root-dir";
                    root;
                    "--graph";
                    ("alpha" ^ suffix);
                    "--output";
                    "json";
                    "sync";
                    "download";
                  |]
              in
              remove_tree root;
              assert_true "download exit" (output.code = 1)
                (Printf.sprintf "expected exit 1, got %d: %s %s" output.code
                   output.stdout output.stderr);
              assert_true "download invoked" (!download_requests = 1)
                "expected one download request";
              expect_named_contains "original download message" output.stdout
                message;
              expect_named_contains "download error status" output.stdout
                "\"status\":\"error\"";
              expect_named_not_contains "no download success" output.stdout
                "\"status\":\"ok\"";
              Js.Promise.resolve pass)))
    [| "error"; "js/Error" |];
  with_unicode test_promise "invoke response decodes bare transit result" (fun suffix ->
      let server =
        create_server (fun[@u] req res ->
            let body = ref "" in
            req_set_encoding req "utf8";
            req_on_data req "data" (fun[@u] chunk -> body := !body ^ chunk);
            req_on_end req "end" (fun[@u] () ->
                let method_ =
                  match query_param (req_url req) "method" with
                  | Some m -> Js.Global.decodeURIComponent m
                  | None -> ""
                in
                if req_method req <> "POST" || not (invoke_url (req_url req))
                then write_json res 404 (error_response "not found")
                else if method_ <> "thread-api/cli-list-pages" then
                  write_json res 400 (error_response "unexpected request")
                else write_transit res 200 "[]"))
      in
      with_server server (fun base_url ->
          let* output =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--graph"; ("alpha" ^ suffix); "--output"; "json"; "list"; "page" |]
          in
          ignore (expect_cli_exit_zero "bare transit result" output);
          if
            Js.String.includes
              ~search:"{\"status\":\"ok\",\"data\":{\"items\":[]}}"
              output.stdout
          then Js.Promise.resolve pass
          else fail_promise ("expected empty list result\n" ^ output.stdout)));

  let run_sync_progress_case name root_prefix handle_events
      ?(delay_download_response = false) ?(delay_events_response = false)
      assert_progress =
    with_unicode test_promise name (fun suffix ->
        let root = temp_dir root_prefix in
        let events_requests = ref 0 in
        let download_requests = ref 0 in
        let server =
          create_server (fun[@u] req res ->
              let body = ref "" in
              req_set_encoding req "utf8";
              req_on_data req "data" (fun[@u] chunk -> body := !body ^ chunk);
              req_on_end req "end" (fun[@u] () ->
                  if req_method req = "GET" && req_url req = "/v1/events" then (
                    incr events_requests;
                    if delay_events_response then
                      set_timeout (fun () -> handle_events res) 100
                    else handle_events res)
                  else if
                    req_method req = "POST" && invoke_url (req_url req)
                  then (
                    let method_ =
                      match query_param (req_url req) "method" with
                      | Some m -> Js.Global.decodeURIComponent m
                      | None -> ""
                    in
                    try
                      match
                        sync_invoke_response suffix download_requests method_ !body
                      with
                      | Some result_transit
                        when delay_download_response
                             && method_
                                = "thread-api/db-sync-download-graph-by-id" ->
                          set_timeout
                            (fun () -> write_transit res 200 result_transit)
                            100
                      | Some result_transit ->
                          write_transit res 200 result_transit
                      | None -> ()
                    with exn ->
                      write_transit res 400
                        ("[\"^ \",\"~:message\","
                         ^ Js.Json.stringify
                             (Js.Json.string (Printexc.to_string exn))
                         ^ "]"))
                  else write_json res 404 (error_response "not found")))
        in
        with_server server (fun base_url ->
            let* output =
              run_cli_p
                ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                [|
                  "--root-dir";
                  root;
                  "--graph";
                  ("alpha" ^ suffix);
                  "--output";
                  "json";
                  "sync";
                  "download";
                  "--progress";
                |]
            in
            remove_tree root;
            ignore (expect_cli_exit_zero name output);
            if !events_requests <> 1 then
              fail_promise
                (Printf.sprintf "expected one events request, got %d"
                   !events_requests)
            else if !download_requests <> 1 then
              fail_promise
                (Printf.sprintf "expected one download request, got %d"
                   !download_requests)
            else if
              not
                (Js.String.includes
                   ~search:"{\"status\":\"ok\",\"data\":{\"result\":true}}"
                   output.stdout)
            then fail_promise ("expected success json output\n" ^ output.stdout)
            else (
              assert_progress output.stdout;
              Js.Promise.resolve pass)))
  in
  run_sync_progress_case
    "sync download prints progress from closed event stream"
    "logseq-cli-sync-progress-" ~delay_download_response:true
    (fun res ->
      res_write_head res 200
        (Js.Dict.fromArray [| ("Content-Type", "text/event-stream") |]);
      res_end res
        ("data: {\"payload\":\"[\\\"~:rtc-log\\\",[\\\"^ \
          \\\",\\\"~:type\\\",\\\"~:rtc.log/download\\\",\\\"~:graph-uuid\\\",\\\"~u"
       ^ sync_graph_id
       ^ "\\\",\\\"~:message\\\",\\\"downloaded 1 block\\\"]]\"}\n\n"))
    (fun stdout ->
      ignore
        (expect_named_contains "progress output" stdout "downloaded 1 block"));

  run_sync_progress_case "sync download decodes JSON escaped progress payload"
    "logseq-cli-sync-progress-escaped-" ~delay_events_response:true
    (fun res ->
      let payload =
        "[\"~:rtc-log\",[\"^ \
         \",\"~:type\",\"~:rtc.log/download\",\"~:graph-uuid\",\"~u"
        ^ sync_graph_id ^ "\",\"~:message\",\"downloaded escaped payload\"]]"
      in
      let payload_json = Js.Json.stringify (Js.Json.string payload) in
      let escaped_payload_json =
        "\"\\u005b" ^ String.sub payload_json 2 (String.length payload_json - 2)
      in
      res_write_head res 200
        (Js.Dict.fromArray [| ("Content-Type", "text/event-stream") |]);
      res_end res ("data: {\"payload\":" ^ escaped_payload_json ^ "}\n\n"))
    (fun stdout ->
      ignore
        (expect_named_contains "escaped progress output" stdout
           "downloaded escaped payload"));

  run_sync_progress_case "sync download finishes while event stream stays open"
    "logseq-cli-sync-progress-stream-" ~delay_download_response:true
    (fun res ->
      res_write_head res 200
        (Js.Dict.fromArray [| ("Content-Type", "text/event-stream") |]);
      let large_sync_payload =
        "[\"~:sync-db-changes\",[\"^ \",\"~:pages\"," ^ "["
        ^ Vec.string_concat ","
            (Vec.init 12000 (fun i ->
                 Printf.sprintf
                   "[\"^ \",\"~:db/id\",%d,\"~:block/title\",\"block %d\"]" i i))
        ^ "]]]"
      in
      res_write res
        ("data: " ^ "{\"type\":\"sync-db-changes\",\"payload\":"
        ^ Js.Json.stringify (Js.Json.string large_sync_payload)
        ^ "}\n\n");
      res_write res
        ("data: {\"payload\":\"[\\\"~:rtc-log\\\",[\\\"^ \
          \\\",\\\"~:type\\\",\\\"~:rtc.log/download\\\",\\\"~:graph-uuid\\\",\\\"~u"
       ^ sync_graph_id
       ^ "\\\",\\\"~:message\\\",\\\"downloaded streaming block\\\"]]\"}\n\n"))
    (fun stdout ->
      ignore
        (expect_named_contains "streaming progress output" stdout
           "downloaded streaming block"));

  run_sync_progress_case "sync download survives event stream disconnect"
    "logseq-cli-sync-progress-disconnect-" ~delay_download_response:true
    (fun res ->
      res_write_head res 200
        (Js.Dict.fromArray [| ("Content-Type", "text/event-stream") |]);
      res_write res
        ("data: {\"payload\":\"[\\\"~:rtc-log\\\",[\\\"^ \
          \\\",\\\"~:type\\\",\\\"~:rtc.log/download\\\",\\\"~:graph-uuid\\\",\\\"~u"
       ^ sync_graph_id
       ^ "\\\",\\\"~:message\\\",\\\"download started\\\"]]\"}\n\n");
      set_timeout (fun () -> res_destroy res) 20)
    (fun _stdout -> ());

  with_unicode test_promise "sync start verifies the password for an encrypted graph"
    (fun suffix ->
      let root = temp_dir "logseq-cli-sync-start-password-" in
      let verified = ref false in
      let output = ref None in
      let server =
        invoke_server (fun method_ body ->
            if method_ = "thread-api/q" then
              (* Match Datascript: only the symbol dot makes a scalar find. *)
              if Js.String.includes ~search:"~$." body then "true"
              else "[\"~#set\",[[true]]]"
            else if
              method_ = "thread-api/verify-and-save-e2ee-password"
            then (
              verified := true;
              "null")
            else if method_ = "thread-api/db-sync-status"
            then "{\"~:ws-state\":\"~:open\",\"~:last-error\":null}"
            else "null")
      in
      let* () =
        with_server server (fun base_url ->
            write_file
              (Node.Path.join [| root; "cli.edn" |])
              "{:refresh-token \"refresh-token\" :id-token \"id-token\"}\n";
            let* result =
              run_cli_p
                ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
                [|
                  "--root-dir";
                  root;
                  "--graph";
                  ("alpha" ^ suffix);
                  "--output";
                  "json";
                  "sync";
                  "start";
                  "--e2ee-password";
                  ("pw" ^ suffix);
                |]
            in
            output := Some result;
            Js.Promise.resolve ())
      in
      remove_tree root;
      ignore (expect_cli_exit_zero "sync start password" (Option.get !output));
      if !verified then Js.Promise.resolve pass
      else fail_promise "encrypted graph password verification was skipped");

  with_unicode test_promise
    "sync upload without password does not require stored e2ee password"
    (fun suffix ->
      let root = temp_dir "logseq-cli-sync-upload-no-password-" in
      let invoke_calls = ref Vec.empty in
      let server =
        invoke_server (fun method_ body ->
            invoke_calls := Vec.push_front !invoke_calls (method_ ^ "
" ^ body);
            if method_ = "thread-api/get-e2ee-password"
            then
              fail_test ("sync upload unexpectedly requested password: " ^ body);
            if method_ = "thread-api/db-sync-upload-graph"
            then "{\"~:graph-id\":\"graph-1\"}"
            else "null")
      in
      with_server server (fun base_url ->
          let env = [| ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let* result =
            run_cli_p ~env
              [|
                "--root-dir";
                root;
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "sync";
                "upload";
              |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "sync upload no password" result);
          if
            Vec.exists
              (Js.String.includes ~search:"thread-api/db-sync-upload-graph")
              !invoke_calls
          then Js.Promise.resolve pass
          else fail_promise ("missing db-sync upload call\n" ^ result.stdout)));

  with_unicode test_promise
    "sync upload with password initializes e2ee keys before verifying password"
    (fun suffix ->
      let root = temp_dir "logseq-cli-sync-upload-password-keys-" in
      let config_path = Node.Path.join [| root; "cli.edn" |] in
      let invoke_calls = ref Vec.empty in
      let method_names = ref Vec.empty in
      let record_method actual method_name =
        if actual = method_name then
          method_names := Vec.push_back !method_names method_name
      in
      let server =
        invoke_server (fun method_ body ->
            invoke_calls := Vec.push_front !invoke_calls (method_ ^ "
" ^ body);
            record_method method_ "thread-api/db-sync-ensure-user-rsa-keys";
            record_method method_ "thread-api/verify-and-save-e2ee-password";
            record_method method_ "thread-api/db-sync-upload-graph";
            if method_ = "thread-api/db-sync-upload-graph"
            then "{\"~:graph-id\":\"graph-1\"}"
            else "null")
      in
      with_server server (fun base_url ->
          write_file config_path
            "{:refresh-token \"refresh-token\"\n :id-token \"id-token\"}\n";
          let env = [| ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let* result =
            run_cli_p ~env
              [|
                "--root-dir";
                root;
                "--graph";
                ("alpha" ^ suffix);
                "--output";
                "json";
                "sync";
                "upload";
                "--e2ee-password";
                ("pw" ^ suffix);
              |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "sync upload password" result);
          if
            Vec.equal String.equal !method_names
              (Vec.of_array
                 [|
                   "thread-api/db-sync-ensure-user-rsa-keys";
                   "thread-api/verify-and-save-e2ee-password";
                   "thread-api/db-sync-upload-graph";
                 |])
          then
            if
              Vec.exists
                (fun body -> Js.String.includes ~search:"thread-api/db-sync-ensure-user-rsa-keys" body && Js.String.includes ~search:"ensure-server" body
                  && Js.String.includes ~search:("pw" ^ suffix) body)
                !invoke_calls
            then Js.Promise.resolve pass
            else fail_promise "missing ensure-keys password options"
          else
            fail_promise
              ("unexpected sync upload method order: "
              ^ Vec.string_concat " -> " !method_names)));

  with_unicode test_promise
    "sync ensure-keys with password verifies password before ensuring local \
     keys" (fun suffix ->
      let root = temp_dir "logseq-cli-sync-ensure-keys-password-" in
      let config_path = Node.Path.join [| root; "cli.edn" |] in
      let method_names = ref Vec.empty in
      let record_method body method_name =
        if Js.String.includes ~search:method_name body then
          method_names := Vec.push_back !method_names method_name
      in
      let server =
        invoke_server (fun method_ _body ->
            record_method method_ "thread-api/verify-and-save-e2ee-password";
            record_method method_ "thread-api/db-sync-ensure-user-rsa-keys";
            "null")
      in
      with_server server (fun base_url ->
          write_file config_path
            "{:refresh-token \"refresh-token\"\n :id-token \"id-token\"}\n";
          let env = [| ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let* result =
            run_cli_p ~env
              [|
                "--root-dir";
                root;
                "--output";
                "json";
                "sync";
                "ensure-keys";
                "--e2ee-password";
                ("pw" ^ suffix);
              |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "sync ensure-keys password" result);
          if
            Vec.equal String.equal !method_names
              (Vec.of_array
                 [|
                   "thread-api/verify-and-save-e2ee-password";
                   "thread-api/db-sync-ensure-user-rsa-keys";
                 |])
          then Js.Promise.resolve pass
          else
            fail_promise
              ("unexpected sync ensure-keys method order: "
              ^ Vec.string_concat " -> " !method_names)));

  with_unicode test_promise "sync status leaves worker credentials untouched" (fun suffix ->
      let root = temp_dir "logseq-cli-sync-status-" in
      let auth_updated = ref false in
      let server =
        invoke_server (fun method_ _body ->
            if method_ = "thread-api/sync-app-state" then
              auth_updated := true;
            "[\"^ \",\"~:ws-state\",\"~:open\"]")
      in
      with_server server (fun base_url ->
          write_file (Node.Path.join [| root; "cli.edn" |])
            "{:refresh-token \"session\"}\n";
          let* result =
            run_cli_p
              ~env:[| ("LOGSEQ_CLI_BASE_URL", base_url) |]
              [| "--root-dir"; root; "--graph"; ("alpha" ^ suffix); "sync"; "status" |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "sync status" result);
          assert_true "sync status" (not !auth_updated)
            "status must not overwrite refreshed tokens";
          Js.Promise.resolve pass));

  with_unicode test_promise "sync ensure-keys resolves auth file before uploading keys"
    (fun suffix ->
      let root = temp_dir "logseq-cli-sync-ensure-keys-auth-" in
      let auth_path = Node.Path.join [| root; "auth.json" |] in
      let config_path = Node.Path.join [| root; "cli.edn" |] in
      let invoke_calls = ref Vec.empty in
      let server =
        invoke_server (fun method_ body ->
            invoke_calls := Vec.push_front !invoke_calls (method_ ^ "
" ^ body);
            "null")
      in
      with_server server (fun base_url ->
          write_file auth_path
            "{\"provider\":\"cognito\",\"id-token\":\"id-token\",\"access-token\":\"access-token\",\"refresh-token\":\"refresh-token\",\"expires-at\":4102444800000}\n";
          write_file config_path
            (Printf.sprintf
               "{:auth-path %S :oauth-token-endpoint %S :oauth-client-id %S}\n"
               auth_path "https://auth.example.test/renew" "sync-client");
          let env = [| ("LOGSEQ_CLI_BASE_URL", base_url) |] in
          let* result =
            run_cli_p ~env
              [|
                "--root-dir";
                root;
                "--output";
                "json";
                "sync";
                "ensure-keys";
                "--e2ee-password";
                ("pw" ^ suffix);
                "--upload-keys";
              |]
          in
          remove_tree root;
          ignore (expect_cli_exit_zero "sync ensure-keys auth" result);
          if
            Vec.exists
              (fun body -> Js.String.includes ~search:"thread-api/sync-app-state" body && Js.String.includes ~search:"auth/id-token" body
                && Js.String.includes ~search:"id-token" body
                && Js.String.includes ~search:"auth/refresh-token" body
                && Js.String.includes ~search:"auth/oauth-token-url" body
                && Js.String.includes ~search:"https://auth.example.test/renew" body
                && Js.String.includes ~search:"auth/oauth-client-id" body
                && Js.String.includes ~search:"sync-client" body)
              !invoke_calls
          then Js.Promise.resolve pass
          else fail_promise "missing sync-app-state auth payload"));

  with_unicode test_promise "fetch timeout exits non-zero with timeout message" (fun suffix ->
      Js.Promise.make (fun ~resolve ~reject ->
          let request_count = ref 0 in
          let server =
            create_server (fun[@u] req res ->
                let body = ref "" in
                req_set_encoding req "utf8";
                req_on_data req "data" (fun[@u] chunk -> body := !body ^ chunk);
                req_on_end req "end" (fun[@u] () ->
                    incr request_count;
                    let method_ =
                      match query_param (req_url req) "method" with
                      | Some m -> Js.Global.decodeURIComponent m
                      | None -> ""
                    in
                    if method_ <> "thread-api/cli-list-pages" then
                      write_json res 400 (error_response "unexpected request")
                    else
                      set_timeout (fun () -> write_transit res 200 "[]") 500))
          in
          server_listen server 0 "127.0.0.1" (fun[@u] () ->
              let port = (server_address server)##port in
              let child =
                spawn_cli_async
                  ~env:
                    [|
                      ( "LOGSEQ_CLI_BASE_URL",
                        Printf.sprintf "http://127.0.0.1:%d" port );
                    |]
                  [|
                    "--timeout-ms";
                    "100";
                    "--graph";
                    ("alpha" ^ suffix);
                    "--output";
                    "json";
                    "list";
                    "page";
                  |]
              in
              let stdout = ref "" in
              let stderr = ref "" in
              stream_set_encoding child##stdout "utf8";
              stream_set_encoding child##stderr "utf8";
              stream_on_data child##stdout "data" (fun[@u] chunk ->
                  stdout := !stdout ^ chunk);
              stream_on_data child##stderr "data" (fun[@u] chunk ->
                  stderr := !stderr ^ chunk);
              child_on_error child "error" (fun[@u] exn -> (reject exn [@u]));
              child_on_exit child "exit" (fun[@u] code ->
                  server_close server (fun[@u] () ->
                      if !request_count <> 1 then
                        reject_with_assertion reject
                          (Printf.sprintf "expected one request, got %d\n%s\n%s"
                             !request_count !stdout !stderr)
                      else if code = 0 then
                        reject_with_assertion reject
                          ("expected CLI list page to time out\n" ^ !stdout)
                      else if
                        String.contains !stdout 'r'
                        && Js.String.includes ~search:"request timeout" !stdout
                        || String.contains !stderr 'r'
                           && Js.String.includes ~search:"request timeout"
                                !stderr
                      then resolve pass [@u]
                      else
                        reject_with_assertion reject
                          (Printf.sprintf "expected timeout message\n%s\n%s"
                             !stdout !stderr))))))

let registered = ()
