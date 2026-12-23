(* Native annotation persistence and ref-block lifecycle. Area images
   arrive as host-rendered bytes and live under the graph's assets dir. *)

open Promise_ext
module W = Wire

let t = Lui_elements.spacer ~key:"pdf-assets" []

let repo () = Runtime.repo ()

let current_asset_state : Model.pdf_asset option Signal.state option ref = ref None

let current_asset_signal context =
  match !current_asset_state with
  | Some state -> Signal.value state
  | None ->
      let state = Signal.state context.Lui_ui.ui_scheduler !Pdf_state.current in
      current_asset_state := Some state;
      Signal.value state

let publish_current_asset asset =
  match !current_asset_state with
  | Some state -> Runtime.signal_set state asset
  | None -> ()

let q query inputs =
  Runtime.invoke2 "thread-api/q" (W.String (repo ()))
    (W.Array ([ W.String query ] @ inputs))

(* cljs inflate_asset — the pdf_asset record the viewer opens on *)
let inflate ~uuid ~db_id ~external_url ~path : Model.pdf_asset =
  let n = String.length path in
  { Model.pdf_key = path
  ; pdf_block_uuid = uuid
  ; pdf_block_db_id = db_id
  ; pdf_block_external_url = external_url
  ; pdf_identity =
      (if n > 15 then String.sub path (n - 15) 15 else path)
  ; pdf_filename = Filename.basename path
  ; pdf_url = path
  ; pdf_original_path = path
  }

let windows_drive_file_path path =
  String.length path >= 4
  && path.[0] = '/'
  &&
  (let c = path.[1] in
   ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'))
   && path.[2] = ':' && path.[3] = '/')

let show_pdf ?external_url path =
  Pdf_state.set_current
    (Some (inflate ~uuid:None ~db_id:None ~external_url ~path))

let inline_pdf_reference ~windows src =
  let uri =
    (* Windows also writes a drive directly after the two scheme slashes. *)
    if windows && String.length src > 7
       && String.lowercase_ascii (String.sub src 0 7) = "file://"
       && windows_drive_file_path (String.sub src 6 (String.length src - 6))
    then Uri.of_string ("file:///" ^ String.sub src 7 (String.length src - 7))
    else Uri.of_string src
  in
  let path = Uri.path uri in
  match Uri.scheme uri, Uri.host uri with
  | Some "file", (None | Some "" | Some "localhost")
    when Uri.userinfo uri = None && Uri.port uri = None
         && (if windows then windows_drive_file_path path
             else String.starts_with ~prefix:"/" path) ->
      `Local_file uri
  | None, None -> `Graph_asset path
  | _ -> `Unsupported

let local_link_path uri =
  let path = Platform_native.file_uri_path uri in
  if String.contains path '\000' then None else Some path

let external_pdf_path source =
  (* Electron can store its assets-protocol wrapper around the file URL. *)
  let prefix = "/logseq__file/" in
  let uri = Uri.of_string source in
  let path = Uri.path uri in
  let source =
    if Uri.scheme uri = Some "assets" && Uri.host uri = Some "localhost"
       && String.starts_with ~prefix path
    then Uri.pct_decode (String.sub path (String.length prefix)
                           (String.length path - String.length prefix))
    else source
  in
  match inline_pdf_reference ~windows:Sys.win32 source with
  | `Local_file uri -> local_link_path uri
  | _ ->
      if Filename.is_relative source || String.contains source '\000'
      then None else Some source

let show_external_pdf path =
  show_pdf ~external_url:(Platform_native.resource_url path) path

(* Zotero's path builder can percent-encode the leading backslashes of a
   Windows share inside the file URL. Keep those explicit opens view-only. *)
let windows_zotero_share_path source =
  let prefix = "file://" in
  if not (String.starts_with ~prefix source) then None
  else
    let offset = String.length prefix in
    let path = Uri.pct_decode (String.sub source offset (String.length source - offset)) in
    let path = String.map (function '/' -> '\\' | c -> c) path in
    match String.split_on_char '\\' path with
    | "" :: "" :: server :: share :: _ :: _
      when server <> "" && server <> "." && server <> "?" && share <> ""
           && not (String.contains path '\000') ->
        Some path
    | _ -> None

let open_pdf_path source =
  match external_pdf_path source with
  | Some path -> show_external_pdf path
  | None when Sys.win32 -> Option.iter show_pdf (windows_zotero_share_path source)
  | None -> ()

let asset_path ~repo ~uuid ~ext ~external_url =
  match Option.bind external_url external_pdf_path with
  | Some path -> path
  | None -> Asset_store.asset_path repo (uuid ^ "." ^ ext)

(* cljs open_pdf_file — an asset block's open affordance *)
let open_pdf_file ~uuid ~ext ~(b : Model.block) : unit =
  let external_url = b.Model.block_asset_url in
  let path = asset_path ~repo:(repo ()) ~uuid ~ext ~external_url in
  Pdf_state.set_current
    (Some (inflate ~uuid:b.block_uuid ~db_id:b.block_db_id ~external_url ~path))

let open_inline_pdf ~src =
  match inline_pdf_reference ~windows:Sys.win32 src with
  | `Local_file uri ->
      Option.iter show_external_pdf (local_link_path uri)
  | `Graph_asset path ->
      let name =
        match Str_util.index_of path "/assets/" with
        | Some i -> String.sub path (i + 8) (String.length path - i - 8)
        | None when String.starts_with ~prefix:"assets/" path ->
            String.sub path 7 (String.length path - 7)
        | None -> path
      in
      let name = Uri.pct_decode name in
      let path =
        try Some (Asset_store.asset_path (repo ()) name)
        with Invalid_argument _ -> None
      in
      Option.iter show_pdf path
  | `Unsupported -> ()

let request_popout ~uuid ?dbid ?page ?highlight ?external_url ?path () =
  let module J = Js.Json in
  let hash = Platform.location_hash () in
  let hash = if String.starts_with ~prefix:"#/" hash then hash else "#/" in
  let hash = if Option.is_some (Str_util.index_of hash "graph-id=") then hash else Runtime.nav_hash hash in
  let optional name = function
    | Some value when value <> "" -> [name, J.string value]
    | _ -> [] in
  let number name = function
    | Some n when n > 0 -> [name, J.string (string_of_int n)]
    | _ -> [] in
  let fields =
    ["uuid", J.string uuid; "hash", J.string hash]
    @ number "dbid" dbid @ number "page" page @ optional "highlight" highlight
    @ optional "external_url" external_url @ optional "path" path in
  Platform.request_host "pdf-popout" (J.stringify (J.object_list fields))

let open_pdf_file_in_new_window ~uuid ~ext:_ ~(b : Model.block) =
  request_popout ~uuid ?dbid:b.block_db_id ?external_url:b.block_asset_url ()

(* ---------- hl <-> wire ---------- *)

let sc_rect_wire (r : Model.hl_rect) : W.t =
  W.Map
    [ W.Keyword "x1", W.Float r.hl_x1
    ; W.Keyword "y1", W.Float r.hl_y1
    ; W.Keyword "x2", W.Float r.hl_x2
    ; W.Keyword "y2", W.Float r.hl_y2
    ; W.Keyword "width", W.Float r.hl_w
    ; W.Keyword "height", W.Float r.hl_h
    ]

(* cljs hl -> :logseq.property.pdf/hl-value map *)
let hl_to_wire (hl : Model.hl) : W.t =
  W.Map
    ([ W.Keyword "page", W.Int hl.hl_page
     ; W.Keyword "position",
       W.Map
         [ W.Keyword "bounding", sc_rect_wire hl.hl_bounding
         ; W.Keyword "rects",
           W.Array (List.map sc_rect_wire hl.hl_rects)
         ; W.Keyword "page", W.Int hl.hl_page
         ]
     ; W.Keyword "content",
       W.Map
         ([ W.Keyword "text", W.String hl.hl_text ]
          @
          match hl.hl_image with
          | Some i -> [ W.Keyword "image", W.Int64 i ]
          | None -> [])
     ; W.Keyword "properties",
       W.Map
         (match hl.hl_color with
          | Some c -> [ W.Keyword "color", W.Keyword c ]
          | None -> [])
     ]
    @
    match hl.hl_id with
    | Some id -> [ W.Keyword "id", W.Uuid id ]
    | None -> [])

let area_highlight (hl : Model.hl) = hl.hl_image <> None

(* ---------- worker access ---------- *)

type write_context =
  { model : Model.t
  ; repo : string
  ; history : W.t
  ; runtime_url : string
  ; current : unit -> bool
  ; journal_day : int
  ; journal_title : string
  }

let capture_write_context ?(current = fun () -> true) () =
  let model = Runtime.model () in
  match model.Model.repo with
  | None -> invalid_arg "PDF annotations require an open graph"
  | Some repo ->
      let asset = !Pdf_state.current in
      let history = Outliner_ops.current_history_opts (W.Map []) in
      let journal_day = Dates.today_journal_day () in
      let journal_title = Dates.today () in
      let* runtime =
        Daemon_client.ipc
          [ W.String "db-worker-runtime"; W.String repo; W.Map [] ]
      in
      (match W.map_get_string runtime "base-url" with
       | Some runtime_url when runtime_url <> "" ->
           Js.Promise.resolve
             { model; repo; history; runtime_url; journal_day; journal_title
             ; current = (fun () ->
                 Runtime.repo () = repo && !Pdf_state.current = asset
                 && current ()) }
       | _ -> Js.Promise.reject (Failure "PDF graph runtime has no endpoint"))

let invoke_for context name args =
  Daemon_client.post_invoke context.runtime_url ("thread-api/" ^ name)
    (W.String context.repo :: args)

let entity_for context ref_wire = invoke_for context "entity" [ ref_wire ]

let q_for context query inputs =
  invoke_for context "q" [ W.Array ([ W.String query ] @ inputs) ]


let apply_for context ?(opts = W.Map []) ops =
  let opts =
    match opts, context.history with
    | W.Map kvs, W.Map history -> W.Map (kvs @ history)
    | _ -> invalid_arg "PDF transaction options must be a map"
  in
  (* Accepted asset writes outlive their view; only UI refresh is guarded. *)
  let current () =
    context.current () && Outliner_ops.context_current context.model
  in
  let invoke3 name repo ops opts =
    Daemon_client.post_invoke context.runtime_url name [ repo; ops; opts ]
  in
  let* result =
    Outliner_ops.submit_result ~invoke3 ~current context.model opts ops
  in
  if current () then
    Outliner_ops.refresh_via_delta result
  else Js.Promise.resolve ()

let find_external_pdf ~context source =
  let* existing =
    q_for context
      "[:find ?uuid . :in $ ?url :where [?b :logseq.property.asset/external-url ?url] \
       [?b :logseq.property.asset/type \"pdf\"] [?b :block/uuid ?uuid]]"
      [ W.String source ]
  in
  match W.as_uuid existing, external_pdf_path source with
  | Some uuid, _ -> Js.Promise.resolve (Some uuid)
  | None, None -> Js.Promise.resolve None
  | None, Some path ->
      (* PDFs registered on desktop or imported from file graphs may use a
         different URL representation for the same local path. *)
      let* rows =
        q_for context
          "[:find ?url ?uuid :where [?b :logseq.property.asset/type \"pdf\"] \
           [?b :logseq.property.asset/external-url ?url] [?b :block/uuid ?uuid]]"
          []
      in
      Js.Promise.resolve
        (List.find_map
           (fun row ->
             match W.elems row with
             | [ W.String url; uuid ] when external_pdf_path url = Some path ->
                 W.as_uuid uuid
             | _ -> None)
           (W.elems rows))

let register_external_pdf ~context ~source ~title =
  let* existing = find_external_pdf ~context source in
  match existing with
  | Some uuid -> Js.Promise.resolve (Some uuid)
  | None ->
      let* asset_page =
        invoke_for context "pull"
          [ W.String "[:block/uuid]"; W.Keyword "logseq.class/Asset" ]
      in
      let page_uuid =
        match W.map_get_uuid asset_page "block/uuid" with
        | Some uuid -> uuid
        | None -> failwith "PDF asset class page is missing"
      in
      let* checksum = Asset_store.sha256_hex (Bytes.of_string source) in
      if not (context.current ()) then Js.Promise.resolve None
      else
        let uuid = Platform.random_uuid () in
        let block =
          W.Map
            [ W.String "block/uuid", W.Uuid uuid
            ; W.String "block/title", W.String title
            ; W.String "block/tags", W.Set [ W.Keyword "logseq.class/Asset" ]
            ; W.String "logseq.property.asset/type", W.String "pdf"
            ; W.String "logseq.property.asset/size", W.Int 0
            ; W.String "logseq.property.asset/checksum", W.String checksum
            ; W.String "logseq.property.asset/external-url", W.String source ]
        in
        let* () =
          apply_for context ~opts:(Outliner_ops.op_opts "insert-blocks")
            [ Outliner_ops.insert_blocks ~bottom:true [ block ] page_uuid
                ~sibling:false ]
        in
        Js.Promise.resolve (Some uuid)

let entity_of ref_wire =
  let* w = Properties_data.entity ref_wire in
  Js.Promise.resolve (Properties_data.untag w)

let entity_uuid (w : W.t) = W.map_get_uuid w "block/uuid"

let entity_dbid (w : W.t) = W.map_get_int w "db/id"

let entity_prop_dbid (w : W.t) k =
  match W.get w k with
  | Some m -> W.map_get_int m "db/id"
  | None -> None

(* cljs <highlight-color-id — closed values of hl-color, match by title *)
let highlight_color_id context color =
  let* ws =
    invoke_for context "get-property-closed-values"
      [ W.Keyword "logseq.property.pdf/hl-color" ]
  in
  Js.Promise.resolve
    (List.find_map
       (fun (w : W.t) ->
         match W.map_get_string w "block/title" with
         | Some t when t = color -> W.map_get_int w "db/id"
         | _ -> None)
       (W.elems ws))

(* cljs :logseq.property.asset/last-visit-page off the pdf block *)
let last_visit_page (asset : Model.pdf_asset) : int option Js.Promise.t =
  match asset.Model.pdf_block_db_id with
  | None -> Js.Promise.resolve None
  | Some id ->
      (let* w = entity_of (W.Int id) in
       Js.Promise.resolve
         (W.map_get_int w "logseq.property.asset/last-visit-page"))
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve None)

let highlight_of_annotation annotation =
  let color = Decode.prop_label annotation "logseq.property.pdf/hl-color" in
  Option.map
    (fun (hl : Model.hl) ->
      match color with
      | Some _ -> { hl with hl_color = color }
      | None -> hl)
    (Decode.hl_of_wire (W.get annotation "logseq.property.pdf/hl-value"))

(* cljs db-based-load-hls-data$ — annotation blocks point at the pdf
   asset via :logseq.property/asset. Prefer the graph color for highlights
   recolored before the two stored values were updated together.
   Returns (hls, last-visit-page, last-visit-scale) like cljs
   {highlights extra}. *)
let load_hls_data (asset : Model.pdf_asset)
    : (Model.hl list * int option * string) Js.Promise.t =
  let scale = Pdf_state.stored_scale ~repo:(repo ()) asset.pdf_block_uuid in
  match asset.Model.pdf_block_db_id with
  | None -> Js.Promise.resolve ([], None, scale)
  | Some ref_id ->
      let hls_p =
        (let* rows =
           q "[:find (pull ?e [:logseq.property.pdf/hl-value \
                     {:logseq.property.pdf/hl-color [:block/title]}]) \
              :in $ ?ref-id \
              :where [?e :logseq.property/asset ?ref-id]]"
             [ W.Int ref_id ]
         in
         (* the daemon wire preserves datascript result sets as
            W.Set — elems covers Array/List/Set *)
         let hls =
           List.filter_map
             (fun row -> List.find_map highlight_of_annotation (W.elems row))
             (W.elems rows)
         in
         Js.Promise.resolve hls)
        |> Js.Promise.catch (fun e ->
               Platform.console_error ("pdf hls load failed", e);
               Js.Promise.resolve [])
      in
      let* hls, page = Js.Promise.all2 (hls_p, last_visit_page asset) in
      Js.Promise.resolve (hls, page, scale)

(* cljs db-based-ensure-ref-block! — annotation ref block under the pdf
   asset block, created on demand when the hl is first referenced *)
let ensure_ref_block ?context
    (asset : Model.pdf_asset) (hl : Model.hl)
    : unit Js.Promise.t =
  let* context =
    match context with
    | Some context -> Js.Promise.resolve context
    | None -> capture_write_context ()
  in
  match hl.hl_id, asset.Model.pdf_block_uuid with
  | None, _ | _, None -> Js.Promise.resolve ()
  | Some id, Some block_uuid ->
      let* w = entity_for context (Properties_data.uuid_ref id) in
      (* An existing reference already contains the current persisted payload. *)
      (match W.map_get_uuid (Properties_data.untag w) "block/uuid" with
       | Some _ -> Js.Promise.resolve ()
       | None ->
           let image' = hl.hl_image <> None in
           let text =
             if image' then Dates.short_date_of_ts (Js.Date.now ())
             else hl.hl_text
           in
           let* color_kvs =
             match hl.hl_color with
             | Some c ->
                 let* i = highlight_color_id context c in
                 Js.Promise.resolve
                   (match i with
                    | Some cid ->
                        [ "logseq.property.pdf/hl-color", W.Int cid ]
                    | None -> [])
             | None -> Js.Promise.resolve []
           in
           (let kvs =
                          [ "block/uuid", W.Uuid id
                          ; "block/title", W.String text
                          ; "block/tags",
                            W.Set
                              [ W.Keyword "logseq.class/Pdf-annotation" ]
                          ; "logseq.property/ls-type",
                            W.Keyword "annotation"
                          ]
                          @ color_kvs
                          @ (match asset.pdf_block_db_id with
                             | Some bid ->
                                 [ "logseq.property/asset", W.Int bid ]
                             | None -> [])
                          @ [ "logseq.property.pdf/hl-page",
                              W.Int hl.hl_page
                            ; "logseq.property.pdf/hl-value",
                              hl_to_wire hl
                            ]
                          @
                          if image' then
                            [ "block/collapsed?", W.Bool true
                            ; "logseq.property.pdf/hl-type",
                              W.Keyword "area"
                            ]
                            @
                            (match hl.hl_image with
                             | Some i ->
                                 [ "logseq.property.pdf/hl-image",
                                   W.Int (Int64.to_int i)
                                 ]
                             | None -> [])
                          else []
                        in
                        let bm =
                          W.Map
                            (List.map (fun (k, v) -> (W.String k, v)) kvs)
                        in
                        apply_for context
                          ~opts:(Outliner_ops.op_opts "insert-blocks")
                          [ Outliner_ops.insert_blocks ~bottom:true
                              [ bm ] block_uuid ~sibling:false ]))
  |> Js.Promise.then_ (fun () ->
         match hl.hl_id, hl.hl_image with
         | Some id, Some image_id ->
             let* image = entity_for context (W.Int64 image_id) in
             (match entity_uuid image with
              | Some uuid ->
                  apply_for context
                    [ Outliner_ops.move_blocks [ uuid ] id ~sibling:false ]
              | None -> Js.Promise.resolve ())
         | _ -> Js.Promise.resolve ())

(* Persist the graph color and the viewer payload in one transaction. *)
let update_hl_block_for context (hl : Model.hl) =
  match hl.hl_id, hl.hl_color with
  | Some uuid, Some color ->
      let* id = highlight_color_id context color in
      (match id with
       | Some cid ->
           let* entity = entity_for context (Properties_data.uuid_ref uuid) in
           let annotation = Properties_data.untag entity in
           (match W.get annotation "logseq.property.pdf/hl-value" with
            | Some (W.Map fields as value) ->
                let stored_properties = W.get value "properties" in
                let color_value =
                  match Option.bind stored_properties (fun p -> W.get p "color") with
                  | Some (W.String _) -> W.String color
                  | _ -> W.Keyword color
                in
                let property_fields =
                  match stored_properties with
                  | Some (W.Map props) -> props
                  | _ -> []
                in
                let properties =
                  W.Map (Decode.map_assoc "color" color_value property_fields)
                in
                let payload =
                  W.Map (Decode.map_assoc "properties" properties fields)
                in
                apply_for context
                  [ Outliner_ops.set_block_property uuid
                      "logseq.property.pdf/hl-color" (W.Int cid)
                  ; Outliner_ops.set_block_property uuid
                      "logseq.property.pdf/hl-value" payload
                  ]
            | _ -> Js.Promise.resolve ())
       | None -> Js.Promise.resolve ())
  | _ -> Js.Promise.resolve ()

let update_hl_block (hl : Model.hl) =
  ignore
    (let* context = capture_write_context () in
     update_hl_block_for context hl)

(* cljs del-ref-block! *)
let del_ref_block (hl : Model.hl) =
  match hl.hl_id with
  | Some uuid ->
      Outliner_ops.apply_and_refresh
        [ Outliner_ops.delete_blocks [ uuid ] ]
  | None -> Js.Promise.resolve ()

(* cljs copy-hl-ref! — ensure the ref block exists, then copy [[uuid]].
   DB graphs treat Pdf-annotation entities as page refs; ((uuid)) stays
   raw text after paste, while [[uuid]] renders as a clickable ref. *)
let copy_hl_ref_for context asset (hl : Model.hl) =
  match hl.hl_id with
  | Some id ->
      let* () = ensure_ref_block ~context asset hl in
      if context.current () then Platform.copy_to_clipboard ("[[" ^ id ^ "]]");
      Js.Promise.resolve ()
  | None -> Js.Promise.resolve ()

let copy_hl_ref (hl : Model.hl) =
  match !Pdf_state.current with
  | Some asset ->
      ignore
        (let* context = capture_write_context () in
         copy_hl_ref_for context asset hl)
  | None -> ()

(* cljs goto-block-ref! — open the ref block's page *)
let goto_block_ref_for ?(close_after = false) context asset (hl : Model.hl) =
  match hl.hl_id with
  | Some id ->
      let* () = ensure_ref_block ~context asset hl in
      if context.current () then begin
        Platform.set_location_hash (Runtime.nav_hash ("#/page/" ^ id));
        if close_after then Pdf_state.set_current None
      end;
      Js.Promise.resolve ()
  | None -> Js.Promise.resolve ()

let goto_block_ref (hl : Model.hl) =
  match !Pdf_state.current with
  | Some asset ->
      ignore
        (let* context = capture_write_context () in
         goto_block_ref_for context asset hl)
  | None -> ()

(* cljs goto-annotations-page! — pdf block page, optionally anchored to
   one annotation block *)
let goto_annotations_page ?id (asset : Model.pdf_asset) =
  match asset.Model.pdf_block_uuid with
  | Some u ->
      let anchor =
        match id with
        | Some id -> "?anchor=block-content-" ^ id
        | None -> ""
      in
      Platform.set_location_hash
        (Runtime.nav_hash ("#/page/" ^ u ^ anchor))
  | None -> ()

(* cljs db-based-open-block-ref! — annotation-block click opens its pdf
   and arms :pdf/ref-highlight for the next viewer boot *)
let open_annotation ~new_window (b : Model.block) =
  match b.Model.block_asset_ref, b.block_hl with
  | Some asset_dbid, Some hl ->
      let repo = repo () in
      ignore
        (let* aw = entity_of (W.Int asset_dbid) in
         match W.map_get_uuid aw "block/uuid" with
         | Some uuid when Runtime.repo () = repo ->
             let external_url = W.map_get_string aw "logseq.property.asset/external-url" in
             let path = asset_path ~repo ~uuid ~ext:"pdf" ~external_url in
             if Sys.file_exists path then begin
               if new_window then
                 request_popout ~uuid ~dbid:asset_dbid ?external_url
                   ~page:hl.hl_page ?highlight:hl.hl_id ()
               else
                 Pdf_state.open_highlight
                   (inflate ~uuid:(Some uuid) ~db_id:(Some asset_dbid)
                      ~external_url ~path) hl
             end;
             Js.Promise.resolve ()
         | _ -> Js.Promise.resolve ())
  | _ -> ()

let open_block_ref = open_annotation ~new_window:false
let open_block_ref_in_new_window = Some (open_annotation ~new_window:true)

(* cljs goto the hl-image asset block (asset-action-bar ref button) *)
let goto_asset_block uuid =
  Platform.set_location_hash (Runtime.nav_hash ("#/page/" ^ uuid))

(* ---------- area image capture + persist ---------- *)

(* cljs editor-assets db-based-save-assets! {:pdf-area? true} — write
   assets/<uuid>.png and insert an asset block under the Asset class page *)
let save_area_png ~context (png : Bytes.t) : int Js.Promise.t =
  let uuid = Platform.random_uuid () in
  let* checksum = Asset_store.sha256_hex png in
  let* () =
    Asset_store.write_asset ~repo:context.repo ~name:(uuid ^ ".png")
      ~u8:png
  in
  let size = Bytes.length png in
  let* asset_page =
    invoke_for context "pull"
      [ W.String "[:block/uuid]"; W.Keyword "logseq.class/Asset" ]
  in
  match W.map_get_uuid asset_page "block/uuid" with
  | Some page_uuid ->
      let bm =
        W.Map
          [ W.String "block/uuid", W.Uuid uuid
          ; W.String "block/title", W.String "pdf area highlight"
          ; W.String "block/tags",
            W.Set [ W.Keyword "logseq.class/Asset" ]
          ; W.String "logseq.property.asset/type", W.String "png"
          ; W.String "logseq.property.asset/size", W.Int size
          ; W.String "logseq.property.asset/checksum",
            W.String checksum
          ]
      in
      let* () =
        apply_for context
          ~opts:(Outliner_ops.op_opts "insert-blocks")
          [ Outliner_ops.insert_blocks ~bottom:true [ bm ] page_uuid
              ~sibling:false ]
      in
      let* dbid =
        q_for context
          "[:find ?e . :in $ ?uuid :where [?e :block/uuid ?uuid]]"
          [ W.Uuid uuid ]
      in
      (match W.as_int dbid with
       | Some id -> Js.Promise.resolve id
       | None -> Js.Promise.reject (Failure "PDF area asset was not created"))
  | None -> Js.Promise.reject (Failure "PDF asset class page is missing")

(* the on-disk path an area hl's image asset resolves to (content.image
   is the asset block's db/id) *)
let hl_image_path (db_id : int64) : string option Js.Promise.t =
  (let* w = entity_of (W.Int (Int64.to_int db_id)) in
   match entity_uuid w with
   | Some u ->
       Js.Promise.resolve
         (Some
            (Filename.concat
               (Asset_store.asset_dir (repo ()))
               (u ^ ".png")))
   | None -> Js.Promise.resolve None)
  |> Js.Promise.catch (fun _ -> Js.Promise.resolve None)
