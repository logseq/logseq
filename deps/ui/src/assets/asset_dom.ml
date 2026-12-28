(* Asset blocks — hidden upload input + pfs storage + image render with
   lightbox / resize handles / action menu.
   Mirrors cljs components/block.cljs asset-cp / resizable-image /
   open-lightbox! and handler/editor/assets.cljs db-based-save-assets! /
   delete-asset-of-block!. *)

open Promise_ext
module S = Editor_state
module W = Wire
module B = Web_dom
module A = Asset_store

open Lui_elements

let dom = Logseq_el.el
let repo = Runtime.repo

(* ---------- raw externals ---------- *)

external file_size : Js.Json.t -> float = "size" [@@mel.get]

type lightbox

external new_lightbox : Js.Json.t -> lightbox = "PhotoSwipeLightbox"
  [@@mel.new] [@@mel.scope "window"]

external lb_init : lightbox -> unit = "init" [@@mel.send]
external lb_open : lightbox -> int -> unit = "loadAndOpen" [@@mel.send]

external pswp_module : Js.Json.t Js.Undefined.t = "PhotoSwipe"
  [@@mel.scope "window"]

(* cljs preview-images! keeps the live lightbox on
   window.photoLightbox *)
let set_photo_lightbox : lightbox -> unit =
  [%mel.raw "function (lb) { window.photoLightbox = lb }"]

(* PhotoSwipe intentionally ignores close while its opening transition is
   running, but its close control is already visible then. Wrap public close
   so direct and programmatic requests queue centrally. Keyboard and pointer
   close gestures are not even bound while opening, so forward only those
   explicit close inputs into the same close path. *)
