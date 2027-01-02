(* Graph operations: list/refresh, create (local + remote-sync), open/switch,
   delete, and ls-graphs-metadata bookkeeping. Mirrors
   components/repo.cljs repos-cp + repo/remove-repo!. *)

open Promise_ext
module T = I18n

(* The reducer owns local graph membership for views and operations. *)
let repos () = (Runtime.model ()).Model.repos

let snapshot graph =
  let* w = Runtime.invoke1 "thread-api/export-db-binary" (Wire.String graph) in
  match w with
  | Wire.Binary data -> Js.Promise.resolve data
  | _ -> Js.Promise.reject (Failure "Could not export the database snapshot")

let zip_options = Wire.Map [Wire.kw "asset-exclusions?", Wire.Bool true]

let zip_asset_filter result =
  let excluded = Hashtbl.create 16 in
  (match Wire.get result "excluded-assets" with
   | Some (Wire.Array files) ->
       List.iter (function
         | Wire.String file -> Hashtbl.replace excluded ("assets/" ^ file) ()
         | _ -> failwith "Invalid ZIP asset exclusion") files
   | _ -> failwith "Missing ZIP asset exclusions");
  fun name -> not (Hashtbl.mem excluded name)

type transfer = Downloading of string | Uploading of string

let active_transfer = ref None
let transfer_state : transfer option Signal.state option ref = ref None

let transfer_signal ~scheduler =
  match !transfer_state with
  | Some state -> Signal.value state
  | None ->
      let state = Signal.state scheduler !active_transfer in
      transfer_state := Some state;
      Signal.value state

let set_transfer value =
  active_transfer := value;
  Option.iter (fun state -> Runtime.signal_set state value) !transfer_state

let with_transfer transfer ~on_error run =
  if Option.is_some !active_transfer then
    Js.Promise.reject (Failure "db-sync/graph-operation-in-progress")
  else begin
    set_transfer (Some transfer);
    (let* () = Js.Promise.resolve () in
     let* () = run () in
     set_transfer None;
     Js.Promise.resolve ())
    |> Js.Promise.catch (fun error ->
           set_transfer None;
           on_error error;
           Js.Promise.resolve ())
  end

(* cljs repo.cljs invalid-graph-name? reserved chars *)
let reserved_characters () =
  [ '<', T.t "graph.validation/reserved-character-less-than"
  ; '>', T.t "graph.validation/reserved-character-greater-than"
  ; ':', T.t "graph.validation/reserved-character-colon"
  ; '"', T.t "graph.validation/reserved-character-double-quote"
  ; '/', T.t "graph.validation/reserved-character-forward-slash"
  ; '\\', T.t "graph.validation/reserved-character-backslash"
  ; '|', T.t "graph.validation/reserved-character-pipe"
  ; '?', T.t "graph.validation/reserved-character-question-mark"
  ; '*', T.t "graph.validation/reserved-character-asterisk"
  ; '#', T.t "graph.validation/reserved-character-hash"
  ; '+', T.t "graph.validation/reserved-character-plus" ]

let invalid_chars name =
  let out = ref [] in
  String.iter
    (fun c ->
      if String.contains "<>:\"/\\|?*#" c then out := c :: !out)
    name;
  if String.contains name '+' then out := '+' :: !out;
  List.rev !out

let invalid_name name =
  invalid_chars name <> [] || Option.is_some (Platform.validate_graph_name name)

let warn_invalid_name name =
  match Platform.validate_graph_name name with
  | Some Platform.Name_too_long ->
      Toast.show ~key:"graph-name-too-long" ~kind:"error" ~duration:3500
        (T.t "graph.validation/name-too-long-error")
  | Some Platform.Db_version_prefix ->
      Toast.error (T.t "graph.validation/name-db-prefix-browser-error")
  | Some Platform.Reserved_name ->
      Toast.error (T.t "graph.validation/name-reserved-error")
  | None ->
      let lines =
        List.map (fun (character, label) -> Printf.sprintf "%c (%s)" character label)
          (reserved_characters ())
      in
      Toast.show ~key:Toast.reserved_graph_name_key ~kind:"warning" ~duration:0
        (String.concat "\n" (T.t "graph.validation/name-reserved-characters-warning" :: lines))

