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

type panel_bounds = { top : int; width : int; height : int }
type pager_layout = { top : int; right : int; page_count : int }
type toolbar_layout =
  { node_id : int
  ; positions : (string * (float * float)) list
  ; overflow : string list
  }

let toolbar_button_size = 28
let pager_width = 68
let close_icon_inset = 9

let highlight_rgba = function
  | "red" -> 239, 68, 68, 92
  | "green" -> 34, 197, 94, 92
  | "blue" -> 59, 130, 246, 92
  | "purple" -> 168, 85, 247, 92
  | _ -> 250, 204, 21, 96

let toolbar_actions =
  [ "settings", "pdf/more-settings"
  ; "area", "pdf/area-highlight-mode"
  ; "highlight", "pdf/highlight-mode"
  ; "zoom-out", "pdf/zoom-out"
  ; "zoom-in", "pdf/zoom-in"
  ; "auto-fit", "pdf/auto-fit"
  ; "outline", "pdf/outline"
  ; "search", "pdf/search"
  ; "annots", "pdf/annotations-page"
  ; "popout", "pdf/open-in-external-window"
  ; "more", "ui/more-actions"
  ; "prev", "ui/previous"
  ; "next", "ui/next"
  ; "close", "ui/close"
  ]

let toolbar_action_identifier name = "native-pdf-action-" ^ name

let is_toolbar_action_identifier id =
  List.exists (fun (name, _) -> toolbar_action_identifier name = id) toolbar_actions

type finder = {
  draft : string;
  match_case : bool;
  result : (int * int) option;
  return_focus : int option;
}
type bookmark = {
  title : string;
  destination : (int * float * float * float option) option;
  children : bookmark list;
}
type outline = {
  bookmarks : bookmark list;
  highlights_tab : bool;
  active_highlight : string option;
  return_focus : int option;
}
type panel =
  | Closed
  | Finder of panel_bounds * finder
  | Outline of panel_bounds * outline
  | Settings of panel_bounds * int option

(* mounted viewer state — None until load_hls_data resolves *)
type view =
  { asset : Model.pdf_asset
  ; path : string
  ; repo : string
  ; instance : int
  ; hls : Model.hl list
  ; image_paths : (string * string) list (* hl id -> area png path *)
  ; page : int
  ; page_request : int
  ; pager_layout : pager_layout option
  ; toolbar_layout : toolbar_layout option
  ; scale : string
  ; ref_hl : (string * int) option
  ; panel : panel
  ; command : (int * J.t) option
  ; rev : int (* bump to force an attrs re-publish *)
  }

let view_sig : view option Signal.state option ref = ref None

(* The self-drawn host installs these in-process callbacks before mounting
   the app. Passwords never travel through extension props or host events. *)
