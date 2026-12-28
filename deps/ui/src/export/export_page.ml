(* Page export plumbing — cljs components/export.cljs
   reset-export-content! + <export-edn-helper + copy/save. Text goes
   through :thread-api/export-blocks-as-format; EDN uses
   :thread-api/export-edn. *)

open Promise_ext
module S = Export_state

(* PNG export is native-only; the web dialog never exposes the PNG tab. *)
let png_export_supported = false

let export_png _ ~current:_ = ()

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

let clipboard_config _ = []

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
  | Some c when String.trim c <> "" -> copied_flash st (clipboard_write c)
  | _ -> ()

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
