module U = Unicode_samples

let failures=ref 0
let check message value =
  if not value then (incr failures;Printf.eprintf "FAIL: %s\n%!" message)

let await ?(timeout=4.) promise =
  let result=ref None in
  ignore (Js.Promise.catch (fun error -> result:=Some (Error error);Js.Promise.resolve ())
    (Js.Promise.then_ (fun value -> result:=Some (Ok value);Js.Promise.resolve ()) promise));
  let deadline=Unix.gettimeofday ()+.timeout in
  while !result=None && Unix.gettimeofday ()<deadline do Host.drain ();Thread.delay 0.001 done;
  match !result with Some value -> value | None -> failwith "Native Fetch completion timed out"

let test_native_zip_entry_limit () =
  let above_limit = (200 * 1024 * 1024) + 1 in
  match Host_requests.inflate_zip_entry ~expected_size:above_limit "" with
  | _ -> check "Oversized ZIP entry is rejected" false
  | exception Failure reason ->
      check "Oversized ZIP entry is rejected before decoding"
        (reason = "Compressed ZIP entry exceeds the 200 MiB limit")

let test_native_graph_downloads () =
  Native_embed.with_entry_lock (fun () ->
    let root = Sys.getenv "LOGSEQ_UI_STATE_DIR" in
    Unix.putenv "LOGSEQ_GRAPHS_DIR" (Filename.concat root "graphs");
    let graph = "logseq_db_Demo" and data = "SQLite fixture\000\255" in
    let asset = "nested/" ^ U.han_grin ^ ".bin" and payload = String.make 300_000 '\255' ^ "\000" in
    Daemon_client.mkdir_p (Asset_store.graph_dir graph);
    let source = Filename.concat (Asset_store.graph_dir graph) "db.sqlite" in
    Out_channel.with_open_bin source
      (fun out -> output_string out "live database");
    Graph_assets.restore (Asset_store.asset_dir graph) asset payload;
    let retained = "deleted.png" in
    Graph_assets.restore (Asset_store.asset_dir graph) retained "undo-only";
    let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model in
    Fun.protect ~finally:(fun () ->
      Runtime.worker := previous_worker;
      Runtime.read_model := previous_model) (fun () ->
      Runtime.read_model := (fun () -> { Model.initial with repo = Some graph });
      let snapshots = ref [] and fail = ref false in
      let invoke_fn name args =
        match name, args with
        | "thread-api/backup-db-sqlite", Wire.String repo :: Wire.String path :: options when repo = graph ->
            let fields = match options with
              | [] -> []
              | [opts] when Wire.get opts "asset-exclusions?" = Some (Wire.Bool true) ->
                  [Wire.kw "excluded-assets", Wire.Array [Wire.String retained]]
              | _ -> failwith "Invalid backup options"
            in
            snapshots := path :: !snapshots;
            Out_channel.with_open_bin path (fun out -> output_string out data);
            Js.Promise.resolve (if !fail then Wire.Nil else Wire.Map ((Wire.kw "path", Wire.String path) :: fields))
        | _ -> failwith ("Unexpected export request: " ^ name) in
      Runtime.worker := Some { Worker_client.invoke_fn; on_message = (fun _ _ -> ());
        dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      let download run destination =
        let promise = run () in
        Graph_download.drain ~choose:(fun _ -> destination);
        await promise in
      check "Cancelling the dialog skips the snapshot"
        (download Exporter.export_zip None = Ok () && !snapshots = []);
      let db = Filename.concat root "export.sqlite" and zip = Filename.concat root "export.zip" in
      let read path = In_channel.with_open_bin path In_channel.input_all in
      check "SQLite replaces the destination with the worker snapshot"
        (download Exporter.export_binary (Some db) = Ok () && read db = data);
      check "Streamed ZIP skips undo-only files and preserves chunked nested UTF-8 files"
        (download Exporter.export_zip (Some zip) = Ok ()
         && read zip = Zip.build ["db.sqlite", data; "assets/" ^ asset, payload]);
      let sqlite () = Graph_download.save ~graph ~filename:"test.sqlite" `Sqlite in
      check "Export cannot overwrite the open database"
        (Result.is_error (download sqlite (Some source)) && read source = "live database");
      let export_zip () = Graph_download.save ~graph ~filename:"test.zip" `Zip in
      check "A failed ZIP rename cleans staging files"
        (Result.is_error (download export_zip (Some (Asset_store.graph_dir graph)))
         && not (Array.exists (String.starts_with ~prefix:".logseq-download-")
                   (Sys.readdir (Filename.dirname (Asset_store.graph_dir graph)))));
      fail := true;
      check "Failed snapshot preserves existing output and removes temporary files"
        (Result.is_error (download sqlite (Some zip))
         && read zip = Zip.build ["db.sqlite", data; "assets/" ^ asset, payload]
         && List.length !snapshots = 4 && not (List.exists Sys.file_exists !snapshots))))

let test_zip_unsigned_fields () =
  let high = 1 lsl 31 in
  let file = Zip.entry ~name:"large.bin" ~size:high ~offset:(high + 1) ~crc:0l in
  let directory = Zip.directory ~cd_offset:0 [file] in
  let entry = List.hd (Zip.checked_entries directory) in
  check "ZIP sizes and offsets retain the high bit"
    (entry.e_size = high && entry.e_csize = high && entry.e_offset = high + 1);
  check "ZIP reads reject offsets outside the archive"
    (Zip.raw_data directory entry = None
     && Zip.entries (Zip.directory ~cd_offset:high [file]) = [])

let test_graph_zip_entry_checksum () =
  Native_embed.with_entry_lock (fun () ->
    let path = "assets/note.txt" in
    let zip = Zip.build [path, "note"] in
    let entry = List.hd (Zip.entries zip) in
    check "Restore intact ZIP attachment"
      (await (Importer.zip_entry_data zip entry) = Ok "note");
    let damaged = Bytes.of_string zip in
    Bytes.set damaged (entry.e_offset + 30 + String.length path) 'N';
    match await (Importer.zip_entry_data (Bytes.to_string damaged) entry) with
    | Error _ -> ()
    | Ok _ -> check "Reject corrupted ZIP attachment of the same size" false)

let with_server ?(requests=1) respond run =
  let socket=Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback,0));Unix.listen socket 4;
  let port=match Unix.getsockname socket with Unix.ADDR_INET (_,port) -> port | _ -> assert false in
  let received=ref [] and error=ref None in
  let worker=Thread.create (fun () ->
    try for _=1 to requests do
      let readable,_,_=Unix.select [socket] [] [] 2. in
      if readable=[] then failwith "Native Fetch did not connect";
      let connection,_=Unix.accept ~cloexec:true socket in
      let input=Unix.in_channel_of_descr connection in
      Fun.protect ~finally:(fun () -> close_in_noerr input) (fun () ->
        let output=Unix.out_channel_of_descr (Unix.dup ~cloexec:true connection) in
        Fun.protect ~finally:(fun () -> close_out_noerr output) (fun () ->
          let request=String.trim (input_line input) in
          let rec headers collected =
            let line=String.trim (input_line input) in
            if line="" then List.rev collected else
            let colon=String.index line ':' in
            headers ((String.lowercase_ascii (String.sub line 0 colon),
              String.trim (String.sub line (colon+1) (String.length line-colon-1)))::collected) in
          let headers=headers [] in
          let length=match List.assoc_opt "content-length" headers with None -> 0 | Some value -> int_of_string value in
          let body=really_input_string input length in
          received:=(request,headers,body)::!received;
          let status,extra,response=respond request headers body in
          Printf.fprintf output "HTTP/1.1 %d Test\r\nConnection: close\r\nContent-Length: %d\r\n%s\r\n%s"
            status (String.length response) extra response;
          flush output))
    done with failure -> error:=Some failure) () in
  let value=Fun.protect ~finally:(fun () -> Thread.join worker;Unix.close socket)
    (fun () -> run ("http://127.0.0.1:" ^ string_of_int port)) in
  Option.iter (fun failure ->
    check (Printf.sprintf "Native Fetch loopback server handled %d/%d requests: %s"
      (List.length !received) requests (Printexc.to_string failure)) false) !error;
  value,List.rev !received