let install_opening_close_queue : lightbox -> unit = [%mel.raw {|
  function (lb) {
    const patchClose = () => {
      const pswp = lb.pswp;
      if (!pswp || pswp.__logseqCloseQueue) return;
      const close = pswp.close.bind(pswp);
      let queued = false;
      const flush = () => {
        pswp.off('openingAnimationEnd', flush);
        if (!queued) return;
        queued = false;
        setTimeout(() => pswp.close(), 0);
      };
      pswp.on('openingAnimationEnd', flush);
      pswp.close = () => {
        if (pswp.opener?.isOpening && !pswp.isDestroying) queued = true;
        else close();
      };
      pswp.__logseqCloseQueue = true;
    };

    let boundElement = null;
    const isOpening = () => !!lb.pswp?.opener?.isOpening;
    const closeFromInput = event => {
      event.preventDefault();
      event.stopPropagation();
      if (event.stopImmediatePropagation) event.stopImmediatePropagation();
      lb.pswp?.close();
    };

    const pointerReleaseEvent = window.PointerEvent ? 'pointerup' : 'mouseup';
    let mouseRelease = false;
    const onPointerRelease = event => {
      // Upstream applies image/backdrop click actions only to mouse release.
      mouseRelease = !event.pointerType || event.pointerType === 'mouse';
    };
    const onClick = event => {
      const wasMouseRelease = mouseRelease;
      mouseRelease = false;
      if (!isOpening() || !wasMouseRelease) return;
      const target = event.target;
      const pswp = lb.pswp;
      const options = pswp?.options;
      if (!target?.classList || !options) return;
      const classes = target.classList;
      const backdrop = (classes.contains('pswp__item') || classes.contains('pswp__zoom-wrap'))
        && options.bgClickAction === 'close';
      let imageClose = false;
      if (classes.contains('pswp__img')) {
        const slide = pswp.currSlide;
        const zoomLevels = slide?.zoomLevels;
        const canZoom = slide?.isZoomable?.()
          && zoomLevels && zoomLevels.secondary !== zoomLevels.initial;
        imageClose = options.imageClickAction === 'close'
          || (options.imageClickAction === 'zoom-or-close'
              && options.clickToCloseNonZoomable && !canZoom);
      }
      if (backdrop || imageClose) closeFromInput(event);
    };

    const onKeydown = event => {
      const options = lb.pswp?.options;
      if (!isOpening() || !options?.escKey || event.key !== 'Escape'
          || event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return;
      closeFromInput(event);
    };

    const unbind = () => {
      if (!boundElement) return;
      boundElement.removeEventListener(pointerReleaseEvent, onPointerRelease, true);
      boundElement.removeEventListener('click', onClick, true);
      document.removeEventListener('keydown', onKeydown, true);
      boundElement = null;
    };
    const bind = () => {
      patchClose();
      const pswp = lb.pswp;
      if (!pswp?.element || boundElement) return;
      boundElement = pswp.element;
      boundElement.addEventListener(pointerReleaseEvent, onPointerRelease, true);
      boundElement.addEventListener('click', onClick, true);
      document.addEventListener('keydown', onKeydown, true);
    };

    lb.on('beforeOpen', patchClose);
    lb.on('afterInit', bind);
    lb.on('openingAnimationEnd', unbind);
    lb.on('destroy', unbind);
  }
|}]

let qs_all = Web_dom.query_selector_all_arr

(* ---------- upload pipeline ---------- *)

let image_exts =
  [ "gif"; "svg"; "jpeg"; "ico"; "png"; "jpg"; "bmp"; "webp"; "avif"; "cr2"
  ; "jxl"; "heic"; "heif" ]

let is_image ext = List.mem ext image_exts

let mime_of_ext = function
  | "png" -> "image/png"
  | "jpg" | "jpeg" -> "image/jpeg"
  | "gif" -> "image/gif"
  | "webp" -> "image/webp"
  | "bmp" -> "image/bmp"
  | "svg" -> "image/svg+xml"
  | "ico" -> "image/x-icon"
  | "avif" -> "image/avif"
  | "heic" -> "image/heic"
  | "heif" -> "image/heif"
  | "jxl" -> "image/jxl"
  | "cr2" -> "image/x-canon-cr2"
  | _ -> "application/octet-stream"

let ext_of_name name =
  match String.rindex_opt name '.' with
  | Some i when i > 0 ->
      String.lowercase_ascii
        (String.sub name (i + 1) (String.length name - i - 1))
  | _ -> ""

let title_of_name name ext =
  let base = Filename.basename name in
  let n =
    if ext <> "" && String.length base > String.length ext + 1
    then String.sub base 0 (String.length base - String.length ext - 1)
    else base
  in
  (* cljs asset-name->title: a file literally named "image.*" gets a
     timestamp title (date/get-date-time-string-2 → yyyy-MM-dd-HH-mm-ss) *)
  if n = "image" then
    let f = Dates.fields (Dates.date_now ()) in
    Printf.sprintf "%04d-%02d-%02d-%02d-%02d-%02d" f.year f.month f.day
      f.hours f.minutes f.seconds
  else n

let find_by_checksum ~upload checksum k =
  let repo = upload.Editor_actions.upload_repo in
  (let* w =
    Runtime.invoke2 "thread-api/q" (W.String repo)
      (W.Array
         [ Editor_actions.asset_checksum_query upload
         ; W.String checksum ])
  in
  let* v =
    Js.Promise.resolve
      ( match
          ( W.map_get_uuid w "block/uuid"
          , W.map_get_string w "block/title"
          , W.map_get_string w "logseq.property.asset/type" )
      with
      | Some u, Some t, Some asset_type -> Some (u, t, asset_type)
      | _ -> None )
  in
  k v)
  |> Js.Promise.catch (fun _ -> k None)

(* cljs new-asset-block — the block/tags ident resolves through
   db/ident uniqueness in the worker *)
let asset_block_map ~block_id ~title ~ext ~size ~checksum =
  W.Map
    [ W.String "block/uuid", W.Uuid block_id
    ; W.String "block/title", W.String title
    ; W.String "logseq.property.asset/type", W.String ext
    ; W.String "logseq.property.asset/size", W.Int64 (Int64.of_float size)
    ; W.String "logseq.property.asset/checksum", W.String checksum
    ; W.String "block/tags", W.Array [ W.Keyword "logseq.class/Asset" ] ]

(* A checksum hit means the selected bytes are authoritative for the
   content-addressed asset. Write them under the existing asset UUID as well:
   if an interrupted upload or crash lost/partially wrote the payload, the
   user's natural retry (uploading the same file again) repairs the canonical
   file instead of only inserting another reference. *)
let repair_duplicate_asset_payload ~upload ~uuid ~asset_type ~u8 =
  if asset_type = "" then Js.Promise.resolve ()
  else
    let* () =
      A.write_asset ~repo:upload.Editor_actions.upload_repo
        ~name:(uuid ^ "." ^ asset_type) ~u8
    in
    ignore
      (Runtime.invoke2 "thread-api/db-sync-retry-asset-upload"
         (W.String upload.Editor_actions.upload_repo) (W.String uuid)
       |> Js.Promise.catch (fun error ->
            Ui_services.log_error ("Asset upload retry scheduling failed", error);
            Js.Promise.resolve Wire.Nil));
    Js.Promise.resolve ()

(* one file -> block map option; writes the pfs file on the way. idx=0
   reuses the editing block's uuid when its content is empty
   (cljs empty-target?) *)
let asset_of_file ~upload ~idx ~collected f =
  Editor_actions.check_asset_upload upload;
  let name = B.file_name f in
  let ext = ext_of_name name in
  let title = title_of_name name ext in
  let size = file_size f in
  if ext = "" then (
    Toast.error (I18n.tf "asset/invalid-ext-error" [ name ]);
    Js.Promise.resolve None)
  else
    let* buf = B.file_buffer f in
    Editor_actions.check_asset_upload upload;
    let u8 = Js.Typed_array.Uint8Array.fromBuffer buf () in
    let* checksum = A.sha256_hex u8 in
    Editor_actions.check_asset_upload upload;
    if Option.is_some upload.upload_property &&
       List.exists (fun block -> W.map_get_string block "logseq.property.asset/checksum"
                                 = Some checksum) collected then
      Js.Promise.resolve None
    else find_by_checksum ~upload checksum (function
      | Some (uuid, _, asset_type) when Option.is_some upload.upload_property ->
          let* () = repair_duplicate_asset_payload ~upload ~uuid ~asset_type ~u8 in
          Js.Promise.resolve (Some (W.Uuid uuid))
      | Some (uuid, t, asset_type) ->
          let* () = repair_duplicate_asset_payload ~upload ~uuid ~asset_type ~u8 in
          if Editor_actions.asset_upload_current upload then
            Toast.warning (I18n.asset_already_exists t uuid);
          (* cljs existing-asset-ref-block: duplicate uploads still insert a
             reference block pointing at the already stored asset. *)
          let block_id =
            match idx = 0, upload.upload_empty with
            | true, true -> upload.upload_target
            | _ -> Ui_services.env_random_uuid ()
          in
          Js.Promise.resolve
            (Some
               (W.Map
                  [ W.String "block/uuid", W.Uuid block_id
                  ; W.String "block/title", W.String ("[[" ^ uuid ^ "]]") ]))
      | None ->
          Editor_actions.check_asset_upload upload;
          let block_id =
            match idx = 0, upload.upload_empty with
            | true, true -> upload.upload_target
            | _ -> Ui_services.env_random_uuid ()
          in
          let* () =
            A.write_asset ~repo:upload.upload_repo
              ~name:(block_id ^ "." ^ ext) ~u8
          in
          Js.Promise.resolve
            (Some
               (asset_block_map ~block_id ~title ~ext
                  ~size ~checksum)))

let collect_files upload files =
  let rec go i acc =
    if i >= Array.length files then Js.Promise.resolve (List.rev acc)
    else
      let* v = asset_of_file ~upload ~idx:i ~collected:acc files.(i) in
      match v with Some b -> go (i + 1) (b :: acc)
    | None -> go (i + 1) acc
  in
  go 0 []

(* cljs db-based-save-assets! — target = edit block when it exists
   (sibling? + replace-empty-target? both true, bottom? true); else the
   drop-target block as a sibling, else the current page. *)
let upload_files ?upload ?drop_target (files : Js.Json.t array) =
  let upload = match upload with
    | Some upload -> Some upload
    | None -> Editor_actions.capture_asset_upload ?drop_target () in
  match upload with
  | Some upload when Array.length files > 0 && Editor_actions.asset_upload_current upload ->
      ignore ((let* blocks = collect_files upload files in
        Editor_actions.commit_uploaded_assets upload blocks)
        |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("Asset upload failed", error);
          if Editor_actions.asset_upload_current upload then
            Toast.error (I18n.t1 "ui/error-boundary-error" "asset-upload:failed");
          Js.Promise.resolve ())
        |> Editor_actions.track_asset_upload upload)
  | _ -> ()

(* cljs image-uploader hid an <input type=file> per editor; here the
   picker is imperative — a transient input via the open-file-picker
   op, no persistent node in the tree. Both the slash command and
   editor_actions.trigger_asset_upload go through this. *)
let upload_picked_files upload files =
  (* The change event is the user's confirmation. Native pickers can steal
     window focus and end the captured editor session before this callback;
     route/repo and competing-editor staleness checks still apply. *)
  upload_files ~upload:{ upload with Editor_actions.upload_confirmed = true } files

let pick_property_files ~multiple upload =
  Web_dom.open_file_picker ~multiple (upload_picked_files upload)