let is_demo repo =
  let suffixed = "Demo" in
  repo = "logseq_db_Demo"
  || let lr = String.length repo and ls = String.length suffixed in
     lr > ls && String.sub repo (lr - ls) ls = suffixed

let short_name = Runtime.short_graph_name

let resolve_link ~uuid_of repos target =
  let normalize s = Js.String.toLowerCase (String.trim s) in
  let name = normalize target in
  let by_id = if Wire.is_canonical_uuid_string name then
      List.find_opt (fun repo -> uuid_of repo = Some name) repos
    else None in
  let rec canonical name =
    let stripped = String.trim (short_name name) in
    if stripped = name then name else canonical stripped in
  let by_name target = List.find_opt (fun repo -> normalize repo = target) repos in
  match by_id with
  | Some _ -> by_id
  | None ->
      match by_name name with
      | Some _ as exact -> exact
      | None ->
          match by_name (Graph.full_graph_name name) with
          | Some _ as short -> short
          | None -> by_name (Graph.full_graph_name (canonical name))

let importing_file_graphs : (string, unit) Hashtbl.t = Hashtbl.create 4

type remote_graph =
  { name : string
  ; uuid : string
  ; e2ee : bool
  ; role : string
  ; ready : bool
  ; schema_version : string option
  ; created_at : float option }

let remote_cache : (unit ref * remote_graph list) option ref = ref None
let remote_views : remote_graph list option Signal.state list ref = ref []
let remote_requests : (unit ref * int ref) option ref = ref None
let remote_loading_views : bool Signal.state list ref = ref []
let remote_failed_views : bool Signal.state list ref = ref []
let remote_failed_now = ref false

let same_session session = function
  | Some current -> session == current
  | None -> false

let remote_loading () =
  match !remote_requests with
  | Some (owner, _) -> same_session owner (Rtc_flows.graph_session ())
  | None -> false

let set_remote_loading loading =
  List.iter (fun state -> Signal.set state loading) !remote_loading_views;
  Runtime.flush ()

let set_remote_failed failed =
  remote_failed_now := failed;
  List.iter (fun state -> Signal.set state failed) !remote_failed_views;
  Runtime.flush ()

let cached_remote_graphs () =
  match !remote_cache with
  | Some (owner, graphs) when same_session owner (Rtc_flows.graph_session ()) ->
      Some graphs
  | _ -> None

let remote_graphs () = Option.value ~default:[] (cached_remote_graphs ())

let already_exists name =
  let repo = Js.String.toLowerCase (Graph.full_graph_name name) in
  let matches candidate = Js.String.toLowerCase candidate = repo in
  List.exists matches (repos ())
  || Seq.exists matches (Hashtbl.to_seq_keys importing_file_graphs)
  || List.exists (fun graph -> matches (Graph.full_graph_name graph.name)) (remote_graphs ())

let publish_remote_graphs () =
  let graphs = cached_remote_graphs () in
  List.iter (fun state -> Signal.set state graphs) !remote_views

let reconcile_remote_session () =
  let session = Rtc_flows.graph_session () in
  (match !remote_cache with
   | Some (owner, _) when not (same_session owner session) ->
       remote_cache := None;
       publish_remote_graphs ();
       set_remote_failed false;
       Runtime.flush ()
   | _ -> ());
  (match !remote_requests with
   | Some (owner, _) when not (same_session owner session) ->
       remote_requests := None;
       set_remote_loading false;
       set_remote_failed false
   | _ -> ());
  session

let () = Rtc_flows.on_auth_changed := (fun () -> ignore (reconcile_remote_session ()))