let prepare_document = ref (fun _ _ -> `Ready)
let forget_unlocked = ref (fun _ ~on_release -> on_release ())
let activate_toolbar_action =
  ref (fun ~node_id:(_ : int) ~instance:(_ : int) ~trigger:(_ : int) (_ : string) -> ())
let password_prompt = ref None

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

(* PDFKit and PDFium need a file for the lifetime of the reader, including
   password prompts. A download never becomes part of the graph. *)
let temporary_pdf = ref None

let remove_download path =
  try Sys.remove path with Sys_error message -> Ui_services.log_error_message message

let () = at_exit (fun () -> Option.iter remove_download !temporary_pdf)

let set_view v =
  if Option.is_none v then begin
    let pending = !password_prompt in
    password_prompt := None;
    Option.iter (fun submit ->
      match (Dialogs_state.value ()).prompt with
      | Some prompt when prompt.on_submit == submit -> Dialogs_state.close_prompt ()
      | _ -> ()) pending;
    match !temporary_pdf with
    | Some path ->
        temporary_pdf := None;
        !forget_unlocked path ~on_release:(fun () -> remove_download path)
    | None -> Option.iter (fun view -> !forget_unlocked view.path ~on_release:ignore) (get_view ())
  end;
  match !view_sig with
  | Some s -> Runtime.signal_set s v
  | None -> ()

let update_view f =
  match get_view () with
  | Some v -> set_view (Some (f v))
  | None -> ()

let asset_signal = Pdf_assets.current_asset_signal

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

let close_viewer () =
  if popout_mode () then Host.request_window_close ()
  else
    match !Layout_state.st_ref with
    | None -> Pdf_state.set_current None
    | Some st ->
        let layout = Runtime.signal_get st.layout in
        match Layout_model.leaves (Layout_model.active layout).root with
        | [{ payload = Pdf _; back; _ }] ->
            if back <> [] || List.length layout.workspaces = 1 then
              Option.iter Ui_services.nav_set_hash (Layout_state.discard_current st)
            else Layout_state.close_workspace st layout.active_ws
        | { payload = Pdf _; leaf_id; _ } :: _ -> Layout_state.close_leaf st leaf_id
        | _ -> Pdf_state.set_current None


(* The inline PDF and workspace are the two children of the native pane row.
   Keep the workspace share derived from the PDF grow value so responsive
   chrome measures the same width the row allocates. *)
let inline_pdf_grow = 0.72

let inline_workspace_width viewport =
  viewport *. (1. /. (inline_pdf_grow +. 1.))

let pending_writes = ref 0

(* Context and entity lookups can still be preparing a write while the
   worker is idle. Share one bounded wait across concurrent close requests. *)
let write_drain = ref None

let await_writes () =
  match !write_drain with
  | Some (promise, _) -> promise
  | None when !pending_writes = 0 -> Js.Promise.resolve ()
  | None ->
      let promise, resolve, reject = Js.Promise.pending () in
      let timer = Host.set_timeout (fun () ->
          write_drain := None;
          reject (Failure "Timed out waiting for PDF writes")) 30_000 in
      let finish result =
        write_drain := None;
        Host.clear_timeout timer;
        match result with Ok () -> resolve () | Error error -> reject error
      in
      write_drain := Some (promise, finish);
      promise

let settle_write result =
  decr pending_writes;
  if !pending_writes = 0 || Result.is_error result then
    Option.iter (fun (_, finish) -> finish result) !write_drain;
  Js.Promise.resolve ()

let track_write p =
  incr pending_writes;
  ignore (Js.Promise.chain p
            (fun _ -> settle_write (Ok ()))
            (fun error -> settle_write (Error error)));
  p

let popout_launch_consumed = ref false

let popout_target hls =
  if !popout_launch_consumed || not (popout_mode ()) then None, None
  else begin
    popout_launch_consumed := true;
    let highlight = Option.bind (argv_value "--pdf-highlight") (fun id ->
        List.find_opt (fun hl -> hl.Model.hl_id = Some id) hls) in
    Option.bind (argv_value "--pdf-page") int_of_string_opt, highlight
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
      if not (Sys.file_exists path || Option.exists (Pdf_assets.matches_web_pdf uuid) external_url)
      then Js.Promise.resolve false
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

(* Annotation blocks belong to a PDF asset in the graph. *)
let can_annotate (asset : Model.pdf_asset) =
  Option.is_some asset.pdf_block_uuid && Option.is_some asset.pdf_block_db_id

let can_register (v : view) =
  v.repo <> "" && v.asset.pdf_block_uuid = None
  && Option.is_some v.asset.pdf_block_external_url

let attrs_of_view (v : view) : (string * string) list =
  [ "path", v.path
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
  ; "page_request", string_of_int v.page_request
  ; "scale", v.scale
  ; "ref_hl", Option.fold ~none:"" ~some:fst v.ref_hl
  ; "ref_hl_request", Option.fold ~none:"" ~some:(fun (_, n) -> string_of_int n) v.ref_hl
  ; "panel", (match v.panel with
      | Closed -> "" | Finder _ -> "search" | Outline _ -> "outline" | Settings _ -> "settings")
  ; "command", Option.fold ~none:"" ~some:(fun (_, command) -> J.stringify command) v.command
  ; "find_result",
    (match v.panel with
     | Finder (_, { result = Some (current, total); _ }) -> Printf.sprintf "%d/%d" current total
     | _ -> "")
  ; "theme", Pdf_state.viewer_theme ()
  ; "dashed", bool_str (Pdf_state.area_dashed ())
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
        ; "search", I18n.t "pdf/search"
        ; "outline", I18n.t "pdf/outline"
        ; "highlight", I18n.t "pdf/highlight-selection"
        ; "hl_mode", I18n.t "pdf/highlight-mode"
        ; "area_mode", I18n.t "pdf/area-highlight-mode"
        ; "copy-ref", I18n.t "pdf/copy-ref"
        ; "copy-text", I18n.t "pdf/copy-text"
        ; "linked-ref", I18n.t "pdf/linked-ref"
        ; "annotations", I18n.t "pdf/annotations-page"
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
  let title = accepted.asset.pdf_filename in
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
       Pdf_annotation.bump_colored_revision ()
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

let persist_page ?(scroll = false) n =
  if n < 1 then invalid_arg "PDF page must be positive";
  match get_view () with
  | None -> ()
  | Some v ->
      if not scroll || v.page <> n then
        let panel = match v.panel with Settings _ when not scroll -> Closed | panel -> panel in
        set_view (Some { v with page = n; panel;
          page_request = v.page_request + (if scroll then 0 else 1) });
      if not scroll || v.page <> n then
        Option.iter (fun uuid ->
          ignore
            (Outliner_ops.apply_maintenance
                [ Outliner_ops.set_block_property uuid "logseq.property.asset/last-visit-page"
                    (W.Int n) ])) v.asset.Model.pdf_block_uuid

let page_entry ~page_count input =
  let input = String.trim input in
  if input = "" || not (String.for_all (function '0' .. '9' -> true | _ -> false) input) then None
  else
    match int_of_string_opt input with
    | Some n when n < 1 -> None
    | Some n -> Some (min n page_count)
    | None -> Some page_count

let linked_page url =
  Option.bind (Uri.fragment (Uri.of_string url)) (fun fragment ->
    match List.assoc_opt "page" (Uri.query_of_encoded fragment) with
    | Some [value] -> page_entry ~page_count:max_int value
    | _ -> None)

let persist_scale s =
  if String.trim s = "" then invalid_arg "PDF scale must not be empty";
  update_view (fun v -> { v with scale = s });
  match get_view () with
  | Some v -> Pdf_state.set_stored_scale ~repo:v.repo v.asset.pdf_block_uuid s
  | None -> ()

let command v action fields =
  let serial = Option.fold ~none:1 ~some:(fun (n, _) -> n + 1) v.command in
  let json = J.object_list
      (("serial", J.number (float serial)) :: ("action", J.string action) :: fields) in
  { v with command = Some (serial, json) }

let empty_finder = { draft = ""; match_case = false; result = None; return_focus = None }

let set_find_draft draft v =
  match v.panel with
  | Finder (bounds, finder) when draft <> finder.draft ->
      let panel = Finder (bounds, { finder with draft; result = None }) in
      let v = { v with panel } in
      (* The host owns the highlights and any in-flight search. *)
      (match v.command with
       | Some (_, json) when jstr json "action" = Some "find" -> command v "clear" []
       | _ -> v)
  | _ -> v

let close_panel v =
  let v = set_find_draft "" v in
  { v with panel = Closed }

let escape_panel v =
  match v.panel with
  | Finder (_, f) when String.trim f.draft <> "" -> set_find_draft "" v
  | _ -> close_panel v

let set_panel_view ?focus v =
  set_view (Some v);
  Option.iter (fun id ->
    Dom_ext.focus (J.object_list [ "node-id", J.number (float id) ])) focus

let dismiss_panel close =
  Option.iter (fun v ->
    let next = close v in
    let focus =
      match v.panel, next.panel with
      | (Finder (_, { return_focus; _ }) | Outline (_, { return_focus; _ })
        | Settings (_, return_focus)), Closed ->
          return_focus
      | _ -> None
    in
    set_panel_view ?focus next) (get_view ())

let search_view v ~previous ~toggle_case =
  match v.panel with
  | Finder (bounds, f) ->
      let f = if toggle_case then { f with match_case = not f.match_case; result = None } else f in
      let v = { v with panel = Finder (bounds, f) } in
      if String.trim f.draft = "" then v
      else
        command v "find"
          [ "query", J.string f.draft; "case", J.boolean f.match_case;
            "previous", J.boolean previous ]
  | _ -> v

let submit_search ~previous =
  update_view (fun v -> search_view v ~previous ~toggle_case:false)

let rec bookmark_of_json j =
  let zoom =
    match jnum j "zoom" with
    | Some scale when Float.is_finite scale && scale > 0. -> Some scale
    | _ -> None
  in
  let destination =
    match jarr j "destination" with
    | [ page; x; y ] ->
        (match J.decodeNumber page, J.decodeNumber x, J.decodeNumber y with
         | Some page, Some x, Some y when page >= 1. -> Some (int_of_float page, x, y, zoom)
         | _ -> None)
    | _ -> None
  in
  { title = Option.value (jstr j "title") ~default:"";
    destination;
    children = List.map bookmark_of_json (jarr j "children") }

let panel_bounds_of_json j =
  let read key = Option.fold ~none:0 ~some:int_of_float (jnum j key) in
  { top = read "top"; width = read "width"; height = read "height" }

let toggle_panel j =
  let bounds = panel_bounds_of_json j in
  let return_focus = Option.map int_of_float (jnum j "returnFocus") in
  Option.iter (fun v ->
    match jstr j "name", v.panel with
    | Some "search", Finder _ -> set_panel_view (close_panel v)
    | Some "outline", Outline _ -> set_panel_view ?focus:return_focus (close_panel v)
    | Some "settings", Settings (_, opener) -> set_panel_view ?focus:opener (close_panel v)
    | Some "search", _ ->
        set_panel_view { v with panel = Finder (bounds, { empty_finder with return_focus }) }
    | Some "outline", _ ->
        let v = close_panel v in
        let bookmarks = List.map bookmark_of_json (jarr j "bookmarks") in
        let highlights_tab = bookmarks = [] && v.hls <> [] in
        set_panel_view { v with
          panel = Outline (bounds, { bookmarks; highlights_tab; active_highlight = None; return_focus }) }
    | Some "settings", _ ->
        let v = close_panel v in
        set_panel_view { v with panel = Settings (bounds, return_focus) }
    | _ -> ()) (get_view ())

let goto_bookmark (page, x, y, zoom) =
  Option.iter (fun scale -> persist_scale (Printf.sprintf "%.12g" scale)) zoom;
  persist_page page;
  update_view (fun v ->
    command v "bookmark" [ "page", J.number (float page); "x", J.number x; "y", J.number y ])

let outline_width = 318

let compact_outline bounds = bounds.width < 2 * outline_width

let goto_panel_highlight id =
  with_hl id (fun _ hl ->
    persist_page hl.Model.hl_page;
    update_view (fun v ->
      match v.panel with
      | Outline (bounds, outline) ->
          let ref_hl = highlight_jump hl in
          (* On a narrow page the list covers the destination. Keep the row
             available for a second click before returning focus to the PDF. *)
          if compact_outline bounds then
            Dom_ext.set_timeout (fun () ->
              match get_view () with
              | Some { ref_hl = current; panel = Outline (bounds, o); _ }
                when current = ref_hl && o.highlights_tab
                     && o.active_highlight = Some id && compact_outline bounds ->
                  dismiss_panel close_panel
              | _ -> ()) 500;
          { v with ref_hl;
              panel = Outline (bounds, { outline with active_highlight = Some id }) }
      | _ -> v))

let open_panel_highlight id =
  with_hl id (fun accepted hl ->
    write_for accepted (fun context ->
      Pdf_assets.goto_block_ref_for ~close_after:(popout_mode ()) context accepted.asset hl))

let metadata_order =
  [ "PDFFormatVersion"; "Language"; "EncryptFilterName"; "IsLinearized"
  ; "IsAcroFormPresent"; "IsXFAPresent"; "IsCollectionPresent"; "IsSignaturesPresent"
  ; "Title"; "Author"; "Subject"; "Keywords"; "Creator"; "Producer"; "CreationDate"; "ModDate" ]

let events =
  "pdf-close pdf-hl-add pdf-hl-area pdf-hl-del pdf-hl-color \
   pdf-hl-ref pdf-hl-link pdf-annots pdf-page pdf-scroll-page pdf-scale \
   pdf-mode pdf-popout pdf-metadata pdf-panel pdf-panel-bounds pdf-panel-escape pdf-panel-outside pdf-toolbar-layout \
   pdf-find-previous pdf-find-result"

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
      close_viewer ()
  | "pdf-popout" ->
      if popout_uuid () <> None then Host.request_window_close ()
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
                  Pdf_assets.request_popout ~uuid ?dbid:v.asset.Model.pdf_block_db_id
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
      | Some id -> open_panel_highlight id
      | None -> ())
  | "pdf-panel" -> toggle_panel j
  | "pdf-panel-bounds" ->
      let bounds = panel_bounds_of_json j in
      update_view (fun v ->
        match v.panel with
        | Finder (old, f) when old <> bounds -> { v with panel = Finder (bounds, f) }
        | Outline (old, outline) when old <> bounds -> { v with panel = Outline (bounds, outline) }
        | Settings (old, opener) when old <> bounds -> { v with panel = Settings (bounds, opener) }
        | _ -> v)
  | "pdf-panel-escape" -> dismiss_panel escape_panel
  | "pdf-panel-outside" ->
      update_view (fun v ->
        match v.panel with
        | Outline _ | Settings _ -> close_panel v
        | Finder (_, f) when String.trim f.draft = "" -> close_panel v
        | _ -> v)
  | "pdf-find-previous" -> submit_search ~previous:true
  | "pdf-find-result" ->
      update_view (fun v ->
        match v.panel, v.command, jnum j "serial", jnum j "current", jnum j "total" with
        | Finder (bounds, f), Some (serial, json), Some received, Some current, Some total
          when float serial = received && jstr json "query" = Some f.draft ->
            { v with panel = Finder (bounds, { f with result = Some (int_of_float current, int_of_float total) }) }
        | _ -> v)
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
  | "pdf-toolbar-layout" ->
      let pager_layout =
        match jnum j "top", jnum j "right", jnum j "pageCount" with
        | Some top, Some right, Some count when count >= 1. ->
            Some { top = int_of_float top; right = int_of_float right; page_count = int_of_float count }
        | _ -> None
      in
      let positions =
        List.filter_map
          (fun entry ->
            match jstr entry "name", jnum entry "top", jnum entry "right" with
            | Some name, Some top, Some right -> Some (name, (top, right))
            | _ -> None)
          (jarr j "actions")
      in
      let overflow = List.filter_map J.decodeString (jarr j "overflow") in
      let toolbar_layout =
        Option.map (fun id -> { node_id = int_of_float id; positions; overflow }) (jnum j "nodeId")
      in
      ignore (Views_popup.close_if_anchor_open (toolbar_action_identifier "more"));
      update_view (fun v -> { v with pager_layout; toolbar_layout })
  | "pdf-scroll-page" ->
      (match get_view (), jnum j "pageRequest", jnum j "page" with
       | Some v, Some request, Some page when request = float v.page_request ->
           persist_page ~scroll:true (int_of_float page)
       | _ -> ())
  | "pdf-metadata" ->
      (match Option.bind (jobj j "rows") J.decodeArray with
       | Some fields ->
           let fields =
             fields |> Array.to_list
             |> List.filter_map (fun entry ->
                  match J.decodeArray entry with
                  | Some pair when Array.length pair = 2 -> (
                      match J.decodeString pair.(0) with
                      | Some key -> Some (key, pair.(1))
                      | None -> None)
                  | _ -> None)
           in
           let rows = metadata_order |> List.filter_map (fun key ->
             List.assoc_opt key fields
             |> Option.map (fun value -> key ^ "::", "  " ^ J.stringify value))
           in
           Dialogs_state.open_docinfo
             { di_rows = rows; di_text = String.concat "\n" (List.map (fun (key, value) -> key ^ value) rows) }
       | None -> ())
  | "pdf-scale" -> (
      match jstr j "scale" with
      | Some s -> persist_scale s
      | None -> ())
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

let download_document ~current url =
  (let* response = Fetch.fetch url in
   let path =
     if not (current () && Fetch.Response.ok response) then None
     else
       let path, channel = Filename.open_temp_file ~mode:[Open_binary] "logseq-reader-" ".pdf" in
       temporary_pdf := Some path;
       Fun.protect ~finally:(fun () -> close_out_noerr channel) (fun () ->
         output_string channel response.body;
         close_out channel);
       Some path
   in
   Js.Promise.resolve path)
  |> Js.Promise.catch (fun _ -> Js.Promise.resolve None)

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
     let remote =
       match a.pdf_block_uuid, a.pdf_block_external_url with
       | Some uuid, Some url when Pdf_assets.matches_web_pdf uuid url && not (Sys.file_exists a.pdf_url) ->
           Some url
       | _ -> None in
     let fallback () =
       if current () then Option.iter (fun url ->
         close_viewer ();
         Plugin_slots.open_link ~shift:a.pdf_fallback_in_split url) remote in
     let show_view path =
       Pdf_state.set_hls hls;
       let launch_page, launch_highlight = popout_target hls in
       let highlight = match !Pdf_state.ref_hl with
         | Some _ as requested -> requested
         | None -> launch_highlight in
       Pdf_state.ref_hl := None;
       let ref_hl = Option.bind highlight highlight_jump in
       let page =
         match highlight, launch_page, Option.bind remote linked_page with
         | Some hl, _, _ -> hl.hl_page
         | _, Some page, _ when page > 0 -> page
         | _, _, Some page -> page
         | _ -> Option.value page_opt ~default:1
       in
       set_view
         (Some
            { asset = a
            ; path
            ; repo
            ; instance = generation
            ; hls
            ; image_paths
            ; page
            ; page_request = 0
            ; pager_layout = None
            ; toolbar_layout = None
            ; scale
            ; ref_hl
            ; panel = Closed
            ; command = None
            ; rev = 0
            })
     in
     let rec open_or_prompt path password =
       if current () then
         match !prepare_document path password with
         | `Unavailable when Option.is_some remote -> fallback ()
         | `Unavailable | `Ready -> show_view path
         | `Password ->
           let submit password =
             password_prompt := None;
             Dialogs_state.close_prompt ();
             open_or_prompt path (Some password)
           in
           password_prompt := Some submit;
           Dialogs_state.prompt ~secure:true
             ~title:(I18n.t "pdf/password-required")
             ~desc:(I18n.t "pdf/password-protected-desc")
             ~on_dismiss:(fun () ->
               if Option.exists (fun pending -> pending == submit) !password_prompt then begin
                 password_prompt := None;
                 if current () then
                   close_viewer ()
               end)
             ~on_submit:submit ()
     in
     let* path = match remote with
       | Some url when current () -> download_document ~current url
       | _ -> Js.Promise.resolve (Some a.pdf_url) in
     (match path with Some path -> open_or_prompt path None | None -> fallback ());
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

let panel_surface = "var(--lx-gray-01, var(--rx-gray-01))"
let panel_border = "var(--lx-gray-06, var(--rx-gray-06))"
let panel_active = "var(--lx-gray-05, var(--rx-gray-05))"

let pager_layout_of_view = function
  | Some v -> v.pager_layout
  | None -> None

let toolbar_position name view =
  Option.bind view (fun view ->
    Option.bind view.toolbar_layout (fun layout -> List.assoc_opt name layout.positions))

let toolbar_action_label name label_key =
  I18n.t (if name = "popout" && popout_mode () then "pdf/open-in-app-window" else label_key)

let toolbar_check_state view name =
  match name with
  | "area" -> Some (can_annotate view.asset && !Pdf_state.area_mode)
  | "highlight" -> Some (can_annotate view.asset && !Pdf_state.highlight_mode)
  | "search" | "outline" | "settings" ->
      Some
        (match name, view.panel with
         | "search", Finder _ | "outline", Outline _ | "settings", Settings _ -> true
         | _ -> false)
  | _ -> None

let overflow_menu_items activate view layout =
  List.filter_map
    (fun name ->
      match List.assoc_opt name toolbar_actions with
      | Some label_key when name <> "more" ->
          let label = toolbar_action_label name label_key in
          let select () = activate name in
          (match toolbar_check_state view name with
           | Some checked ->
               Some (Views_popup.MCheck (label, checked, fun _ -> select ()))
           | None -> Some (Views_popup.MItem (label, select)))
      | _ -> None)
    layout.overflow

let show_overflow_menu activate identifier view layout =
  let items = overflow_menu_items activate view layout in
  if items <> [] then
    match Ui_services.dom_query ("#" ^ identifier) with
    | Some anchor ->
        Views_popup.show_menu ~anchor ~align_end:true ~toggle:true items
    | None -> ()

let unavailable name = function
  | Some { page; pager_layout = Some layout; _ } ->
      (name = "prev" && page <= 1) || (name = "next" && page >= layout.page_count)
  | _ -> false

let pdf_button_style =
  Lui_elements.Slot_style.make ~focus_shadow:"inset 0 0 0 1px var(--lx-gray-11, #71717a)" ()

let toolbar_button source (name, label_key) =
  let open Lui_elements in
  let position view = toolbar_position name view in
  let inset coordinate view =
    Option.fold ~none:0. ~some:coordinate (position view)
  in
  let label = toolbar_action_label name label_key in
  if_ ~test:(reactive (fun view -> Option.is_some (position view)) source)
    (custom (fun context parent ->
      let button_node = ref 0 in
      let identifier = toolbar_action_identifier name in
      let activate action =
        match get_view () with
        | Some { repo; instance; toolbar_layout = Some layout; _ }
          when repo = Runtime.repo () ->
            let trigger = Lui_runtime.canonical_node context.Lui_ui.ui_application !button_node in
            !activate_toolbar_action ~node_id:layout.node_id ~instance ~trigger action
        | _ -> ()
      in
      let on_press () =
        if name = "more" then
          match get_view () with
          | Some ({ toolbar_layout = Some layout; _ } as view) ->
              show_overflow_menu activate identifier view layout
          | _ -> ()
        else activate name
      in
      (if name = "more" then
         Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
           ignore (Views_popup.close_if_anchor_open identifier)));
      let control =
        match name with
        | "area" | "highlight" ->
            let checked = Option.exists (fun view -> toolbar_check_state view name = Some true) in
            toggle_button ~key:name ~accessibility_identifier:identifier
              ~text:"" ~variant:`ghost ~label ~width:toolbar_button_size
              ~height:toolbar_button_size ~padding:0 ~border_width:0
              ~corner_radius:6 ~background:"transparent" ~style:pdf_button_style
              ~checked:(reactive checked source) ~on_toggle:(fun _ -> on_press ()) []
        | _ ->
            button ~key:name ~accessibility_identifier:identifier
              ~text:"" ~variant:`ghost ~label ~width:toolbar_button_size
              ~height:toolbar_button_size ~padding:0 ~border_width:0
              ~corner_radius:6 ~background:"transparent" ~style:pdf_button_style
              ~tooltip:label ~disabled:(reactive (unavailable name) source) ~on_press []
      in
      let id = mount context ?parent
        (Ui_components.with_props
           [ Ui_components.Prop.position `absolute
           ; Ui_components.Prop.hover_background "rgba(128,128,128,0.18)"
           ; Ui_components.Prop.cursor `pointer ]
           (Ui_parts.float_prop Lui_protocol.InsetTop
              ~value:(reactive (inset fst) source)
              (Ui_parts.float_prop Lui_protocol.InsetRight
                 ~value:(reactive (inset snd) source) control)))
      in
      button_node := id;
      id))

let pager_el source : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let open Lui_elements in
  let draft = Signal.state context.Lui_ui.ui_scheduler None in
  let draft_s = Signal.value draft in
  let set_draft value = Runtime.signal_set draft value in
  let page_version v = v.instance, v.page, v.page_request in
  let draft_for v = function
    | Some (version, input) when version = page_version v -> Some input
    | _ -> None
  in
  let input_node = ref 0 in
  let select_page _ =
    match get_view (), Dom_ext.active_element () with
    | Some ({ pager_layout = Some layout; _ } as view), Some element
      when Dom_ext.node_id_of element = Some !input_node
           && Option.is_none (draft_for view (Runtime.signal_get draft)) ->
        Dom_ext.set_selection_range element 0 (String.length (string_of_int layout.page_count))
    | _ -> ()
  in
  let on_input value =
    Option.iter (fun view -> set_draft (Some (page_version view, value))) (get_view ())
  in
  let submit () =
    (match get_view () with
     | Some ({ pager_layout = Some layout; _ } as view) ->
         Option.iter persist_page
           (Option.bind (draft_for view (Runtime.signal_get draft))
              (page_entry ~page_count:layout.page_count))
     | _ -> ());
    set_draft None
  in
  let layout_field ~default f v = Option.fold ~none:default ~some:f (pager_layout_of_view v) in
  let page_input = Lui_elements.custom (fun ctx parent ->
    let node =
      Lui_elements.mount ctx ?parent (Ui_parts.string_prop Lui_protocol.FontSize ~value:"11px"
         (Ui_components.input ~key:"pdf-page-input"
            ~accessibility_identifier:"native-pdf-page-input"
            ~label:(I18n.t "pdf/go-to-page") ~width:34 ~height:22
            ~padding_horizontal:3 ~padding_vertical:0 ~border_color:panel_border
            ~text:(reactive (fun view draft ->
                match view with
                | Some ({ page; pager_layout = Some layout; _ } as view) ->
                    (match draft_for view draft with
                     | Some input -> input
                     | None -> string_of_int (min page layout.page_count))
                | _ -> "") source draft_s)
            ~on_input ~on_submit:submit []))
    in
    input_node := node;
    node)
  in
  Lui_elements.mount context ?parent (Ui_components.with_props [ Ui_components.Prop.position `absolute ]
     (Ui_parts.float_prop Lui_protocol.InsetTop
        ~value:(reactive (layout_field ~default:0. (fun layout -> float layout.top)) source)
        (Ui_parts.float_prop Lui_protocol.InsetRight
           ~value:(reactive (layout_field ~default:0. (fun layout -> float layout.right)) source)
           (row ~key:"pdf-pager" ~width:pager_width ~height:28 ~main:`center ~cross:`center ~gap:3
              ~on_pointer_up:select_page
              [ page_input
              ; text ~key:"pdf-page-count" ~font_size:"11px"
                  ~value:(reactive (layout_field ~default:"" (fun layout -> "/ " ^ string_of_int layout.page_count)) source)
                  [] ])))))

