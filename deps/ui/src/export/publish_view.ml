(* Single-page publishing follows frontend/handler/publish.cljs. *)

open Promise_ext
open Lui_elements

module W = Wire
type pst = {
  page_uuid : string option;
  page_db_id : int option;
  password : string;
  visible : bool;
  publishing : bool;
  committed : bool;
      (* the page POST is on the wire — the publish can no longer be
         cancelled, only observed through its reported outcome *)
  password_error : bool;
  instance : unit ref;
}

include State_cell.Make (struct
  type t = pst
  let name = "publish"
end)

let st ctx =
  get_or_init ctx.Lui_ui.ui_scheduler
    { page_uuid = None
    ; page_db_id = None
    ; password = ""
    ; visible = false
    ; publishing = false
    ; committed = false
    ; password_error = false
    ; instance = ref () }

let pending : (string * int option) option ref = ref None

let open_dialog uuid db_id =
  if not (Ui_services.env_publishing () || Dialogs_state.is_open "publish-page") then begin
    pending := Some (uuid, db_id);
    Dialogs_state.open_ "publish-page"
  end

let api_base () =
  match Settings_url_view.get_url "publish-server-url" with
  | None -> Some Settings_url_view.default_publish_base
  | Some url when Settings_url_view.valid_publish_url url ->
      Some (Str_util.strip_trailing_slashes url)
  | Some _ -> None

let json_header fields =
  let json_value = function
    | W.String s | W.Keyword s -> Js.Json.string s
    | W.Int i -> Js.Json.number (float_of_int i)
    | W.Int64 i -> Js.Json.number (Int64.to_float i)
    | W.Nil -> Js.Json.null
    | _ -> invalid_arg "Unsupported publish metadata value"
  in
  let json = fields |> List.map (fun (k, v) -> k, json_value v)
    |> Js.Dict.fromList |> Js.Json.object_ |> Js.Json.stringify in
  (* Fetch header values cannot carry arbitrary Unicode. JSON escapes keep
     the same metadata value on both transports. *)
  let escaped = Buffer.create (String.length json) in
  let add_unit u =
    if u < 0x7f then Buffer.add_char escaped (Char.chr u)
    else Printf.bprintf escaped "\\u%04x" u
  in
  (match Sys.backend_type with
   | Other "Melange" -> String.iter (fun c -> add_unit (Char.code c)) json
   | _ ->
       let rec add offset =
         if offset < String.length json then begin
           let decoded = String.get_utf_8_uchar json offset in
           let u = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
           if u <= 0xffff then add_unit u
           else begin
             let u = u - 0x10000 in
             add_unit (0xd800 + (u lsr 10));
             add_unit (0xdc00 + (u land 0x3ff))
           end;
           add (offset + Uchar.utf_decode_length decoded)
         end
       in
       add 0);
  Buffer.contents escaped

let session_token () =
  match Ui_services.storage_get "id-token" with
  | Some token when token <> "" -> Some token
  | _ -> None

let authorization token =
  match token with Some token -> ["authorization", "Bearer " ^ token] | None -> []

let post ~token ~url ~content_type ~meta_header ~meta body =
  let headers = ("content-type", content_type) :: (meta_header, json_header meta)
      :: authorization token in
  let init = Fetch.RequestInit.make ~method_:Post ~redirect:Fetch.Error ~body
      ~headers:(Fetch.HeadersInit.makeWithArray (Array.of_list headers)) () in
  Fetch.fetchWithInit url init

let required field = function
  | Some value -> value
  | None -> failwith ("Missing publish " ^ field)

let metadata_string = function Some s -> W.String s | None -> W.Nil

let uuid_string id =
  List.map String.length (String.split_on_char '-' id) = [8; 4; 4; 4; 12]
  && String.for_all (function
    | 'a' .. 'f' | 'A' .. 'F' | '0' .. '9' | '-' -> true
    | _ -> false) id