let pick_files () =
  Option.iter (fun upload -> Web_dom.open_file_picker (upload_picked_files upload))
    (Editor_actions.capture_asset_upload ())

(* ---------- lightbox ---------- *)

(* lightbox/preview-images! — shared by asset imgs and pdf .hl-area imgs *)
let preview_images items =
  match Js.Undefined.toOption pswp_module with
  | None -> ()
  | Some m ->
      let opts =
        B.json_props
          [ "dataSource", Js.Json.array items
          ; "pswpModule", m
          ; "showHideAnimationType", B.str_to_json "fade" ]
      in
      let lb = new_lightbox opts in
      set_photo_lightbox lb;
      install_opening_close_queue lb;
      lb_init lb;
      lb_open lb 0

let open_lightbox clicked =
  let imgs = qs_all ".asset-container img" in
  let n = Array.length imgs in
  if n > 0 then begin
    let rec find i =
      if i >= n then 0
      else if imgs.(i) == clicked then i
      else find (i + 1)
    in
    let idx = find 0 in
    let items =
      Array.init n (fun j ->
          let img = imgs.((idx + j) mod n) in
          let src =
            Option.value (B.el_get_attr img "src") ~default:""
          in
          B.json_props
            [ "src", B.str_to_json src
            ; "w", B.str_to_json (Printf.sprintf "%.0f" (B.el_nat_width img))
            ; "h", B.str_to_json (Printf.sprintf "%.0f" (B.el_nat_height img)) ])
    in
    preview_images items
  end

(* ---------- resize ---------- *)

let finish_drag uuid w =
  B.doc_rm_class "is-resizing-buf";
  ignore
    (Outliner_ops.apply_and_refresh
       ~opts:(Outliner_ops.op_opts "set-block-property")
       [ Outliner_ops.set_block_property uuid
           "logseq.property.asset/resize-metadata"
           (W.Map [ W.Keyword "width", W.Int (int_of_float w) ]) ])

(* resize gesture width: centered images grow symmetrically around the
   column center, so one side of pointer travel maps to twice the width
   delta; the 60px floor matches the cljs resize handler *)
let drag_width ~centered ~side ~start_x ~x ~start_w =
  let dx =
    (if side = `Left then start_x -. x else x -. start_x)
    *. (if centered then 2. else 1.)
  in
  max 60. (start_w +. dx)

let start_drag ~scope ~side ~centered ~instance ~uuid ~start_x =
  match B.query_selector ("#asset-resize-" ^ instance) with
  | None -> ()
  | Some box -> (
      match B.el_query box ".lui-image", Runtime.capture_reload_origin () with
      | Some frame, Some origin when not (Ui_services.env_publishing ()) ->
          let start_w = B.el_offset_width frame in
          let start_h = B.el_offset_height frame in
          (* the outer alignment row positions a fixed-width column; unless
             the column (and its wrap row) track the same live width, a
             centered preview keeps its left edge pinned during the gesture
             and jumps sideways once the saved width re-centers it. The
             column gets width only — its height stays auto so the action
             bar below the image is not clipped. *)
          let width_only =
            match B.query_selector ("#asset-col-" ^ instance) with
            | Some el -> [ el ]
            | None -> []
          in
          let sized =
            [ box; frame ]
            @ (match B.query_selector ("#asset-row-" ^ instance) with
               | Some el -> [ el ]
               | None -> [])
          in
          let original = List.map (fun el ->
            el, B.el_style_get_property el "width", B.el_style_get_property el "height")
            (width_only @ sized) in
          let width = ref start_w in
          let active = ref true in
          let current () =
            not (Signal.scope_is_disposed scope)
            && Runtime.reload_origin_current origin
            && B.el_is_connected box
            && not (Ui_services.env_publishing ())
          in
          B.doc_add_class "is-resizing-buf";
          let rec stop () =
            if !active then begin
              active := false;
              B.remove_window_listener "pointermove" on_move;
              B.remove_window_listener "pointerup" on_up;
              B.remove_window_listener "pointercancel" on_cancel;
              B.doc_rm_class "is-resizing-buf"
            end
          and cancel () =
            if !active then begin
              List.iter (fun (el, w, h) ->
                B.el_style_set_property el "width" w;
                B.el_style_set_property el "height" h) original;
              stop ()
            end
          and on_move ev =
            if not !active || not (current ()) then cancel ()
            else begin
              width := drag_width ~centered ~side ~start_x
                         ~x:(Web_dom.ev_client_x ev) ~start_w;
              let w = string_of_int (int_of_float !width) ^ "px" in
              let h = string_of_int (int_of_float (start_h *. !width /. start_w)) ^ "px" in
              List.iter (fun el ->
                B.el_style_set_property el "width" w) width_only;
              List.iter (fun el ->
                B.el_style_set_property el "width" w;
                B.el_style_set_property el "height" h) sized
            end
          and on_up _ev =
            let save = !active && current () && !width <> start_w in
            if save then begin stop (); finish_drag uuid !width end
            else cancel ()
          and on_cancel _ev = cancel ()
          in
          Signal.on_dispose scope cancel;
          B.add_window_listener "pointermove" on_move;
          B.add_window_listener "pointerup" on_up;
          B.add_window_listener "pointercancel" on_cancel
      | _ -> ())

(* ---------- action menu + delete ---------- *)

let delete_asset uuid =
  (* Leave file lifetime to graph cleanup so undo can restore the image.
     Invalidate the object URL so live references cannot reuse a deleted
     asset's stale rendering; undo resolves a fresh URL from the retained
     asset file. *)
  let ext =
    match S.find uuid with
    | Some b -> Option.value b.Model.block_asset_type ~default:""
    | None -> ""
  in
  if ext <> "" then
    A.clear_url ~repo:(repo ()) ~name:(uuid ^ "." ^ ext);
  ignore
    (let* () =
       Outliner_ops.apply_and_refresh
         [ Outliner_ops.delete_blocks [ uuid ] ]
     in
     (* Deleting the asset rewrites references in open blocks too. The
        broadcast echo can remain deferred while editing, so reconcile the
        clean editor against the spliced operation result immediately. *)
     Outliner_ops.resync_open_editor ())

let align_op uuid alignment =
  Outliner_ops.set_block_property uuid "logseq.property.asset/align"
    (W.Keyword alignment)

let set_align uuid alignment =
  ignore
    (Outliner_ops.apply_and_refresh
       ~opts:(Outliner_ops.op_opts "set-block-property")
       [ align_op uuid alignment ])

let alignment_menu_items uuid align_v =
  let item value label checked =
    Views_popup.MCheckGroup
      ( "asset-align"
      , label
      , checked
      , fun _ -> set_align uuid value )
  in
  [ item "left" (I18n.t "asset/align-left") (align_v = None || align_v = Some "left")
  ; item "center" (I18n.t "asset/align-center") (align_v = Some "center")
  ; item "right" (I18n.t "asset/align-right") (align_v = Some "right")
  ]

let menu_items ~allow_delete uuid (b : Model.block) : Views_popup.menu_item list =
  [ Views_popup.MSub
      ( (I18n.t "asset/align")
      , alignment_menu_items uuid b.Model.block_asset_align )
  ] @ if not allow_delete then [] else
  [ Views_popup.MSep
  ; Views_popup.MItem
      ( (I18n.t "asset/delete")
      , fun () ->
          let repo = Runtime.repo () in
          Dialogs_state.ask ~title:(I18n.t "asset/confirm-delete-image")
            ~desc:"" ~destructive:true ~confirm_label:(I18n.t "asset/delete")
            ~on_confirm:(fun () ->
              if Runtime.repo () = repo then delete_asset uuid) () )
  ]

(* ---------- render ---------- *)

let action_bar ~instance ~allow_delete uuid b : t =
  let identifier = "asset-menu-btn-" ^ instance in
  box ~key:("aab-" ^ uuid)
    [ Ui_components.icon_button ~key:("aabbtn-" ^ uuid) ~variant:`ghost ~size:`icon
        ~label:(I18n.t "ui/show-more")
        ~accessibility_identifier:identifier
        ~icon:(`app "dots-vertical")
        ~on_press:(fun _ ->
          match Ui_services.dom_by_id identifier with
          | Some el ->
              Views_popup.show_menu ~anchor:el
                (menu_items ~allow_delete uuid b)
          | None -> ())
        [] ]