let bounds_of_view = function
  | Some { panel = (Finder (bounds, _) | Outline (bounds, _) | Settings (bounds, _)); _ } -> bounds
  | _ -> { top = 0; width = 0; height = 0 }

let panel_box source width children =
  let open Lui_elements in
  let right view =
    match toolbar_position "close" view with
    | Some (_, inset) -> int_of_float inset + close_icon_inset
    | None -> 0
  in
  align `top_trailing
    (Ui_parts.int_prop Lui_protocol.WidthValue
       ~value:(reactive (fun v -> min width (bounds_of_view v).width) source)
       (Ui_parts.int_prop Lui_protocol.MarginTop
          ~value:(reactive (fun v -> (bounds_of_view v).top) source)
          (Ui_parts.int_prop Lui_protocol.MarginRight ~value:(reactive right source)
             (column ~key:"pdf-panel" ~accessibility_identifier:"native-pdf-panel"
                ~background:panel_surface ~border_color:panel_border
                ~border_width:1 ~corner_radius:8 ~padding:8 ~gap:4 children))))

let panel_icon ?(width = 26) name label on_press =
  Lui_elements.button ~key:name ~text:"" ~variant:`ghost ~width ~height:26
    ~padding:0 ~label ~tooltip:label ~on_press
    [ Icons.icon ~size:15. name ]

