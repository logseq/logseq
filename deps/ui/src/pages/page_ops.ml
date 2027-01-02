(* Page mutations against the db-worker outliner ops. Each applies then
   re-resolves the current route so views re-render. *)

open Promise_ext
let repo = Runtime.repo

let reload () = Router.resolve ()

let open_recycle () =
  Runtime.mark_nav ();
  Ui_services.nav_set_hash "#/page/Recycle"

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
         Option.is_some (target.Ui_services.closest ("#" ^ editor_id))
         || Option.is_some (target.Ui_services.closest "[data-editor-popup-ref]")) ev.target)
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

(* cljs db-based-open-block-ref!: a page-ref to a Pdf-annotation opens
   the PDF viewer at that highlight instead of zooming the annotation
   block page. *)
let try_open_pdf_annotation ?annotation ?(open_pdf = Pdf_assets.open_block_ref) target : bool Js.Promise.t =
  if not (Wire.is_uuid_string target) then Js.Promise.resolve false
  else
    let* w =
      match annotation with
      | Some w -> Js.Promise.resolve w
      | None ->
          Runtime.invoke3 "thread-api/pull" (Wire.String (Runtime.repo ()))
            (Wire.String
               "[:block/uuid :db/id :logseq.property/ls-type \
                 :logseq.property.pdf/hl-value :logseq.property.pdf/hl-page \
                 :logseq.property.pdf/hl-type :logseq.property.pdf/hl-image \
                 {:logseq.property/asset [:db/id]} \
                 {:block/tags [:db/ident]}]")
            (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid target ])
    in
    let b = Decode.block_of_wire w in
    let is_annot =
      b.Model.block_ls_type = Some "annotation"
      || List.mem "logseq.class/Pdf-annotation" b.block_tag_idents
    in
    if
      is_annot && b.block_asset_ref <> None && b.block_hl <> None
    then (
      open_pdf b;
      Js.Promise.resolve true)
    else Js.Promise.resolve false

let open_ref_in_new_window ?(open_pdf = Pdf_assets.open_block_ref_in_new_window) target =
  cancel_title_navigation ();
  let open_hash () =
    let encode = Ui_services.uri_encode_component in
    let url =
      if Platform.desktop then "#/?graph-repo=" ^ encode (repo ()) ^ "&page=" ^ encode target
      else Runtime.nav_hash ("#/page/" ^ encode target)
    in
    Ui_services.env_open_url url
  in
  match open_pdf with
  | Some open_pdf when Wire.is_uuid_string target ->
      ignore
        ((let* opened = try_open_pdf_annotation ~open_pdf target in
          if not opened then open_hash ();
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ ->
             open_hash ();
             Js.Promise.resolve ()))
  | _ -> open_hash ()

let cloud_graph ~sync_server id =
  String.trim id <> "" && not (String.starts_with ~prefix:"00000000-" id)
  && not (Option.exists (fun url -> String.trim url <> "") sync_server)

let copy_url ?(block = false) uuid =
  match uuid with
  | None -> Toast.warning (I18n.t "page/no-page-found-to-copy")
  | Some uuid ->
      let graph = Runtime.repo () in
      let encode = Ui_services.uri_encode_component in
      let url = match !Runtime.current_graph_uuid with
        | Some id when cloud_graph ~sync_server:(Ui_services.storage_get "sync-server-url") id ->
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

let trim_edge_slashes s =
  let n = String.length s in
  let first = ref 0 and last = ref n in
  while !first < n && s.[!first] = '/' do incr first done;
  while !last > !first && s.[!last - 1] = '/' do decr last done;
  String.sub s !first (!last - !first)

let page_name_key s = String.lowercase_ascii (trim_edge_slashes (String.trim s))

let configured_home_page () =
  match Wire.get (Runtime.model ()).Model.graph_config "default-home" with
  | Some home -> Wire.map_get_string home "page"
  | None -> None

let is_configured_home title =
  match configured_home_page () with
  | Some home -> page_name_key home = page_name_key title
  | None -> false

let update_default_home_config update cfg =
  match cfg with
  | Wire.Map entries ->
      Wire.Map
        (List.map
           (fun ((key, value) as entry) ->
             if key = Wire.kw "default-home" then
               match value with
               | Wire.Map home -> key, Wire.Map (update home)
               | _ -> entry
             else entry)
           entries)
  | _ -> cfg

