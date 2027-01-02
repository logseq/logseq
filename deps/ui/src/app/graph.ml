(* Graph lifecycle: init worker, list/open/create graphs, today journal.
   Mirrors frontend/persist_db/browser.cljs start-db-worker! +
   frontend/handler/repo.cljs get-repos/new-db!/create-db. *)

open Promise_ext
let db_version_prefix = "logseq_db_"

let full_graph_name name = db_version_prefix ^ String.trim name

let default_config = "{:feature/enable-git-auto-commit? false}"

(* boot timing trace; off by default. Native hosts flip it from
   LOGSEQ_BOOT_TRACE so the web console stays quiet. *)
let boot_trace = ref false

let boot_mark name =
  if !boot_trace then
    Printf.eprintf "[app %.3f] %s\n%!" (Js.Date.now () /. 1000.) name

let init_worker () =
  let* _ = Runtime.invoke1 "thread-api/init" (Wire.Array []) in
  boot_mark "init-worker queued";
  (* cljs events.cljs :graph/sync-context — :dev? flips the
            worker's OUTLINER-PERF-LOGGING mirror used by e2e *)
  let* _ =
    Runtime.invoke1 "thread-api/set-context"
      (Wire.Map
         [ (Wire.kw "dev?", Wire.Bool (Ui_services.env_dev_build ())) ])
  in
  (* single-arg map like cljs state/set-db-sync-config *)
  let* _ =
    Runtime.invoke1 "thread-api/set-db-sync-config"
      (Rtc_ops.db_sync_config ())
  in
  (* cljs pushes sync-app-state at boot so a stored login reaches
            the worker before any db-sync call *)
  let* _ = Rtc_ops.sync_app_state (Runtime.model ()).Model.repo in
  (* cljs ships a transact context with :dev? = config/dev?
            (DEV-RELEASE); e2e builds compile that flag in, which turns
            on the worker's :db-worker/outliner-op-perf logging *)
  let* _ =
    if Ui_services.env_rtc_test_mode () then
      Runtime.invoke1 "thread-api/set-context"
        (Wire.Map [ (Wire.kw "dev?", Wire.Bool true) ])
    else Js.Promise.resolve Wire.Nil
  in
  boot_mark "init-worker done";
  Js.Promise.resolve ()

let list_graphs () =
  let* w = Runtime.invoke "thread-api/list-db" [] in
  boot_mark "list-db replied";
  Js.Promise.resolve (Decode.repos_of_list_db w)

let open_graph ?(drain = true) repo =
  let open_db () =
    (* cljs theme.cljs effect [current-repo]: pdf viewer resets when the
       repo changes *)
    Pdf_state.set_current None;
    boot_mark "create-or-open issued";
    let* _ =
      Runtime.invoke2 "thread-api/create-or-open-db" (Wire.String repo)
        (Wire.Map [ Wire.kw "return-schema?", Wire.Bool false ])
    in
    boot_mark "create-or-open replied";
    Sdk_config.read_config repo
  in
  if drain then Editor_actions.after_pending_input open_db else open_db ()

(* cljs events.cljs <build-search-index!: on graph open the frontend asks
   the worker to build blocks_fts; seed entities (Library etc.) only reach
   the index through this call since the tx listener ignores seed txns *)
let build_search_index repo =
  (let* _ =
    Runtime.invoke1 "thread-api/search-build-blocks-indice-in-worker"
      (Wire.String repo)
  in
  Js.Promise.resolve ())
  |> Js.Promise.catch (fun e ->
         Ui_services.log_error ("search-build-blocks-indice failed", e);
         Js.Promise.resolve ())
  |> ignore

let create_graph ?(remote = false) ?(background = false) ?(create_only = false) ?import_type name =
  Editor_actions.after_pending_input (fun () ->
  let repo = full_graph_name name in
  let* created =
    Runtime.invoke2 "thread-api/create-or-open-db" (Wire.String repo)
      (Wire.Map
         ([ (Wire.kw "config", Wire.String default_config)
          ; (Wire.kw "graph-git-sha", Wire.String (Version.revision ()))
          ; (Wire.kw "return-schema?", Wire.Bool false)
          ]
          @ (match import_type with
             | Some import_type -> [ (Wire.kw "import-type", Wire.Keyword import_type) ]
             | None -> [])
         (* cljs repo-handler/new-db! passes {:creating-remote-graph? true}
            when the graph will sync — the worker seeds client-ops local-tx
            on that flag, which db-sync-start requires *)
          @ (if background then [ (Wire.kw "background?", Wire.Bool true) ] else [])
          @ (if create_only then [ (Wire.kw "create-only?", Wire.Bool true) ] else [])
          @ if remote then
             [ (Wire.kw "creating-remote-graph?", Wire.Bool true) ]
           else []))
  in
  match created with
  | Wire.Tagged (("error" | "js/Error"), payload) ->
      let message =
        match Wire.get payload "message" with
        | Some (Wire.String message) -> message
        | _ -> "Graph creation failed"
      in
      Js.Promise.reject (Failure message)
  | _ -> Js.Promise.resolve repo)

(* cljs <create! title {:today-journal? true} via outliner-op create-page *)
let create_today_journal repo =
  let title = Dates.today () in
  let* _ =
    Outliner_request.submit ~origin:Maintenance Runtime.invoke3
      (Wire.String repo)
      (Wire.Array
         [ Wire.Array
             [ Wire.Keyword "create-page"
             ; Wire.Array
                 [ Wire.String title
                 ; Wire.Map
                     [ (Wire.kw "today-journal?", Wire.Bool true)
                     ; (Wire.kw "split-namespace?", Wire.Bool false)
                     ]
                 ]
             ]
         ])
      (Wire.Map [])
  in
  Js.Promise.resolve title