let test_graph_delete_requests_use_worker_token_without_local_graph () =
  let uuid = "10000000-0000-4000-8000-000000000001" in
  (* Expired JWT fixture with sub=fixture-member. *)
  let expired_token = "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImV4cCI6MX0.fixture" in
  let renewed_token = "renewed-fixture-token" in
  let check_delete message ~path ~response ~expected perform =
    let respond request headers _ =
      if request = "DELETE " ^ path ^ " HTTP/1.1"
         && List.assoc_opt "authorization" headers = Some ("Bearer " ^ renewed_token)
      then response
      else 401, "", ""
    in
    let result, _ =
      with_server respond (fun base ->
        Native_embed.with_entry_lock (fun () ->
          let previous_tokens = !Platform.auth_tokens in
          let previous_worker = !Runtime.worker in
          let previous_model = !Runtime.read_model in
          Fun.protect ~finally:(fun () ->
            Platform.auth_tokens := previous_tokens;
            Runtime.worker := previous_worker;
            Runtime.read_model := previous_model;
            Ui_services.storage_remove "sync-server-url") (fun () ->
            Platform.auth_tokens := ["id-token", expired_token];
            Ui_services.storage_set "sync-server-url" base;
            Runtime.read_model := (fun () -> { Model.initial with repo = None });
            Runtime.worker := Some
              { Worker_client.invoke_fn = (fun name _ ->
                  match name with
                  | "thread-api/ensure-id&access-token" ->
                      Js.Promise.resolve
                        (Wire.Map [Wire.kw "id-token", Wire.String renewed_token])
                  | _ -> Js.Promise.reject (Failure "Unexpected worker endpoint"))
              ; on_message = (fun _ _ -> ())
              ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
            await (perform ()))))
    in
    check message (result = Ok expected)
  in
  let member_path = "/graphs/" ^ uuid ^ "/members/fixture-member" in
  check_delete "A shared graph can be left with the worker-renewed token and no open local graph"
    ~path:member_path ~response:(200, "Content-Type: application/json\r\n", {|{"ok":true}|})
    ~expected:true
    (fun () -> Collaborators.leave_graph ~uuid);
  check_delete "A successful HTTP status without a member removal acknowledgement does not leave the graph"
    ~path:member_path ~response:(200, "Content-Type: application/json\r\n", "{}")
    ~expected:false
    (fun () -> Collaborators.leave_graph ~uuid);
  let graph_path = "/graphs/" ^ uuid in
  let json_headers = "Content-Type: application/json\r\n" in
  List.iter (fun (body, expected) ->
    check_delete ("Cloud graph deletion acknowledgement: " ^ body)
      ~path:graph_path ~response:(200, json_headers, body) ~expected
      (fun () -> Graphs_ops.delete_remote_http uuid))
    [ (Printf.sprintf {|{"graph-id":"%s","deleted":true}|} uuid, true)
    ; (Printf.sprintf {|{"graph-id":"%s","deleted":false}|} uuid, false)
    ; ({|{"graph-id":"10000000-0000-4000-8000-000000000002","deleted":true}|}, false)
    ; ("{}", false) ]

let test_graph_access_token_management_with_expired_login () =
  let path = "/api/v1/personal-access-tokens" in
  let renewed_token = "renewed-fixture-token" in
  let saved_token = "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImV4cCI6MX0.fixture" in
  let json = "Content-Type: application/json\r\n" in
  let revoked = ref false in
  let respond request headers _ =
    if List.assoc_opt "authorization" headers <> Some ("Bearer " ^ renewed_token)
    then 401, json, "{}"
    else if request = "GET " ^ path ^ " HTTP/1.1" then
      200, json,
      (if !revoked then {|{"tokens":[]}|}
       else {|{"tokens":[{"id":"test-token","token-prefix":"existing-prefix"}]}|})
    else if request = "POST " ^ path ^ " HTTP/1.1" then
      201, json, {|{"token":"new-test-token"}|}
    else if request = "DELETE " ^ path ^ "/test-token HTTP/1.1" then begin
      revoked := true;
      204, "", ""
    end else 404, json, "{}"
  in
  let (), requests = with_server ~requests:5 respond (fun base ->
    Native_embed.with_entry_lock (fun () ->
      let previous_tokens = !Platform.auth_tokens
      and previous_worker = !Runtime.worker
      and previous_model = !Runtime.read_model
      and previous_flush = !Runtime.app_flush
      and previous_session = !Rtc_flows.graph_session_state
      and previous_graphs = !Graphs_ops.remote_cache
      and previous_dialogs = !Dialogs_state.st
      and previous_server = Ui_services.storage_get "sync-server-url" in
      Fun.protect ~finally:(fun () ->
        Platform.auth_tokens := previous_tokens;
        Runtime.worker := previous_worker;
        Runtime.read_model := previous_model;
        Runtime.app_flush := previous_flush;
        Rtc_flows.graph_session_state := previous_session;
        Graphs_ops.remote_cache := previous_graphs;
        Dialogs_state.st := previous_dialogs;
        (match previous_server with
         | Some url -> Ui_services.storage_set "sync-server-url" url
         | None -> Ui_services.storage_remove "sync-server-url")) (fun () ->
        let model = {Model.initial with phase = Model.Ready} in
        Runtime.read_model := (fun () -> model);
        Platform.auth_tokens := ["id-token", saved_token];
        Ui_services.storage_set "sync-server-url" base;
        Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name _ ->
              match name with
              | "thread-api/ensure-id&access-token" -> Js.Promise.resolve
                  (Wire.Map [Wire.kw "id-token", Wire.String renewed_token])
              | "thread-api/db-sync-list-remote-graphs" -> Js.Promise.resolve
                  (Wire.Array [Wire.Map [Wire.kw "graph-name", Wire.String "Fixture graph";
                                         Wire.kw "graph-id", Wire.String "fixture-graph"]])
              | _ -> Js.Promise.reject (Failure "Unexpected worker endpoint"))
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        let store = Lui_store.create () in
        let backend =
          { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
          ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
        Dialogs_state.st := None;
        let app = Lui_app.create backend model (fun old () -> old)
            (fun _ _ _ -> Lui_elements.scoped (fun ctx ->
              Dialogs_state.ensure ctx;
              Settings_page.Account_settings.tokens)) in
        Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
          let flush () = ignore (Lui_app.flush app) in
          Runtime.app_flush := flush;
          let find text = List.find_opt (fun id ->
              Lui_store.string_prop store id "text" = Some text) (Lui_store.preorder store) in
          let visible text = Option.is_some (find text) in
          let button label = find (I18n.t ("sync.personal-access-token/" ^ label)) in
          let press id = ignore (Lui_app.dispatch_event app (Press id)); flush () in
          let wait_for condition =
            let deadline = Unix.gettimeofday () +. 1.5 in
            while not (condition ()) && Unix.gettimeofday () < deadline do
              Host.drain (); flush (); Thread.delay 0.001
            done
          in
          ignore (Lui_app.start app);
          let listed () = visible "existing-prefix..." in
          let error () = visible (I18n.t "sync.personal-access-token/request-error") in
          wait_for (fun () -> listed () || error ());
          check "Graph token settings list existing tokens after login renewal" (listed ());
          if listed () then begin
            Option.iter press (button "create");
            wait_for (fun () -> visible "new-test-token");
            check "Graph token settings create a token after login renewal" (visible "new-test-token");
            wait_for (fun () -> Option.is_some (button "revoke"));
            Option.iter (fun id -> press id; Dialogs_state.confirm ()) (button "revoke");
            let empty () = visible (I18n.t "sync.personal-access-token/empty") in
            wait_for empty;
            check "Graph token settings reload after revoking the token" (empty ())
          end)))) in
  check "Graph token management authorizes each HTTP request using the renewed login"
    (List.length requests = 5 &&
     List.for_all (fun (_, headers, _) ->
       List.assoc_opt "authorization" headers = Some ("Bearer " ^ renewed_token)) requests)

let test_encrypted_cloud_creation_waits_for_keys () =
  Native_embed.with_entry_lock (fun () ->
    let previous_tokens = !Platform.auth_tokens
    and previous_worker = !Runtime.worker
    and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush in
    Fun.protect ~finally:(fun () ->
      Platform.auth_tokens := previous_tokens;
      Runtime.worker := previous_worker;
      Runtime.read_model := previous_model;
      Runtime.app_flush := previous_flush) (fun () ->
      let model = {Model.initial with phase = Model.Ready} in
      Runtime.read_model := (fun () -> model);
      Platform.auth_tokens :=
        [ "id-token", "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImNvZ25pdG86Z3JvdXBzIjpbInRlYW0iXX0.fixture"
        ; "refresh-token", "fixture-refresh" ];
      let attempts = Queue.create () in
      let create_requested = ref false in
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun name _ ->
            match name with
            | "thread-api/db-sync-prepare-user-rsa-keys"
            | "thread-api/db-sync-ensure-user-rsa-keys" ->
                Js.Promise.make (fun ~resolve ~reject:_ ->
                  Queue.add (fun result -> resolve result [@u]) attempts)
            | "thread-api/create-or-open-db" ->
                create_requested := true;
                Js.Promise.reject (Failure "Stop before opening the fixture graph")
            | _ -> Js.Promise.reject (Failure ("Unexpected worker endpoint " ^ name)))
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      let store = Lui_store.create () in
      let backend =
        { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
      let app = Lui_app.create backend model (fun old () -> old)
          (fun _ models _ -> New_graph.body models) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        let flush () = ignore (Lui_app.flush app) in
        let settle () = Host.drain (); flush () in
        Runtime.app_flush := flush;
        ignore (Lui_app.start app);
        settle ();
        let find prop key =
          List.find (fun id -> Lui_store.string_prop store id prop = Some (I18n.t key))
            (Lui_store.preorder store)
        in
        let input = find "placeholder" "graph/name-placeholder" in
        let send event = ignore (Lui_app.dispatch_event app event); settle () in
        let toggle_sync () = send (Press (find "text" "graph/use-sync-label")) in
        let enabled () = Lui_store.bool_prop store (find "text" "ui/submit") "enabled" in
        let finish result = Option.iter (fun resolve -> resolve result) (Queue.take_opt attempts); settle () in
        send (TextChanged (input, "Encrypted fixture"));
        toggle_sync ();
        check "Encrypted cloud creation prepares keys before Submit" (not (Queue.is_empty attempts));
        check "Submit is disabled while encryption keys are pending" (not (enabled ()));
        send (Submit input);
        finish Wire.Nil;
        check "A missing key result leaves encrypted Submit retryable" (enabled ());
        send (Submit input);
        check "Submit retries encryption key preparation" (not (Queue.is_empty attempts));
        check "Enter cannot create a graph before its encryption keys are ready" (not !create_requested);
        finish Wire.Nil;
        let toggle_encryption () = send (Press (find "text" "graph/encrypt-data-label")) in
        toggle_encryption ();
        check "Unencrypted cloud creation is available without encryption keys" (enabled ());
        toggle_sync ();
        check "Local creation is available without encryption keys" (enabled ());
        toggle_sync ();
        toggle_encryption ();
        finish (Wire.Bool true);
        check "Submit is enabled after the worker prepares encryption keys" (enabled ()))))

