(* Page export plumbing — cljs components/export.cljs
   reset-export-content! + <export-edn-helper + copy/save. Text goes
   through :thread-api/export-blocks-as-format; EDN uses
   :thread-api/export-edn. *)

open Promise_ext
module S = Export_state

(* html2canvas vendored UMD — cljs export.cljs get-image-blob *)
type canvas

external html2canvas_ : Web_dom.el -> Js.Json.t -> canvas Js.Promise.t =
  "html2canvas" [@@mel.scope "window"]

external canvas_to_blob :
  canvas -> (Webapi.Blob.t Js.Nullable.t -> unit) -> string -> unit =
  "toBlob" [@@mel.send]

let html2canvas_load = ref None

let load_html2canvas () =
  if [%mel.raw "typeof window.html2canvas === 'function'"] then Js.Promise.resolve ()
  else
    match !html2canvas_load with
    | Some p -> p
    | None ->
        let p = Render_libs.inject_script "./js/html2canvas.min.js" in
        html2canvas_load := Some p;
        ignore (p |> Js.Promise.catch (fun _ ->
          html2canvas_load := None;
          Js.Promise.resolve ()));
        p

(* cljs get-image-blob — page export snapshots #main-content-container;
   a block export snapshots [blockid='<top-level-id>'] (windowHeight is
   page-only in cljs). *)
let png_export_supported = false

let export_png (st : S.t Signal.state) ~current =
  Runtime.flush ();
  let cur = S.cur st in
  let selector =
    match cur.S.block_uuids with
    | u :: _ -> "[data-blockid='" ^ u ^ "']"
    | [] -> "#main-content-container"
  in
  match Web_dom.query_selector selector with
  | None -> ()
  | Some container ->
      let background =
        if cur.S.png_transparent then "transparent"
        else
          match
            Web_dom.style_get_property
              (Web_dom.el_computed_style Web_dom.document_body)
              "--ls-primary-background-color"
          with
          | "" -> "transparent"
          | v -> v
      in
      let options =
        Web_dom.json_props
          ([ "allowTaint", Js.Json.boolean true
           ; "useCORS", Js.Json.boolean true
           ; "backgroundColor", Js.Json.string background
           ; "x", Js.Json.number 0.
           ; "y", Js.Json.number 0.
           ; "width", Js.Json.null
           ; "height", Js.Json.null
           ; "scrollX", Js.Json.number 0.
           ; "scrollY", Js.Json.number 0.
           ; "scale", Js.Json.number 1. ]
          @ (match cur.S.block_uuids with
             | [] ->
                 [ ( "windowHeight"
                   , Js.Json.number
                       (Web_dom.el_scroll_height container) ) ]
             | _ -> []))
      in
      (let* () = load_html2canvas () in
       let* cv = html2canvas_ container options in
       canvas_to_blob cv
         (fun blob ->
           match Js.Nullable.toOption blob with
           | Some blob when current () ->
               let url = Web_dom.create_object_url blob in
               S.own_preview (fun () -> Web_dom.revoke_object_url url);
               S.mutate st (fun s ->
                   { s with png = Some blob; png_url = Some url; png_ready = true });
               Runtime.flush ();
               (* cljs sets img#export-preview .src imperatively — the id
                  now ids the .lui-image wrapper, the pixels img inside
                  takes the blob URL *)
               (match
                  Web_dom.query_selector
                    "#export-preview .lui-image-pixels"
                with
                | Some img -> Web_dom.el_set_attr img "src" url
                | None -> ())
           | Some _ | None -> ())
         "image/png";
       Js.Promise.resolve ())
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())
      |> ignore

let pdf_export_supported = false
let regen = S.regenerate ~serialize:Edn.to_string ~png:export_png ~pdf:(fun _ ~current:_ _ -> ())

let set_png_transparent (st : S.t Signal.state) =
  S.mutate st (fun s -> { s with png_transparent = not s.png_transparent });
  Runtime.flush ();
  regen st

let set_fmt (st : S.t Signal.state) fmt =
  S.mutate st (fun s -> { s with fmt; copied = false; pdf_bytes = None });
  Runtime.flush ();
  regen st

let opt_change (st : S.t Signal.state) f =
  S.mutate st f;
  S.persist (S.cur st);
  Runtime.flush ();
  regen st

external clipboard_write : string -> unit Js.Promise.t
  = "navigator.clipboard.writeText"

let copied_flash (st : S.t Signal.state) p =
  (let* _ = p in
  S.mutate st (fun s -> { s with copied = true });
  Runtime.flush ();
  Web_dom.later ~ms:2000 (fun () ->
      S.mutate st (fun s -> { s with copied = false });
      Runtime.flush ());
  Js.Promise.resolve ())
  |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())
  |> ignore

(* cljs :on-click #(copy-to-clipboard content) — e2e reads the textarea *)
let copy (st : S.t Signal.state) =
  match (S.cur st).content with
  | Some c -> copied_flash st (clipboard_write c)
  | None -> ()

(* cljs ClipboardItem path for the png blob *)
let copy_png (st : S.t Signal.state) =
  match (S.cur st).png with
  | Some b -> copied_flash st (Platform.clipboard_write_blob b)
  | None -> ()

let download_blob ~filename (blob : Webapi.Blob.t) =
  let url = Web_dom.create_object_url blob in
  let a = Web_dom.create_element "a" in
  Web_dom.el_set_attr a "href" url;
  Web_dom.el_set_attr a "download" filename;
  (match Web_dom.query_selector "body" with Some b -> Web_dom.el_append_child b a | None -> ());
  Web_dom.el_click a;
  Web_dom.later ~ms:0 (fun () ->
      Web_dom.el_remove a;
      Web_dom.revoke_object_url url)

(* cljs filename: "logseq_" + (t/now) + ext — txt for text else format *)
let save_to_file (st : S.t Signal.state) =
  let cur = S.cur st in
  match cur.fmt, cur.content, cur.png with
  | S.Png, _, Some blob ->
      download_blob
        ~filename:(Export_filename.filename (Ui_services.time_now ()) "png")
        blob
  | S.Png, _, None -> ()
  | _ -> S.save_text cur