let with_remote_loading session ~on_error run =
  let pending =
    match !remote_requests with
    | Some (_, pending) -> incr pending; pending
    | None ->
        let pending = ref 1 in
        remote_requests := Some (session, pending);
        set_remote_loading true;
        pending
  in
  let request = try run () with error -> Js.Promise.reject error in
  let finish () =
    decr pending;
    match !remote_requests with
    | Some (_, current) when current == pending && !pending = 0 ->
        remote_requests := None;
        set_remote_loading false
    | _ -> ()
  in
  let* outcome =
    (let* value = request in Js.Promise.resolve (Ok value))
    |> Js.Promise.catch (fun error -> Js.Promise.resolve (Error error))
  in
  finish ();
  match outcome with
  | Ok value -> Js.Promise.resolve value
  | Error error -> on_error error

let run_remote_removal ~remove ~on_result =
  match reconcile_remote_session () with
  | None -> Js.Promise.resolve ()
  | Some session ->
      let report removed =
        if same_session session (reconcile_remote_session ()) then on_result removed
        else Js.Promise.resolve ()
      in
      with_remote_loading session
        ~on_error:(fun error ->
          Ui_services.log_error ("Cloud graph removal failed", error);
          report false)
        (fun () -> let* removed = remove () in report removed)

let set_remote_graphs graphs =
  remote_cache := Option.map (fun session -> session, graphs) (Rtc_flows.graph_session ());
  publish_remote_graphs ();
  Runtime.flush ()

let cached_remote_graphs_signal (ctx : Lui_ui.ui_context) =
  let state = Signal.state ctx.ui_scheduler (cached_remote_graphs ()) in
  remote_views := state :: !remote_views;
  Signal.on_dispose ctx.ui_scope (fun () ->
    remote_views := List.filter (fun view -> view != state) !remote_views);
  Signal.value state

let remote_graphs_signal (ctx : Lui_ui.ui_context) =
  Signal.own_signal ctx.ui_scope
    (Signal.map (Option.value ~default:[]) (cached_remote_graphs_signal ctx))

let remote_loading_signal (ctx : Lui_ui.ui_context) =
  let state = Signal.state ctx.ui_scheduler (remote_loading ()) in
  remote_loading_views := state :: !remote_loading_views;
  Signal.on_dispose ctx.ui_scope (fun () ->
    remote_loading_views := List.filter (fun view -> view != state) !remote_loading_views);
  Signal.value state

let remote_failed_signal (ctx : Lui_ui.ui_context) =
  let state = Signal.state ctx.ui_scheduler !remote_failed_now in
  remote_failed_views := state :: !remote_failed_views;
  Signal.on_dispose ctx.ui_scope (fun () ->
    remote_failed_views := List.filter (fun view -> view != state) !remote_failed_views);
  Signal.value state

