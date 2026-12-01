(* Native twin — the pdf viewer is a declarative logseq-pdf extension
   element inside #app-single-container (requires a host PDF adapter),
   instead of the imperative pdf.js portal. S.open_request pushes the
   asset into a signal the chrome's container reads.

   Annotation layer: the element's `attrs` prop carries the viewer
   state (hls, initial page, scale, armed ref-highlight, mode flags) as
   JSON strings; the host side reports user actions back as pdf-*
   dom-events whose payloads this module persists through
   Pdf_assets. *)

open Promise_ext
module W = Wire
module J = Js.Json

let load_generation = ref 0

let current_sig : Model.pdf_asset option Signal.state option ref =
  ref None

(* mounted viewer state — None until load_hls_data resolves *)
type view =
  { asset : Model.pdf_asset
  ; repo : string
  ; instance : int
  ; hls : Model.hl list
  ; image_paths : (string * string) list (* hl id -> area png path *)
  ; page : int
  ; scale : string
  ; ref_hl : (string * int) option
  ; rev : int (* bump to force an attrs re-publish *)
  }

let view_sig : view option Signal.state option ref = ref None

let highlight_jump_serial = ref 0

let highlight_jump hl =
  Option.map
    (fun id ->
      incr highlight_jump_serial;
      id, !highlight_jump_serial)
    hl.Model.hl_id

let get_view () =
  match !view_sig with
  | Some s -> Runtime.signal_get s
  | None -> None

let set_view v =
  match !view_sig with
  | Some s -> Runtime.signal_set s v
  | None -> ()

let update_view f =
  match get_view () with
  | Some v -> set_view (Some (f v))
  | None -> ()

