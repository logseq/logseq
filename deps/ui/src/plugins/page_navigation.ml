open Promise_ext

let pending = ref None

let blocked info =
  let flag key = Wire.get info key = Some (Wire.Bool true) in
  not (Ui_services.env_dev_build ())
  && Wire.map_get_string info "page-title" <> Some "Recycle"
  && ((flag "hidden?" && not (flag "property?"))
      || (flag "built-in?" && flag "private-built-in?"))

let navigate_to_page ?open_known target =
  let repo = Runtime.repo () and origin = Ui_services.nav_hash () in
  let request = repo, origin, target, Option.is_some open_known in
  if !pending <> Some request then begin
    pending := Some request;
    let owns_request () = Option.exists (fun active -> active == request) !pending in
    let current () =
      owns_request () && Runtime.repo () = repo && Ui_services.nav_hash () = origin in
    let open_page = Option.value open_known ~default:Router.open_sidebar_page in
    let lookup =
      (let* info = Runtime.invoke2 "thread-api/get-page-route-info"
          (Wire.String repo) (Wire.page_ref target) in
       Outliner_ops.check_loader_result info;
       Js.Promise.resolve (Some info))
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve None) in
    ignore
      (let* info = lookup in
       (* A failed lookup cannot rule out an annotation. *)
       let annotation = Option.bind info (fun route -> Wire.get route "route/pdf-annotation") in
       let* opened =
         if current () && Option.is_none open_known
            && (Option.is_none info || Option.is_some annotation) then
           Page_ops.try_open_pdf_annotation ?annotation target ~open_pdf:(fun block ->
             if current () then Pdf_assets.open_block_ref block)
           |> Js.Promise.catch (fun _ -> Js.Promise.resolve false)
         else Js.Promise.resolve false in
       let navigate = current () && not opened in
       if owns_request () then pending := None;
       if navigate then (
         if Option.exists blocked info then Toast.warning (I18n.t "nav/cannot-go-to-internal-page")
         else match Option.bind info (fun route -> Wire.map_get_uuid route "alias-source-uuid") with
           | Some src -> open_page src None
           | None -> open_page target info);
       Js.Promise.resolve ())
  end

let click_target sel (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | Some tgt -> tgt.Ui_services.closest sel
  | None -> None

let recent_ids_of_storage repo =
  match Ui_services.storage_get "recent-pages" with
  | Some s -> (
      try
        match Edn.parse s with
        | Wire.Map kvs -> (
            match
              List.find_map
                (fun (k, v) ->
                  match k with
                  | Wire.String r | Wire.Keyword r | Wire.Symbol r ->
                      if r = repo then Some v else None
                  | _ -> None)
                kvs
            with
            | Some v -> List.filter_map Wire.as_int (Wire.elems v)
            | None -> [])
        | _ -> []
      with _ -> [])
  | None -> []

let page_set_tags =
  [ "page-membership"; "page-lookup"; "route-page"; "journals"
  ; "recycle-roots"; "class-tree" ]

let page_set_hits affected =
  affected = [] || List.exists (function
    | Wire.Array [ Wire.Keyword "page-lookup"; Wire.Uuid _ ] -> false
    | key -> Option.exists (fun tag -> List.mem tag page_set_tags) (Subs_state.key_tag key)) affected

let page_ref_target ev = click_target "a.page-ref, a.tag" ev

let page_ref_destination el =
  (* UUID refs carry data-uuid since their resolved titles can change.
     Tag chips keep the UUID on the .block-tag wrapper. *)
  match el.Ui_services.attr "data-uuid" with
  | Some u when u <> "" -> Some u
  | _ ->
      match
        Option.bind (el.Ui_services.closest ".block-tag[data-tag-uuid]")
          (fun chip -> chip.Ui_services.attr "data-tag-uuid")
      with
      | Some u when u <> "" -> Some u
      | _ -> el.Ui_services.attr "data-ref"

let open_ref_in_tab ref_ =
  Page_ops.cancel_title_navigation ();
  Option.iter (fun lst -> Layout_state.open_in_new_workspace lst (Layout_model.Page ref_))
    !Layout_state.st_ref

let tab_modifier ~ctrl ~meta =
  Option.is_some !Layout_state.st_ref && (if Ui_services.env_is_mac () then meta else ctrl)