let list_remote_graphs () =
  (* the sync server rejects list-remote-graphs without a token — skip
     the request entirely when logged out and keep the local list *)
  match reconcile_remote_session () with
  | None -> Js.Promise.resolve []
  | Some session ->
    let session_current () = same_session session (reconcile_remote_session ()) in
    let on_error error =
      Ui_services.log_error ("list-remote-graphs failed", error);
      if session_current () then set_remote_failed true;
      Js.Promise.resolve (if session_current () then remote_graphs () else [])
    in
    with_remote_loading session ~on_error @@ fun () ->
    let* w = Rtc_ops.list_remote_graphs () in
       if not (session_current ()) then Js.Promise.resolve [] else
       let entries =
         match w with
         | Wire.Array xs | Wire.List xs -> xs
         | _ when Rtc_error.is_error w ->
             let messages =
               Rtc_error.fold_maps w ~f:(fun m ->
                   match Wire.get m "message" with
                   | Some (Wire.String message) -> [ message ]
                   | _ -> [])
             in
             let message =
               match messages with
               | message :: _ -> message
               | [] -> "Cloud graph list request failed"
             in
             failwith message
         | _ -> failwith "Invalid cloud graph list response"
       in
       let graphs =
         List.filter_map
           (fun g ->
             match
               ( Wire.map_get_string g "graph-name"
               , Wire.map_get_string g "graph-id" )
             with
             | Some name, Some id ->
                 let e2ee =
                   match Wire.get g "graph-e2ee?" with
                   (* Match master's normalize-graph-e2ee? for older rows. *)
                   | None | Some Wire.Nil | Some (Wire.Bool true) -> true
                   | Some _ -> false
                 in
                 let role =
                   Option.value (Wire.map_get_string g "role") ~default:"" in
                 let ready = Wire.get g "graph-ready-for-use?" <> Some (Wire.Bool false) in
                 let schema_version = Wire.map_get_string g "schema-version" in
                 let created_at = Option.bind (Wire.get g "created-at") Graphs_meta.timestamp_value in
                 Some {name; uuid = id; e2ee; role; ready; schema_version; created_at}
             | _ -> None)
           entries in
       set_remote_graphs graphs;
       set_remote_failed false;
       Js.Promise.resolve graphs

let ensure_remote_graphs () =
  if Rtc_flows.logged_in () && Option.is_none (cached_remote_graphs ())
     && not (remote_loading ()) then
    ignore (list_remote_graphs ())

let removable_from repo local_repos =
  not (is_demo repo) || List.exists (( <> ) repo) local_repos

let removable repo = removable_from repo (repos ())

(* -- ls-graphs-metadata (localStorage EDN map, see Graphs_meta) -- *)

let meta_last_seen = Graphs_meta.last_seen

(* -- list + refresh -- *)

(* graphs_view registers a rerender callback here (avoids a module cycle) *)
let on_repos_changed : (unit -> unit) ref = ref (fun () -> ())

(* remote-graph-gone broadcast hookup (same cycle-avoidance trick) *)
let () =
  Runtime.remote_graph_gone :=
    (fun gone_repo ->
      (match gone_repo with
       | Some repo when (Runtime.model ()).Model.repo = Some repo ->
           Rtc_flows.forget_remote_graph repo;
           Worker_events.reset_rtc ();
           Runtime.send Action.Rtc_state_clear;
           Runtime.flush ()
       | _ -> ());
      ignore
        (let* _ = list_remote_graphs () in
        !on_repos_changed ();
        Js.Promise.resolve ()))

let refresh ?(notify = true) () =
  let* rs = Graph.list_graphs () in
  Runtime.send (Action.Repos_loaded rs);
  Runtime.flush ();
  if notify then !on_repos_changed ();
  Js.Promise.resolve rs

(* cljs state/add-repo! — the worker broadcasts add-repo when a remote
   graph download finishes; the local list must include it without
   waiting for a full list-db refresh *)
let add_repo repo =
  if not (List.mem repo (repos ())) then begin
    Runtime.send (Action.Repos_loaded (repos () @ [ repo ]));
    !on_repos_changed ()
  end

let () = Runtime.add_repo := add_repo

(* -- switch / navigate -- *)

(* Generation counter on navigation requests: two navigations can be
   in flight at once (e.g. delete-redirect racing a remote-graph
   download), and the earlier one's continuation must not win just
   because it resolved later. Only the newest request applies. *)
let nav_req = ref 0

let navigate_journal ?(drain = true) repo =
  incr nav_req;
  let seq = !nav_req in
  let open_target () =
    if !nav_req <> seq then Js.Promise.resolve ()
    else begin
      Graphs_meta.touch repo;
      let* config = Graph.open_graph ~drain repo in
      let* () = Boot.ensure_today_journal repo in
      let commit () =
        if !nav_req = seq then begin
          let switching = Runtime.repo () <> repo in
          Worker_events.reset_rtc ();
          Runtime.send (Action.Boot_graph_ready (repo,config));
          Graph.build_search_index repo;
          (* Selecting the current graph on All graphs opens its home. *)
          let saved = if switching then Router.saved_destination () else None in
          Ui_services.nav_replace_hash (Option.value saved ~default:(Runtime.nav_hash "#/"));
          Router.resolve ~boot_config:config ~record_history:false ()
        end;
        Js.Promise.resolve ()
      in
      if drain then Editor_actions.after_pending_input commit else commit ()
    end
  in
  let run = if drain then Editor_actions.after_pending_input open_target else open_target () in
  run
  |> Js.Promise.catch (fun error ->
      Ui_services.log_error ("Graph open failed", error);
      Toast.error (T.t "graph/load-error");
      (* Callers use this promise to decide whether download/import/upload
         succeeded. Surface the failure in the UI, but keep the rejection
         intact instead of letting those callers continue as if the graph
         had opened. *)
      Js.Promise.reject (Failure "Graph open failed"))

let on_cloud_graph = ref (fun ~repo:(_ : string) ~uuid:(_ : string) -> ())

let remember_graph_uuid repo uuid =
  Ui_services.session_set "ls-tab-graph-id" uuid;
  Runtime.current_graph_uuid := Some uuid;
  Graphs_meta.remember_uuid repo uuid;
  Runtime.sync_hash_graph_id ()

(* -- create -- *)

(* cljs create-db (with creating-remote-graph?) then
   <rtc-create-graph-and-start-sync!: open + today's journal land
   BEFORE create-remote/start so flush-pending has a graph-id and the
   initial page txs upload. *)
let create_remote name e2ee =
  let* r = Graph.create_graph ~remote:true name in
  add_repo r;
  let* config = Graph.open_graph r in
  let* () = Boot.ensure_today_journal r in
  Worker_events.reset_rtc ();
  Runtime.send (Action.Boot_graph_ready (r, config));
  Graph.build_search_index r;
  let* _ = Rtc_ops.sync_app_state (Some r) in
  let* _ = Rtc_ops.set_sync_config () in
  let* w =
    Runtime.invoke3 "thread-api/db-sync-create-remote-graph"
      (Wire.String r) (Wire.Bool e2ee) (Wire.Bool true)
  in
  if Rtc_error.is_error w then begin
    Rtc_error.report_outcome "create-remote-graph" w;
    Js.Promise.resolve r
  end
  else begin
    (match Wire.map_get_string w "graph-id" with
     | Some uuid when uuid <> "" && Runtime.repo () = r -> !on_cloud_graph ~repo:r ~uuid
     | _ -> ());
    let* _ = list_remote_graphs () in
    Rtc_ops.start r;
    Js.Promise.resolve r
  end

(* cljs :rtc/download-remote-graph -> <rtc-download-graph! ->
   <get-remote-graphs -> :graph/switch -> <rtc-start!. A failed
   download (e.g. wrong e2ee password — toasted inside
   Rtc_ops.download) aborts the chain; the cljs rejected promise did
   the same *)
let download_remote ({name; uuid; e2ee; schema_version; _} : remote_graph) =
  let repo = Graph.full_graph_name name in
  (* If the user switches graphs while the snapshot downloads, the
     downloaded graph must not yank navigation back when it lands. *)
  let nav_at_start = !nav_req in
  with_transfer (Downloading uuid)
    ~on_error:(fun error ->
      Ui_services.log_error ("Graph download failed", error);
      Toast.error (T.t "sync/download-error"))
    (fun () ->
      let* ok = Editor_actions.after_pending_input (fun () ->
          Rtc_ops.download ~schema_version repo uuid e2ee) in
      if not ok then Js.Promise.resolve ()
      else begin
        add_repo repo;
        (* The account-wide list refresh is unrelated to opening this
           graph — refresh it in the background instead of blocking
           navigation on it. *)
        ignore (list_remote_graphs ());
        if !nav_req = nav_at_start then begin
          let* () = navigate_journal repo in
          (if !nav_req = nav_at_start + 1 then Rtc_ops.start repo);
          Js.Promise.resolve ()
        end else Js.Promise.resolve ()
      end)

let remember_open repo =
  Graphs_meta.touch repo;
  refresh () |> ignore

(* Delayed import opens are keyed by repository and generation so deleting
   then re-importing the same name cannot let an older timer open the new
   graph early. *)
let pending_auto_open_req = ref 0
let pending_auto_opens : (string, int) Hashtbl.t = Hashtbl.create 4

let register_pending_auto_open repo =
  incr pending_auto_open_req;
  Hashtbl.replace pending_auto_opens repo !pending_auto_open_req;
  !pending_auto_open_req

let cancel_pending_auto_open repo = Hashtbl.remove pending_auto_opens repo

let finish_pending_auto_open repo req =
  match Hashtbl.find_opt pending_auto_opens repo with
  | Some current when current = req -> Hashtbl.remove pending_auto_opens repo
  | _ -> ()

let is_pending_auto_open repo req =
  Hashtbl.find_opt pending_auto_opens repo = Some req

(* -- delete (remove-repo!) -- *)

(* cljs <rtc-delete-graph!: renew the account token before the HTTP DELETE. *)
let delete_remote_http uuid =
  (let* fetch = Rtc_ops.authenticated_fetch () in
   let* response = fetch ~method_:Fetch.Delete (Rtc_ops.http_base () ^ "/graphs/" ^ uuid) in
   if not (Fetch.Response.ok response) then Js.Promise.resolve false
   else
     let* json = Fetch.Response.json response in
     match Js.Json.classify json with
     | Js.Json.JSONObject fields ->
         let graph_id = Option.bind (Js.Dict.get fields "graph-id") Js.Json.decodeString in
         let deleted = Option.bind (Js.Dict.get fields "deleted") Js.Json.decodeBoolean in
         Js.Promise.resolve (graph_id = Some uuid && deleted = Some true)
     | _ -> Js.Promise.resolve false)
  |> Js.Promise.catch (fun error ->
         Ui_services.log_error ("remote graph delete failed", error);
         Js.Promise.resolve false)

let locally_deleting : (string, unit) Hashtbl.t = Hashtbl.create 7

let finish_deleted_graph repo =
  (* Normally navigation drains pending editor input first. Once the
     shared database has already been unlinked, that save can fail; the
     graph is gone either way, so still close/navigate instead of leaving
     an editor active against a deleted database. *)
  let drained =
    Editor_actions.after_pending_input (fun () -> Js.Promise.resolve ())
    |> Js.Promise.catch (fun error ->
           Ui_services.log_error ("pending input save failed after graph deletion", error);
           Js.Promise.resolve ())
  in
  let* () = drained in
  Asset_store.clear_repo_urls ~repo;
  Graphs_meta.drop repo;
  Runtime.send
    (Action.Repos_loaded (List.filter (fun r -> r <> repo) (repos ())));
  !on_repos_changed ();
  match (Runtime.model ()).Model.repo = Some repo, (repos ()) with
  | true, next :: _ ->
      Toast.success (T.removed_redirecting (short_name repo) (short_name next));
      (* navigate_journal already reports the open failure; deletion itself
         succeeded before the redirect started. *)
      navigate_journal ~drain:false next
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())
  | true, [] ->
      Toast.success (T.removed (short_name repo));
      Custom_css.remove ();
      Runtime.send Action.Graph_closed;
      Router.resolve ();
      Js.Promise.resolve ()
  | false, _ ->
      Toast.success (T.removed (short_name repo));
      Js.Promise.resolve ()