let test_graph_upload_replaces_main_content () =
  Native_embed.with_entry_lock (fun () ->
    let repo = "logseq_db_Upload fixture" in
    let model = {Model.initial with phase = Model.Ready; repo = Some repo;
      repos = [repo]; route = Model.All_graphs} in
    let previous_model = !Runtime.read_model
    and previous_worker = !Runtime.worker
    and previous_flush = !Runtime.app_flush
    and previous_transfer = !Graphs_ops.active_transfer
    and previous_transfer_state = !Graphs_ops.transfer_state
    and previous_repos_changed = !Graphs_ops.on_repos_changed in
    let request = ref (Js.Promise.resolve Wire.Nil) in
    let store = Lui_store.create () in
    let backend =
      { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;
    Logseq_katex.register registry;
    Logseq_codemirror.register registry;
    Logseq_editor.register registry;
    let app = ref None in
    Fun.protect ~finally:(fun () ->
      Option.iter (fun app -> ignore (Lui_app.dispose app)) !app;
      Runtime.read_model := previous_model;
      Runtime.worker := previous_worker;
      Runtime.app_flush := previous_flush;
      Graphs_ops.active_transfer := previous_transfer;
      Graphs_ops.transfer_state := previous_transfer_state;
      Graphs_ops.on_repos_changed := previous_repos_changed) (fun () ->
      Runtime.read_model := (fun () -> model);
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun name _ ->
            if name = "thread-api/db-sync-upload-graph" then !request
            else Js.Promise.resolve Wire.Nil)
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      Graphs_ops.transfer_state := None;
      Graphs_ops.on_repos_changed := (fun () -> ());
      Graphs_ops.set_transfer None;
      let mounted = Lui_app.create_with_extensions backend registry model (fun old () -> old)
        (fun _ models _ -> Chrome.shell models) in
      app := Some mounted;
      let flush () = ignore (Lui_app.flush mounted) in
      let settle () = Host.drain (); flush () in
      let visible label =
        List.exists (fun id -> Lui_store.string_prop store id "text" = Some label)
          (Lui_store.preorder store)
      in
      Runtime.app_flush := flush;
      ignore (Lui_app.start mounted);
      settle ();
      let route_label = I18n.t "graph/all-graphs" in
      let upload_label = I18n.t "sync/creating-remote-graph" in
      check "The current route is visible before upload" (visible route_label);
      let run finish =
        let pending, resolve, reject = Js.Promise.pending () in
        request := pending;
        let upload = Graphs_ops.upload ~graph_e2ee:true repo in
        settle ();
        check "The upload screen replaces the current route while upload is pending"
          (visible upload_label && not (visible route_label));
        finish resolve reject;
        ignore (await upload);
        settle ();
        check "The current route returns when upload settles"
          (visible route_label && not (visible upload_label))
      in
      run (fun _ reject -> reject (Failure "fixture upload failed"));
      run (fun resolve _ ->
        resolve (Wire.Map [Wire.Keyword "graph-id", Wire.String "fixture"]))))

let test_publish_linear_png () =
  (* Deflated linear RGB ICC profile. These source samples all round to zero
     at eight bits, but the sRGB transfer function distinguishes them. *)
  let profile = Transit.base64_decode
      "eJx1kT9IQlEUxj9TMVKowKGhQaKiQUEqyKGGdBBCwqygouV5fWrw3uvx3pNwbmkMWluK5qhRGmx0D2qJ\
       2qMhCFpCbt/NSIk8l3vPj4/z3T/nAgMpQ5huIAmYlucUsunY1vZOLPSCCHwIYgIJTbj2cj6fQ9/4uGct\
       4y6h9upf92+ES7orAN8geV7YjkdeJOcOPFvxETkqqlqJfEqOO7wguaX0YocfFVc6/KbY2ShkgIEAeaTS\
       w8UeFlXHJEfJk6ZREz/3US+J6NbmOvMY5zgKyCKNGIqoYQ8GPCSYrT6e5LdnFft0CK426nBYX0GVzjjV\
       GlzozGXqOoeBuur531665bnZzu6RNBB8kvJ9CgidAO1jKT/PpGyfA36+/dbq+g+fgaWmlPKmq82kgNEw\
       0Gp0tZUmcL0ADDVszdF+f4Nnd/rC8Kvlkv1ZewUyD8DVBTBdBoZ3vwBQ/GTO" in
  let png = Buffer.create 512 in
  Buffer.add_string png "\x89PNG\r\n\x1a\n";
  Host_png.chunk png "IHDR" (Bytes.of_string "\000\000\000\003\000\000\000\002\016\006\000\000\000");
  Host_png.chunk png "iCCP" (Bytes.of_string ("Linear RGB\000\000" ^ profile));
  let pixels = Bytes.make 50 '\000' in
  let write_row row alpha values =
    List.iteri (fun x value ->
      let offset = row * 25 + 1 + x * 8 in
      for channel = 0 to 2 do
        Bytes.set_uint16_be pixels (offset + channel * 2) value
      done;
      Bytes.set_uint16_be pixels (offset + 6) alpha) values
  in
  write_row 0 65535 [0; 64; 128];
  write_row 1 32768 [65535; 0; 65535];
  Host_png.chunk png "IDAT" (Bytes.of_string (Host_png.deflate_stored pixels));
  Host_png.chunk png "IEND" Bytes.empty;
  let encoded = Host_image.publish_variant ~mime:"image/png" ~size:1024
      (Buffer.to_bytes png) |> Option.get in
  let image = Result.fold ~ok:Fun.id ~error:failwith (Host_image.decode encoded) in
  check "Published 16-bit linear PNG preserves sRGB shadow detail"
    (List.for_all (fun (index, expected) ->
       abs (Bytes.get_uint8 image.Lui_scene.ipix index - expected) <= 1)
       [0, 0; 4, 3; 8, 6]);
  check "Published 16-bit linear PNG preserves the second row and its alpha"
    (image.Lui_scene.iw = 3 && image.ih = 2 &&
     List.for_all (fun (index, expected) -> Bytes.get_uint8 image.ipix index = expected)
       [12, 128; 15, 128; 16, 0; 19, 128; 20, 128; 23, 128])