let asset_content_type ext =
  match String.lowercase_ascii ext with
  | "png" -> "image/png"
  | "jpg" | "jpeg" -> "image/jpeg"
  | "gif" -> "image/gif"
  | "webp" -> "image/webp"
  | "svg" -> "image/svg+xml"
  | "bmp" -> "image/bmp"
  | "avif" -> "image/avif"
  | "jxl" -> "image/jxl"
  | "mp4" -> "video/mp4"
  | "webm" -> "video/webm"
  | "mov" -> "video/quicktime"
  | "mp3" -> "audio/mpeg"
  | "wav" -> "audio/wav"
  | "ogg" -> "audio/ogg"
  | "pdf" -> "application/pdf"
  | _ -> "application/octet-stream"

let asset_fields payload =
  let entities = Hashtbl.create 16 in
  let add datom =
    match W.elems datom with
    | [eid; W.Keyword attr; value; _; W.Bool true]
      when List.mem attr
        [ "block/uuid"; "block/title"; "logseq.property.asset/type"
        ; "logseq.property.asset/external-url"; "logseq.property.asset/checksum"
        ; "logseq.property.asset/size" ] ->
        let fields = Option.value ~default:[] (Hashtbl.find_opt entities eid) in
        Hashtbl.replace entities eid ((W.kw attr, value) :: fields)
    | _ -> ()
  in
  Option.iter (fun datoms -> List.iter add (W.elems datoms)) (W.get payload "datoms");
  Hashtbl.to_seq_values entities |> Seq.filter_map (fun fields ->
      let asset = W.Map fields in
      match W.map_get_uuid asset "block/uuid", W.map_get_string asset "logseq.property.asset/type",
            W.get asset "logseq.property.asset/external-url" with
      | Some uuid, Some ext, (None | Some (W.Nil | W.Bool false))
        when uuid_string uuid && String.trim ext <> ""
          && not (String.exists (function '/' | '\\' | '\000' -> true | _ -> false) ext) ->
          Some (uuid, ext, asset)
      | _ -> None)

let upload_asset ~base ~token ~content_type ~meta body =
  let* resp = post ~token ~url:(base ^ "/assets") ~content_type
      ~meta_header:"x-asset-meta" ~meta body in
  let ok = Fetch.Response.ok resp in
  if not ok then Ui_services.log_error_message "Publish asset upload failed";
  Js.Promise.resolve ok

let upload_page_assets ~repo ~base ~token ~graph_uuid ?(is_cancelled = fun () -> false) payload =
  let upload (uuid, ext, asset) =
    let field attr = Option.value ~default:W.Nil (W.get asset attr) in
    let content_type = asset_content_type ext in
    let send id meta data =
      if is_cancelled () then Js.Promise.resolve false
      else
        upload_asset ~base ~token ~content_type
          ~meta:([ "graph", W.String graph_uuid; "asset_uuid", W.String id
                 ; "asset_type", W.String ext; "title", field "block/title" ] @ meta)
          (Asset_store.upload_body data)
    in
    (let* data = Asset_store.read_asset ~repo ~name:(uuid ^ "." ^ ext) in
     let* variants =
       match String.lowercase_ascii ext with
       | "png" | "jpg" | "jpeg" | "webp" -> Asset_store.publish_image_variants ~mime:content_type data
       | _ -> Js.Promise.resolve []
     in
     let send_original () =
       send uuid [ "checksum", field "logseq.property.asset/checksum"
                 ; "size", field "logseq.property.asset/size" ] data
     in
     match List.rev variants with
     | [] ->
         let* _ = send_original () in
         Js.Promise.resolve []
     | (_, base_width, largest) :: _ ->
         let send_encoded id data =
           (let* checksum = Asset_store.sha256_hex data in
            send id [ "checksum", W.String checksum
                   ; "size", W.Int (Js.Typed_array.Uint8Array.length data)
                   ; "content_type", W.String content_type ] data)
           |> Js.Promise.catch (fun _ ->
                Ui_services.log_error_message "Publish asset upload failed";
                Js.Promise.resolve false)
         in
         let send_variant (size, width, data) =
           let* ok = send_encoded (uuid ^ "@" ^ string_of_int size) data in
           Js.Promise.resolve (if ok then Some (W.Int size, W.Int width) else None)
         in
         let base_upload = send_encoded uuid largest in
         let* results = Js.Promise.all (Array.of_list (List.map send_variant variants)) in
         let confirmed = List.filter_map Fun.id (Array.to_list results) in
         let* base_ok = base_upload in
         if base_ok then Js.Promise.resolve ((W.String "base", W.Int base_width) :: confirmed)
         else
           let* _ = send_original () |> Js.Promise.catch (fun _ ->
               Ui_services.log_error_message "Publish asset upload failed";
               Js.Promise.resolve false) in
           Js.Promise.resolve confirmed)
    |> Js.Promise.catch (fun _ ->
         Ui_services.log_error_message "Could not read or upload a page asset";
         Js.Promise.resolve [])
  in
  (* Read and upload one original at a time to bound memory use. *)
  let* images = Seq.fold_left (fun ready ((uuid, _, _) as asset) ->
      let* images = ready in
      if is_cancelled () then Js.Promise.resolve images
      else
        let* variants = upload asset in
        Js.Promise.resolve (match variants with
          | [] -> images
          | _ -> (W.String uuid, W.Map variants) :: images))
    (Js.Promise.resolve []) (asset_fields payload) in
  Js.Promise.resolve (W.Map images)