let handle_local_graph_gone repo =
  if not (Hashtbl.mem locally_deleting repo) then
    ignore
      (finish_deleted_graph repo
       |> Js.Promise.catch (fun error ->
              Ui_services.log_error ("local graph deletion handling failed", error);
              Js.Promise.resolve ()))

let () = Runtime.local_graph_gone := handle_local_graph_gone

let delete_graph repo =
  cancel_pending_auto_open repo;
  Hashtbl.replace locally_deleting repo ();
  let unlink () =
    let* ok =
      (let* w = Runtime.invoke2 "thread-api/unsafe-unlink-db" (Wire.String repo)
        (Wire.Map [ (Wire.kw "broadcast?", Wire.Bool true) ]) in
       if Rtc_error.is_error w then begin
         if not (Rtc_error.report w) then begin
           Ui_services.log_error ("unlink-db failed", Transit.to_string w);
           Toast.error (T.t "graph/delete-local-error")
         end;
         Js.Promise.resolve false
       end else Js.Promise.resolve true)
      |> Js.Promise.catch (fun e ->
             Ui_services.log_error ("unlink-db failed " ^ repo, e);
             Toast.error (T.t "graph/delete-local-error");
             Js.Promise.resolve false)
    in
    if not ok then Js.Promise.resolve ()
    else finish_deleted_graph repo
  in
  let run =
    Editor_actions.after_pending_input (fun () ->
        if is_demo repo then
          (* Another window can remove the last other graph while the confirmation is open. *)
          let* local_repos = refresh () in
          if removable_from repo local_repos then unlink ()
          else Js.Promise.resolve ()
        else unlink ())
  in
  (let* () = run in
   Hashtbl.remove locally_deleting repo;
   Js.Promise.resolve ())
  |> Js.Promise.catch (fun error ->
         Hashtbl.remove locally_deleting repo;
         Ui_services.log_error ("delete graph failed", error);
         Toast.error (T.t "graph/delete-local-error");
         Js.Promise.resolve ())

