(* All-graphs page content (route #/all-graphs) — a LUI view mounted by
   Page.region for Model.All_graphs. Mirrors components/repo.cljs
   repos-inner: .graphs-host > h1.title "All graphs" + "Create a new
   graph" button + local rows + remote section. *)

open Promise_ext
open Lui_elements
module T = I18n

let short_name repo =
  let p = "logseq_db_" in
  let lp = String.length p in
  if String.length repo > lp && String.sub repo 0 lp = p then
    String.sub repo lp (String.length repo - lp)
  else repo

let refresh_remote () =
  let* _ = Graphs_ops.list_remote_graphs () in
  Js.Promise.resolve ()

let open_in_another_tab repo =
  if Ui_services.env_native_drag () then
    (* The native launcher can open a local graph before it has a cached UUID. *)
    Ui_services.env_open_url ("#/?graph-repo=" ^ Ui_services.uri_encode_component repo)
  else
    Option.iter (fun uuid ->
      Ui_services.env_open_url
        (Ui_services.nav_origin () ^ Ui_services.nav_pathname () ^ "#/?graph-id=" ^ uuid))
      (Graphs_meta.uuid_of repo)

let open_in_another_tab_label () =
  T.t
    (if Ui_services.env_native_drag () then "graph/open-in-new-window-action"
     else "graph/open-in-another-tab-action")

let open_folder_item repo =
  if Ui_services.env_native_drag () then
    [ ("open-graph-folder-menu-item", T.t "graph/open-folder-action", false,
       fun () -> Daemon_client.open_graph_folder repo) ]
  else []

let selector ~remove (ms : Model.t Signal.signal) : t = Lui_elements.scoped (fun ctx ->
  if Ui_services.env_native_drag () then ignore (Graphs_ops.refresh ~notify:false ());
  let query = Signal.state ctx.Lui_ui.ui_scheduler "" in
  let chosen = Signal.state ctx.Lui_ui.ui_scheduler 0 in
  let candidates model query =
    let repos = List.filter (fun repo ->
      not (Graphs_ops.is_demo repo)
      && (remove || model.Model.repo <> Some repo)) model.Model.repos in
    if String.trim query = "" then repos
    else Fuzzy.fuzzy_search ~extract:short_name ~limit:(List.length repos) repos query in
  let select repo =
    Dialogs_state.close_named (if remove then "graph-remove" else "graph-open");
    if remove then Graphs_ops.ask_delete repo
    else ignore (Graphs_ops.navigate_journal repo) in
  let submit () =
    Option.iter select (List.nth_opt
      (candidates (Runtime.model ()) (Runtime.signal_get query)) (Runtime.signal_get chosen)) in
  (column ~key:"graph-selector" ~gap:12
    [ Ui_components.input ~text:(reactive (Signal.value query)) ~autofocus:true
        ~placeholder:(T.t (if remove then "select/default-prompt" else "graph.switch/select-prompt"))
        ~label:(T.t (if remove then "command.graph/remove" else "command.graph/open"))
        ~on_input:(function
          | value -> Signal.set query value; Signal.set chosen 0)
        ~on_navigate:(fun event ->
          let count = List.length (candidates (Runtime.model ()) (Runtime.signal_get query)) in
          let delta = match event with Next -> 1
            | Previous -> -1 | _ -> 0 in
          if count > 0 then Signal.update chosen (fun value -> (value + delta + count) mod count))
        ~on_submit:(fun _ -> submit ()) []
    ; scroll ~max_height:360
        [ reactive (fun model query chosen ->
            let repos = candidates model query in
            if repos = [] && not remove then
              column ~gap:8
                [text ~value:(T.t "graph.switch/empty-desc") [];
                 Ui_components.button ~variant:`secondary ~size:`sm
                   ~text:(T.t "graph.switch/add-graph-action")
                   ~on_press:(fun _ -> Dialogs_state.close_named "graph-open";
                     Ui_services.nav_set_hash (Runtime.nav_hash "#/graphs")) []]
            else column (List.mapi (fun index repo ->
              Ui_components.button ~key:repo ~variant:`ghost ~size:`sm
                ~background:(if index = chosen then "hsl(var(--accent))" else "transparent")
                ~text:(short_name repo) ~on_press:(fun _ -> select repo) [])
              repos)) ms (Signal.value query) (Signal.value chosen) ]
    ]))

(* Local graphs stay clickable while a snapshot downloads — switching
   away must not wait for the transfer, and the download continues in
   the background. Only starting another download stays gated. *)
let local_delete_class = "delete-local-graph-menu-item"

let local_delete_item repo =
  (local_delete_class, T.t "graph/delete-local-action", false,
   fun () -> Graphs_ops.ask_delete repo)

let local_delete_signals ctx (ms : Model.t Signal.signal) repo =
  let disabled = Logseq_el.own ctx (Signal.map (fun model ->
    not (Graphs_ops.removable_from repo model.Model.repos)) ms) in
  [local_delete_class, disabled]

(* cljs repo.cljs repo-item row *)
let graph_row repo (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let transfer = Graphs_ops.transfer_signal ~scheduler:ctx.ui_scheduler in
  let auth = Rtc_flows.auth_signal ctx in
  let disabled_signals = local_delete_signals ctx ms repo in
  let can_upload model =
    model.Model.repo = Some repo
    && Rtc_flows.logged_in () && Rtc_flows.rtc_group ()
    && not (List.exists (fun (graph : Graphs_ops.remote_graph) ->
      graph.name = short_name repo) (Graphs_ops.remote_graphs ())) in
  let upload_available =
    Logseq_el.own ctx (Signal.map2 (fun model _ -> can_upload model) ms auth) in
  (row ~key:("gr-" ^ repo) ~main:`space_between ~cross:`center
    ~margin_bottom:8
    ~style_class:"group"
    ~data_attrs:[ ("data-testid", repo) ]
    [ column ~key:("grl-" ^ repo)
        ([ row ~key:("grt-" ^ repo) ~gap:4 ~cross:`center
            (* e2e: div[data-testid='logseq_db_<n>'] span:has-text('<n>') *)
            [ text ~key:("grn-" ^ repo)
                ~foreground:"var(--lx-accent-11)"
                ~data_attrs:
                  [ ("style", "cursor:pointer")
                  ; ("aria-label", "logseq/graphs/" ^ short_name repo) ]
                ~value:(short_name repo)
                ~on_press:(fun _ ->
                  ignore (Graphs_ops.navigate_journal repo))
                []
            ; reactive (function
                | Some (Graphs_ops.Uploading selected) when selected = repo ->
                    text ~value:(T.t "sync/uploading") []
                | _ -> Logseq_el.nothing) transfer
            ]
        ] @ (match (match Graphs_ops.meta_last_seen repo with
          | Some _ as time -> time | None -> Graphs_meta.created_at repo) with
          | None -> []
          | Some ms -> [box ~min_height:24 [text ~key:("grs-" ^ repo) ~as_:`Small
            ~font_size:"0.8em" ~line_height:"normal"
            ~foreground:"hsl(var(--muted-foreground))"
            ~value:
              (T.last_opened_at
                 (Ui_services.time_fmt_date ms))
            []]]))
    ; column ~key:("grc-" ^ repo) ~style_class:"controls"
        [ reactive (fun allowed ->
            let sync_item =
              if allowed then
                [ ("", T.t "graph/use-sync-beta", false,
                   fun () ->
                     if can_upload (Runtime.model ()) then Graphs_ops.ask_upload repo) ]
              else [] in
            Menu_item.dots_menu ~key:("grm-" ^ repo) ~compact:true ~disabled_signals
              ([ ( "open-in-another-tab-menu-item"
                 , (open_in_another_tab_label ())
                 , false
                 , fun () -> open_in_another_tab repo )
               ; local_delete_item repo
               ] @ open_folder_item repo @ sync_item))
            upload_available
        ]
    ]))

