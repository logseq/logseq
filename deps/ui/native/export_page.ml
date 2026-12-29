(* Native page export uses worker serializers and authorized host downloads. *)

open Promise_ext
module S = Export_state


let default_date_formatter = S.Request.default_date_formatter
let date_formatter = S.Request.date_formatter

let write_preview payload =
  let path, output = Filename.open_temp_file ~mode:[Open_binary] "logseq-export-" ".png" in
  S.own_preview (fun () ->
    try Sys.remove path with Sys_error message ->
      Ui_services.log_error_message ("Could not release export preview: " ^ message));
  Fun.protect ~finally:(fun () -> close_out output) (fun () -> output_string output payload);
  "file://" ^ path

(* cljs get-image-blob — page export captures #main-content-container,
   a block export its top-level block. The native host re-lays out the
   retained subtree offscreen at the target's live width with
   virtualization disabled, paints and rasterizes it, then crops the
   target rect using fresh-layout export semantics. *)
let png_export_supported = true

let export_png (st : S.t Signal.state) ~current =
  Runtime.flush ();
  let cur = S.cur st in
  let target : Dom_ext.export_target =
    match cur.S.block_uuids with
    | u :: _ -> `Block u
    | [] -> `Page
  in
  !Dom_ext.request_png_export target ~transparent:cur.S.png_transparent ~current
    ~complete:(fun result ->
      if current () then match result with
      | Ok (Some (bytes, _w, _h)) ->
          let url = write_preview bytes in
          S.mutate st (fun s ->
              { s with png_url = Some url; png_ready = true; png_bytes = Some bytes });
          Runtime.flush ()
      | Ok None ->
          Toast.error (I18n.t1 "file/format-not-supported" "PNG")
      | Error error ->
          Ui_services.log_error ("Page export failed", error);
          Toast.error (I18n.t1 "ui/error-boundary-error" "page-export:failed"))

let pdf_export_supported = Platform.is_mac ()

let export_pdf (st : S.t Signal.state) ~current (cur : S.t) =
  S.mutate st (fun s ->
      { s with
        pdf_bytes = None
      ; pdf_status = S.Pdf_loading
      ; pdf_preview_url = None });
  Runtime.flush ();
  let target : Dom_ext.export_target =
    match cur.S.block_uuids with
    | [ u ] -> `Block u
    | _ :: _ as us -> `Blocks us
    | [] -> (
        match cur.S.page_uuid with
        | Some uuid -> `Page_uuid uuid
        | None -> `Page)
  in
  !Dom_ext.request_pdf_export target ~page_size:Dom_ext.A4_pdf ~current
    ~complete:(fun result ->
      if current () then match result with
      | Ok (Some (payload, preview_png)) ->
          let pdf_preview_url = Option.map write_preview preview_png in
          S.mutate st (fun s ->
              { s with
                pdf_bytes = Some payload
              ; pdf_status = S.Pdf_ready
              ; pdf_preview_url });
          Runtime.flush ()
      | Ok None ->
          S.mutate st (fun s -> { s with pdf_status = S.Pdf_error });
          Runtime.flush ();
          Toast.error (I18n.t1 "file/format-not-supported" "PDF")
      | Error error ->
          S.mutate st (fun s -> { s with pdf_status = S.Pdf_error });
          Runtime.flush ();
          Ui_services.log_error ("Page export failed", error);
          Toast.error (I18n.t1 "ui/error-boundary-error" "page-export:failed"))

let regen = S.regenerate ~serialize:Edn.pretty ~png:export_png ~pdf:export_pdf

let set_png_transparent (st : S.t Signal.state) =
  S.mutate st (fun s ->
      { s with png_transparent = not s.png_transparent });
  Runtime.flush ();
  regen st

let set_fmt (st : S.t Signal.state) fmt =
  S.mutate st (fun s ->
      { s with
        fmt
      ; copied = false
      ; pdf_bytes = None
      ; pdf_status = S.Pdf_idle
      ; pdf_preview_url = None });
  Runtime.flush ();
  regen st

let opt_change (st : S.t Signal.state) f =
  S.mutate st f;
  S.persist (S.cur st);
  Runtime.flush ();
  regen st

let clipboard_write ~(fmt : S.fmt) (s : string) : unit Js.Promise.t =
  match fmt with
  | S.Html ->
      Subs_state.promise_of_task
        (Platform.clipboard_write_rich_text ~text:s ~html:s)
  | _ -> Subs_state.promise_of_task (Platform.clipboard_write_text s)

let copied_flash (st : S.t Signal.state) p =
  let current = S.current_request (Runtime.repo ()) in
  (let* () = p in
   if current () then (
     S.mutate st (fun s -> { s with copied = true });
     Runtime.flush ();
     ignore (Host.set_timeout (fun () ->
         if current () then (
           S.mutate st (fun s -> { s with copied = false });
           Runtime.flush ())) 2000));
   Js.Promise.resolve ())
  |> Js.Promise.catch (function
       | Ui_task.Cancelled -> Js.Promise.resolve ()
       | error ->
           if current () then (
             Ui_services.log_error ("Page export failed", error);
             Toast.error (I18n.t1 "ui/error-boundary-error" "page-export:failed"));
           Js.Promise.resolve ())
  |> ignore

let clipboard_config repo =
  [Wire.kw "asset-base-url", Wire.String
     (Platform_native.external_file_url ~windows:Sys.win32 (Asset_store.asset_dir repo))]

let copy (st : S.t Signal.state) =
  let state = S.cur st in
  match state.content with
  | None -> ()
  | Some content when String.trim content = "" -> ()
  | Some content ->
      let write = clipboard_write ~fmt:state.fmt in
      match state.fmt with
      | (S.Text | S.Html | S.Opml) when Str_util.contains content "../assets/" ->
          let graph = Runtime.repo () in
          let current = S.current_request graph in
          let extra_config = clipboard_config graph in
          copied_flash st
            (let* text = S.Request.export_formatted ~extra_config graph state in
             if current () then write text
             else Js.Promise.reject Ui_task.Cancelled)
      | _ -> copied_flash st (write content)

(* same platform binary clipboard path as PDF area copy *)
let copy_png (st : S.t Signal.state) =
  match (S.cur st).S.png_bytes with
  | Some payload ->
      copied_flash st
        (Subs_state.promise_of_task
           (Platform.clipboard_write_image_png (Bytes.of_string payload)))
  | None -> ()

let save_to_file (st : S.t Signal.state) =
  let cur = S.cur st in
  match cur.fmt, cur.content with
  | S.Pdf, _ -> (
      match cur.S.pdf_bytes with
      | Some bytes ->
          let filename = Export_filename.filename (Ui_services.time_now ()) "pdf" in
          Ui_services.files_download_binary ~filename ~mime:"application/pdf" bytes
      | None -> ())
  | S.Png, _ -> (
      match cur.S.png_bytes with
      | Some bytes ->
          let filename = Export_filename.filename (Ui_services.time_now ()) "png" in
          Ui_services.files_download_binary ~filename ~mime:"image/png" bytes
      | None -> ())
  | _ -> S.save_text cur