let img_dims (b : Model.block) =
  (* cljs img-metadata: resize-metadata width, else 250 *)
  let w =
    match b.Model.block_asset_resize with
    | Some r -> r
    | None -> 250
  in
  match b.Model.block_asset_width, b.Model.block_asset_height with
  | Some aw, Some ah when aw > 0 && ah > 0 -> (w, max 1 (w * ah / aw))
  | _ -> (w, max 1 (w * 3 / 4))

(* asset render readiness — the img only mounts once the asset file exists
   in pfs (cljs asset-cp renders asset-link only when file-ready?). A per-uuid
   signal flips true when the object URL resolves; remote downloads are
   requested once per uuid and retried on asset-file-write-finish *)
let ready_sigs
    : (string, string * string * bool Signal.state) Hashtbl.t =
  Hashtbl.create 17

let download_requested : (string, string) Hashtbl.t = Hashtbl.create 17

type missing_entry =
  { missing_state : bool Signal.state
  ; mutable missing_eligible : bool
  }

let missing_sigs : (string * string, missing_entry) Hashtbl.t = Hashtbl.create 17

let asset_missing_eligible (b : Model.block) =
  (match b.Model.block_asset_url with
   | Some url -> String.trim url = ""
   | None -> true)
  && not b.Model.block_asset_remote_metadata

let missing_for uuid context eligible : bool Signal.state =
  let key = repo (), uuid in
  match Hashtbl.find_opt missing_sigs key with
  | Some entry ->
      entry.missing_eligible <- eligible;
      if not eligible then Runtime.signal_set entry.missing_state false;
      entry.missing_state
  | None ->
      let state = Signal.state context.Lui_ui.ui_scheduler false in
      Hashtbl.replace missing_sigs key { missing_state = state; missing_eligible = eligible };
      state

let mark_missing repo uuid missing =
  match Hashtbl.find_opt missing_sigs (repo, uuid) with
  | Some entry when entry.missing_eligible || not missing ->
      Runtime.signal_set entry.missing_state (missing && entry.missing_eligible)
  | _ -> ()

(* cljs maybe-request-remote-asset-download! — the worker no-ops when the
   asset lacks remote-metadata or the file already exists *)
let request_remote_download uuid ext =
  let r = repo () in
  if
    r <> "" && ext <> "" && not (Hashtbl.mem download_requested uuid)
  then begin
    Hashtbl.replace download_requested uuid ext;
    ignore
      ((let* _ =
         Runtime.invoke2 "thread-api/db-sync-request-asset-download"
           (W.String r) (W.String uuid)
       in
       Js.Promise.resolve ())
       |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()))
  end

let resolve_img uuid file ext st =
  (* readiness means the object URL is still cached. Deleting or rewriting
     the file invalidates that cache, so a re-resolution first drops the
     sticky true state instead of letting a remount paint an empty URL. *)
  if Runtime.signal_get st then Runtime.signal_set st false;
  ignore
    ((let* _ = A.object_url ~repo:(repo ()) ~name:file ~mime:(mime_of_ext ext) in
     Runtime.signal_set st true;
     mark_missing (repo ()) uuid false;
     Js.Promise.resolve ())
     |> Js.Promise.catch (fun _ ->
            request_remote_download uuid ext;
            mark_missing (repo ()) uuid true;
            Js.Promise.resolve ()))

let ready_for uuid ext context : bool Signal.state =
  match Hashtbl.find_opt ready_sigs uuid with
  | Some (_, _, st) -> st
  | None ->
      let st = Signal.state context.Lui_ui.ui_scheduler false in
      Hashtbl.replace ready_sigs uuid (repo (), ext, st);
      st