let upload_custom_assets ~repo ~base ~token ~graph_uuid ~is_cancelled =
  let upload (ext, content_type, key) =
    let name = "publish." ^ ext in
    let* result = Runtime.invoke2 "thread-api/get-file-content"
        (W.String repo) (W.String ("logseq/" ^ name)) in
    match W.as_string result with
    | Some content when Str_util.trim content <> "" ->
        let* checksum = Asset_store.sha256_hex (Asset_store.utf8_bytes content) in
        let meta = [ "graph", W.String graph_uuid; "asset_uuid", W.String "publish"
                   ; "asset_type", W.String ext; "content_type", W.String content_type
                   ; "checksum", W.String checksum; "title", W.String name ] in
        if is_cancelled () then Js.Promise.resolve None
        else
          let* ok = upload_asset ~base ~token ~content_type ~meta (Fetch.BodyInit.make content) in
          Js.Promise.resolve (if ok then Some (key, W.String checksum) else None)
    | _ -> Js.Promise.resolve None
  in
  let* results = Js.Promise.all (Array.map upload
      [| "css", "text/css; charset=utf-8", "custom_publish_css_hash"
       ; "js", "text/javascript; charset=utf-8", "custom_publish_js_hash" |]) in
  Js.Promise.resolve (List.filter_map Fun.id (Array.to_list results))