let replace_home_page home new_title =
  List.map
    (fun ((key, _) as entry) ->
      if key = Wire.kw "page" then key, Wire.String new_title
      else entry)
    home

let remove_home_page home =
  List.filter (fun (key, _) -> key <> Wire.kw "page") home

let mutate_default_home repo title update =
  if not (is_configured_home title) then Js.Promise.resolve ()
  else
    Sdk_config.mutate_config repo (update_default_home_config update)
    |> Js.Promise.catch (fun error ->
           Ui_services.log_error ("Failed to update default home page", error);
           Js.Promise.resolve ())

let pull_page_title graph uuid =
  let* page =
    Runtime.invoke3 "thread-api/pull" (Wire.String graph)
      (Wire.String "[:block/uuid :block/title]")
      (Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid uuid ])
  in
  Js.Promise.resolve (Wire.map_get_string page "block/title")

let set_public uuid value =
  let graph = repo () in
  let* _ = Properties_data.set_block_property ~block_uuid:uuid
    ~ident:"logseq.property/publishing-public?" ~value:(Wire.Bool value) in
  if repo () = graph then reload ();
  Js.Promise.resolve ()

let set_long_form uuid value =
  let graph = repo () in
  let* _ = Properties_data.set_block_property ~block_uuid:uuid
    ~ident:"logseq.property/long-form?" ~value:(Wire.Bool value) in
  if repo () = graph then reload ();
  Js.Promise.resolve ()

let rename uuid new_title =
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
    let* old_title = pull_page_title graph uuid in
    let* _ =
      Sdk_util.apply_ops_for_repo ~origin:User_edit ~refresh:false graph
        [ Wire.Array [ Wire.Keyword "rename-page"
                     ; Wire.Array [ Wire.Uuid uuid; Wire.String new_title ] ] ]
        (Wire.Map [])
    in
    let* () =
      match old_title with
      | Some old_title ->
          mutate_default_home graph old_title (fun home -> replace_home_page home new_title)
      | None -> Js.Promise.resolve ()
    in
    if not (current ()) then Js.Promise.resolve ()
    else begin
      (* Keep the current history entry resolvable after a rename. *)
      if Ui_services.nav_hash () <> renamed_hash then
        Ui_services.nav_replace_hash renamed_hash;
      if route <> Model.Page uuid && Router.parse_hash () = Model.Page uuid then
        Router.canonicalize_page uuid;
      reload ();
      Js.Promise.resolve ()
    end

let restore_recycled uuid title =
  let* response = Outliner_ops.apply_result
      [ Outliner_ops.op "restore-recycled" [ Wire.Uuid uuid ] ] in
  (match Option.bind response (fun r -> Wire.get r "result") with
   | Some (Wire.Bool true) ->
       Toast.success (I18n.t1 "storage.recycle/restored-feedback" title)
   | Some (Wire.Bool false) -> reload ()
   | _ -> ());
  Js.Promise.resolve ()

let delete uuid =
  let context = Runtime.model () in
  let graph = repo () in
  let* title = pull_page_title graph uuid in
  let* () =
    match title with
    | Some title when is_configured_home title ->
        let* () = mutate_default_home graph title remove_home_page in
        Toast.success (I18n.t "settings.features/home-default-page-update-success");
        Js.Promise.resolve ()
    | _ -> Js.Promise.resolve ()
  in
  let* response = Outliner_ops.apply_result
      [ Outliner_ops.op "delete-page" [Wire.Uuid uuid; Wire.Map []] ] in
  (match Option.bind response (fun r -> Wire.get r "result") with
   | Some result when Wire.get result "truncated?" = Some (Wire.Bool true) ->
       Toast.success (I18n.t "page.delete/today-journal-truncate-success");
       reload ()
   | Some (Wire.Bool true) ->
       (match context.route_page, context.route with
        | Some p, Model.Page name when p.page_uuid = Some uuid ->
            Toast.success (I18n.t1 "page.delete/success" p.page_title);
            if p.page_is_tag || p.page_is_property then
              ignore (Router.load_page_ref ~accept_missing:true context.route (Wire.page_ref name))
            else Router.leave_recycled_page ()
        | _ -> reload ())
   | _ -> ());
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