let utf8_length s =
  let count = ref 0 in
  String.iter (fun c -> if Char.code c land 0xc0 <> 0x80 then incr count) s;
  !count

let wrap_balanced_label value =
  let total = utf8_length value in
  if total <= 30 then value
  else begin
    let best = ref None in
    let best_distance = ref max_int in
    let seen = ref 0 in
    String.iteri
      (fun index c ->
        if Char.code c land 0xc0 <> 0x80 then begin
          if c = ' ' then begin
            let distance = abs ((2 * !seen) - total) in
            if !seen > 0 && distance < !best_distance then begin
              best := Some index;
              best_distance := distance
            end
          end;
          incr seen
        end)
      value;
    match !best with
    | Some space ->
        String.sub value 0 space ^ "\n"
        ^ String.sub value (space + 1) (String.length value - space - 1)
    | None -> value
  end

let settings_el source =
  let open Lui_elements in
  let theme name label background foreground =
    let selected _ = Pdf_state.viewer_theme () = name in
    let label = I18n.t label in
    button ~style:pdf_button_style ~key:name ~label ~text:"" ~width:30 ~height:30
      ~corner_radius:15 ~padding:0 ~background ~border_width:1 ~border_color:"#71717a" ~tooltip:label
      ~selected:(reactive selected source) ~autofocus:(name = "light")
      ~on_press:(fun () -> set_flag "theme" name)
      [ if_ ~test:(reactive selected source)
          (icon ~name:(Icons.name_ref "check") ~point_size:14 ~foreground []) ]
  in
  let flag name label checked =
    let label = I18n.t label in
    let style = Slot_style.(merge pdf_button_style (typography ~font_size:"12px" ())) in
    checkbox ~style ~key:name ~text:(wrap_balanced_label label) ~label ~height:34
      ~checked:(reactive (fun _ -> checked ()) source)
      ~on_toggle:(fun checked -> set_flag name (bool_str checked)) []
  in
  let metadata () =
    Option.iter (fun v ->
      match v.panel with
      | Settings (_, opener) -> set_panel_view ?focus:opener (command (close_panel v) "metadata" [])
      | _ -> ()) (get_view ())
  in
  panel_box source 260
    [ Ui_parts.int_prop Lui_protocol.HeightValue
        ~value:(reactive (fun v -> max 1 (min 188 ((bounds_of_view v).height - 16))) source)
        (scroll
           [ column ~gap:4
               [ row ~main:`space_between ~padding_horizontal:16 ~height:32
                   [ theme "light" "pdf/theme-light" "#ffffff" "#3f3f46"
                   ; theme "warm" "pdf/theme-warm" "#f9efdb" "#3f3f46"
                   ; theme "dark" "pdf/theme-dark" "#0a4251" "#ffffff" ]
               ; flag "dashed" "pdf/toggle-dashed" Pdf_state.area_dashed
               ; flag "colored" "pdf/hl-block-colored" Pdf_state.hl_colored
               ; flag "automenu" "pdf/auto-open-context-menu" Pdf_state.auto_open_ctx
               ; button ~style:pdf_button_style ~key:"metadata" ~variant:`ghost ~height:28
                   ~text:(I18n.t "pdf/doc-metadata") ~text_alignment:`start ~on_press:metadata []
               ] ])
    ]

let finder_of_view = function
  | Some { panel = Finder (_, finder); _ } -> finder
  | _ -> empty_finder

let finder_el source =
  let open Lui_elements in
  let update_draft text = update_view (set_find_draft text) in
  let result = function
    | Some { panel = Finder (_, { result = Some (_, 0); _ }); _ } ->
        text ~key:"pdf-find-empty" ~font_size:"12px" ~foreground:"var(--lx-red-11, #dc2626)"
          ~value:(I18n.t "pdf/not-found") []
    | Some { panel = Finder (_, { result = Some (pos, total); draft; _ }); _ } ->
        text ~key:"pdf-find-count" ~font_size:"12px"
          ~value:(I18n.sub (I18n.t "pdf/find-results") [ string_of_int pos; string_of_int total; draft ]) []
    | _ -> spacer ~height:0 []
  in
  panel_box source 346
    [ row ~cross:`center ~gap:2
        [ Ui_components.input ~key:"pdf-find-input"
            ~accessibility_identifier:"native-pdf-find-input"
            ~label:(I18n.t "pdf/search") ~placeholder:(I18n.t "pdf/search-placeholder")
            ~grow:1. ~min_width:40 ~height:28 ~padding_horizontal:6 ~autofocus:true
            ~text:(reactive (fun v -> (finder_of_view v).draft) source)
            ~on_input:update_draft ~on_submit:(fun _ -> submit_search ~previous:false) []
        ; if_ ~test:(reactive (fun v -> String.trim (finder_of_view v).draft <> "") source)
            (panel_icon "arrow-back" (I18n.t "pdf/enter-to-search") (fun () -> submit_search ~previous:false))
        ; button ~key:"pdf-find-case" ~text:"Aa" ~variant:`ghost ~width:28 ~height:26 ~padding:0
            ~label:(I18n.t "search.find-in-page/match-case")
            ~tooltip:(I18n.t "search.find-in-page/match-case")
            ~selected:(reactive (fun v -> (finder_of_view v).match_case) source)
            ~background:(reactive (fun v -> if (finder_of_view v).match_case then panel_active else "transparent") source)
            ~on_press:(fun () -> update_view (fun v -> search_view v ~previous:false ~toggle_case:true)) []
        ; panel_icon "chevron-up" (I18n.t "ui/previous") (fun () -> submit_search ~previous:true)
        ; panel_icon "chevron-down" (I18n.t "ui/next") (fun () -> submit_search ~previous:false)
        ; panel_icon "x" (I18n.t "ui/close") (fun () -> dismiss_panel close_panel)
        ]
    ; reactive result source
    ]

let rec bookmark_rows depth bookmarks =
  List.mapi
    (fun index bookmark ->
      Lui_elements.custom (fun context parent ->
        let open Lui_elements in
        let expanded = Signal.state context.Lui_ui.ui_scheduler false in
        let expanded_s = Signal.value expanded in
        Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal expanded_s);
        let arrow =
          if bookmark.children = [] then spacer ~width:26 ~grow:0. []
          else
            button ~style:pdf_button_style ~key:"toggle" ~text:"" ~variant:`ghost
              ~width:26 ~height:26 ~padding:0
              ~label:bookmark.title
              ~on_press:(fun () -> Signal.set expanded (not (Signal.get_state expanded)))
              [ reactive (fun expanded -> Icons.icon ~size:14.
                    (if expanded then "chevron-down" else "chevron-right")) expanded_s ]
        in
        let title =
          match bookmark.destination with
          | Some target ->
              button ~style:pdf_button_style ~key:"destination" ~text:bookmark.title ~text_alignment:`start
                ~variant:`ghost ~grow:1. ~height:26 ~padding_horizontal:4
                ~on_press:(fun () -> goto_bookmark target) []
          | None -> text ~key:"title" ~padding_horizontal:4 ~font_size:"12px" ~value:bookmark.title []
        in
        Lui_elements.mount context ?parent (column ~key:(string_of_int index)
          [ row ~cross:`center ~margin_left:(min 128 (depth * 14)) [ arrow; title ]
          ; if_ ~test:expanded_s
              (column ~key:"children" (bookmark_rows (depth + 1) bookmark.children))
          ])))
    bookmarks

let highlight_outline_items view_s =
  let highlights = function
      | Some v ->
          List.filter_map
            (fun (hl : Model.hl) ->
              Option.map (fun id -> id, hl, List.assoc_opt id v.image_paths) hl.hl_id)
            (List.stable_sort (fun (a : Model.hl) b -> Int.compare a.hl_page b.hl_page) v.hls)
      | None -> []
  in
  Lui_elements.keyed ~source:(reactive highlights view_s) ~key:(fun (id, _, _) -> id) ~cmp:String.compare
    ~mount:(fun item_s ->
      reactive (fun (id, hl, image_path) ->
        let open Lui_elements in
        let r, g, b, _ = highlight_rgba (Option.value hl.Model.hl_color ~default:"yellow") in
        let page = I18n.sub (I18n.t "pdf/page-label") [ string_of_int hl.hl_page ] in
        list_item ~key:id ~padding:7
          ~background:(reactive (function
              | Some { panel = Outline (_, { active_highlight = Some active; _ }); _ } when id = active -> panel_active
              | _ -> "transparent") view_s)
          ~on_press:(fun () -> goto_panel_highlight id)
          ~on_double_press:(fun () -> open_panel_highlight id)
          [ column ~gap:4 ~grow:1. ~min_width:0 ~cross:`stretch
            [ row ~gap:6 ~cross:`center
              [ box ~width:8 ~height:8 ~corner_radius:4
                  ~background:(Printf.sprintf "#%02x%02x%02x" r g b) []
              ; text ~grow:1. ~font_size:"12px" ~value:page []
              ; panel_icon "external-link" (I18n.t "pdf/linked-ref") (fun () -> open_panel_highlight id)
              ]
          ; (match hl.hl_image, image_path with
             | Some _, Some path ->
                 Lui_elements.image ~url:(Platform_native.resource_url path)
                   ~max_height:120 ~alt:page []
             | Some _, None -> spacer ~height:0 []
             | None, _ -> text ~font_size:"12px" ~value:hl.hl_text [])
            ] ])
        item_s)

let outline_el source ~focus_contents bookmarks =
  let open Lui_elements in
  let is_highlights = function
    | Some { panel = Outline (_, o); _ } -> o.highlights_tab
    | _ -> false
  in
  let tab key label show_highlights =
    button ~style:pdf_button_style ~key ~text:(I18n.t label) ~variant:`ghost ~height:28 ~grow:1.
      ~autofocus:(focus_contents && not show_highlights)
      ~selected:(reactive (fun v -> is_highlights v = show_highlights) source)
      ~background:(reactive (fun v -> if is_highlights v = show_highlights then panel_active else "transparent") source)
      ~on_press:(fun () ->
        update_view (fun v ->
          match v.panel with
          | Outline (bounds, o) -> { v with panel = Outline (bounds, { o with highlights_tab = show_highlights }) }
          | _ -> v)) []
  in
  panel_box source outline_width
    [ row ~gap:4
        [ tab "contents" "page/contents" false; tab "highlights" "pdf/highlights" true ]
    ; reactive ~equal:(fun before after -> is_highlights before = is_highlights after) (fun view ->
        let highlights = is_highlights view in
        Ui_parts.int_prop Lui_protocol.MaxHeight
          ~value:(reactive (fun v -> max 48 (min 358 ((bounds_of_view v).height - 48))) source)
          (scroll
             [ column ~gap:2
                 (if highlights then [ highlight_outline_items source ]
                  else if bookmarks = [] then
                    [ text ~padding:8 ~font_size:"12px" ~value:(I18n.t "pdf/no-outlines") [] ]
                  else bookmark_rows 0 bookmarks) ]))
        source
    ]

let viewer_el ~toolbar_left : Lui_elements.t =
 Lui_elements.scoped (fun context ->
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
          let attrs = Logseq_el.own context (Signal.map2 (fun view left ->
              let fields = match view with
                | Some v -> attrs_of_view v
                | None -> []
              in
              Lui_protocol.StringValue
                (Logseq_el.attrs_json (("toolbar_left", string_of_int left) :: fields)))
              view_s toolbar_left) in
          let canvas =
            Logseq_el.el ~tag:"pdf" ~events ~on_dom_event
              ~ext_props:
                [ "grow", Lui_protocol.FloatValue 1.
                ; "font-size", Lui_protocol.FloatValue 11. ]
              ~attrs_signal_v:attrs
              []
          in
          let panel_shape = function
            | Some { panel = Finder _; _ } -> `Finder
            | Some { panel = Outline (_, outline); _ } ->
                `Outline (outline.bookmarks, Option.is_some outline.return_focus)
            | Some { panel = Settings _; _ } -> `Settings
            | _ -> `Closed
          in
          Lui_elements.overlay ~key:"pdf-viewer" ~grow:1.
            ([ Lui_elements.column ~grow:1. [ canvas ] ]
             @ List.map (toolbar_button view_s) toolbar_actions
             @ [ Lui_elements.if_ ~test:(reactive (fun view -> Option.is_some (pager_layout_of_view view)) view_s)
                (pager_el view_s)
            ; reactive ~equal:(fun before after -> panel_shape before = panel_shape after) (fun view -> match panel_shape view with
                | `Closed -> Lui_elements.spacer ~height:0 []
                | `Finder -> finder_el view_s
                | `Settings -> settings_el view_s
                | `Outline (bookmarks, focus_contents) -> outline_el view_s ~focus_contents bookmarks)
                view_s
               ])) (asset_signal context)))

let tab_view uuid =
  Lui_elements.scoped (fun context ->
    let previous = !Pdf_state.current in
    let repo = Runtime.repo () in
    Signal.on_dispose context.ui_scope (fun () ->
      if Runtime.repo () = repo then Pdf_state.set_current previous);
    Pdf_state.set_current None;
    let active () = Ui_effect.alive context.ui_scope && Runtime.repo () = repo in
    let missing () =
      Toast.error (I18n.t1 "pdf/missing-file-error" uuid);
      close_viewer () in
    ignore ((let* wire = Properties_data.entity_by_uuid uuid in
      if active () then (
        let block = Decode.block_of_wire (Properties_data.untag wire) in
        if block.block_asset_type = Some "pdf" then
          Pdf_assets.open_pdf_file ~shift:false ~uuid ~ext:"pdf" ~b:block
        else missing ());
      Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
         if active () then (
           Ui_services.log_error ("Cannot load PDF tab", error);
           missing ());
         Js.Promise.resolve ()));
    viewer_el ~toolbar_left:(Signal.constant context.ui_scheduler 0))

let container_el ~key ~id ~toolbar_left : Lui_elements.t =
  Lui_elements.scoped (fun context ->
    Lui_elements.column ~key ~accessibility_identifier:id
     ~grow:(reactive (fun ao -> if Option.is_some ao then (if popout_mode () then 1. else inline_pdf_grow) else 0.)
              (asset_signal context))
     [ viewer_el ~toolbar_left ])

let install () =
  Pdf_state.highlight_request :=
    (fun hl ->
      update_view (fun v ->
          Pdf_state.ref_hl := None;
          { v with page = hl.Model.hl_page; page_request = v.page_request + 1;
              ref_hl = highlight_jump hl
          ; rev = v.rev + 1 }));
  Pdf_state.open_request :=
    (fun a ->
      incr load_generation;
      set_view None;
      Pdf_assets.publish_current_asset a);
  Render_inline.pdf_link_press := Pdf_assets.open_inline_pdf;
  Render_inline.pdf_link_new_window_press := Some Pdf_assets.open_inline_pdf_in_new_window;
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