let post_payload ~base ~token ~owner_sub ~owner_username ~password
    ~graph_uuid ~page_uuid ~custom_assets payload =
  let password = Str_util.trim password in
  let payload = if password = "" then payload
    else (W.kw "page-password", W.String password) :: payload in
  let body = Transit.to_string (W.Map payload) in
  let custom_asset_digest =
    custom_assets
    |> List.filter_map (fun (key, value) ->
         match W.as_string value with
         | Some digest -> Some (key ^ ":" ^ digest)
         | None -> None)
    |> String.concat "\n"
  in
  (* Custom publish assets change the rendered page even when the page datoms
     are unchanged. Include their successful upload digests in the content
     hash so republishing invalidates the immutable publish object and ETag. *)
  let content_hash_input =
    if custom_asset_digest = "" then body
    else body ^ "\nlogseq/custom-publish-assets\n" ^ custom_asset_digest
  in
  let* content_hash = Asset_store.sha256_hex (Asset_store.utf8_bytes content_hash_input) in
  let page = W.Map payload in
  let meta =
    [ "graph", W.String graph_uuid
    ; "page_uuid", W.String page_uuid
    ; "block_count", required "block count" (W.get page "block-count")
    ; "schema_version", required "schema version" (W.get page "schema-version")
    ; "format", W.kw "transit"
    ; "compression", W.kw "none"
    ; "content_hash", W.String content_hash
    ; "content_length", W.Int (Asset_store.utf16_length body)
    ; "owner_sub", metadata_string owner_sub
    ; "owner_username", metadata_string owner_username
    ; "created_at", W.Int64 (Int64.of_float (Ui_services.time_now ())) ]
    @ custom_assets
  in
  let body_meta = W.Map (List.map (fun (k, v) -> W.kw k, v) meta) in
  let body = Fetch.BodyInit.make (Transit.to_string (W.Map (payload @ [W.kw "meta", body_meta]))) in
  let* resp = post ~token ~url:(base ^ "/pages") ~content_type:"application/transit+json"
      ~meta_header:"x-publish-meta" ~meta body in
  if Fetch.Response.status resp = 400 then
    let* code =
      (let* response = Fetch.Response.json resp in
       Js.Promise.resolve (Option.bind (Js.Json.decodeObject response) (fun obj ->
           Option.bind (Js.Dict.get obj "code") Js.Json.decodeString)))
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve None)
    in
    if code = Some "password-too-long" then Js.Promise.resolve (Error `Password_too_long)
    else Js.Promise.reject (Failure "Page publish request failed")
  else if not (Fetch.Response.ok resp) then Js.Promise.reject (Failure "Page publish request failed")
  else
    let* response = Fetch.Response.json resp in
    let short_url = Option.bind (Js.Json.decodeObject response) (fun obj ->
        Option.bind (Js.Dict.get obj "short_url") Js.Json.decodeString) in
    let url = match short_url with
      | Some path when String.starts_with ~prefix:"/" path -> base ^ path
      | _ -> base ^ "/page/" ^ graph_uuid ^ "/" ^ page_uuid
    in
    Js.Promise.resolve (Ok url)

let published_url_ident = "logseq.property.publish/published-url"

let unpublish_endpoint ~base ~graph_uuid ~local_graph_uuid ~page_uuid url =
  let suffix = String.to_seq url |> Seq.take_while (fun c -> c <> '?' && c <> '#') in
  let unqualified = String.of_seq suffix in
  let path_for_base base =
    if String.starts_with ~prefix:(base ^ "/") unqualified then
      Some (String.sub unqualified (String.length base) (String.length unqualified - String.length base))
    else None
  in
  let path =
    match path_for_base base with
    | Some _ as path -> path
    | None when String.starts_with ~prefix:"http://" unqualified
             && String.starts_with ~prefix:"https://" base ->
        (* An older share link may predate the server's HTTPS upgrade. *)
        path_for_base ("http://" ^ String.sub base 8 (String.length base - 8))
    | None when String.starts_with ~prefix:"/" unqualified
             && not (String.starts_with ~prefix:"//" unqualified) ->
      let origin_start = match Str_util.index_of base "://" with
        | Some offset -> offset + 3
        | None -> 0 in
      let base_path = match String.index_from_opt base origin_start '/' with
        | None -> ""
        | Some offset -> String.sub base offset (String.length base - offset) in
      if String.starts_with ~prefix:(base_path ^ "/") unqualified then
        Some (String.sub unqualified (String.length base_path)
          (String.length unqualified - String.length base_path))
      else None
    | None -> None
  in
  let short_id id =
    id <> "" && String.for_all (function
      | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> true
      | _ -> false) id in
  if not (uuid_string graph_uuid && uuid_string page_uuid) then None
  else
    let target graph = Some (base ^ "/pages/" ^ graph ^ "/" ^ page_uuid) in
    let same_uuid a b = String.lowercase_ascii a = String.lowercase_ascii b in
    match Option.map (String.split_on_char '/') path with
    (* The displayed URL is a graph property. Scope DELETE to the selected
       page's identity even when the display property contains a short link. *)
    | Some [""; ("p" | "s"); id] when short_id id -> target graph_uuid
    | Some [""; route; graph; page]
      when List.mem (String.lowercase_ascii route) ["page"; "pages"]
        && same_uuid page page_uuid ->
        if same_uuid graph graph_uuid then target graph_uuid
        else (match local_graph_uuid with
          | Some local when uuid_string local && same_uuid graph local -> target local
          | _ -> None)
    | _ -> None

let graph_uuid_for_repo repo =
  let* id = Runtime.invoke1 "thread-api/get-graph-uuid" (W.String repo) in
  Js.Promise.resolve (required "graph UUID" (W.as_uuid id))

let unpublish ~page_uuid url =
  let show_error () = Toast.error (I18n.t "publish/unpublish-error") in
  if page_uuid = "" then Toast.error (I18n.t "publish/unpublish-missing-page-id")
  else
    match (Runtime.model ()).Model.repo, api_base () with
    | Some repo, Some base ->
        let token = session_token () in
        ignore ((let* () = Js.Promise.resolve () in
          let* graph_uuid = graph_uuid_for_repo repo in
          let* local_id = Runtime.invoke2 "thread-api/get-key-value"
              (W.String repo) (W.kw "logseq.kv/local-graph-uuid") in
          let endpoint = required "unpublish endpoint"
              (unpublish_endpoint ~base ~graph_uuid ~local_graph_uuid:(W.as_uuid local_id) ~page_uuid url) in
          let init = Fetch.RequestInit.make ~method_:Delete ~redirect:Fetch.Error
              ~headers:(Fetch.HeadersInit.makeWithArray (Array.of_list (authorization token))) () in
          let* response = Fetch.fetchWithInit endpoint init in
          if not (Fetch.Response.ok response) then Js.Promise.reject (Failure "Unpublish request failed")
          else
            let* response = Fetch.Response.json response in
            let ok = Option.bind (Js.Json.decodeObject response) (fun obj ->
                Option.bind (Js.Dict.get obj "ok") Js.Json.decodeBoolean) in
            if ok <> Some true || Runtime.repo () <> repo then
              Js.Promise.reject (Failure "Unpublish did not complete")
            else
              let* _ = Sdk_util.apply_op_for_repo ~origin:Maintenance repo "remove-block-property"
                  [W.Uuid page_uuid; W.kw published_url_ident] in
              Toast.show ~kind:"success" ~duration:0 (I18n.t "publish/unpublished");
              Js.Promise.resolve ())
          |> Js.Promise.catch (fun _ -> show_error (); Js.Promise.resolve ()))
    | _, None -> Toast.error (I18n.t "publish/server-url-invalid-error")
    | None, Some _ -> show_error ()

let publish ~base ~repo ~page_db_id ~page_uuid:expected_uuid ~password
    ~is_cancelled ~on_commit =
  let token = session_token () in
  let owner_sub = Rtc_flows.user_uuid () in
  let owner_username = Rtc_flows.username () in
  let* () = Js.Promise.resolve () in
  let* payload =
    Runtime.invoke2 "thread-api/build-publish-page-payload"
      (W.String repo) (W.Int page_db_id)
  in
  match payload with
  | W.Map fields ->
      let page_uuid = required "page UUID" (W.map_get_uuid payload "page-uuid") in
      if page_uuid <> expected_uuid then failwith "Publish page identity changed";
      let* graph_uuid =
        match W.map_get_uuid payload "graph-uuid" with
        | Some id -> Js.Promise.resolve id
        | None -> graph_uuid_for_repo repo
      in
      if is_cancelled () then Js.Promise.resolve (Error `Cancelled)
      else begin
        let* image_variants = upload_page_assets ~repo ~base ~token ~graph_uuid
            ~is_cancelled payload in
        let* custom_assets =
          if is_cancelled () then Js.Promise.resolve []
          else upload_custom_assets ~repo ~base ~token ~graph_uuid ~is_cancelled in
        if is_cancelled () then Js.Promise.resolve (Error `Cancelled)
        else begin
          (* From here the publish is committed: the footer switches to
             Close and the outcome is reported by toast. *)
          on_commit ();
          let page_fields = (W.kw "image-variants", image_variants) :: fields in
          let* result = post_payload ~base ~token ~owner_sub ~owner_username ~password
              ~graph_uuid ~page_uuid ~custom_assets page_fields in
          (match result with
           | Error _ as error -> Js.Promise.resolve error
           | Ok url ->
               let* _ = Sdk_util.apply_op_for_repo ~origin:Maintenance repo "set-block-property"
                   [W.Uuid page_uuid; W.kw published_url_ident; W.String url] in
               Toast.link ~label:(I18n.t1 "publish/published-to" url) url;
               Js.Promise.resolve (Ok ()))
        end
      end
  | _ -> Js.Promise.reject (Failure "Missing publish payload")

let submit ctx =
  let state = st ctx in
  let cur = Runtime.signal_get state in
  if not cur.publishing then begin
    Signal.update state (fun s ->
        { s with publishing = true; committed = false });
    Runtime.flush ();
    let same_dialog () =
      Dialogs_state.is_open "publish-page"
      && (Runtime.signal_get state).instance == cur.instance in
    let submitted = ref false in
    let finish ~password_error =
      if (Runtime.signal_get state).instance == cur.instance then begin
        Signal.update state (fun s ->
            { s with publishing = false; password_error
            ; password = if password_error then s.password else "" });
        if not password_error then Dialogs_state.close_named "publish-page"
      end;
      Js.Promise.resolve ()
    in
    let request =
      match (Runtime.model ()).Model.repo, cur.page_db_id, cur.page_uuid, api_base () with
      | Some repo, Some page_db_id, Some page_uuid, Some base ->
          publish ~base ~repo ~page_db_id ~page_uuid ~password:cur.password
            ~is_cancelled:(fun () -> not (same_dialog ()))
            ~on_commit:(fun () ->
              submitted := true;
              Signal.update state (fun s -> { s with committed = true });
              Runtime.flush ())
      | _, _, _, None ->
          Toast.error (I18n.t "publish/server-url-invalid-error");
          Js.Promise.resolve (Ok ())
      | _ ->
          Toast.error (I18n.t "publish/invalid-page-error");
          Js.Promise.resolve (Ok ())
    in
    ignore ((let* result = request in
        (match result with
         | Error `Cancelled -> finish ~password_error:false
         | Error `Password_too_long
           when not (same_dialog ()) ->
             (* The dialog is gone — the inline error has nowhere to
                render, so report the outcome instead. *)
             Toast.error (I18n.t "publish/password-too-long-error");
             finish ~password_error:false
         | result -> finish ~password_error:(Result.is_error result)))
      |> Js.Promise.catch (fun _ ->
          (if !submitted || same_dialog () then Toast.error (I18n.t "publish/publish-error"));
          finish ~password_error:false))
  end

(* Cancel before the commit request aborts the in-flight publish; after
   the commit the same press would be a lie, so the footer swaps to
   Close and the outcome arrives by toast. *)
let footer_button ctx =
  let state = st ctx in
  let st_sig = Signal.value state in
  box ~key:"pub-cancel-slot"
    [ if_
        ~test:(reactive (fun (s : pst) -> s.publishing && s.committed) st_sig)
        (Ui_components.button ~key:"pub-close" ~variant:`ghost
           ~style_class:"ui__button as-ghost"
           ~text:(I18n.t "ui/close")
           ~on_press:(fun _ -> Dialogs_state.close_named "publish-page")
           [])
    ; if_
        ~test:(reactive
                 (fun (s : pst) -> not (s.publishing && s.committed))
                 st_sig)
        (Ui_components.button ~key:"pub-cancel" ~variant:`ghost
           ~style_class:"ui__button as-ghost"
           ~text:(I18n.t "ui/cancel")
           ~on_press:(fun _ ->
             Signal.update state (fun s ->
                 { s with password = "" });
             Dialogs_state.close_named "publish-page")
           []) ]

let password_error_id = "publish-password-error"

(* password input + trailing visibility toggle — the field kind itself
   swaps (secure_field <-> input), a structural branch, so if_ mounts the
   alternative; the eye icon is just a prop flip -> ~icon_signal *)
let toggle_pw ctx =
  let st_sig = (Signal.value (st ctx)) in
  let has_password =
    Signal.map (fun (s : pst) -> Str_util.trim s.password <> "") st_sig in
  let pw_input ~key ~visible =
    let value_sig = Signal.map (fun (s : pst) -> s.password) st_sig in
    let on_input password =
      Signal.update (st ctx) (fun s -> { s with password; password_error = false })
    in
    let placeholder = I18n.t "publish/password-optional-placeholder" in
    if visible then
      Ui_components.input ~key ~grow:1. ~height:29 ~style_class:"ui__input" ~placeholder
        ~data_attrs:["aria-describedby", password_error_id]
        ~read_only:(reactive (fun (s : pst) -> s.publishing) st_sig)
        ~text_signal:value_sig ~on_input
        ~on_submit:(fun _ -> submit ctx) []
    else
      Ui_components.secure_field ~key ~grow:1. ~height:29 ~style_class:"ui__input" ~placeholder
        ~data_attrs:["aria-describedby", password_error_id]
        ~read_only:(reactive (fun (s : pst) -> s.publishing) st_sig)
        ~text_signal:value_sig ~on_input
        ~on_submit:(fun _ -> submit ctx)
        []
  in
  (* Keep the control mounted while typing. The disabled opacity takes
     precedence over the base opacity, so hide the blank state there. *)
  row ~key:"pub-pw-wrap" ~cross:`center ~gap:8
    ~style_class:"ls-toggle-password-input"
    [ reactive ~equal:Bool.equal
        (fun visible -> pw_input ~key:"pub-pw" ~visible)
        (Signal.map (fun (s : pst) -> s.visible) st_sig)
    ; Ui_components.with_props [ Ui_components.Prop.disabled_opacity 0. ]
        (Ui_parts.prop_signal Lui_protocol.AccessibilityLabel
           (Signal.map (fun (s : pst) -> s.visible) st_sig)
           (fun v ->
             I18n.t
               (if v then "publish/hide-password" else "publish/show-password"))
           (Ui_components.icon_button ~key:"pub-eye" ~variant:`ghost ~size:`sm
              ~label:(I18n.t "publish/show-password")
              ~style_class:"ui__button as-ghost"
              ~disabled:(reactive not has_password)
              ~icon:(reactive
                   (fun (s : pst) ->
                     if s.visible then `app "eye-off" else `app "eye")
                   st_sig)
              ~on_press:(fun _ ->
                Signal.update (st ctx) (fun x ->
                    { x with visible = not x.visible }))
              [])) ]

let body (_ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
    let st = st ctx in
    let uuid, db_id =
      match !pending with
      | Some (u, d) -> (Some u, d)
      | None -> (None, None)
    in
    pending := None;
    Signal.update st (fun _ ->
        { page_uuid = uuid
        ; page_db_id = db_id
        ; password = ""
        ; visible = false
        ; publishing = false
        ; committed = false
        ; password_error = false
        ; instance = ref () });
    (* cljs <form onsubmit> -> column; Enter submits through the
       field's ~on_submit *)
    (column ~key:"publish" ~gap:16 ~padding:8
      [ text ~key:"pub-t" ~value:(I18n.t "publish/dialog-title") []
      ; text ~key:"pub-d" ~value:(I18n.t "publish/dialog-desc") []
      ; column
          [ toggle_pw ctx
          ; box ~accessibility_identifier:password_error_id ~data_attrs:["role", "alert"]
              [ if_ ~test:(reactive (fun (s : pst) -> s.password_error) (Signal.value st))
                  (text ~key:"pub-pw-error" ~font_size:"0.875rem" ~margin_top:8
                     ~value:(I18n.t "publish/password-too-long-error") []) ] ]
      ; row ~key:"pub-btns" ~main:`end_ ~gap:8
          [ footer_button ctx
          ; Ui_components.button ~key:"pub-submit" ~variant:`primary
              ~style_class:"ui__button as-solid" ~autofocus:true
              ~disabled:(reactive
                   (fun (s : pst) -> s.publishing)
                   (Signal.value st))
              ~on_press:(fun _ -> submit ctx)
              ~text:(reactive
                   (fun (s : pst) ->
                     if s.publishing then I18n.t "publish/publishing"
                     else I18n.t "publish/action")
                   (Signal.value st))
              [] ] ]))
