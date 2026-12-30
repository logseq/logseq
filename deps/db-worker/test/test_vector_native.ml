let rec remove_tree path =
  if Sys.file_exists path then
    if Sys.is_directory path then begin
      Array.iter (fun entry -> remove_tree (Filename.concat path entry)) (Sys.readdir path);
      Unix.rmdir path
    end
    else Sys.remove path

let check condition message =
  if not condition then failwith message

let ids results = List.map (fun (r : Vector_index.query_result) -> r.id) results

let open_index path =
  let result = ref None in
  Db_worker_effect.on_any (Vector_index.open_index ~path ~dimension:3)
    (fun index -> result := Some index) raise;
  match !result with
  | Some index -> index
  | None -> failwith "vector open_index effect did not resolve"

let doc id page embedding vector_title =
  { Vector_index.id; page; embedding = Array.of_list embedding; vector_title }


let test_embedding_client () =
  let endpoint = "http://127.0.0.1:1/v1/embeddings" in
  Unix.putenv "LOGSEQ_EMBEDDINGS_URL" endpoint;
  let seen_request = ref None in
  let body =
    {|{"data":[{"index":1,"embedding":[0.0,1.0]},{"index":0,"embedding":[1.0,0.0]}]}|}
  in
  Native_test_hooks.install_http
    ~send:(fun request ->
      seen_request := Some request;
      Db_worker_effect.pure
        { Native_test_hooks.status = 200; headers = []; body })
    ~send_binary:(fun _ -> Db_worker_effect.pure "");
  Fun.protect ~finally:Native_test_hooks.restore_http (fun () ->
      let result = ref None in
      Db_worker_effect.on_any (Embedding.embed_texts [ "first"; "second" ])
        (fun vectors -> result := Some vectors) raise;
      match !seen_request, !result with
      | Some request, Some [ first; second ] ->
          check (request.Native_test_hooks.url = endpoint) "embedding request must use the configured endpoint";
          check (request.Native_test_hooks.method_ = "POST") "embedding request must be a POST";
          check
            (request.Native_test_hooks.body
             = Some {|{"model":"all-MiniLM-L6-v2","input":["first","second"]}|})
            "embedding request must use the OpenAI-compatible embeddings shape";
          check (first = [| 1.0; 0.0 |] && second = [| 0.0; 1.0 |])
            "embedding response vectors must be sorted by response index";
          print_endline "PASS native embedding client"
      | _ -> failwith "embedding effect did not resolve")

let test_reopened_index directory ~fail_before_close =
  let module E = Db_worker_effect in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" directory;
  let repo = "logseq_db_vector-reopen" in
  let path = Endpoint_search.vector_index_path repo in
  let metadata = Filename.concat path "metadata.json" in
  let open_graph () =
    let index = Option.get (open_index path) in
    Worker_state.set_vector_index repo index;
    let db = Sqlite.open_db ~path:":memory:" in
    Search_index.create_tables_and_triggers db;
    Worker_state.set_sqlite_conn_of repo Worker_state.Search db;
    E.on_any (Endpoint_search.persist_vector_index_metadata index) ignore raise;
    check (Sys.file_exists metadata) "opened index should have metadata";
    db
  in
  let response, resolve = E.wait () in
  let requested = ref false in
  Native_test_hooks.install_http
    ~send:(fun _ -> requested := true; response)
    ~send_binary:(fun _ -> failwith "unexpected binary request");
  Fun.protect ~finally:Native_test_hooks.restore_http (fun () ->
      let db = open_graph () in
      let id = "11111111-1111-4111-8111-111111111111" in
      let item = Search_index.mk_index_item ~id ~page:id ~title:"old" () in
      E.on_any (Endpoint_search.upsert_search_items repo db [ item ]) ignore raise;
      check !requested "embedding request should be in flight";
      Endpoint_lifecycle.close_db_aux repo;
      check (not (Sys.file_exists metadata)) "pending job must invalidate its own index";
      let reopened = open_graph () in
      let fail_request () =
        E.wakeup resolve { Native_test_hooks.status = 500; headers = []; body = "" }
      in
      if fail_before_close then fail_request ();
      check (Sys.file_exists metadata) "stale embedding failure removed current metadata";
      if fail_before_close then begin
        E.on_any (Endpoint_search.upsert_search_items repo reopened [ item ]) ignore raise;
        check (not (Sys.file_exists metadata)) "current failure must invalidate its own index"
      end;
      Endpoint_lifecycle.close_db_aux repo;
      if not fail_before_close then begin
        check (Sys.file_exists metadata) "old job invalidated the reopened index on close";
        fail_request ();
        check (Sys.file_exists metadata) "late failure invalidated the closed index"
      end)

let () =
  Unix.putenv "LOGSEQ_EMBEDDINGS_URL" "http://127.0.0.1:1/v1/embeddings";
  let directory = Filename.temp_dir "logseq-vector-native" "" in
  Fun.protect
    ~finally:(fun () -> remove_tree directory)
    (fun () ->
      let path = Filename.concat directory "search/vector" in
      match open_index path with
      | None -> failwith "native vector capability must be available"
      | Some index ->
          Vector_index.upsert index
            [ doc "block-a" "page-one" [ 1.0; 0.0; 0.0 ] (Some "alpha")
            ; doc "block-b" "page-one" [ 0.9; 0.1; 0.0 ] (Some "beta")
            ; doc "block-c" "page-two" [ 0.0; 1.0; 0.0 ] (Some "gamma") ];
          let results =
            Vector_index.query index ~embedding:[| 1.0; 0.0; 0.0 |] ~limit:2 ~page:None
          in
          check (ids results = [ "block-a"; "block-b" ]) "vector query must rank nearest cosine neighbors";
          check
            (match results with
             | first :: _ -> first.vector_score > 0.99
             | [] -> false)
            "vector query must expose score as 1/(1+distance)";
          let page_results =
            Vector_index.query index ~embedding:[| 1.0; 0.0; 0.0 |] ~limit:2 ~page:(Some "page-two")
          in
          check (ids page_results = [ "block-c" ]) "page-scoped vector query must filter by page";
          Vector_index.upsert index
            [ doc "block-c" "page-two" [ 1.0; 0.0; 0.0 ] (Some "gamma-updated") ];
          let updated_results =
            Vector_index.query index ~embedding:[| 1.0; 0.0; 0.0 |] ~limit:1 ~page:(Some "page-two")
          in
          check
            (match updated_results with
             | [ row ] -> row.vector_score > 0.99 && row.vector_title = Some "gamma-updated"
             | _ -> false)
            "upsert must replace an existing vector row";
          Vector_index.delete index [ "block-a" ];
          Vector_index.close index;
          (match open_index path with
           | None -> failwith "native vector capability must reopen"
           | Some reopened ->
               let persisted =
                 Vector_index.query reopened ~embedding:[| 1.0; 0.0; 0.0 |] ~limit:3 ~page:None
               in
               check (ids persisted = [ "block-c"; "block-b" ])
                 "vector index must persist rows and deletions across reopen";
               Vector_index.truncate reopened;
               check
                 (Vector_index.query reopened ~embedding:[| 1.0; 0.0; 0.0 |] ~limit:3 ~page:None = [])
                 "truncate must remove vector rows";
               Vector_index.close reopened);
          print_endline "PASS native sqlite-vec vector index";
          test_embedding_client ();
          test_reopened_index directory ~fail_before_close:true;
          test_reopened_index directory ~fail_before_close:false)
