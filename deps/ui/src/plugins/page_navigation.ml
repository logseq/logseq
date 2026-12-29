open Promise_ext

(* Ref value for get-page-route-info / get-page-blocks-tree: a bare uuid
   or page-name string. The [:block/uuid u] lookup-ref ARRAY that
   Router.page_ref builds decodes to a Vector that the endpoints'
   Ldb.get_page does not match (returns nil) — TODO(shared): fix
   Router.page_ref / Ldb.get_page so #/page/<uuid> hash routes work. *)
let route_ref s =
  if Wire.is_uuid_string s then Wire.Uuid s else Wire.String s

let push_page_route target =
  let target =
    if Wire.is_uuid_string target then target
    else Ui_services.uri_encode_component target
  in
  Runtime.mark_nav ();
  Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ target));
  Ui_services.dom_dispatch "ls:navigate"

(* cljs redirect-to-page!: route-info first — hidden and
   private-built-in pages warn instead of navigating, and alias pages
   redirect to their source page *)
let navigate_to_page ?open_known target =
  let go ?info target =
    match open_known with
    | Some open_page -> open_page target info
    | None -> push_page_route target in
  ignore
    ((let* opened = match open_known with
      | Some _ -> Js.Promise.resolve false
      | None -> Page_ops.try_open_pdf_annotation target in
      if opened then Js.Promise.resolve ()
      else
        let* info =
          Runtime.invoke2 "thread-api/get-page-route-info"
            (Wire.String (Runtime.repo ())) (route_ref target)
        in
        let flag k =
          Option.value
            (Option.bind (Wire.get info k) Wire.as_bool)
            ~default:false
        in
        let blocked =
          (* cljs gates this on (not config/dev?) — our bundle is
             the dev build — and exempts the Recycle page *)
          (not (Ui_services.env_dev_build ()))
          && Wire.map_get_string info "block/title" <> Some "Recycle"
          && ((flag "hidden?" && not (flag "property?"))
              || (flag "built-in?" && flag "private-built-in?"))
        in
        if blocked then Toast.warning (I18n.t "nav/cannot-go-to-internal-page")
        else
          (match Wire.map_get_uuid info "alias-source-uuid" with
           | Some src -> go src
           | None -> go ~info target);
        Js.Promise.resolve ())
     |> Js.Promise.catch (fun _ ->
            (* cljs treats a nil route-info as navigable *)
            go target;
            Js.Promise.resolve ()))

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
  affected = [] || List.exists (fun key ->
    Option.exists (fun tag -> List.mem tag page_set_tags) (Subs_state.key_tag key)) affected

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