let missing_file_warning uuid ext ~on_retry =
  let file = "assets/" ^ uuid ^ "." ^ ext in
  row ~key:("amf-" ^ uuid) ~style_class:"asset-missing-file warning"
    ~cross:`center ~gap:8
    [ icon ~key:"amfi" ~name:(`app "alert-triangle") ~point_size:16 []
    ; text ~key:"amft" ~value:(I18n.t1 "asset/missing-file" file)
        ~font_size:"0.875rem" ~grow:1. ~min_width:0 []
    ; Ui_components.button ~key:"amfr" ~variant:`outline ~size:`sm
        ~icon:(`app "refresh") ~text:(I18n.t "asset/reload-file")
        ~label:(I18n.t "asset/reload-file") ~on_press:on_retry [] ]

(* record asset/width+height once the img decodes — cljs measure-image! *)
let measure_on_load ~instance uuid (b : Model.block) =
  if Ui_services.env_publishing () then () else
  match b.Model.block_asset_width, b.Model.block_asset_height with
  | Some _, Some _ -> ()
  | _ -> (
      (* #asset-img-<instance> ids the .lui-image wrapper; the pixels img
         inside carries the natural size *)
      match B.query_selector ("#asset-img-" ^ instance ^ " .lui-image-pixels")
      with
      | Some img when B.el_nat_width img > 0. && B.el_nat_height img > 0. ->
          ignore
            (Outliner_ops.apply_maintenance
               ~options:
                 (W.Map
                    [ W.Keyword "db-sync/history-transparent?", W.Bool true ])
               [ Outliner_ops.set_block_property uuid
                   "logseq.property.asset/width"
                   (W.Int (int_of_float (B.el_nat_width img)))
               ; Outliner_ops.set_block_property uuid
                   "logseq.property.asset/height"
                   (W.Int (int_of_float (B.el_nat_height img))) ])
      | _ -> ())

let cached_file_url file =
  match Hashtbl.find_opt A.url_cache (A.cache_key (repo ()) file) with
  | Some url when url <> "" -> Some url
  | _ -> None

let asset_img ~instance uuid (b : Model.block) url : t =
  (* title tooltip is dropped — alt covers the same text; no tooltip
     prop exists on image. #asset-img-<instance> ids the .lui-image wrapper —
     the lightbox and measure paths reach the inner .lui-image-pixels *)
  let w, h = img_dims b in
  Ui_components.with_props [Ui_components.Prop.image_fit `fit] @@
  image ~key:("acimg-" ^ uuid)
    ~accessibility_identifier:("asset-img-" ^ instance)
    ~url ~alt:b.Model.block_title ~loading:`lazy_
    ~referrer_policy:`no_referrer ~width:w ~height:h
    ~corner_radius:4 ~background:Render_inline.image_backdrop
    ~on_load:(fun _ -> measure_on_load ~instance uuid b)
    []

let lightbox_trigger uuid child : t =
 Lui_elements.custom (fun context parent ->
  let node = Lui_elements.mount context ?parent (row ~key:("asset-press-" ^ uuid) [child]) in
  let attr = "data-asset-lightbox-trigger" in
  let occurrence = string_of_int node in
  let on_press _ =
    Option.iter open_lightbox
      (B.query_selector ("[" ^ attr ^ "='" ^ occurrence ^ "'] .lui-image-pixels")) in
  Lui_ui.string_property context node Lui_protocol.DataAttrs
    (Lui_protocol.data_attrs_encode [attr, occurrence]);
  enable context node Lui_protocol.PressEnabled;
  register_press context node on_press;
  node)