(* created lazily inside the view where ui_scheduler exists; before
   that, set_current's write to S.current is picked up on first read *)
let asset_signal context : Model.pdf_asset option Signal.signal =
  match !current_sig with
  | Some s -> Signal.value (s)
  | None ->
      let s =
        Signal.state context.Lui_ui.ui_scheduler !Pdf_state.current
      in
      current_sig := Some s;
      (Signal.value (s))
let view_signal context : view option Signal.signal =
  match !view_sig with
  | Some s -> Signal.value (s)
  | None ->
      let s = Signal.state context.Lui_ui.ui_scheduler None in
      view_sig := Some s;
      (Signal.value (s))
(* ---------- attrs ---------- *)

let hl_rect_json (r : Model.hl_rect) : J.t =
  J.object_list
    [ "x1", J.number r.hl_x1
    ; "y1", J.number r.hl_y1
    ; "x2", J.number r.hl_x2
    ; "y2", J.number r.hl_y2
    ; "w", J.number r.hl_w
    ; "h", J.number r.hl_h
    ]

let hl_json image_paths (hl : Model.hl) : J.t =
  let image =
    match hl.hl_id, hl.hl_image with
    | Some id, Some _ -> (
        match List.assoc_opt id image_paths with
        | Some p -> J.string p
        | None -> J.null)
    | _ -> J.null
  in
  J.object_list
    [ "id", J.string (Option.value hl.hl_id ~default:"")
    ; "type", J.string (if hl.hl_image = None then "text" else "area")
    ; "page", J.number (float_of_int hl.hl_page)
    ; ( "color"
      , match hl.hl_color with
        | Some c -> J.string c
        | None -> J.null )
    ; "bounding", hl_rect_json hl.hl_bounding
    ; "rects",
      J.array (Array.of_list (List.map hl_rect_json hl.hl_rects))
    ; "text", J.string hl.hl_text
    ; "image", image
    ]

let bool_str b = if b then "true" else "false"

let argv_value flag =
  let rec scan index =
    if index + 1 >= Array.length Sys.argv then None
    else if Sys.argv.(index) = flag then Some Sys.argv.(index + 1)
    else scan (index + 1)
  in
  scan 1

let popout_uuid () = argv_value "--pdf-open"

let popout_mode () = popout_uuid () <> None

let pending_writes = ref 0

let close_after_writes = ref false

let request_window_close () =
  if popout_mode () && !pending_writes > 0 then close_after_writes := true
  else Host.request_window_close ()

let settle_write () =
  if !pending_writes > 0 then decr pending_writes;
  if !pending_writes = 0 && !close_after_writes then begin
    close_after_writes := false;
    Host.request_window_close ()
  end

let track_write p =
  incr pending_writes;
  ignore
    (Js.Promise.then_
       (fun _ -> settle_write (); Js.Promise.resolve ())
       p
     |> Js.Promise.catch (fun _ ->
            settle_write ();
            Js.Promise.resolve ()));
  p

let popout_launch_page_consumed = ref false

let popout_page () =
  if !popout_launch_page_consumed then None
  else begin
    popout_launch_page_consumed := true;
    match argv_value "--pdf-page" with
    | Some value -> int_of_string_opt value
    | None -> None
  end

let open_popout_asset uuid =
  let external_url = argv_value "--pdf-external-url" in
  match argv_value "--pdf-path" with
  | Some path when Sys.file_exists path ->
      Pdf_state.set_current
        (Some
           (Pdf_assets.inflate ~uuid:None ~db_id:None ~external_url ~path));
      Js.Promise.resolve true
  | _ ->
      let path = Pdf_assets.asset_path ~repo:(Runtime.repo ()) ~uuid ~ext:"pdf"
          ~external_url in
      if not (Sys.file_exists path) then Js.Promise.resolve false
      else begin
        let db_id =
          match argv_value "--pdf-dbid" with
          | Some value -> int_of_string_opt value
          | None -> None
        in
        Pdf_state.set_current
           (Some
             (Pdf_assets.inflate ~uuid:(Some uuid) ~db_id
                ~external_url ~path));
        Js.Promise.resolve true
      end

let schedule_popout_open uuid =
  let rec retry attempts =
    if attempts > 0 then
      ignore
        (Host.set_timeout
           (fun () ->
             if Runtime.repo () = "" then retry (attempts - 1)
             else
               ignore
                 ((let* opened = open_popout_asset uuid in
                   if not opened then retry (attempts - 1);
                   Js.Promise.resolve ())
                  |> Js.Promise.catch (fun _ ->
                         retry (attempts - 1);
                         Js.Promise.resolve ())))
           250)
  in
  retry 80


let asset_uuid (asset : Model.pdf_asset) =
  match asset.Model.pdf_block_uuid with
  | Some uuid -> Some uuid
  | None ->
      if asset.Model.pdf_url <> "" then Some asset.Model.pdf_key else None

let string_contains text needle =
  let text_len = String.length text in
  let needle_len = String.length needle in
  let rec scan index =
    if index + needle_len > text_len then false
    else if String.sub text index needle_len = needle then true
    else scan (index + 1)
  in
  needle_len = 0 || scan 0

let hash_with_graph_id hash =
  let hash = if String.starts_with ~prefix:"#/" hash then hash else "#/" in
  if string_contains hash "graph-id=" then hash else Runtime.nav_hash hash


let request_popout ~uuid ?dbid ?page ?external_url ?path () =
  let payload =
    J.stringify
      (J.object_list
        ([ "uuid", J.string uuid
         ; "hash", J.string (hash_with_graph_id (Platform.location_hash ())) ]
         @ (match dbid with
            | Some id when id > 0 -> [ "dbid", J.string (string_of_int id) ]
            | _ -> [])
         @ (match page with
            | Some page when page > 0 -> [ "page", J.string (string_of_int page) ]
            | _ -> [])
         @ (match external_url with
            | Some url when url <> "" -> [ "external_url", J.string url ]
            | _ -> [])
         @ (match path with
            | Some path when path <> "" -> [ "path", J.string path ]
            | _ -> [])))
  in
  Platform.request_host "pdf-popout" payload

let open_pdf_file_in_new_window ~uuid ~ext:_ ~(b : Model.block) =
  request_popout ~uuid ?dbid:b.Model.block_db_id
    ?external_url:b.Model.block_asset_url ()


(* Annotation blocks belong to a PDF asset in the graph. *)
let can_annotate (asset : Model.pdf_asset) =
  Option.is_some asset.pdf_block_uuid && Option.is_some asset.pdf_block_db_id

let can_register (v : view) =
  v.repo <> "" && v.asset.pdf_block_uuid = None
  && Option.is_some v.asset.pdf_block_external_url

let attrs_of_view (v : view) : (string * string) list =
  [ "path", v.asset.Model.pdf_url
  ; "identity", v.asset.Model.pdf_identity
  ; "asset_key", v.asset.Model.pdf_key
  ; "repo", v.repo
  ; "instance", string_of_int v.instance
  ; "block_uuid", Option.value v.asset.Model.pdf_block_uuid ~default:""
  ; "can_annotate", bool_str (can_annotate v.asset)
  ; "can_register", bool_str (can_register v)
  ; "filename", v.asset.Model.pdf_filename
  ; "hls",
    J.stringify (J.array (Array.of_list (List.map (hl_json v.image_paths) v.hls)))
  ; "page", string_of_int v.page
  ; "scale", v.scale
  ; "ref_hl", Option.fold ~none:"" ~some:fst v.ref_hl
  ; "ref_hl_request", Option.fold ~none:"" ~some:(fun (_, n) -> string_of_int n) v.ref_hl
  ; "theme", Pdf_state.viewer_theme ()
  ; "dashed", bool_str (Pdf_state.area_dashed ())
  ; "colored", bool_str (Pdf_state.hl_colored ())
  ; "automenu", bool_str (Pdf_state.auto_open_ctx ())
  ; "last_color", !Pdf_state.last_color
  ; "hl_mode", bool_str !Pdf_state.highlight_mode
  ; "area_mode", bool_str !Pdf_state.area_mode
  ; "popout", bool_str (popout_uuid () <> None)
  ; "labels", J.stringify (J.object_list
      (List.map (fun (key, value) -> key, J.string value)
        [ "close", I18n.t "ui/close"
        ; "delete", I18n.t "ui/delete"
        ; "zoom-in", I18n.t "pdf/zoom-in"
        ; "zoom-out", I18n.t "pdf/zoom-out"
        ; "auto-fit", I18n.t "pdf/auto-fit"
        ; "highlight", I18n.t "pdf/highlight-selection"
        ; "hl_mode", I18n.t "pdf/highlight-mode"
        ; "area_mode", I18n.t "pdf/area-highlight-mode"
        ; "copy-ref", I18n.t "pdf/copy-ref"
        ; "copy-text", I18n.t "pdf/copy-text"
        ; "linked-ref", I18n.t "pdf/linked-ref"
        ; "annotations", I18n.t "pdf/annotations-page"
        ; "dashed", I18n.t "pdf/toggle-dashed"
        ; "colored", I18n.t "pdf/hl-block-colored"
        ; "automenu", I18n.t "pdf/auto-open-context-menu"
        ; "yellow", I18n.t "color/yellow"
        ; "red", I18n.t "color/red"
        ; "green", I18n.t "color/green"
        ; "blue", I18n.t "color/blue"
        ; "purple", I18n.t "color/purple"
        ]))
  ]

(* ---------- event payload parsing ---------- *)

let jget (j : J.t) k =
  match J.decodeObject j with
  | Some d -> Js.Dict.get d k
  | None -> None

let jstr j k = Option.bind (jget j k) J.decodeString

let jnum j k = Option.bind (jget j k) J.decodeNumber

let jobj j k = jget j k

let jarr j k =
  match jget j k with
  | Some j -> (
      match J.decodeArray j with
      | Some a -> Array.to_list a
      | None -> [])
  | None -> []

let hl_rect_of_json (j : J.t) : Model.hl_rect =
  let f k = Option.value (jnum j k) ~default:0. in
  { Model.hl_x1 = f "x1"
  ; hl_y1 = f "y1"
  ; hl_x2 = f "x2"
  ; hl_y2 = f "y2"
  ; hl_w = f "w"
  ; hl_h = f "h"
  }

(* Swift emits the hl in the same shape as cljs position/content/
   properties maps *)
let hl_of_json (j : J.t) : Model.hl =
  let bounding =
    Option.map hl_rect_of_json (jobj j "bounding")
    |> Option.value ~default:(hl_rect_of_json J.null)
  in
  { Model.hl_id = jstr j "id"
  ; hl_page = Option.value (Option.map int_of_float (jnum j "page"))
        ~default:1
  ; hl_bounding = bounding
  ; hl_rects = List.map hl_rect_of_json (jarr j "rects")
  ; hl_text = Option.value (jstr j "text") ~default:""
  ; hl_image = None
  ; hl_color = jstr j "color"
  }

(* ---------- dom events from Swift ---------- *)

let update_hls f =
  update_view (fun v ->
      let hls = f v.hls in
      Pdf_state.set_hls hls;
      { v with hls; rev = v.rev + 1 })

let view_current accepted () =
  match get_view () with
  | Some current ->
      current.repo = accepted.repo && current.instance = accepted.instance
      && current.asset = accepted.asset && Runtime.repo () = accepted.repo
      && !load_generation = accepted.instance
      && !Pdf_state.current = Some accepted.asset
  | None -> false

let write_for accepted f =
  ignore
    (track_write
       (let* context =
          Pdf_assets.capture_write_context ~current:(view_current accepted) ()
        in
        f context))

let registering_external = ref false

let ask_to_register_source accepted source =
  let title = Uri.pct_encode ~component:`Generic accepted.asset.pdf_filename in
  let is_readable_pdf path =
    try
      String.lowercase_ascii (Filename.extension path) = ".pdf"
      && (Unix.stat path).st_kind = Unix.S_REG
      && (Unix.access path [ Unix.R_OK ]; true)
    with Unix.Unix_error _ -> false
  in
  let pick_source set_source =
    Browser_ui.open_file_picker ~accept:".pdf" (fun files ->
        if Array.length files > 0 then
          Option.iter
            (fun path -> set_source (Platform_native.resource_url path))
            (Dom_ext.str_prop "path" files.(0)))
  in
  let create ~current ~title ~source =
    let current () = current () && view_current accepted () in
    if not (current ()) || !registering_external then
      Js.Promise.resolve (Ok None)
    else
      match Pdf_assets.external_pdf_path source with
      | Some path when is_readable_pdf path ->
          registering_external := true;
          track_write
            (let* context = Pdf_assets.capture_write_context ~current () in
             Pdf_assets.register_external_pdf ~context ~source ~title)
          |> Js.Promise.then_ (fun uuid ->
                 registering_external := false;
                 Js.Promise.resolve (Ok (if current () then uuid else None)))
          |> Js.Promise.catch (fun error ->
                 registering_external := false;
                 Ui_services.log_error ("Cannot register PDF asset", error);
                 Js.Promise.resolve (Error (I18n.t "ui/save-changes-error")))
      | _ ->
          Js.Promise.resolve (Error (I18n.t "pdf/register-local-asset-invalid-url"))
  in
  let on_created uuid =
    if view_current accepted () then begin
      Pdf_state.set_current None;
      Platform.set_location_hash (Runtime.nav_hash ("#/page/" ^ uuid))
    end
  in
  Dialogs_state.open_pdf_asset { title; source; pick_source; create; on_created }

let ask_to_register accepted =
  if can_register accepted && not !registering_external
     && Option.is_none (Dialogs_state.value ()).pdf_asset then
    Option.iter (ask_to_register_source accepted) accepted.asset.pdf_block_external_url

let copy_hl_ref accepted hl =
  write_for accepted (fun context ->
      Pdf_assets.copy_hl_ref_for context accepted.asset hl)

let add_hl hl =
  match get_view () with
  | Some accepted when can_annotate accepted.asset ->
      Option.iter (fun color -> Pdf_state.last_color := color) hl.Model.hl_color;
      update_hls (fun hls -> hls @ [ hl ]);
      copy_hl_ref accepted hl
  | _ -> ()

let add_area_hl (j : J.t) =
  match get_view (), jstr j "png" with
  | Some accepted, Some b64 when can_annotate accepted.asset ->
      Option.iter (fun color -> Pdf_state.last_color := color) (jstr j "color");
      let context =
        Pdf_assets.capture_write_context ~current:(view_current accepted) ()
      in
      let hl = hl_of_json j in
      ignore
        (track_write
           (let* context = context in
            let png = Bytes.of_string (Transit.base64_decode b64) in
            let* db_id = Pdf_assets.save_area_png ~context png in
            let hl =
              { hl with
                Model.hl_image = Some (Int64.of_int db_id) }
            in
            if context.current () then update_hls (fun hls -> hls @ [ hl ]);
            let* () = Pdf_assets.copy_hl_ref_for context accepted.asset hl in
            Js.Promise.resolve ())
         |> Js.Promise.catch (fun e ->
                Platform.console_error ("pdf area annotation write failed", e);
                Js.Promise.resolve ()))
  | _ -> ()

let del_hl id =
  match get_view () with
  | None -> ()
  | Some v -> (
      match
        List.find_opt (fun (hl : Model.hl) -> hl.hl_id = Some id) v.hls
      with
      | Some hl ->
          update_hls
            (fun hls ->
              List.filter (fun (h : Model.hl) -> h.hl_id <> Some id) hls);
          ignore (track_write (Pdf_assets.del_ref_block hl))
      | None -> ())

let color_hl id color =
  match get_view () with
  | Some accepted ->
      update_hls
        (fun hls ->
          List.map
            (fun (hl : Model.hl) ->
              if hl.hl_id = Some id then begin
                Pdf_state.last_color := color;
                let hl' = { hl with Model.hl_color = Some color } in
                write_for accepted (fun context ->
                    Pdf_assets.update_hl_block_for context hl');
                hl'
              end else hl)
            hls)
  | None -> ()

let with_hl id f =
  match get_view () with
  | Some v -> (
      match
        List.find_opt (fun (hl : Model.hl) -> hl.hl_id = Some id) v.hls
      with
      | Some hl -> f v hl
      | None -> ())
  | None -> ()

let set_flag name value =
  (match name with
   | "dashed" -> Pdf_state.set_area_dashed (value = "true")
   | "colored" ->
       Pdf_state.set_hl_colored (value = "true");
       (try Ui_services.doc_reload () with _ -> ())
   | "automenu" -> Pdf_state.set_auto_open_ctx (value = "true")
   | "theme" -> Pdf_state.set_viewer_theme value
   | _ -> ());
  update_view (fun v -> { v with rev = v.rev + 1 })

let set_mode name on =
  (match name with
   | "area" ->
       Pdf_state.area_mode := on;
       if on then Pdf_state.highlight_mode := false
   | "highlight" ->
       Pdf_state.highlight_mode := on;
       if on then Pdf_state.area_mode := false
   | _ -> ());
  update_view (fun v -> { v with rev = v.rev + 1 })

let persist_page n =
  if n < 1 then invalid_arg "PDF page must be positive";
  update_view (fun v -> { v with page = n });
  match get_view () with
  | Some { asset = { Model.pdf_block_uuid = Some uuid; _ }; _ } ->
      ignore
        (Properties_data.set_block_property ~block_uuid:uuid
           ~ident:"logseq.property.asset/last-visit-page"
           ~value:(W.Int n))
  | _ -> ()

let persist_scale s =
  if String.trim s = "" then invalid_arg "PDF scale must not be empty";
  update_view (fun v -> { v with scale = s });
  match get_view () with
  | Some { asset = { Model.pdf_block_db_id = Some id; _ }; _ } ->
      Pdf_state.set_stored_scale id s
  | _ -> ()

let events =
  "pdf-close pdf-hl-add pdf-hl-area pdf-hl-del pdf-hl-color \
   pdf-hl-ref pdf-hl-link pdf-annots pdf-page pdf-scale pdf-flag \
   pdf-mode pdf-popout"

let on_dom_event name payload =
  let j =
    match payload with
    | Some p -> ( try J.parseExn p with _ -> J.null)
    | None -> J.null
  in
  let current =
    match get_view () with
    | Some v ->
        Runtime.repo () = v.repo
        && jstr j "repo" = Some v.repo
        && jstr j "identity" = Some v.asset.Model.pdf_identity
        && jstr j "instance" = Some (string_of_int v.instance)
    | None -> false
  in
  if current then match name with
  | "pdf-close" ->
      if popout_mode () then request_window_close ()
      else Pdf_state.set_current None
  | "pdf-popout" ->
      if popout_uuid () <> None then request_window_close ()
      else
        (match get_view () with
         | Some v ->
             (match asset_uuid v.asset with
              | Some uuid ->
                  let path =
                    match v.asset.Model.pdf_block_uuid with
                    | Some _ -> None
                    | None -> Some v.asset.Model.pdf_url
                  in
                  request_popout ~uuid ?dbid:v.asset.Model.pdf_block_db_id
                    ~page:v.page ?external_url:v.asset.Model.pdf_block_external_url
                    ?path ()
              | None -> ())
         | None -> ())
  | "pdf-hl-add" -> add_hl (hl_of_json j)
  | "pdf-hl-area" -> add_area_hl j
  | "pdf-hl-del" -> (
      match jstr j "id" with
      | Some id -> del_hl id
      | None -> ())
  | "pdf-hl-color" -> (
      match jstr j "id", jstr j "color" with
      | Some id, Some color -> color_hl id color
      | _ -> ())
  | "pdf-hl-ref" -> (
      match jstr j "id" with
      | Some id -> with_hl id copy_hl_ref
      | None -> ())
  | "pdf-hl-link" -> (
      match jstr j "id" with
      | Some id -> with_hl id (fun accepted hl ->
          write_for accepted (fun context ->
              Pdf_assets.goto_block_ref_for ~close_after:(popout_mode ())
                context accepted.asset hl))
      | None -> ())
  | "pdf-annots" -> (
      match get_view () with
      | Some v when can_annotate v.asset ->
          Pdf_assets.goto_annotations_page v.asset;
          if popout_mode () then Pdf_state.set_current None
      | Some v -> ask_to_register v
      | None -> ())
  | "pdf-page" -> (
      match jnum j "page" with
      | Some n -> persist_page (int_of_float n)
      | None -> ())
  | "pdf-scale" -> (
      match jstr j "scale" with
      | Some s -> persist_scale s
      | None -> ())
  | "pdf-flag" -> (
      match jstr j "name", jstr j "value" with
      | Some n, Some v -> set_flag n v
      | _ -> ())
  | "pdf-mode" -> (
      match jstr j "name", jstr j "on" with
      | Some (("area" | "highlight") as mode), Some value ->
          (match get_view () with
           | Some v when can_annotate v.asset -> set_mode mode (value = "true")
           | Some v when value = "true" -> ask_to_register v
           | _ -> ())
      | _ -> ())
  | _ -> ()

(* ---------- element ---------- *)

(* resolves hl-image asset db/ids to on-disk png paths *)
let image_paths_of (hls : Model.hl list) :
    (string * string) list Js.Promise.t =
  let* pairs =
    Js.Promise.all
      (Array.of_list
         (List.filter_map
            (fun (hl : Model.hl) ->
              match hl.hl_id, hl.hl_image with
              | Some id, Some db_id ->
                  Some
                    (let* p = Pdf_assets.hl_image_path db_id in
                     Js.Promise.resolve
                       (match p with
                        | Some path -> Some (id, path)
                        | None -> None))
              | _ -> None)
            hls))
  in
  Js.Promise.resolve (List.filter_map Fun.id (Array.to_list pairs))

let load_view (a : Model.pdf_asset) =
  incr load_generation;
  let generation = !load_generation in
  let repo = Runtime.repo () in
  let current () =
    generation = !load_generation && Runtime.repo () = repo
    && !Pdf_state.current = Some a
  in
  set_view None;
  ignore
    (let* hls, page_opt, scale = Pdf_assets.load_hls_data a in
     let* image_paths =
       if current () then image_paths_of hls else Js.Promise.resolve []
     in
     if current () then (
     Pdf_state.set_hls hls;
     let highlight = !Pdf_state.ref_hl in
     Pdf_state.ref_hl := None;
     let ref_hl = Option.bind highlight highlight_jump in
     let launch_page = popout_page () in
     let page =
       match highlight with
       | Some hl -> hl.hl_page
       | None -> (
           match launch_page with
           | Some page when popout_mode () && page > 0 -> page
           | _ -> Option.value page_opt ~default:1)
     in
     set_view
       (Some
          { asset = a
          ; repo
          ; instance = generation
          ; hls
          ; image_paths
          ; page
          ; scale
          ; ref_hl
          ; rev = 0
          }));
     Js.Promise.resolve ())

let refresh_generation = ref 0

let refresh_hls_from_worker () =
  match get_view () with
  | Some v when !pending_writes = 0 ->
      incr refresh_generation;
      let generation = !refresh_generation in
      ignore
        (let* hls, _, _ = Pdf_assets.load_hls_data v.asset in
         let* image_paths =
           if generation = !refresh_generation && view_current v () then
             image_paths_of hls
           else Js.Promise.resolve []
         in
         if generation = !refresh_generation && view_current v () then begin
           Pdf_state.set_hls hls;
           update_view (fun current ->
               { current with hls; image_paths; rev = current.rev + 1 })
         end;
         Js.Promise.resolve ())
  | _ -> ()

let viewer_el : Lui_elements.t =
 fun context parent ->
  let view_s = view_signal context in
  (reactive (fun ao ->
      match ao with
      | None ->
          set_view None;
          Lui_elements.spacer ~key:"pdf-none" []
      | Some a ->
          (match get_view () with
           | Some v when v.asset = a -> ()
           | _ -> load_view a);
          (* the whole viewer — canvas, toolbar, sidebar, popovers — is
             the native logseq-pdf component; OCaml supplies only data
             (hls/page/scale/modes/flags) and receives annotation events *)
          (* TODO(component): logseq-pdf native extension widget —
             events + on_dom_event have no component equivalent *)
          (fun context parent ->
            let node =
              Logseq_el.el ~tag:"pdf"
                ~events
                ~on_dom_event
                ~ext_props:[ "grow", Lui_protocol.FloatValue 1. ]
                ~attrs_signal_v:
                  (Logseq_el.attrs_signal view_s (fun vo ->
                       match vo with
                       | Some v -> attrs_of_view v
                       | None -> [ "path", a.Model.pdf_url ]))
                [] context parent
            in
            (* The host-drawn toolbar and settings labels use the extension
               node's font. Master sizes the settings text at 11px. *)
            Lui_ui.string_property context node Lui_protocol.FontSize "11px";
            node)) (asset_signal context))
    context parent

let container_el ~key ~id : Lui_elements.t =
 fun context ->
  (Lui_elements.column ~key ~accessibility_identifier:id
     ~grow:(reactive (fun ao -> if Option.is_some ao then (if popout_mode () then 1. else 0.72) else 0.)
              (asset_signal context))
     [ viewer_el ])
    context

let install () =
  Pdf_assets.set_open_pdf_file_in_new_window_hook open_pdf_file_in_new_window;
  Pdf_state.highlight_request :=
    (fun hl ->
      update_view (fun v ->
          Pdf_state.ref_hl := None;
          { v with page = hl.Model.hl_page; ref_hl = highlight_jump hl
          ; rev = v.rev + 1 }));
  Pdf_state.open_request :=
    (fun a ->
      incr load_generation;
      set_view None;
      match !current_sig with
      | Some s ->
          let unchanged = Runtime.signal_get s = a in
          Runtime.signal_set s a;
          if unchanged then Option.iter load_view a
      | None -> ());
  Render_inline.pdf_link_press := Pdf_assets.open_inline_pdf;
  Render_inline.zotero_pdf_press :=
    (fun ~path -> Pdf_assets.open_pdf_path path);
  Pdf_state.create_today_journal :=
    (fun () ->
      let* _ = Graph.create_today_journal (Runtime.repo ()) in
      Js.Promise.resolve ());
  let watch =
    { Subs_state.w_all = false
    ; w_tags = []
    ; w_keys =
        [ Subs_state.watch_key "attr" (W.Keyword "logseq.property.pdf/hl-value")
        ; Subs_state.watch_key "attr" (W.Keyword "logseq.property.pdf/hl-color")
        ; Subs_state.watch_key "attr" (W.Keyword "logseq.property/asset") ]
    }
  in
  ignore (Subs_state.on_sync ~watch (fun _ -> refresh_hls_from_worker ()));
  Option.iter schedule_popout_open (popout_uuid ())