let ask_delete repo =
  Dialogs_state.ask
    ~title:(T.delete_local_confirm (short_name repo))
    ~desc:(T.t "graph/delete-warning")
    ~destructive:true
    ~confirm_label:(T.t "graph/delete-local-action")
    ~on_confirm:(fun () -> ignore (delete_graph repo))
    ()

let ask_delete_remote ~name ~uuid ~repo ~refresh =
  Dialogs_state.ask
    ~title:(T.delete_remote_confirm name)
    ~desc:(T.t "graph/delete-warning")
    ~destructive:true
    ~confirm_label:(T.t "graph/delete-server-action")
    ~on_confirm:(fun () ->
      ignore (run_remote_removal
        ~remove:(fun () -> delete_remote_http uuid)
        ~on_result:(fun deleted ->
          if not deleted then begin
            Toast.error (T.t "graph/delete-remote-server-error");
            Js.Promise.resolve ()
          end
          else begin
            let local_repo =
              match repo with
              | Some _ as explicit -> explicit
              | None -> Graphs_meta.repo_of_uuid uuid
            in
            let* notified =
              match local_repo with
              | Some repo ->
                  Runtime.invoke2 "thread-api/db-sync-remote-graph-deleted"
                    (Wire.String repo) (Wire.String uuid)
                  |> Js.Promise.then_ (fun w ->
                         if Rtc_error.is_error w then begin
                           Ui_services.log_error ("Remote graph detach failed", w);
                           Js.Promise.resolve false
                         end
                         else Js.Promise.resolve true)
                  |> Js.Promise.catch (fun error ->
                         Ui_services.log_error ("Remote graph detach failed", error);
                         Js.Promise.resolve false)
              | None -> Js.Promise.resolve false
            in
            if (not notified) && !Rtc_flows.db_rtc_uuid = Some uuid then Rtc_ops.stop ();
            refresh ();
            Js.Promise.resolve ()
          end)))
    ()