let resize_handle ~centered ~instance ~scope ~hovered ~height uuid side : t =
  let cls, alignment = match side with
    | `Left -> "handle-left image-resize", `leading
    | `Right -> "handle-right image-resize", `trailing
  in
  align alignment
    (box ~key:("rh-" ^ uuid ^ (if side = `Left then "l" else "r"))
       ~style_class:cls ~width:6 ~height ~margin_horizontal:5
       ~background:"rgba(0,0,0,0.3)" ~border_color:"#e5e7eb" ~border_width:1
       ~corner_radius:999 ~opacity:(reactive (fun h -> if h then 1. else 0.) hovered)
       ~data_attrs:[("style", "cursor:col-resize;user-select:none;touch-action:none")]
       ~on_pointer_down:(fun ev -> match ev with
         | d ->
             start_drag ~scope ~side ~centered ~instance ~uuid ~start_x:d.Lui_protocol.x) [])

let image_block ?reference uuid (b : Model.block) : t =
  let ext = Option.value b.Model.block_asset_type ~default:"" in
  let file = uuid ^ "." ^ ext in
  Lui_elements.scoped (fun context ->
    let hovered = Signal.state context.Lui_ui.ui_scheduler false in
    let hover value = Runtime.signal_set hovered value in
    (* Repeated references share the stored asset, but each menu and drag
       gesture must target its own mounted image. *)
    let instance = match reference with
      | None -> uuid
      | Some _ -> "ref-" ^ Ui_services.env_random_uuid () in
    let controls = not (Ui_services.env_publishing ()) && reference <> Some Render_inline.Preview in
    let w, h = img_dims b in
    let ready = ready_for uuid ext context in
    let missing = missing_for uuid context (asset_missing_eligible b) in
    let main =
      match b.Model.block_asset_align with
      | Some "center" -> `center
      | Some "right" -> `end_
      | _ -> `start
    in
    (if not (Runtime.signal_get ready) || cached_file_url file = None then
       resolve_img uuid file ext ready);
    (* the lightbox press lives on the img branch only — clicks on the
       action bar (sibling, outside the pressable) must not open it *)
    let image_content () =
      row ~key:("acw-" ^ uuid) ~main
        [ column ~key:("aci-" ^ uuid) ~width:w
            ~accessibility_identifier:("asset-col-" ^ instance)
            ([ reactive (fun r ->
                  match r, cached_file_url file with
                  | true, Some url ->
                    row ~width:w ~height:h
                      ~accessibility_identifier:("asset-row-" ^ instance)
                      [ overlay ~key:("rim-" ^ uuid) ~corner_radius:6 ~width:w ~height:h
                        ~accessibility_identifier:("asset-resize-" ^ instance)
                        ~style_class:"ls-resize-image"
                        ~on_pointer_enter:(fun _ -> hover true)
                        ~on_pointer_leave:(fun _ -> hover false)
                        (lightbox_trigger uuid (asset_img ~instance uuid b url)
                         :: if not controls then [] else
                           let height = max 30 (h * 15 / 100) in
                           List.map (resize_handle ~centered:(main = `center)
                             ~instance ~scope:context.ui_scope
                             ~hovered:(Signal.value hovered) ~height uuid)
                             [`Left; `Right]) ]
                  | _ -> box ~key:"acph" ~width:w ~height:h ~corner_radius:4
                         ~background:Render_inline.image_backdrop [])
                (Signal.value ready)
             ] @ (if controls then [ action_bar ~instance ~allow_delete:(Option.is_none reference) uuid b ] else [])) ]
    in
    (box ~key:("ac-" ^ uuid) ~style_class:"asset-container"
       [ reactive (fun missing ->
             if missing then
               let warning =
                 missing_file_warning uuid ext
                   ~on_retry:(fun _ ->
                     request_remote_download uuid ext;
                     resolve_img uuid file ext ready)
               in
               if controls then
                 row ~key:("amfw-" ^ uuid) ~cross:`center
                   [ box ~key:"amfwb" ~grow:1. ~min_width:0 [ warning ]
                   ; action_bar ~instance ~allow_delete:(Option.is_none reference) uuid b ]
               else warning
             else image_content ())
           (Signal.value missing) ]))

let asset_container uuid b = image_block uuid b

let mime_of_ext ext =
  match ext with
  | "mp3" | "mpeg" -> "audio/mpeg"
  | "ogg" -> "audio/ogg"
  | "wav" -> "audio/wav"
  | "m4a" -> "audio/mp4"
  | "flac" -> "audio/flac"
  | "aac" -> "audio/aac"
  | "wma" -> "audio/x-ms-wma"
  | "mp4" -> "video/mp4"
  | "webm" -> "video/webm"
  | "mov" -> "video/quicktime"
  | "pdf" -> "application/pdf"
  | _ -> "application/octet-stream"

let asset_file_identity name =
  let base = Filename.basename name in
  match String.rindex_opt base '.' with
  | Some i when i > 0 ->
      String.sub base 0 i, String.sub base (i + 1) (String.length base - i - 1)
  | _ -> base, ""

let mark_media_missing repo name missing =
  let uuid, ext = asset_file_identity name in
  if uuid <> "" then begin
    if missing then request_remote_download uuid ext;
    mark_missing repo uuid missing
  end

let refresh_media_url ~repo ~name ~mime state =
  ignore
    ((let* url = A.object_url ~repo ~name ~mime in
      if Hashtbl.find_opt A.url_cache (A.cache_key repo name) = Some url then
        Runtime.signal_set state url;
      mark_media_missing repo name false;
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun _ ->
            mark_media_missing repo name true;
            Js.Promise.resolve ()))

(* Plugin writes update a mounted preview in place. *)
let () =
  A.on_asset_written := (fun ~repo:r ~name ->
    if r = repo () then
      match Hashtbl.find_opt A.media_signals (A.cache_key r name) with
      | None -> ()
      | Some state ->
          let ext = match String.rindex_opt name '.' with
            | None -> ""
            | Some i -> String.sub name (i + 1) (String.length name - i - 1) in
          refresh_media_url ~repo:r ~name ~mime:(mime_of_ext ext) state)

let asset_url_sig ~mime file context =
  let repo = repo () in
  let key = A.cache_key repo file in
  match Hashtbl.find_opt A.media_signals key with
  | Some state -> state
  | None ->
      let state = Signal.state context.Lui_ui.ui_scheduler "" in
      Hashtbl.replace A.media_signals key state;
      refresh_media_url ~repo ~name:file ~mime state;
      state

let media_file_entries repo uuid =
  let prefix = uuid ^ "." in
  Hashtbl.fold
    (fun (owner, name) state acc ->
      if owner = repo && Str_util.starts_with name prefix then (name, state) :: acc
      else acc)
    A.media_signals []

let refresh_downloaded_media repo uuid =
  List.iter
    (fun (name, state) ->
      let _, ext = asset_file_identity name in
      refresh_media_url ~repo ~name ~mime:(mime_of_ext ext) state)
    (media_file_entries repo uuid)

(* worker wrote assets/<uuid>.<ext> to pfs after a remote download —
   re-resolve the object URL and flip mounted media back on *)
let on_asset_write_finish ~repo' ~asset_id =
  if repo' = repo () then begin
    Hashtbl.remove download_requested asset_id;
    (match Hashtbl.find_opt ready_sigs asset_id with
     | Some (_, ext, st) ->
         resolve_img asset_id (asset_id ^ "." ^ ext) ext st
     | None -> ());
    refresh_downloaded_media repo' asset_id
  end

(* a download request issued before db-sync-start has a live client is a
   silent no-op on the worker — on each rtc-sync-state broadcast re-resolve
   every still-pending asset so it asks again once the client exists *)
let retry_pending () =
  let r = repo () in
  if r <> "" then begin
    let requested =
      Hashtbl.fold (fun uuid ext acc -> (uuid, ext) :: acc) download_requested []
    in
    List.iter
      (fun (uuid, ext) ->
        let file = uuid ^ "." ^ ext in
        let image =
          match Hashtbl.find_opt ready_sigs uuid with
          | Some (repo', _, st) when repo' = r && not (Runtime.signal_get st) -> Some st
          | _ -> None
        in
        let media =
          match Hashtbl.find_opt A.media_signals (A.cache_key r file) with
          | Some state when Runtime.signal_get state = "" -> Some state
          | _ -> None
        in
        if image <> None || media <> None then begin
          Hashtbl.remove download_requested uuid;
          Option.iter (resolve_img uuid file ext) image;
          Option.iter (refresh_media_url ~repo:r ~name:file ~mime:(mime_of_ext ext)) media
        end)
      requested
  end

let retry_missing_file uuid ext =
  let r = repo () and file = uuid ^ "." ^ ext in
  if r <> "" then begin
    request_remote_download uuid ext;
    (match Hashtbl.find_opt A.media_signals (A.cache_key r file) with
     | Some state -> refresh_media_url ~repo:r ~name:file ~mime:(mime_of_ext ext) state
     | None -> ());
    match Hashtbl.find_opt ready_sigs uuid with
    | Some (_, _, st) -> resolve_img uuid file ext st
    | None -> ()
  end

let audio_exts =
  [ "mp3"; "ogg"; "mpeg"; "wav"; "m4a"; "flac"; "wma"; "aac" ]

let video_exts = [ "mp4"; "webm"; "mov"; "flv"; "avi"; "mkv" ]

let video_extension ext = List.mem (String.lowercase_ascii ext) video_exts
let is_media ext = is_image ext || List.mem ext audio_exts || video_extension ext

let preview_dimensions (b : Model.block) =
  match b.block_asset_type with
  | Some ext when is_image ext -> Some (img_dims b)
  | _ -> None

let external_http_media_url source =
  match Webapi.Url.make source with
  | exception _ -> None
  | url ->
      match Webapi.Url.protocol url with
      | "http:" | "https:" -> Some (Webapi.Url.href url)
      | _ -> None

(* cljs asset-link non-image branches: <audio>/<video> for media,
   a.asset-ref[href][download] for everything else — the elements ride
   the dom channel since controls/src/download/href have no props *)
let file_block ?(captioned = false) uuid (b : Model.block) : t =
 Lui_elements.scoped (fun context ->
  let ext = Option.value b.Model.block_asset_type ~default:"" in
  let file = uuid ^ "." ^ ext in
  let missing = missing_for uuid context (asset_missing_eligible b) in
  (* cljs shows the human title (e.g. sample.docx), not the stored
     <uuid>.ext path *)
  let label =
    let t = String.trim b.Model.block_title in
    if t = "" then file
    else if ext <> "" && not (String.contains t '.') then t ^ "." ^ ext
    else t
  in
  let is_audio =
    List.mem ext audio_exts
    || (ext = "webm" && Str_util.starts_with b.Model.block_title "Audio-")
  in
  let is_video = video_extension ext in
  let external_url =
    if is_audio || is_video then
      Option.bind b.Model.block_asset_url external_http_media_url
    else None
  in
  let url =
    match external_url with
    | Some url -> Signal.constant context.Lui_ui.ui_scheduler url
    | None -> Signal.value (asset_url_sig ~mime:(mime_of_ext ext) file context)
  in
  let src_attrs base =
    Logseq_el.attrs_signal url (fun u ->
        if u = "" then base else ("src", u) :: base)
  in
  let body () =
    if is_audio then
      (* cljs audio-cp: <audio controls> — m4a carries a typed
         <source> child instead of a src attr *)
      Logseq_el.el ~key:("au-" ^ uuid) ~tag:"audio"
        ~attrs_signal_v:(src_attrs [ ("controls", "") ])
        (if ext = "m4a" then
           [ Logseq_el.el ~key:"src" ~tag:"source"
               ~attrs_signal_v:
                 (src_attrs [ ("type", "audio/mp4") ])
               [] ]
         else [])
    else if is_video then
      (* cljs asset-video: <video.asset-video controls src> *)
      Logseq_el.el ~key:("vd-" ^ uuid) ~tag:"video" ~style_class:"asset-video"
        ~attrs_signal_v:(src_attrs [ ("controls", "") ])
        []
    else
      (* cljs web: a.asset-ref[href=src][download=file-name] *)
      Logseq_el.el ~key:("afl-" ^ uuid) ~tag:"a"
        ~text:(if captioned then String.uppercase_ascii ext else label)
        ~attrs_signal_v:
          (Logseq_el.attrs_signal url (fun u ->
               if u = "" then [ ("download", label) ]
               else [ ("href", u); ("download", label) ]))
        []
  in
  (box ~key:("af-" ^ uuid)
     [ reactive (fun missing ->
           if missing then
             missing_file_warning uuid ext
               ~on_retry:(fun _ -> retry_missing_file uuid ext)
           else body ())
         (Signal.value missing) ]))

(* cljs a.asset-ref.is-pdf — data-url resolves to the blob object URL
   async via the same url signal *)

let open_local_asset_file ~uuid ~ext ~label ~open_file =
  let file = uuid ^ "." ^ ext and graph = repo () in
  ignore (Js.Promise.catch (fun error ->
    if graph = repo () then (
      Ui_services.log_error ("Open asset file failed", error);
      request_remote_download uuid ext;
      Toast.warning (I18n.t1 "asset/missing-file" label));
    Js.Promise.resolve ())
    (let* url = A.object_url ~repo:graph ~name:file ~mime:(mime_of_ext ext) in
     if graph = repo () then open_file url;
     Js.Promise.resolve ()))

let pdf_block ?(captioned = false) uuid (b : Model.block) : t =
 Lui_elements.scoped (fun context ->
  let file = uuid ^ ".pdf" in
  let href = "../assets/" ^ file in
  let missing = missing_for uuid context (asset_missing_eligible b) in
  let st = asset_url_sig ~mime:"application/pdf" file context in
  let label =
    let title = String.trim b.Model.block_title in
    if title = "" then file else title
  in
  let open_pdf url =
    Pdf_assets.open_pdf_file ~original_path:href ~href:url ~b
  in
  let link () =
    (* cljs a.asset-ref.is-pdf — the click opens the in-app pdf viewer (not
       a navigation), and data-href/data-url have no readers, so this is a
       pressable label, not a link *)
    Ui_components.with_props [Ui_components.Prop.cursor `pointer] @@
    (Ui_parts.pressable ~on_press:(fun _ ->
         let url = Runtime.signal_get st in
         if url <> "" then open_pdf url
         else open_local_asset_file ~uuid ~ext:"pdf" ~label ~open_file:open_pdf)
       (text ~key:("pdf-" ^ uuid)
           ~value:(if captioned then String.uppercase_ascii (Option.get b.Model.block_asset_type)
                   else b.Model.block_title)
           []))
  in
  reactive (fun missing ->
      if missing then
        missing_file_warning uuid "pdf"
          ~on_retry:(fun _ -> retry_missing_file uuid "pdf")
      else link ())
    (Signal.value missing))

(* whiteboard asset types map to their webview-island plugin — the
   trust model is the pdf/media embed one: the host decides how an
   asset type renders, the plugin never leaves its sandbox *)
(* the host core knows nothing about concrete whiteboard types — the
   webview layer installs the manifest-driven lookup at startup *)
let whiteboard_plugin_lookup : (string -> string option) ref = ref (fun _ -> None)
let whiteboard_plugin ext = !whiteboard_plugin_lookup ext

let whiteboard_block uuid ext (b : Model.block) : t =
  match whiteboard_plugin ext with
  | None -> file_block uuid b
  | Some plugin_id ->
   Lui_elements.scoped (fun context ->
      let scene = uuid ^ "." ^ ext in
      let open_editor _ =
        let cover =
          match b.Model.block_cover with
          | Some c -> "/" ^ c ^ ".png"
          | None -> (
              match Hashtbl.find_opt Runtime.whiteboard_cover_hints uuid with
              | Some c -> "/" ^ c ^ ".png"
              | None -> "")
        in
        Ui_services.nav_set_hash
          (Runtime.nav_hash ("#/plugin/" ^ plugin_id ^ "/" ^ scene ^ cover))
      in
      (* static cover image — the plugin exports the png alongside every
         scene save; before the first edit the file is empty and the
         preview shows a blank framed area *)
      (* the cover png starts as an empty file — the browser cannot decode
         it, the img fires error and stays invisible behind the placeholder;
         after the first export it fires load and swaps in. No db size
         decoding: the element itself knows whether the image exists *)
      let placeholder_style pos =
        pos
        ^ "align-items:center;justify-content:center;border:1.5px dashed var(--ls-border-color);border-radius:6px;color:var(--ls-secondary-text-color);font-size:13px;background:var(--ls-secondary-background-color)"
      in
      let placeholder_static key =
        Logseq_el.el ~key ~tag:"div"
          ~attrs:
            [ "style",
              placeholder_style "min-height:120px;display:flex;" ]
          ~text:(I18n.t "asset/whiteboard-empty-preview") []
      in
      let body =
        match b.Model.block_cover with
        | Some cover_uuid ->
            let file = cover_uuid ^ ".png" in
            let st = asset_url_sig ~mime:"image/png" file context in
            let status = Signal.state context.Lui_ui.ui_scheduler `loading in
            let combined =
              Signal.map2 (fun u s -> u, s) (Signal.value st) (Signal.value status)
            in
            let img =
              Logseq_el.el ~key:("wbi-" ^ uuid) ~tag:"img"
                ~events:"load error"
                ~on_dom_event:(fun name _payload ->
                  Runtime.signal_set status (if name = "load" then `ok else `broken))
                ~attrs_signal_v:
                  (Logseq_el.attrs_signal combined (fun (u, s) ->
                       [ "src", u
                       ; "style",
                         (if s = `ok then "visibility:visible;" else "visibility:hidden;")
                         ^ "max-width:100%;max-height:320px;object-fit:contain;display:block;background:var(--ls-secondary-background-color);min-height:120px;border-radius:6px"
                       ; "draggable", "false" ]))
                []
            in
            (* overlay sits above the img while it cannot decode (empty
               cover) and hides itself once the first valid png loads *)
            let overlay =
              Logseq_el.el ~key:("wbph-" ^ uuid) ~tag:"div"
                ~attrs_signal_v:
                  (Logseq_el.attrs_signal (Signal.value status) (fun s ->
                       [ "style",
                         placeholder_style
                           ((if s = `ok then "display:none;" else "display:flex;")
                            ^ "position:absolute;inset:0;") ]))
                ~text:(I18n.t "asset/whiteboard-empty-preview") []
            in
            Logseq_el.el ~key:("wbc-" ^ uuid) ~tag:"div"
              ~attrs:[ "style", "position:relative" ]
              [ img; overlay ]
        | None -> placeholder_static ("wbph-" ^ uuid)
      in
      Ui_parts.pressable ~on_press:open_editor
        (box ~key:("wb-" ^ uuid) ~style_class:"whiteboard-preview" [ body ]))

let content_view ?(captioned = false) uuid (b : Model.block) : t =
  match b.Model.block_asset_type with
  | Some ext when is_image ext -> image_block uuid b
  | Some "pdf" -> pdf_block ~captioned uuid b
  | Some ext when whiteboard_plugin ext <> None -> whiteboard_block uuid ext b
  | _ -> file_block ~captioned uuid b

(* whole asset branch — .asset-block-wrap replaces .block-content inside
   .block-content-wrapper (cljs block.cljs asset render path). PDF and
   generic file links already show the title once; a second
   .block-title-wrap duplicated "doc" / the filename. *)
let block_view uuid (b : Model.block) : t =
  let title_row =
    match b.Model.block_asset_type with
    | Some "pdf" -> []
    | Some ext when not (is_image ext) -> []
    | _ ->
        let title = box ~key:("abt-" ^ uuid) ~min_height:24
            [ text ~key:("abtt-" ^ uuid) ~value:b.Model.block_title
                ~style_class:"block-title-wrap" [] ] in
        if S.title_too_long uuid b then
          [ text ~font_size:"0.875rem" ~foreground:"var(--lx-warning-color)"
              ~value:(I18n.t "block/large-block-warning") []
          ; title ]
        else [ Ui_parts.pressable ~on_press:(fun _ -> Editor_actions.enter_edit uuid 0) title ]
  in
  column ~key:("abw-" ^ uuid) ~style_class:"asset-block-wrap" ~grow:1.
    ([ box ~key:("abcc-" ^ uuid) ~grow:1. [ content_view uuid b ] ] @ title_row)

let open_table_file ~uuid ~ext ~label ~shift:_ ~new_window:_ value =
  let b = Decode.block_of_wire value in
  let file = uuid ^ "." ^ ext in
  let open_file url =
    if ext = "pdf" then
      Pdf_assets.open_pdf_file ~original_path:("../assets/" ^ file) ~href:url ~b
    else
      let a = B.create_element "a" in
      B.el_set_attr a "href" url;
      B.el_set_attr a "download" label;
      B.el_click a
  in
  match b.Model.block_asset_url with
  | Some url when url <> "" -> Option.iter open_file (external_http_media_url url)
  | _ -> open_local_asset_file ~uuid ~ext ~label ~open_file

let gallery_cover ?(captioned = false) ?(preview_image = true) ~width ~height (value : W.t) : t =
  let block = Decode.block_of_wire value in
  let thumbnail uuid url =
    let img = Ui_components.with_props
        [Ui_components.Prop.image_fit `fit; Ui_components.Prop.accessibility_label block.Model.block_title]
        (image ~url ~alt:"" ~width ~height ~loading:`lazy_ ~referrer_policy:`no_referrer []) in
    box ~width ~height ~style_class:"asset-container"
      [if preview_image then lightbox_trigger uuid img else img] in
  match block.Model.block_uuid, block.Model.block_asset_type with
  | Some uuid, Some ext when is_image ext ->
      (match block.Model.block_asset_url with
       | Some url when url <> "" ->
           thumbnail uuid url
       | _ -> Lui_elements.scoped (fun context ->
           let ready = ready_for uuid ext context in
           let file = uuid ^ "." ^ ext in
           if not (Runtime.signal_get ready) then resolve_img uuid file ext ready;
           (box ~width ~height
              [reactive (fun ready ->
                 if not ready then spacer []
                 else
                   match Hashtbl.find_opt A.url_cache (A.cache_key (repo ()) file) with
                   | Some url when url <> "" -> thumbnail uuid url
                   | _ -> spacer [])
                 (Signal.value ready)])))
  | Some uuid, Some ext when ext <> "" ->
      Ui_components.with_props [Ui_components.Prop.overflow `hidden]
        (column ~width ~height ~main:`end_ ~cross:`center [content_view ~captioned uuid block])
  | _ -> spacer []


(* Plugin declarative media on web hosts is the browser's own controls-bearing
   media element. Native hosts substitute their host-owned player through the
   same entry point. *)
let plugin_media_element ~is_video ~source ~width ~height : t =
  let tag = if is_video then "video" else "audio" in
  dom ~tag ~attrs:[ "controls", ""; "src", source; "preload", "metadata" ]
    ~ext_props:
      [ "src", Lui_protocol.StringValue source
      ; "width", Lui_protocol.StringValue (Printf.sprintf "%dpx" width)
      ; "height", Lui_protocol.StringValue (Printf.sprintf "%dpx" height)
      ; "mute-control", Lui_protocol.BoolValue true ]
    []

(* ---------- command hookup ---------- *)


(* Inline references reuse the asset renderers through a boot-time hook. *)
let install () =
  Render_inline.read_image_size := (fun node ->
    B.query_selector (Printf.sprintf "#markdown-img-%d .lui-image-pixels" node)
    |> Option.map (fun img -> int_of_float (B.el_nat_width img), int_of_float (B.el_nat_height img)));
  Render_inline.inline_asset_renderer :=
    Some (fun reference uuid b ->
      match b.Model.block_asset_type with
      | Some ext when is_image ext ->
          Render_inline.image_reference reference ~title:b.block_title (image_block ~reference uuid b)
      | _ -> content_view uuid b)