let test_publish_image_uploads () =
  Asset_store.install_image_variant_encoder Host_image.publish_variant_with_width;
  let marker = Filename.temp_file "native-publish" ".tmp" in
  let graph_root = marker ^ ".graphs" in
  Unix.mkdir graph_root 0o700;
  Unix.putenv "LOGSEQ_GRAPHS_DIR" graph_root;
  let repo = "publish-test" and uuid = "10000000-0000-4000-8000-000000000001" in
  let name = uuid ^ ".png" in
  Fun.protect ~finally:(fun () ->
      let path = Asset_store.asset_path repo name in
      if Sys.file_exists path then Sys.remove path;
      List.iter (fun path -> if Sys.file_exists path then Unix.rmdir path)
        [Asset_store.asset_dir repo; Asset_store.graph_dir repo; graph_root];
      Sys.remove marker)
    (fun () ->
      let payload =
        let open Wire in
        let datom attr value = Array [Int 1; kw attr; value; Int 1; Bool true] in
        Map [kw "datoms", Array [datom "block/uuid" (Uuid uuid);
          datom "logseq.property.asset/type" (String "png")]] in
      let tagged = not Host_platform.is_macos in
      let color = if tagged then "\180\075\055\255" else "\255\255\255\255" in
      let original =
        if Sys.win32 then begin
          (* A palette PNG with a transparent right half. *)
          let png = Buffer.create 1024 in
          Buffer.add_string png "\x89PNG\r\n\x1a\n";
          Host_png.chunk png "IHDR"
            (Bytes.of_string "\000\000\000\128\000\000\008\000\008\003\000\000\000");
          Host_png.chunk png "PLTE" (Bytes.of_string "\180\075\055\000\000\000");
          Host_png.chunk png "tRNS" (Bytes.of_string "\255\000");
          let pixels = Bytes.init (2048 * 129)
              (fun i -> if i mod 129 > 64 then '\001' else '\000') in
          Host_png.chunk png "IDAT" (Bytes.of_string (Host_png.deflate_stored pixels));
          Host_png.chunk png "IEND" Bytes.empty;
          Buffer.contents png
        end else
          let pixels = Bytes.init (2048 * 128 * 4) (fun i -> color.[i mod 4]) in
          Host_png.encode_compressed ~w:128 ~h:2048 pixels
      in
      let original =
        if not tagged then original else
          (* A deflated Display P3 ICC profile. In sRGB, (180, 75, 55) becomes
             (195, 66, 46). The color difference detects ignored profiles. *)
          let profile = Transit.base64_decode
              "eJx1kD1IQlEUx3+pYaQRkURDg4NFQ0FfUEMN6WCEhFlBVos+vwKfPd5TwrmlMWhtKYK2qFEabHQMglqi9miIgpaQ23kZ\
                GJHncu/58T/nf7n3gGMhr+mWawz0QtGMhYP+9fiG3/2Mlzba6WM8oVnGfDQaoWV83EmvxO2ofVfrvn/Dk0pbGrR1CE9p\
                hlkUnhWO7BYNm/eFfVoukRI+Eh4x5YHCNVtPNvjB5myDX202V2MhcLiE/dlfnPzFWs7UhQPCAT1f0n7eY//Emy6srUju\
                lz1AjDBB/CQpsU2eIqOSCy08Y9+eJXbEoclpUMaU/iw5cY6IWsIiLTkjelpWnrI987+ztDKTE43bvUFof1TqfRDch1A/\
                UOrzWKn6CTjl79eFpn/vCeaqSqmrpjY8Az0eqFWa2mIVLqehs2IkzMS35JTtyGTg7Qy64tB7I/XNxpx+6pz7YPkFQvdw\
                cQpD0t+99QVVFmkt" in
          let chunk = Buffer.create 400 in
          Host_png.chunk chunk "iCCP" (Bytes.of_string ("Display P3\000\000" ^ profile));
          String.sub original 0 33 ^ Buffer.contents chunk ^
            String.sub original 33 (String.length original - 33)
      in
      ignore (Asset_store.write_asset ~repo ~name ~u8:(Bytes.of_string original));
      let asset_id headers =
        Yojson.Safe.from_string (List.assoc "x-asset-meta" headers)
        |> Yojson.Safe.Util.member "asset_uuid" |> Yojson.Safe.Util.to_string
      in
      let respond _ headers _ =
        (if asset_id headers = uuid ^ "@1024" then 500 else 200), "", ""
      in
      let upload base = Native_embed.with_entry_lock (fun () ->
        await (Publish_view.upload_page_assets ~repo ~base ~token:None
          ~graph_uuid:"10000000-0000-4000-8000-000000000002" payload)) in
      let response, requests = with_server ~requests:3 respond upload in
      let reported = Result.fold ~ok:Transit.to_string ~error:Printexc.to_string response in
      check ("Native publishing reports only the accepted variant with its encoded width: " ^ reported)
        (response = Ok (Wire.Map [Wire.String uuid,
          Wire.Map [Wire.String "base", Wire.Int 100; Wire.Int 1600, Wire.Int 100]]));
      check "Native image publishing sends three asset requests" (List.length requests = 3);
      let uploads = List.map (fun (request, headers, body) ->
          let metadata = Yojson.Safe.from_string (List.assoc "x-asset-meta" headers) in
          let field name = Yojson.Safe.Util.member name metadata in
          check "Published image metadata describes the uploaded bytes"
            (request = "POST /assets HTTP/1.1"
             && List.assoc "content-type" headers = "image/png"
             && field "content_type" = `String "image/png"
             && field "asset_type" = `String "png"
             && field "graph" = `String "10000000-0000-4000-8000-000000000002"
             && field "size" = `Int (String.length body)
             && field "checksum" = `String Digestif.SHA256.(to_hex (digest_string body)));
          let image = Result.fold ~ok:Fun.id ~error:failwith
              (Host_image.decode (Bytes.of_string body)) in
          if tagged then
            check "Published PNG converts Display P3 colors to sRGB"
              (List.for_all (fun (index, expected) ->
                 abs (Bytes.get_uint8 image.Lui_scene.ipix index - expected) <= 2)
                 [0, 195; 1, 66; 2, 46; 3, 255]);
          if Sys.win32 then
            check "Published palette PNG preserves transparency"
              (Bytes.get_uint8 image.ipix (image.iw * 4 - 1) = 0);
          Yojson.Safe.Util.to_string (field "asset_uuid"), ((image.Lui_scene.iw, image.ih), body))
        requests in
      check "Published PNG reaches the base and both responsive URLs"
        (List.map (fun (id, (dimensions, _)) -> id, dimensions) (List.sort compare uploads)
         = [uuid, (100, 1600); uuid ^ "@1024", (64, 1024); uuid ^ "@1600", (100, 1600)]);
      check "The base PNG has the same bytes as the larger variant"
        (List.assoc_opt uuid uploads = List.assoc_opt (uuid ^ "@1600") uploads);
      let base_rejected = ref false in
      let reject_first_base _ headers _ =
        if asset_id headers = uuid && not !base_rejected then begin
          base_rejected := true;
          500, "", ""
        end else
          200, "", ""
      in
      let retry_result, retry_requests = with_server ~requests:4 reject_first_base upload in
      let base_bodies = List.filter_map (fun (_, headers, body) ->
          if asset_id headers = uuid then Some body else None) retry_requests in
      check "A rejected base upload retries the original and reports only responsive widths"
        (base_bodies = [snd (List.assoc uuid uploads); original]
         && retry_result = Ok (Wire.Map [Wire.String uuid,
              Wire.Map [Wire.Int 1024, Wire.Int 64; Wire.Int 1600, Wire.Int 100]])))

let test_publish_password_retry () =
  if Sys.getenv_opt "LOGSEQ_UI_STATE_DIR" = None then
    failwith "The publish dialog test requires an isolated LOGSEQ_UI_STATE_DIR";
  let module W = Wire in
  let oversized_password = String.make 17_000 'a' in
  let uuid = "10000000-0000-4000-8000-000000000001" in
  let repo = "publish-password-test" in
  let model = { Model.initial with repo = Some repo } in
  let payload = W.Map
      [ W.kw "page-uuid", W.Uuid uuid
      ; W.kw "graph-uuid", W.Uuid "10000000-0000-4000-8000-000000000002"
      ; W.kw "block-count", W.Int 1
      ; W.kw "schema-version", W.Int 1 ] in
  let responses = ref
      [ 400, {|{"code":"password-too-long"}|}
      ; 200, {|{"short_url":"/p/test"}|}
      ; 400, {|{"error":"other error"}|} ] in
  let respond _ _ _ =
    match !responses with
    | (status, body) :: rest ->
        responses := rest;
        status, "Content-Type: application/json\r\n", body
    | [] -> failwith "Unexpected publish request"
  in
  let (), requests = with_server ~requests:3 respond (fun base ->
    Native_embed.with_entry_lock (fun () ->
      Ui_services.storage_set "publish-server-url" base;
      Runtime.read_model := (fun () -> model);
      let saved_urls = ref [] in
      let delay_payload = ref false in
      let pending_payload = ref None in
      Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name args ->
                match name, args with
                | "thread-api/build-publish-page-payload", _ when !delay_payload ->
                    Js.Promise.make (fun ~resolve ~reject:_ -> pending_payload := Some resolve)
                | "thread-api/build-publish-page-payload", _ ->
                    Js.Promise.resolve payload
                | "thread-api/apply-outliner-ops",
                  [ W.String graph; W.Array
                      [ W.Array [ W.Keyword "set-block-property";
                                  W.Array [W.Uuid page; W.Keyword property; W.String url] ] ]; _ ]
                  when graph = repo && page = uuid
                    && property = Publish_view.published_url_ident ->
                    saved_urls := url :: !saved_urls;
                    Js.Promise.resolve W.Nil
                | "thread-api/apply-outliner-ops", _ ->
                    Js.Promise.reject (Failure "Unexpected publish property write")
                | _ -> Js.Promise.resolve W.Nil)
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      let store = Lui_store.create () in
      let backend =
        { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
      let app = Lui_app.create backend model (fun old () -> old)
          (fun _ models _ -> Dialogs_view.render models) in
      let toasts = ref [] in
      Fun.protect ~finally:(fun () ->
        ignore (Lui_app.dispose app);
        Runtime.app_flush := ignore;
        Runtime.app_send := (fun _ -> false);
        Runtime.worker := None) (fun () ->
        let flush () = ignore (Lui_app.flush app) in
        Runtime.app_flush := flush;
        Runtime.app_send := (fun action ->
          (match action with Action.Toast_push toast -> toasts := toast :: !toasts | _ -> ());
          true);
        ignore (Lui_app.start app);
        let send event = ignore (Lui_app.dispatch_event app event); flush () in
        let open_dialog () =
          Publish_view.open_dialog uuid (Some 1);
          flush ();
          List.find (fun id -> Lui_store.kind store id = "secure-field")
            (Lui_store.preorder store)
        in
        let error_visible () =
          Lui_store.preorder store |> List.exists (fun id ->
            Lui_store.string_prop store id "text"
            = Some (I18n.t "publish/password-too-long-error"))
        in
        let open_ () = Dialogs_state.is_open "publish-page" in
        let wait_for_publish () =
          let deadline = Unix.gettimeofday () +. 2. in
          while (Publish_view.value ()).publishing && Unix.gettimeofday () < deadline do
            Host.drain (); flush (); Thread.delay 0.001
          done;
          check "Publish request settles" (not (Publish_view.value ()).publishing)
        in
        let field = open_dialog () in
        delay_payload := true;
        send (Submit field);
        check "Publish is still cancellable before building its payload"
          ((Publish_view.value ()).publishing && not (Publish_view.value ()).committed);
        let cancel =
          List.find (fun id ->
            Lui_store.kind store id = "button"
            && Lui_store.string_prop store id "text" = Some (I18n.t "ui/cancel"))
            (Lui_store.preorder store) in
        send (Press cancel);
        check "Cancel closes an uncommitted publish" (not (open_ ()));
        let deadline = Unix.gettimeofday () +. 2. in
        while Option.is_none !pending_payload && Unix.gettimeofday () < deadline do
          Host.drain (); flush (); Thread.delay 0.001
        done;
        Option.get !pending_payload payload;
        delay_payload := false;
        wait_for_publish ();
        check "Cancelled publication produced no URL or success message"
          (!saved_urls = [] && !toasts = []);
        let field = open_dialog () in
        send (TextChanged (field, oversized_password));
        send (Submit field);
        wait_for_publish ();
        check "Password rejection keeps the dialog and its editable value"
          (open_ () && error_visible ()
           && Lui_store.string_prop store field "text" = Some oversized_password
           && not (Lui_store.bool_prop store field "read-only"));
        let check_single_line label field =
          let layout = Lui_layout.create () in
          Lui_layout.sync ~width:900. ~height:600.
            ~measure:(fun id _ _ _ -> Some (160., if id = field then 600. else 20.))
            layout store;
          check label
            (Lui_store.string_prop store field "text" = Some oversized_password &&
             match Lui_layout.rect layout field with
             | Some rect -> rect.Lui_scene.h > 0. && rect.h <= 40.
             | None -> false)
        in
        check_single_line "The oversized masked password fits in a single-line field" field;
        let show_password =
          List.find (fun id ->
            Lui_store.string_prop store id "accessibility-label" =
              Some (I18n.t "publish/show-password"))
            (Lui_store.preorder store)
        in
        send (Press show_password);
        check "Revealing the password keeps its error visible" (error_visible ());
        let field = List.find (fun id -> Lui_store.kind store id = "input")
            (Lui_store.preorder store) in
        check_single_line "The oversized revealed password fits in a single-line field" field;
        send (TextChanged (field, "retry"));
        check "Editing the password clears its error" (not (error_visible ()));
        send (Submit field);
        wait_for_publish ();
        check "Successful retry saves and reports the published URL and closes the dialog"
          (not (open_ ()) &&
           !saved_urls = [base ^ "/p/test"] &&
           match !toasts with
           | [{ Model.toast_kind = "success"; toast_code = Some (Model.Link url); _ }] ->
               url = base ^ "/p/test"
           | _ -> false);
        let field = open_dialog () in
        send (Submit field);
        wait_for_publish ();
        check "Unrelated HTTP 400 dismisses the dialog" (not (open_ ()))))) in
  check "Publish requests contain the original and corrected passwords"
    (List.map (fun (path, _, body) ->
       path, Option.bind (W.get (Transit.of_string body) "page-password") W.as_string)
       requests =
     [ "POST /pages HTTP/1.1", Some oversized_password
     ; "POST /pages HTTP/1.1", Some "retry"
     ; "POST /pages HTTP/1.1", None ])

let test_remote_graph_encryption_default () =
  Native_embed.with_entry_lock (fun () ->
    let previous_tokens = !Platform.auth_tokens
    and previous_worker = !Runtime.worker
    and previous_session = !Rtc_flows.graph_session_state
    and previous_graphs = !Graphs_ops.remote_cache in
    Fun.protect ~finally:(fun () ->
      Platform.auth_tokens := previous_tokens;
      Runtime.worker := previous_worker;
      Rtc_flows.graph_session_state := previous_session;
      Graphs_ops.remote_cache := previous_graphs) (fun () ->
      let graph name uuid fields =
        Wire.Map ((Wire.kw "graph-name", Wire.String name)
                  :: (Wire.kw "graph-id", Wire.String uuid) :: fields) in
      let rows = Wire.Array
        [ graph "Legacy" "10000000-0000-4000-8000-000000000001" []
        ; graph "Unencrypted" "10000000-0000-4000-8000-000000000002"
            [Wire.kw "graph-e2ee?", Wire.Bool false] ] in
      Platform.auth_tokens := ["id-token", "fixture-encryption-account"];
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun endpoint _ ->
            if endpoint = "thread-api/db-sync-list-remote-graphs" then
              Js.Promise.resolve rows
            else Js.Promise.reject (Failure "Unexpected worker endpoint"))
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      check "Cloud graphs default to encryption when the server omits graph-e2ee?"
        (match await (Graphs_ops.list_remote_graphs ()) with
         | Ok [{e2ee = true; _}; {e2ee = false; _}] -> true
         | _ -> false)))

let test_remote_graph_cache_after_failed_refresh () =
  Native_embed.with_entry_lock (fun () ->
    let previous_tokens = !Platform.auth_tokens in
    let previous_worker = !Runtime.worker in
    let previous_graphs = !Graphs_ops.remote_cache in
    let previous_views = !Graphs_ops.remote_views in
    Fun.protect ~finally:(fun () ->
      Platform.auth_tokens := previous_tokens;
      Runtime.worker := previous_worker;
      Graphs_ops.remote_views := previous_views;
      Graphs_ops.remote_cache := previous_graphs) (fun () ->
      let scheduler = Signal.scheduler () in
      let view_rows = Signal.state scheduler None in
      Graphs_ops.remote_views := [view_rows];
      (* JWT fixtures with the same sub and different exp claims. *)
      Platform.auth_tokens :=
        ["id-token", "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImV4cCI6MX0.fixture"];
      let name = "Known cloud graph" in
      let uuid = "10000000-0000-4000-8000-000000000001" in
      let successful_reply = Wire.Array
        [Wire.Map [Wire.kw "graph-name", Wire.String name;
                   Wire.kw "graph-id", Wire.String uuid]] in
      let reply = ref (Js.Promise.resolve successful_reply) in
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun name _ ->
            match name with
            | "thread-api/sync-app-state" -> Js.Promise.resolve Wire.Nil
            | "thread-api/db-sync-list-remote-graphs" -> !reply
            | _ -> Js.Promise.reject (Failure "Unexpected worker endpoint"))
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      let known = await (Graphs_ops.list_remote_graphs ()) in
      check "A successful refresh caches the known cloud graph"
        (match known with
         | Ok [{ Graphs_ops.name = actual_name; uuid = actual_uuid; _ }] ->
             actual_name = name && actual_uuid = uuid
         | _ -> false);
      let failed_reply =
        Js.Promise.resolve (Wire.Tagged ("error", Wire.Map [Wire.kw "status", Wire.Int 503])) in
      reply := failed_reply;
      Platform.auth_tokens :=
        ["id-token", "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImV4cCI6Mn0.fixture"];
      check "A worker error retains the known cloud graph"
        (await (Graphs_ops.list_remote_graphs ()) = known
         && Ok (Graphs_ops.remote_graphs ()) = known);
      reply := Js.Promise.resolve (Wire.Array []);
      check "A successful empty list clears the cached cloud graph"
        (await (Graphs_ops.list_remote_graphs ()) = Ok []
         && Graphs_ops.remote_graphs () = []);
      reply := Js.Promise.resolve successful_reply;
      ignore (await (Graphs_ops.list_remote_graphs ()));
      let delayed, resolve, _ = Js.Promise.pending () in
      reply := delayed;
      let previous_refresh = Graphs_ops.list_remote_graphs () in
      Host.drain ();
      Platform.auth_tokens := ["id-token", "different-account"];
      reply := failed_reply;
      check "A failed refresh after switching accounts hides the previous account's graphs"
        (await (Graphs_ops.list_remote_graphs ()) = Ok []
         && Graphs_ops.remote_graphs () = []);
      resolve successful_reply;
      check "A delayed refresh cannot restore the previous account's graphs"
        (await previous_refresh = Ok [] && Graphs_ops.remote_graphs () = []);
      reply := Js.Promise.resolve successful_reply;
      ignore (await (Graphs_ops.list_remote_graphs ()));
      Signal.stabilize scheduler;
      check "The mounted view receives the current account's cloud rows"
        (Signal.get (Signal.value view_rows) = Result.to_option known);
      (* Simulate a different tab clearing storage without a local auth event. *)
      Platform.auth_tokens := [];
      check "Refreshing after external logout returns an empty list"
        (await (Graphs_ops.list_remote_graphs ()) = Ok []);
      Signal.stabilize scheduler;
      check "Refreshing after external logout clears the mounted view"
        (Signal.get (Signal.value view_rows) = None)))

let test_all_graphs_follows_auth_session () =
  Native_embed.with_entry_lock (fun () ->
    let previous_tokens = !Platform.auth_tokens
    and previous_worker = !Runtime.worker
    and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush
    and previous_session = !Rtc_flows.graph_session_state
    and previous_graphs = !Graphs_ops.remote_cache
    and previous_repos_changed = !Graphs_ops.on_repos_changed in
    let model = { Model.initial with phase = Model.Ready; route = Model.All_graphs;
      repos = ["logseq_db_Local"] } in
    let store = Lui_store.create () in
    let backend =
      { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
    Fun.protect ~finally:(fun () ->
      Platform.auth_tokens := previous_tokens;
      Runtime.worker := previous_worker;
      Runtime.read_model := previous_model;
      Runtime.app_flush := previous_flush;
      Rtc_flows.graph_session_state := previous_session;
      Graphs_ops.remote_cache := previous_graphs;
      Graphs_ops.on_repos_changed := previous_repos_changed) (fun () ->
      Runtime.read_model := (fun () -> model);
      Graphs_ops.remote_cache := None;
      let name = ref "First account cloud graph" in
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun endpoint _ ->
            match endpoint with
            | "thread-api/list-db" ->
                Js.Promise.resolve (Wire.Array [Wire.Map [Wire.kw "name", Wire.String "logseq_db_Local"]])
            | "thread-api/db-sync-list-remote-graphs" ->
                Js.Promise.resolve (Wire.Array
                  [Wire.Map [Wire.kw "graph-name", Wire.String !name;
                             Wire.kw "graph-id", Wire.String !name;
                             Wire.kw "role", Wire.String "manager"]])
            | _ -> Js.Promise.reject (Failure "Unexpected worker endpoint"))
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      Platform.auth_tokens := ["id-token", "fixture-first-account"];
      let app = Lui_app.create backend model (fun model () -> model)
          (fun _ models _ -> Graphs_view.view models) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
        let visible title =
          List.exists (fun id -> Lui_store.string_prop store id "text" = Some title)
            (Lui_store.preorder store) in
        let settle () =
          for _ = 1 to 8 do
            Host.drain ();
            ignore (Lui_app.flush app)
          done in
        ignore (Lui_app.start app);
        settle ();
        check "Mounted All Graphs starts with the first account's cloud graph" (visible !name);
        let old_name = !name in
        name := "Second account cloud graph";
        Platform.auth_tokens := ["id-token", "fixture-second-account"];
        Rtc_flows.bump_auth ();
        settle ();
        check "Mounted All Graphs replaces cloud rows on account change"
          (visible !name && not (visible old_name)))))

let test_all_graphs_refresh_button () =
  Native_embed.with_entry_lock (fun () ->
    let previous_tokens = !Platform.auth_tokens
    and previous_worker = !Runtime.worker
    and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush
    and previous_session = !Rtc_flows.graph_session_state
    and previous_graphs = !Graphs_ops.remote_cache
    and previous_transfer_state = !Graphs_ops.transfer_state
    and previous_repos_changed = !Graphs_ops.on_repos_changed in
    Fun.protect ~finally:(fun () ->
      Platform.auth_tokens := previous_tokens;
      Runtime.worker := previous_worker;
      Runtime.read_model := previous_model;
      Runtime.app_flush := previous_flush;
      Rtc_flows.graph_session_state := previous_session;
      Graphs_ops.remote_cache := previous_graphs;
      Graphs_ops.transfer_state := previous_transfer_state;
      Graphs_ops.on_repos_changed := previous_repos_changed) (fun () ->
      let model = { Model.initial with phase = Model.Ready; route = Model.All_graphs;
        repos = ["logseq_db_Local"] } in
      Runtime.read_model := (fun () -> model);
      Graphs_ops.transfer_state := None;
      Platform.auth_tokens := ["id-token", "fixture-refresh-account"];
      Graphs_ops.set_remote_graphs
        [{name = "Cached cloud graph"; uuid = "cached"; role = "manager";
          ready = true; e2ee = false; schema_version = None; created_at = None}];
      let first_response, resolve_first, _ = Js.Promise.pending () in
      let retry_response, resolve_retry, _ = Js.Promise.pending () in
      let cloud_response = ref first_response in
      let requests = ref 0 in
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun endpoint _ ->
            match endpoint with
            | "thread-api/db-sync-list-remote-graphs" ->
                incr requests;
                !cloud_response
            | "thread-api/list-db" -> Js.Promise.resolve (Wire.Array [])
            | _ -> Js.Promise.reject (Failure "Unexpected worker endpoint"))
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      let store = Lui_store.create () in
      let backend =
        { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
      let app = Lui_app.create backend (model, false)
          (fun (model, _) switcher_open -> model, switcher_open)
          (fun ctx state _ ->
            let models = Logseq_el.own ctx (Signal.map fst state) in
            let switcher_open = Logseq_el.own ctx (Signal.map snd state) in
            let state value = Signal.state ctx.Lui_ui.ui_scheduler value in
            let sidebar : Sidebar_state.t =
              { favorites = state []; home_page = state None; favorite_drop = state None;
                recents = state []; nav_checked = state []; nav_tag_uuids = state [];
                open_menu = state "repos"; groups_collapsed = state [];
                left_width = state 246.; viewport_w = state 1440.} in
            Lui_elements.column
              [ Graphs_view.view models
              ; Lui_elements.if_ ~test:switcher_open
                  (Left_sidebar_view.repos_menu sidebar models) ]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        let flush () = ignore (Lui_app.flush app) in
        Runtime.app_flush := flush;
        let settle () = for _ = 1 to 8 do Host.drain (); flush () done in
        let refresh_button () =
          List.find (fun id ->
            Lui_store.string_prop store id "text" = Some (I18n.t "ui/refresh"))
            (Lui_store.preorder store) in
        let button_enabled () = Lui_store.bool_prop store (refresh_button ()) "enabled" in
        let switcher_refresh_enabled () =
          let button = List.find (fun id ->
            Lui_store.string_prop store id "accessibility-label"
              = Some (I18n.t "graph/refresh-remote-graphs"))
            (Lui_store.preorder store) in
          Lui_store.bool_prop store button "enabled" in
        ignore (Lui_app.start app);
        settle ();
        check "All Graphs disables Refresh while its automatic cloud refresh is pending"
          (not (button_enabled ()));
        ignore (Lui_app.send app true);
        settle ();
        check "Opening the switcher during a cloud list request does not send another request"
          (!requests = 1);
        check "The switcher disables Refresh while the shared cloud list is pending"
          (not (switcher_refresh_enabled ()));
        resolve_first (Wire.Tagged ("error", Wire.Map [Wire.kw "status", Wire.Int 503]));
        settle ();
        check "All Graphs re-enables Refresh after a failed cloud refresh"
          (button_enabled ());
        check "The switcher re-enables Refresh after a failed cloud refresh"
          (switcher_refresh_enabled ());
        cloud_response := retry_response;
        let before_click = !requests in
        ignore (Lui_app.dispatch_event app (Press (refresh_button ())));
        settle ();
        check "One manual Refresh sends a single cloud list request"
          (!requests = before_click + 1);
        check "All Graphs disables Refresh while a retry is pending" (not (button_enabled ()));
        check "The switcher also disables Refresh while the retry is pending"
          (not (switcher_refresh_enabled ()));
        resolve_retry (Wire.Array [
          Wire.Map [Wire.kw "graph-name", Wire.String "Cached cloud graph";
                    Wire.kw "graph-id", Wire.String "cached";
                    Wire.kw "role", Wire.String "manager";
                    Wire.kw "graph-e2ee?", Wire.Bool false] ]);
        settle ();
        check "Both views re-enable Refresh after a successful retry"
          (button_enabled () && switcher_refresh_enabled ()))))

let test_all_graphs_upload_availability () =
  Native_embed.with_entry_lock (fun () ->
    let previous_tokens = !Platform.auth_tokens
    and previous_worker = !Runtime.worker
    and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush
    and previous_session = !Rtc_flows.graph_session_state
    and previous_graphs = !Graphs_ops.remote_cache
    and previous_repos_changed = !Graphs_ops.on_repos_changed in
    Fun.protect ~finally:(fun () ->
      Platform.auth_tokens := previous_tokens;
      Runtime.worker := previous_worker;
      Runtime.read_model := previous_model;
      Runtime.app_flush := previous_flush;
      Rtc_flows.graph_session_state := previous_session;
      Graphs_ops.remote_cache := previous_graphs;
      Graphs_ops.on_repos_changed := previous_repos_changed) (fun () ->
      Platform.auth_tokens := [];
      Graphs_ops.remote_cache := None;
      let repo = "logseq_db_Upload fixture" in
      let model = {Model.initial with phase = Model.Ready;
        route = Model.All_graphs; repos = [repo]; repo = Some repo} in
      Runtime.read_model := (fun () -> model);
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun endpoint _ ->
            match endpoint with
            | "thread-api/list-db" ->
                Js.Promise.resolve (Wire.Array [Wire.Map [Wire.kw "name", Wire.String repo]])
            | "thread-api/db-sync-list-remote-graphs" -> Js.Promise.resolve (Wire.Array [])
            | _ -> Js.Promise.reject (Failure "Unexpected worker endpoint"))
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      let store = Lui_store.create () in
      let backend =
        { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
      let app = Lui_app.create backend model (fun _ next -> next)
          (fun _ models _ -> Graphs_view.view models) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        Runtime.read_model := (fun () -> Lui_app.model app);
        let flush () = ignore (Lui_app.flush app) in
        Runtime.app_flush := flush;
        let visible key =
          List.exists (fun id -> Lui_store.string_prop store id "text" = Some (I18n.t key))
            (Lui_store.preorder store) in
        let upload_visible () =
          Host.drain ();
          flush ();
          if not (visible "graph/delete-local-action") then begin
            let trigger = List.find (fun id ->
              Lui_store.string_prop store id "style-class" = Some "graph-action-btn")
              (Lui_store.preorder store) in
            ignore (Lui_app.dispatch_event app (Press trigger));
            flush ()
          end;
          if not (visible "graph/delete-local-action") then failwith "Graph actions did not open";
          visible "graph/use-sync-beta" in
        ignore (Lui_app.start app);
        flush ();
        check "A signed-out user cannot upload the current graph" (not (upload_visible ()));
        Platform.auth_tokens :=
          ["id-token", "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImNvZ25pdG86Z3JvdXBzIjpbInRlYW0iXX0.fixture"];
        Rtc_flows.bump_auth ();
        check "Signing in enables uploading from the mounted graph row" (upload_visible ());
        ignore (Lui_app.send app {model with repo = None});
        flush ();
        check "Only the open graph can be uploaded" (not (upload_visible ()));
        ignore (Lui_app.send app model);
        flush ();
        check "Selecting the graph makes the upload action available again" (upload_visible ());
        Platform.auth_tokens := [];
        Rtc_flows.bump_auth ();
        check "Signing out removes upload from the mounted graph row" (not (upload_visible ())))))

let test_toolbar_graph_actions ~signed_in_at_mount =
  Native_embed.with_entry_lock (fun () ->
    let local_repo = "logseq_db_Local"
    and synced = "logseq_db_Synced"
    and slow = "logseq_db_Slow"
    and remote = "logseq_db_Preparing" in
    let block = "10000000-0000-4000-8000-000000000002" in
    let model = { Model.initial with phase = Model.Ready; repo = Some local_repo;
      repos = [local_repo; synced; slow; remote] } in
    let previous_tokens = !Platform.auth_tokens
    and previous_worker = !Runtime.worker
    and previous_model = !Runtime.read_model
    and previous_flush = !Runtime.app_flush
    and previous_session = !Rtc_flows.graph_session_state
    and previous_graphs = !Graphs_ops.remote_cache
    and previous_transfer_state = !Graphs_ops.transfer_state
    and previous_sidebar = !Sidebar_state.st_ref
    and previous_dialogs = !Dialogs_state.st
    and previous_focus = !Dialogs_state.focus_returns
    and previous_settings = !Settings_state.st in
    Fun.protect ~finally:(fun () ->
      Settings_state.st := previous_settings;
      Platform.auth_tokens := previous_tokens;
      Runtime.worker := previous_worker;
      Runtime.read_model := previous_model;
      Runtime.app_flush := previous_flush;
      Rtc_flows.graph_session_state := previous_session;
      Graphs_ops.remote_cache := previous_graphs;
      Graphs_ops.transfer_state := previous_transfer_state;
      Sidebar_state.st_ref := previous_sidebar;
      Dialogs_state.st := previous_dialogs;
      Dialogs_state.focus_returns := previous_focus) (fun () ->
      Settings_state.st := None;
      let slow_lookup, finish_slow_lookup, _ = Js.Promise.pending () in
      let cloud_list, finish_cloud_list, reject_cloud_list = Js.Promise.pending () in
      let cloud_reply = ref cloud_list in
      let visible = ref None in
      let tokens =
        ["id-token", "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImNvZ25pdG86Z3JvdXBzIjpbInRlYW0iXX0.fixture"] in
      Platform.auth_tokens := if signed_in_at_mount then tokens else [];
      Graphs_ops.remote_cache := None;
      Graphs_ops.transfer_state := None;
      Sidebar_state.st_ref := None;
      Dialogs_state.st := None;
      Dialogs_state.focus_returns := [];
      Runtime.worker := Some
        { Worker_client.invoke_fn = (fun endpoint args ->
            match endpoint, args with
            | "thread-api/db-sync-list-remote-graphs", _ -> !cloud_reply
            | "thread-api/get-blocks", [Wire.String repo; Wire.Array []] when repo = synced ->
                Js.Promise.resolve (Wire.Array [])
            | "thread-api/get-blocks", [Wire.String repo; Wire.Array [request]]
                when repo = synced && Wire.get request "id" = Some (Wire.Uuid block) ->
                Js.Promise.resolve (Wire.Array [Wire.Map [Wire.kw "block", Wire.Map
                  [Wire.kw "block/uuid", Wire.Uuid block;
                   Wire.kw "block/updated-at", Wire.Float (Ui_services.time_now () -. 86400000.)]]])
            | "thread-api/get-rtc-graph-uuid", [Wire.String repo] when repo = slow ->
                slow_lookup
            | "thread-api/get-rtc-graph-uuid", [Wire.String repo] when repo = synced ->
                Js.Promise.resolve (Wire.Uuid "10000000-0000-4000-8000-000000000001")
            | "thread-api/get-key-value", [Wire.String repo; Wire.Keyword "logseq.kv/graph-remote?"]
                when repo = remote -> Js.Promise.resolve (Wire.Bool true)
            | _ -> Js.Promise.resolve Wire.Nil)
        ; on_message = (fun _ _ -> ())
        ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      let store = Lui_store.create () in
      let backend =
        { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;
      Logseq_katex.register registry;
      Logseq_codemirror.register registry;
      Logseq_editor.register registry;
      let app = Lui_app.create_with_extensions backend registry model (fun _ next -> next)
        (fun context models _ ->
          let inset = Signal.constant context.Lui_ui.ui_scheduler 0 in
          Settings_state.ensure context;
          let mounted = Signal.state context.ui_scheduler true in
          visible := Some mounted;
          Lui_elements.column [Chrome.topbar ~inset models; Dialogs_view.render models;
            Lui_elements.if_ ~test:(Signal.value mounted)
              (Lazy_children.track_mounted ~scope:"main" ~uuid:block (Lui_elements.row []))])
      in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        Runtime.read_model := (fun () -> Lui_app.model app);
        let flush () = ignore (Lui_app.flush app) in
        Runtime.app_flush := flush;
        let settle () = for _ = 1 to 8 do Host.drain (); flush () done in
        let upload_button () =
          List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-label"
            = Some (I18n.t "graph/use-sync-beta")) (Lui_store.preorder store) in
        let select repo =
          ignore (Lui_app.send app {model with repo = Some repo});
          settle () in
        ignore (Lui_app.start app);
        settle ();
        if not signed_in_at_mount then begin
          check "The toolbar does not offer to upload a graph when signed out"
            (upload_button () = None);
          Platform.auth_tokens := tokens;
          Rtc_flows.bump_auth ();
          settle ()
        end;
        check "The native toolbar waits for the first cloud list before offering upload"
          (upload_button () = None);
        if signed_in_at_mount then begin
          reject_cloud_list (Failure "503 Service Unavailable");
          settle ();
          check "A failed initial cloud list leaves upload unavailable"
            (upload_button () = None)
        end else begin
          finish_cloud_list (Wire.Array [Wire.Map
            [Wire.kw "graph-name", Wire.String "Local";
             Wire.kw "graph-id", Wire.String "matching-cloud-graph"]]);
          settle ();
          check "The initial cloud list blocks upload for the same-name graph"
            (upload_button () = None)
        end;
        cloud_reply := Js.Promise.resolve (Wire.Array []);
        ignore (Graphs_ops.list_remote_graphs ());
        settle ();
        let confirmation =
          match upload_button () with
          | None -> None
          | Some button ->
              ignore (Lui_app.dispatch_event app (Press button));
              settle ();
              (Dialogs_state.value ()).confirm
        in
        check "The toolbar opens the upload confirmation for the current local graph"
          (Option.map (fun (c : Dialogs_state.confirm) -> c.desc) confirmation =
           Some (I18n.t1 "graph/upload-local-confirm-desc" "Local"));
        check "The upload dialog starts with encryption enabled on its own scheduler"
          (match confirmation with
           | Some { checkbox = Some checkbox; _ } ->
               Runtime.signal_get checkbox.cc_checked
               && Signal.signal_owner (Signal.value checkbox.cc_checked)
                  == Signal.signal_owner (Dialogs_state.signal ())
           | _ -> false);
        Dialogs_state.close_confirm ();
        select slow;
        select synced;
        finish_slow_lookup Wire.Nil;
        settle ();
        check "A late local graph lookup cannot offer to upload the current synced graph"
          (upload_button () = None);
        select remote;
        check "The toolbar does not offer to upload a remote graph awaiting its UUID"
          (upload_button () = None);
        select local_repo;
        check "Switching back to a local graph restores the toolbar upload button"
          (upload_button () <> None);
        Graphs_ops.set_remote_graphs
          [{name = "Local"; uuid = "matching-cloud-graph"; role = "manager";
            ready = true; e2ee = false; schema_version = None; created_at = None}];
        settle ();
        check "A matching cloud graph hides upload for the current local graph"
          (upload_button () = None);
        Graphs_ops.set_remote_graphs [];
        settle ();
        check "Removing the cloud collision restores the toolbar upload button"
          (upload_button () <> None);
        let slider () = List.find_opt (fun id -> Lui_store.kind store id = "slider")
          (Lui_store.preorder store) in
        Settings_state.toggle_recent ();
        settle ();
        check "Local graphs have no recent slider" (slider () = None);
        select synced;
        Graphs_ops.set_remote_graphs
          [{name = "Synced"; uuid = "10000000-0000-4000-8000-000000000001"; role = "manager";
            ready = true; e2ee = false; schema_version = None; created_at = None}];
        settle ();
        check "A synced graph shows the recent slider when its cloud entry arrives"
          (slider () <> None);
        let highlighted () = Settings_state.Recent_blocks.mem block (Settings_state.value ()).recent_blocks in
        check "The default window includes yesterday's mounted block without moving the slider"
          (highlighted ());
        Signal.set (Option.get !visible) false;
        settle ();
        check "Unmounted rows leave the recent set" (not (highlighted ()));
        Signal.set (Option.get !visible) true;
        settle ();
        check "Remounted recent rows are highlighted without moving the slider" (highlighted ());
        let days = Option.get (slider ()) in
        let layout = Lui_layout.create () in
        Lui_layout.sync ~width:900. ~height:600. layout store;
        check "Recent days slider has a visible track and pointer target"
          (match Lui_layout.rect layout days with
           | Some rect -> rect.Lui_scene.w >= 100. && rect.h >= 16.
           | None -> false);
        ignore (Lui_app.dispatch_event app (ValueChanged (days, 0.)));
        settle ();
        check "Zero days excludes yesterday's block" (not (highlighted ()));
        ignore (Lui_app.dispatch_event app (ValueChanged (days, 0.03)));
        settle ();
        check "Widening the window restores the highlight" (highlighted ());
        let quit = List.find (fun id -> Lui_store.string_prop store id "accessibility-label"
          = Some (I18n.t "header/quit-highlight-recent-blocks")) (Lui_store.preorder store) in
        ignore (Lui_app.dispatch_event app (Press quit));
        settle ();
        check "Quit removes the native slider and highlights"
          (slider () = None && Settings_state.Recent_blocks.is_empty (Settings_state.value ()).recent_blocks))))

let test_invitation_dialog ~manager ~count =
  let role = if manager then "manager" else "member" in
  let token = "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciJ9.fixture" in
  let manager_index = if manager then 0 else 1 in
  let members = List.init count (fun i ->
    let id = if i = 0 then "fixture-member" else "person-" ^ string_of_int i in
    let member_role = if i = manager_index then "manager" else "member" in
    Printf.sprintf {|{"user-id":"%s","username":"%s","role":"%s","email":"%s@example.org"}|} id id member_role id) in
  let respond _ _ _ =
    200, "Content-Type: application/json\r\n", {|{"members":[|} ^ String.concat "," members ^ "]}" in
  ignore (with_server respond (fun base ->
    Native_embed.with_entry_lock (fun () ->
      let tokens = !Platform.auth_tokens and worker = !Runtime.worker
      and read_model = !Runtime.read_model and app_flush = !Runtime.app_flush
      and session = !Rtc_flows.graph_session_state
      and server = Ui_services.storage_get "sync-server-url" in
      let model = {Model.initial with repo = Some "logseq_db_Shared"; phase = Model.Ready} in
      let store = Lui_store.create () in
      let backend =
        { Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
      Fun.protect ~finally:(fun () ->
        Platform.auth_tokens := tokens;
        Runtime.worker := worker;
        Runtime.read_model := read_model;
        Runtime.app_flush := app_flush;
        Rtc_flows.graph_session_state := session;
        match server with
        | None -> Ui_services.storage_remove "sync-server-url"
        | Some url -> Ui_services.storage_set "sync-server-url" url) (fun () ->
        Platform.auth_tokens := ["id-token", token];
        Ui_services.storage_set "sync-server-url" base;
        Runtime.read_model := (fun () -> model);
        Runtime.worker := Some
          { Worker_client.invoke_fn = (fun name _ ->
              match name with
              | "thread-api/ensure-id&access-token" ->
                  Js.Promise.resolve (Wire.Map [Wire.kw "id-token", Wire.String token])
              | "thread-api/get-rtc-graph-uuid" ->
                  Js.Promise.resolve (Wire.Uuid "10000000-0000-4000-8000-000000000001")
              | _ -> failwith ("Unexpected worker endpoint: " ^ name))
          ; on_message = (fun _ _ -> ())
          ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
        let app = Lui_app.create backend model (fun old () -> old)
            (fun _ models _ -> Dialogs_view.dialog_view "rtc-collaborators" models) in
        Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
          let flush () = ignore (Lui_app.flush app) in
          Runtime.app_flush := flush;
          ignore (Lui_app.start app);
          let find prop value = List.find_opt (fun id ->
            Lui_store.string_prop store id prop = Some value) (Lui_store.preorder store) in
          let deadline = Unix.gettimeofday () +. 2. in
          while find "text" "fixture-member" = None && Unix.gettimeofday () < deadline do
            Host.drain (); flush (); Thread.delay 0.001
          done;
          check "Dialog loads the current member" (find "text" "fixture-member" <> None);
          let layout = Lui_layout.create () in
          Lui_layout.sync ~width:900. ~height:460. layout store;
          let visible id =
            match Lui_layout.rect layout id with
            | Some rect ->
                rect.h >= 30. && rect.y >= 0. && rect.y +. rect.h <= 460.
            | None -> false in
          List.iter (fun (prop, key) ->
            let node = find prop (I18n.t key) in
            check (role ^ " visibility of " ^ key)
              (if manager then Option.fold ~none:false ~some:visible node else node = None))
            ["placeholder", "collaboration/email-address"; "text", "collaboration/invite"])))))

let test_collaborator_toolbar () =
  Native_embed.with_entry_lock (fun () ->
    let tokens = !Platform.auth_tokens
    and rtc_repo = !Rtc_flows.db_rtc_repo
    and rtc_uuid = !Rtc_flows.db_rtc_uuid in
    Fun.protect ~finally:(fun () ->
      Platform.auth_tokens := tokens;
      Rtc_flows.db_rtc_repo := rtc_repo;
      Rtc_flows.db_rtc_uuid := rtc_uuid) (fun () ->
      let repo = Some "logseq_db_Shared" in
      let graph_uuid = Some "10000000-0000-4000-8000-000000000001" in
      Platform.auth_tokens :=
        ["id-token", "fixture.eyJzdWIiOiJmaXh0dXJlLW1lbWJlciIsImNvZ25pdG86Z3JvdXBzIjpbInRlYW0iXX0.fixture"];
      Rtc_flows.db_rtc_repo := repo;
      Rtc_flows.db_rtc_uuid := graph_uuid;
      let email = "alice@example.org" in
      let user : Model.rtc_user =
        {ru_uuid = "alice"; ru_name = "Alice"; ru_email = Some email; ru_editing_block = None} in
      let self = {user with ru_uuid = "fixture-member"; ru_name = "Ti"; ru_email = None} in
      let rtc : Model.rtc =
        {rtc_lock = true; rtc_graph_uuid = graph_uuid; rtc_ws_state = "open";
         rtc_local_tx = None; rtc_remote_tx = None; rtc_pending_local = 0;
         rtc_failed_local = 0; rtc_pending_asset = 0; rtc_pending_server = 0;
         rtc_online_users = [self; user]; rtc_missing_files = []} in
      let model = {Model.initial with repo; rtc = Some rtc} in
      let store = Lui_store.create () in
      let backend =
        {Lui_protocol.backend_profile = Lui_protocol.profile MacOS GenericHost;
         apply_batch = (fun batch -> Lui_store.apply_batch store batch; true)} in
      let app = Lui_app.create backend model (fun _ next -> next)
          (fun ctx models _ ->
            let status = Lui_ui.map ctx (fun m -> m.Model.rtc) models in
            Lui_elements.row [Collaborators.widget models; Rtc_indicator.button (Option.get repo) status]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        let avatar_shows_email label =
          List.exists (fun id ->
            Lui_store.string_prop store id "accessibility-label" = Some label
            && Dom_ext.get_attribute (Native_embed.ext_shallow_snapshot (Lui_app.runtime app) id)
                 "data-tooltip" = Some label)
            (Lui_store.preorder store) in
        ignore (Lui_app.start app);
        ignore (Lui_app.flush app);
        let icons = List.filter (fun id -> Lui_store.kind store id = "icon") (Lui_store.preorder store) in
        check "Invite and sync both use 20px icons"
          (List.length icons = 2 && List.for_all (fun id ->
             Lui_store.int_prop store id "width" = Some 20
             && Lui_store.int_prop store id "height" = Some 20) icons);
        check "The sync dot sits on the lower right edge of the cloud"
          (List.exists (fun id ->
             Lui_store.int_prop store id "width" = Some 7
             && Lui_store.int_prop store id "height" = Some 7
             && Lui_store.float_prop store id "inset-right" = Some 7.
             && Lui_store.float_prop store id "inset-bottom" = Some 10.)
             (Lui_store.preorder store));
        let avatars () = List.filter_map (fun id ->
          match Lui_store.string_prop store id "text" with
          | Some ("TI" | "AL" as initials) ->
              Some (initials, Lui_store.string_prop store (Lui_store.parent_id store id) "background")
          | _ -> None) (Lui_store.preorder store) in
        check "Online avatars include the current user in presence order with UUID colors"
          (avatars () = ["TI", Some "#7ee7e350"; "AL", Some "#dd888850"]);
        check "The collaborator avatar masks email by default"
          (avatar_shows_email "a****@*******.**g");
        ignore (Lui_app.send app {model with
          graph_config = Wire.Map [Wire.kw "ui/mask-email?", Wire.Bool false]});
        ignore (Lui_app.flush app);
        check "The collaborator avatar follows the graph's email preference"
          (avatar_shows_email email);
        ignore (Lui_app.send app {model with rtc = Some {rtc with rtc_online_users = [user]}});
        ignore (Lui_app.flush app);
        check "The toolbar removes users who leave" (avatars () = ["AL", Some "#dd888850"]);
        check "The mounted avatar masks the email again"
          (avatar_shows_email "a****@*******.**g"))))

let () =
  Installed_plugins.install ();
  let owner=Thread.id (Thread.self ()) in
  let exercise text =
    let payload = Yojson.Safe.to_string (`Assoc ["value", `String text]) in
    let released=Atomic.make false and responded_early=Atomic.make false in
    let response,_=with_server (fun _ _ _ ->
        let deadline=Unix.gettimeofday ()+.0.5 in
        while not (Atomic.get released) && Unix.gettimeofday ()<deadline do Thread.delay 0.001 done;
        Atomic.set responded_early (not (Atomic.get released));
        200,"Content-Type: application/json\r\n",payload)
      (fun base ->
        let callback=ref None in
        let pending=Fetch.fetch (base ^ "/content") in
        Atomic.set released true;
        check "Native Fetch returns while the response is still pending" (not (Atomic.get responded_early));
        ignore (Js.Promise.then_ (fun response ->
          callback:=Some (Thread.id (Thread.self ()));Js.Promise.resolve response) pending);
        check "Native Fetch settles only through the UI mailbox" (!callback=None);
        let response=await pending in
        check "Native Fetch callbacks run on the owning UI thread" (!callback=Some owner);
        response) in
    check "Native Fetch returns the real status and Unicode body"
      (match response with Ok response -> response.Fetch.Response.status=200 &&
        Fetch.Response.ok response && await (Fetch.Response.text response)=Ok payload | Error _ -> false);
    check "Native Fetch parses the actual Unicode JSON response"
      (match response with Ok response ->
        (match await (Fetch.Response.json response) with
         | Ok (Js.Json.JObject [("value",Js.Json.JString value)]) -> value=text
         | _ -> false) | Error _ -> false);
    let response,received=with_server (fun _ _ body -> 201,"",body) (fun base ->
      await (Fetch.fetchWithInit (base ^ "/submit")
        (Fetch.RequestInit.make ~method_:Fetch.Post
          ~headers:(Fetch.HeadersInit.makeWithArray [|"X-Request","native";"Content-Type","text/plain"|])
          ~body:(Fetch.BodyInit.make ("native request " ^ text)) ()))) in
    check "Native Fetch sends the requested method, headers and body"
      (match received with [("POST /submit HTTP/1.1",headers,body)] ->
        List.assoc_opt "x-request" headers=Some "native" &&
        List.assoc_opt "content-type" headers=Some "text/plain" && body=("native request " ^ text)
       | _ -> false);
    check "Native Fetch preserves created responses"
      (match response with Ok response -> response.Fetch.Response.status=201 && Fetch.Response.ok response | _ -> false) in
  List.iter exercise [U.cafe_chinese_grin; (U.rare_nfd ^ " " ^ U.woman_technologist_medium ^ U.un_flag ^ " " ^ U.jamo); (U.arabic ^ " " ^ U.hebrew ^ " " ^ U.devanagari)];
  let response,_=with_server ~requests:2 (fun request _ _ ->
    if request="GET /redirect HTTP/1.1" then 302,"Location: /final\r\n",""
    else 200,"","redirected") (fun base -> await (Fetch.fetch (base ^ "/redirect"))) in
  check "Native Fetch follows redirects and returns the final response"
    (match response with Ok response -> response.Fetch.Response.status=200 &&
      await (Fetch.Response.text response)=Ok "redirected" | _ -> false);
  let response,_=with_server (fun _ _ _ -> 503,"","unavailable")
    (fun base -> await (Fetch.fetch (base ^ "/failure"))) in
  check "HTTP failure remains a response with its real status and body"
    (match response with Ok response -> response.Fetch.Response.status=503 &&
      not (Fetch.Response.ok response) && await (Fetch.Response.text response)=Ok "unavailable" | _ -> false);
  let response,_=with_server (fun _ _ _ -> 200,"","invalid json")
    (fun base -> await (Fetch.fetch (base ^ "/invalid-json"))) in
  check "Invalid response JSON rejects rather than inventing content"
    (match response with Ok response -> Result.is_error (await (Fetch.Response.json response)) | _ -> false);
  check "Malformed native Fetch URLs reject" (Result.is_error (await (Fetch.fetch "not a URL")));
  check "Unsupported native Fetch schemes reject" (Result.is_error (await (Fetch.fetch "file:///etc/hosts")));
  let socket=Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback,0));
  let port=match Unix.getsockname socket with Unix.ADDR_INET (_,port) -> port | _ -> assert false in
  Unix.close socket;
  check "Connection failures reject instead of resolving status zero"
    (Result.is_error (await (Fetch.fetch ("http://127.0.0.1:" ^ string_of_int port ^ "/"))));
  if Array.mem "--handbook" Sys.argv then begin
    match await ~timeout:35. (Fetch.fetch (Handbook_data.asset_url "handbooks.edn")) with
    | Ok response ->
        check "Public Handbook HTTPS returns actual content"
          (response.Fetch.Response.status=200 && String.length response.body>10_000);
        check "Public Handbook content contains the real EDN catalog"
          (match Edn.parse response.body with
           | Wire.Map fields -> List.assoc_opt (Wire.Keyword "title") fields=Some (Wire.String "logseq Handbook")
           | _ -> false);
        Printf.printf "native Handbook HTTPS status=%d bytes=%d\n%!"
          response.status (String.length response.body)
    | Error failure -> incr failures;Printf.eprintf "Handbook HTTPS: %s\n%!" (Printexc.to_string failure)
  end;
  Native_embed.with_entry_lock (fun () ->
    Platform.install_ui_services ~paints_caret:false
      ~assert_owner:Native_embed.assert_entry_owner ~request_flush:Runtime.flush
      ~dom:Ui_dom_native.ops ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files);
  let reload_zoom () =
    Platform_native.with_state_lock Platform_native.reload_state_unlocked;
    Platform_native.content_zoom () in
  check "Fresh desktop preferences use actual size" (reload_zoom () = 1.);
  List.iter (fun zoom ->
    Platform_native.save_content_zoom zoom;
    check "Desktop zoom survives reloading preferences" (reload_zoom () = zoom))
    [1.1 *. 1.1; 0.5; 3.; 1.];
  test_graph_delete_requests_use_worker_token_without_local_graph ();
  test_graph_access_token_management_with_expired_login ();
  test_encrypted_cloud_creation_waits_for_keys ();
  if Host_image.supports_publish_variants then test_publish_image_uploads ();
  test_publish_password_retry ();
  test_remote_graph_encryption_default ();
  test_native_zip_entry_limit ();
  test_zip_unsigned_fields ();
  test_graph_zip_entry_checksum ();
  test_remote_graph_cache_after_failed_refresh ();
  test_all_graphs_follows_auth_session ();
  test_all_graphs_refresh_button ();
  test_all_graphs_upload_availability ();
  test_collaborator_toolbar ();
  test_invitation_dialog ~manager:true ~count:5;
  test_invitation_dialog ~manager:true ~count:24;
  test_invitation_dialog ~manager:false ~count:5;
  if Host_image.supports_publish_variants && not Host_platform.is_macos then
    test_publish_linear_png ();
  test_graph_upload_replaces_main_content ();
  List.iter (fun signed_in_at_mount ->
    test_toolbar_graph_actions ~signed_in_at_mount) [false; true];
  test_native_graph_downloads ();
  Printf.printf "native Fetch: %d failures\n%!" !failures;
  if !failures<>0 then exit 1
