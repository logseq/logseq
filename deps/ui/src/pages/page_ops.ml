(* Page mutations against the db-worker outliner ops. Each applies then
   re-resolves the current route so views re-render. *)

open Promise_ext
let repo = Runtime.repo

let reload () = Router.resolve ()

let active_title_commit : (unit -> bool Js.Promise.t) option ref = ref None

let register_title_commit ~scope ~editor_id commit =
  active_title_commit := Some commit;
  Signal.on_dispose scope (fun () ->
    match !active_title_commit with
    | Some active when active == commit -> active_title_commit := None
    | _ -> ());
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "click" (fun ev ->
    if ev.Ui_services.button = 0
       && not (Option.exists (fun target ->
         Option.is_some (target.Ui_services.closest ("#" ^ editor_id))) ev.target)
    then ignore (commit ()));
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "ls:webview-press"
    (fun _ -> ignore (commit ()))

let title_navigation = Ui_effect.request ()
let cancel_title_navigation () = ignore (Ui_effect.issue title_navigation)

let after_title_edit navigate =
  let request = Ui_effect.issue title_navigation in
  match !active_title_commit with
  | None -> navigate ()
  | Some commit ->
      let graph = repo () and origin = Ui_services.nav_hash () in
      let renamed_origin =
        match Runtime.route (), (Runtime.model ()).Model.route_page with
        | Model.Page _, Some { Model.page_uuid = Some uuid; _ } ->
            Runtime.nav_hash ("#/page/" ^ uuid)
        | _ -> origin
      in
      ignore (commit () |> Js.Promise.then_ (fun can_leave ->
        let hash = Ui_services.nav_hash () in
        if can_leave && Ui_effect.is_current title_navigation request
           && repo () = graph && (hash = origin || hash = renamed_origin)
        then navigate ();
        Js.Promise.resolve ())
        |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()))

let copy_url ?(block = false) uuid =
  match uuid with
  | None -> Toast.warning (I18n.t "page/no-page-found-to-copy")
  | Some uuid ->
      let graph = Runtime.repo () in
      let encode = Ui_services.uri_encode_component in
      let url = match !Runtime.current_graph_uuid with
        | Some id when String.trim id <> "" ->
            let base = if Ui_services.env_dev_build () then "http://localhost:3001"
              else "https://app.logseq.com" in
            Some (base ^ "/#/page/" ^ encode uuid ^ "?graph-id=" ^ encode id)
        | _ when String.trim graph <> "" ->
            Some ("logseq://graph/" ^ encode (Graphs_ops.short_name graph) ^ "?block-id=" ^ uuid)
        | _ -> None in
      match url with
      | Some url -> Ui_services.clipboard_copy url
      | None -> Toast.warning (I18n.t (if block then "block/copy-url-unavailable-warning"
                                      else "page/copy-url-unavailable-warning"))

let set_public uuid value =
  let graph = repo () in
  let* _ = Properties_data.set_block_property ~block_uuid:uuid
    ~ident:"logseq.property/publishing-public?" ~value:(Wire.Bool value) in
  if repo () = graph then reload ();
  Js.Promise.resolve ()

let refresh_renamed_title uuid ~after_refresh =
  let graph = repo () and hash = Ui_services.nav_hash () in
  let uuid_route = Model.Page uuid in
  if Runtime.route () <> uuid_route && Router.parse_hash () = uuid_route then begin
    (* Commit the equivalent UUID route before selecting the title. A
       navigation commit clears the previous page's selection. *)
    let* () = Router.navigate uuid_route in
    if repo () = graph && Runtime.route () = uuid_route
       && Ui_services.nav_hash () = hash then after_refresh ();
    Js.Promise.resolve ()
  end else begin
    reload ();
    after_refresh ();
    Js.Promise.resolve ()
  end

let rename ?(finish_title_edit = fun _ -> None) ?(after_refresh = fun () -> ())
    ?on_rejected uuid new_title =
  if String.trim new_title = "" then Js.Promise.resolve ()
  else
    let graph = repo () and route = Runtime.route ()
    and hash = Ui_services.nav_hash () in
    let renamed_hash =
      match route, (Runtime.model ()).Model.route_page with
      | Model.Page _, Some { Model.page_uuid = Some current_uuid; _ }
        when current_uuid = uuid -> Runtime.nav_hash ("#/page/" ^ uuid)
      | _ -> hash
    in
    let current () =
      let live_hash = Ui_services.nav_hash () in
      repo () = graph && Runtime.route () = route
      && (live_hash = hash || live_hash = renamed_hash)
    in
    let rec write title =
      let completed =
        let* _ =
          Sdk_util.apply_ops_for_repo ~refresh:false graph
            [ Wire.Array [ Wire.Keyword "rename-page"
                         ; Wire.Array [ Wire.Uuid uuid; Wire.String title ] ] ]
            (Wire.Map [])
        in
        (* Keep the current history entry resolvable after any accepted
           write. Defer the route refresh until the draft editor closes. *)
        if current () && Ui_services.nav_hash () <> renamed_hash then
          Ui_services.nav_replace_hash renamed_hash;
        Js.Promise.resolve true
      in
      let* accepted =
        match on_rejected with
        | None -> completed
        | Some notify -> Worker_client.recover_validation_error (fun () ->
            notify title;
            Js.Promise.resolve false) completed
      in
      if not accepted then Js.Promise.resolve false
      else
        match finish_title_edit title with
        | Some newer_title -> write newer_title
        | None -> Js.Promise.resolve true
    in
    let* accepted = write new_title in
    if accepted && current () then refresh_renamed_title uuid ~after_refresh
    else Js.Promise.resolve ()

let delete uuid =
  (* cljs delete-page! stays on the page route; page.cljs recycled?
     swaps the body for :page/moved-to-recycle. Do not bounce Home.
     Classes/properties are hard-retracted — accept_missing so the
     stale route_page is replaced with the not-found shell. *)
  let route_page = (Runtime.model ()).Model.route_page in
  let title, today, permanent =
    match route_page with
    | Some p when p.Model.page_uuid = Some uuid ->
        ( p.page_title
        , (match p.page_journal_day with
           | Some d -> d = Dates.today_journal_day ()
           | None -> false)
        , p.page_is_tag || p.page_is_property )
    | _ -> ("", false, false)
  in
  let route = Runtime.route () in
  let* _ = Sdk_util.apply_op "delete-page" [ Wire.Uuid uuid; Wire.Map [] ] in
  if today then
    Toast.success (I18n.t "page.delete/today-journal-truncate-success")
  else if title <> "" then
    Toast.success (I18n.t1 "page.delete/success" title);
  if Runtime.route () = route then (
    match permanent, route with
    | true, Model.Page name ->
        ignore
          (Router.load_page_ref ~accept_missing:true route
             (Wire.page_ref name))
    | _ -> reload ());
  Js.Promise.resolve ()

let convert_to_tag db_id =
  let* _ =
    Runtime.invoke2 "thread-api/convert-page-to-tag"
      (Wire.String (repo ())) (Wire.Int db_id)
  in
  Js.Promise.resolve (reload ())

let convert_tag_to_page db_id =
  let* _ =
    Runtime.invoke2 "thread-api/convert-tag-to-page"
      (Wire.String (repo ())) (Wire.Int db_id)
  in
  Js.Promise.resolve (reload ())