(* cljs sync.cljs <rtc-upload-graph!: sync-auth-state ->
   db-sync-upload-graph -> <get-remote-graphs -> <rtc-start!. Worker
   failures resolve as error transits — toast the known ones and skip
   list/start like the cljs rejected chain *)

(* RTC startup is owned by Rtc_ops, but remote graph membership and transfer
   state live here. Install the predicate through its hook to avoid a module
   cycle. *)
let () =
  Rtc_ops.should_start_hook := (fun repo ->
    (match !active_transfer with
     | Some (Uploading _) -> false
     | _ ->
         match
           List.find_opt
             (fun graph -> "logseq_db_" ^ graph.name = repo)
             (remote_graphs ())
         with
         | Some graph ->
             graph.ready
             || Graphs_meta.uuid_of repo = Some graph.uuid
         (* The remote list can still be loading during startup. Do not
            treat absence from that incomplete cache as proof that the
            graph is local; otherwise a reload can stop an already-synced
            graph before the list arrives. *)
         | None -> true))

let upload ~graph_e2ee repo =
  with_transfer (Uploading repo)
    ~on_error:(fun error ->
      Ui_services.log_error ("Graph upload failed", error);
      Toast.error (T.t "sync/something-wrong"))
    (fun () ->
      (* Switch first so the upload binds to the target graph's worker. *)
      let* () =
        if (Runtime.model ()).Model.repo = Some repo then Js.Promise.resolve ()
        else navigate_journal repo
      in
      if (Runtime.model ()).Model.repo <> Some repo then
        failwith "The graph selected for upload is no longer open";
      let* _ = Rtc_ops.sync_app_state (Some repo) in
      let* _ = Rtc_ops.set_sync_config () in
      let session = Rtc_flows.graph_session () in
      let* w =
        Runtime.invoke2 "thread-api/db-sync-upload-graph"
          (Wire.String repo) (Wire.Bool graph_e2ee)
      in
      if Rtc_error.is_error w then begin
        if not (Rtc_error.report w) then
          failwith ("Graph upload failed: " ^ Transit.to_string w);
        Js.Promise.resolve ()
      end
      else begin
        if (Runtime.model ()).Model.repo = Some repo
           && Option.equal ( == ) session (Rtc_flows.graph_session ())
        then
          (match Wire.map_get_string w "graph-id" with
           | Some uuid when uuid <> "" ->
               Rtc_flows.remember_uploaded_graph ~repo ~uuid;
               !on_cloud_graph ~repo ~uuid
           | _ -> ());
        let* _ = list_remote_graphs () in
        (* The upload itself is complete here; keeping the mutex marked active
           would make the RTC readiness gate reject its own restart. *)
        set_transfer None;
        Rtc_ops.start repo;
        !on_repos_changed ();
        Js.Promise.resolve ()
      end)

(* cljs repo.cljs upload-local-graph-with-confirm!: confirm dialog
   (content-only alert) then the upload chain. The encryption choice
   defaults to enabled and is sent explicitly with the upload request. *)
let ask_upload ?(initial_e2ee = true) ?(after_upload = fun () -> ()) repo =
  let graph_e2ee = Signal.state (Signal.signal_owner (Dialogs_state.signal ())) initial_e2ee in
  Dialogs_state.ask
    ~title:""
    ~desc:(I18n.t1 "graph/upload-local-confirm-desc" (short_name repo))
    ~destructive:false
    ~checkbox:
      { Dialogs_state.cc_id = "rtc-upload-graph-e2ee"
      ; cc_label = I18n.t "graph/encrypt-data-label"
      ; cc_checked = graph_e2ee
      }
    ~on_confirm:(fun () ->
      ignore
        ((let* () = upload ~graph_e2ee:(Runtime.signal_get graph_e2ee) repo in
          after_upload ();
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun error ->
           Ui_services.log_error ("Graph upload completion failed", error);
           Js.Promise.resolve ())))
    ()

(* after a graph opens, fetch + remember its worker uuid; in-graph routes
   carry ?graph-id=<uuid> inside the hash so deep links and reloads can
   resolve back to the repo (cljs handler.graph/remember-current-graph-id-in-tab!) *)
let () =
  Runtime.hooks.on_graph_opened <- fun repo ->
    (* cljs theme.cljs reset-custom-css! on :current-graph-changed *)
    ignore (Custom_css.reset_for_repo repo);
    ignore
      (let* w = Runtime.invoke1 "thread-api/get-graph-uuid" (Wire.String repo) in
      (* cljs graph_tab/set-tab-graph! — sessionStorage keys so a
                 reload reopens this tab's graph *)
      Ui_services.session_set "ls-tab-repo" repo;
      (* Persistent (cross-restart) counterpart of the tab-scoped key:
         boot prefers the last opened graph over the alphabetical first. *)
      if not !Quick_add_state.standalone then Ui_services.storage_set "ls-last-repo" repo;
      (match Wire.as_uuid w with
       | Some uuid -> remember_graph_uuid repo uuid
       | None -> ());
      Js.Promise.resolve ())
