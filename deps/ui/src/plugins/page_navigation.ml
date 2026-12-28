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