(* cljs remote row — e2e: (.last (w/-query "div[data-testid='logseq_db_<n>']
   span:has-text('<n>')")) clicks the remote row to download+switch *)
let remote_row ms (({name; uuid; e2ee; role; ready; _} as graph : Graphs_ops.remote_graph), date) : t =
 Lui_elements.scoped (fun ctx ->
  let local_repo = Graph.full_graph_name name in
  let has_local_copy model = List.mem local_repo model.Model.repos in
  let local = Logseq_el.own ctx (Signal.map has_local_copy ms) in
  let disabled_signals = local_delete_signals ctx ms local_repo in
  let transfer = Graphs_ops.transfer_signal ~scheduler:ctx.ui_scheduler in
  let leave_item =
    (* cljs repo.cljs: leave-shared-graph only for a remote graph the
       caller doesn't manage *)
    if role <> "manager" then
      [ ("", I18n.t "graph/leave-action", false, fun () ->
            Dialogs_state.ask ~title:""
              ~desc:(I18n.t "graph/leave-confirm-desc")
              ~destructive:true
              ~confirm_label:(I18n.t "graph/leave-action")
              ~on_confirm:(fun () ->
                ignore
                  (Graphs_ops.run_remote_removal
                    ~remove:(fun () -> Collaborators.leave_graph ~uuid)
                    ~on_result:(fun ok ->
                      if ok then begin
                        if !Rtc_flows.db_rtc_uuid = Some uuid then Rtc_ops.stop ();
                        Toast.success (I18n.t "graph/left");
                        refresh_remote ()
                      end
                      else begin
                        Toast.error (I18n.t "graph/leave-error");
                        Js.Promise.resolve ()
                      end))) ()) ]
    else []
  in
  let items local =
    (* cljs shows open-in-another-tab + local-delete when the remote
       graph also has a local root *)
    (if local then
       [ ( "open-in-another-tab-menu-item"
         , (open_in_another_tab_label ())
         , false
         , fun () -> open_in_another_tab local_repo )
       ; local_delete_item local_repo
       ] @ open_folder_item local_repo
     else [])
    @ (if role = "manager" then
         [ ( "delete-remote-graph-menu-item", T.t "graph/delete-server-action"
           , false
           , fun () ->
               Graphs_ops.ask_delete_remote ~name ~uuid
                 ~repo:(if local then Some local_repo else None)
                 ~refresh:(fun () -> ignore (refresh_remote ())) ) ]
       else leave_item)
  in
  let last_opened =
    match date with
    | None -> Logseq_el.nothing
    | Some ms ->
        box ~min_height:24
          [ text ~key:("rrs-" ^ uuid) ~as_:`Small ~font_size:"0.8em"
              ~line_height:"normal"
              ~foreground:"hsl(var(--muted-foreground))"
              ~value:(T.last_opened_at (Ui_services.time_fmt_date ms))
              [] ]
  in
  (row ~key:("rr-" ^ uuid) ~main:`space_between ~cross:`center
    ~margin_bottom:8
    ~style_class:"group"
    ~data_attrs:[ ("data-testid", "logseq_db_" ^ name) ]
    [ column ~key:("rrl-" ^ uuid)
        [ row ~key:("rrt-" ^ uuid) ~gap:4 ~cross:`center
            [ text ~key:("rrn-" ^ uuid)
                ~foreground:"var(--lx-accent-11)"
                ~data_attrs:(reactive (fun local ->
                    if local || ready then [ ("style", "cursor:pointer") ] else []) local)
                ~value:name
                ~on_press:(fun _ ->
                  (* cljs: clicking a merged remote row with a local
                     root switches instead of re-downloading *)
                  if List.mem local_repo (Graphs_ops.repos ()) then
                    ignore (Graphs_ops.navigate_journal local_repo)
                  else if ready && Option.is_none !Graphs_ops.active_transfer then
                    ignore (Graphs_ops.download_remote graph))
                []
            ; (* cljs repos-cp: strong.px-1 > ui/icon lock (e2ee) |
                 cloud for every remote row *)
              icon ~key:("rri-" ^ uuid)
                ~name:(Icons.name_ref (if e2ee then "lock" else "cloud"))
                ~point_size:14 []
            ; if not ready then text ~value:(T.t "graph/preparing") []
              else reactive (function
                | Some (Graphs_ops.Downloading selected) when selected = uuid ->
                    text ~value:(T.t "graph/downloading") []
                | _ -> Logseq_el.nothing) transfer
            ]
        ; last_opened
        ]
    ; column ~key:("rrc-" ^ uuid) ~style_class:"controls"
        [ reactive (fun local ->
            Menu_item.dots_menu ~key:("rrm-" ^ uuid) ~compact:true ~disabled_signals
              (items local)) local ]
    ]))

let section_heading ~key ~value =
  heading ~key ~level:`h2 ~as_:`H2 ~font_size:"1.125rem"
    ~line_height:"1.75rem" ~font_weight:500 ~margin_bottom:16 ~value []

(* cljs repos-cp remote section: hr + h2 "Remote graphs:" + refresh
   button + rows — only rendered for a logged-in user with remote
   graphs. The refresh button stays disabled while loading (e2e
   asserts the [disabled] toggle) *)
let remote_section ms loading graphs : t =
 Lui_elements.scoped (fun ctx ->
  let refreshing = Signal.state ctx.Lui_ui.ui_scheduler false in
  (column ~key:"remote-sec"
    [ divider ~key:"remote-hr" ~margin_top:32 []
    ; row ~key:"remote-head" ~main:`space_between ~cross:`center
        [ section_heading ~key:"rh" ~value:(T.t "graph/remote-graphs")
        ; Ui_components.button ~variant:`outline ~key:"refresh" ~text:(T.t "ui/refresh")
            ~disabled:(reactive ( || ) loading (Signal.value refreshing))
            ~on_press:(fun _ ->
              if not (Graphs_ops.remote_loading () || Runtime.signal_get refreshing) then begin
                Runtime.signal_set refreshing true;
                ignore
                  ((let* _ = Graphs_ops.refresh ~notify:false () in
                    let* _ = refresh_remote () in
                    Runtime.signal_set refreshing false;
                    Js.Promise.resolve ())
                   |> Js.Promise.catch (fun _ ->
                          Runtime.signal_set refreshing false;
                          Js.Promise.resolve ()))
              end)
            []
        ]
    ; column (List.map (remote_row ms) graphs)
    ]))

(* A failed or empty first load still needs a Refresh action. *)
let remote_sections ms loading remote failed auth =
  reactive ~equal:(fun (a, graphs_a, failed_a, auth_a)
                    (b, graphs_b, failed_b, auth_b) ->
      graphs_a = graphs_b && failed_a = failed_b && auth_a = auth_b
      && a.Model.repos = b.Model.repos && a.Model.repo = b.Model.repo)
    (fun _ graphs failed_now _ ->
    let local_dates = Graphs_meta.activity_dates () in
    let duplicate_names = Hashtbl.create (List.length graphs) in
    List.iter (fun (graph : Graphs_ops.remote_graph) ->
      Hashtbl.replace duplicate_names graph.name
        (Hashtbl.mem duplicate_names graph.name)) graphs;
    let dated = List.map (fun (graph : Graphs_ops.remote_graph) ->
      let repo = Graph.full_graph_name graph.name in
      let date = match Hashtbl.find_opt local_dates repo with
        | Some (uuid, (Some _ as date))
          when not (Hashtbl.find duplicate_names graph.name) || uuid = Some graph.uuid ->
            date
        | _ -> graph.created_at
      in
      graph, date) graphs
      |> List.stable_sort (fun (_, a) (_, b) -> compare b a)
    in
    let owned, shared = List.partition (fun ((graph : Graphs_ops.remote_graph), _) ->
        graph.role = "manager") dated in
    if graphs = [] && not (Rtc_flows.logged_in ()) then Logseq_el.nothing
    else
      let sections =
        remote_section ms loading owned
        :: (if shared = [] then [] else
            [ column ~key:"shared-graphs"
                (divider ~margin_top:32 []
                 :: section_heading ~key:"sh" ~value:(T.t "graph/shared-graphs")
                 :: List.map (remote_row ms) shared) ])
      in
      column
        ((if failed_now then
            [ text ~key:"remote-err" ~font_size:"0.875rem"
                ~foreground:"hsl(var(--muted-foreground))"
                ~value:(T.t "graph/remote-graphs-load-error") [] ]
          else [])
         @ sections))
    ms remote failed auth

let view (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let remote_sig = Graphs_ops.remote_graphs_signal ctx in
  let loading = Graphs_ops.remote_loading_signal ctx in
  let failed = Graphs_ops.remote_failed_signal ctx in
  (* local repos minus the graphs the sync server also hosts — cljs
     combine-local-&-remote-graphs merges by :url so a downloaded
     remote renders once, under Remote graphs *)
  let local_repos (m : Model.t) remote =
    let remote_names = List.map (fun (graph : Graphs_ops.remote_graph) -> graph.name) remote in
    let repos = List.filter
      (fun r -> not (List.mem (short_name r) remote_names))
      m.Model.repos
    in
    if Graphs_meta.read () = [] then repos
    else
      let date repo = match Graphs_meta.last_seen repo with
        | Some _ as time -> time | None -> Graphs_meta.created_at repo in
      List.stable_sort (fun a b -> compare (date b) (date a)) repos
  in
  (* Other desktop windows can add or remove graphs after boot. *)
  if Ui_services.env_native_drag () || Graphs_ops.repos () = [] then
    ignore (Graphs_ops.refresh ~notify:false ());
  (* Master refreshes the cloud list on mount and when the account session changes. *)
  let session = ref (Rtc_flows.graph_session ()) in
  let auth = Rtc_flows.auth_signal ctx in
  ignore (Signal.own ctx.ui_scope
    (Signal.subscribe ~emit_initial:false auth (fun _ ->
      let current = Rtc_flows.graph_session () in
      if not (Option.equal ( == ) current !session) then begin
        session := current;
        if Option.is_some current then ignore (refresh_remote ())
      end)));
  if not (Graphs_ops.remote_loading ()) then ignore (refresh_remote ());
  Graphs_ops.on_repos_changed :=
    (fun () -> ignore (refresh_remote ()));
  (* own the derived source signals to the view scope: a bare Signal.map
     stays subscribed upstream after unmount and leaks computations *)
  let merged_src =
    Logseq_el.own ctx (Signal.map2 local_repos ms remote_sig)
  in

  (column ~key:"graphs-root"
    [ Ui_components.page_heading ~key:"title" ~value:(T.t "graph/all-graphs") ()
    ; Ui_components.with_props [Ui_components.Prop.padding_left 4]
        (column ~key:"content" ~style_class:"content"
        [ row ~key:"create-row" ~padding_vertical:32
            [ Ui_components.button ~key:"create" ~variant:`primary ~size:`sm
                ~text:(T.t "graph/create-new")
                ~on_press:(fun _ -> Dialogs_state.open_ "new-graph")
                []
            ; if Ui_services.env_native_drag () then
                Ui_components.button ~key:"add-existing" ~variant:`outline ~size:`sm
                  ~margin_left:8 ~text:(T.t "graph.add-existing/action")
                  ~on_press:(fun _ -> Dialogs_state.open_ "add-existing-graph") []
              else Logseq_el.nothing
            ]
        ; column ~key:"local"
            [ section_heading ~key:"lh" ~value:(T.t "graph/local-graphs")
            ; keyed ~source:merged_src ~key:(fun r -> r)
                ~cmp:String.compare
                ~mount:(fun rs -> graph_row (Signal.get rs) ms)
            ]
        ; remote_sections ms loading remote_sig failed auth
        ])
    ]))
