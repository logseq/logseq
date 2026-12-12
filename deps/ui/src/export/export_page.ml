(* Page export plumbing — cljs components/export.cljs
   reset-export-content! + <export-edn-helper + copy/save. Text goes
   through :thread-api/export-blocks-as-format :markdown; OPML/HTML get
   :thread-api/export-get-blocks-data and are formatted client-side in
   Export_formats (mldoc is native-only); EDN via :thread-api/export-edn. *)

open Promise_ext
module W = Wire
module S = Export_state
module F = Export_formats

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

let repo () =
  match (Runtime.model ()).Model.repo with
  | Some r -> r
  | None -> failwith "Page export requires an open graph"

(* cljs export-common/get-content-config defaults. The date formatter is
   graph state, not a constant: master restores
   :logseq.property.journal/title-format before export callers read it. *)
let default_date_formatter = "MMM do, yyyy"

let date_formatter () =
  let* w =
    Runtime.invoke3 "thread-api/pull" (W.String (repo ()))
      (W.String "[:logseq.property.journal/title-format]")
      (W.Keyword "logseq.class/Journal")
  in
  Js.Promise.resolve
    (match W.get w "logseq.property.journal/title-format" with
     | Some (W.String s) -> s
     | _ -> default_date_formatter)

let content_config () =
  let* formatter = date_formatter () in
  Js.Promise.resolve
    (W.Map
       [ (W.kw "export-bullet-indentation", W.String "\t")
       ; (W.kw "date-formatter", W.String formatter)
       ; (W.kw "encode-highlight-as-mark?", W.Bool true)
       ; (W.kw "export-default-property-values-as-blocks?", W.Bool true) ])

let indent_unit = "\t"

let uuids_v st =
  match st.S.block_uuids with
  | [] -> (
      match st.S.page_uuid with
      | Some u -> W.List [ W.Uuid u ]
      | None -> W.List [])
  | us -> W.List (List.map (fun u -> W.Uuid u) us)

let tree_opts_v (st : S.t) =
  W.Map
    [ (W.kw "open-blocks-only?", W.Bool st.open_blocks_only)
    ; ( W.kw "include-properties?"
      , W.Bool (not (List.mem "property" st.remove_options)) ) ]

let options_v (st : S.t) =
  W.Map
    [ ( W.kw "remove-options"
      , W.Set (List.map (fun k -> W.Keyword k) st.remove_options) )
    ; (W.kw "indent-style", W.String st.indent_style)
    ; ( W.kw "other-options"
      , W.Map
          [ (W.kw "newline-after-block", W.Bool st.newline_after_block)
          ; (W.kw "open-blocks-only", W.Bool st.open_blocks_only)
          ; ( W.kw "keep-only-level<=N"
            , match st.level_lte with
              | None -> W.Keyword "all"
              | Some n -> W.Int n ) ] ) ]

let map_str w k =
  match w with
  | W.Map kvs -> (
      match
        List.find_map
          (fun (kk, v) ->
            match (kk, v) with
            | (W.String s | W.Keyword s), W.String v when s = k -> Some v
            | _ -> None)
          kvs
      with
      | Some v -> v
      | None -> "")
  | _ -> ""

let export_text (st : S.t) =
  let* config = content_config () in
  let* w =
    Runtime.invoke "thread-api/export-blocks-as-format"
      [ W.String (repo ())
      ; uuids_v st
      ; W.Keyword "markdown"
      ; options_v st
      ; config ]
  in
  Js.Promise.resolve (Option.value ~default:"" (W.as_string w))

let export_structured (st : S.t) =
  let* config = content_config () in
  let* w =
    Runtime.invoke "thread-api/export-get-blocks-data"
      [ W.String (repo ()); uuids_v st; tree_opts_v st; config ]
  in
  let content = map_str w "content" in
  let title = map_str w "title" in
  Js.Promise.resolve
    (let removals = F.removals_of_list st.remove_options in
     match st.fmt with
     | S.Opml ->
         F.opml ~title ~indent_unit ~removals ~level:st.level_lte content
     | S.Html ->
         F.html ~indent_unit ~removals ~level:st.level_lte content
     | _ -> content)

let export_edn (st : S.t) =
  let uuid_id u = W.List [ W.Keyword "block/uuid"; W.Uuid u ] in
  let options_v =
    match st.block_uuids with
    | [ u ] ->
        (* cljs <export-edn-helper :block — no validation *)
        W.Map
          [ (W.kw "export-type", W.Keyword "block")
          ; (W.kw "block-id", uuid_id u) ]
    | _ :: _ as us ->
        W.Map
          [ (W.kw "export-type", W.Keyword "selected-nodes")
          ; (W.kw "node-ids", W.List (List.map uuid_id us)) ]
    | [] ->
        let page_id =
          match st.page_uuid with
          | Some u -> uuid_id u
          | None -> (
              match st.page_db_id with
              | Some id -> W.Int id
              | None -> W.Nil)
        in
        W.Map
          [ (W.kw "export-type", W.Keyword "page")
          ; (W.kw "page-id", page_id) ]
  in
  let* w =
    Runtime.invoke2 "thread-api/export-edn" (W.String (repo ()))
      options_v
  in
  Js.Promise.resolve (Edn.to_string w)

(* cljs get-image-blob — page export snapshots #main-content-container;
   a block export snapshots [blockid='<top-level-id>'] (windowHeight is
   page-only in cljs). *)
let png_export_supported = false

let export_png (st : S.t Signal.state) =
  S.mutate st (fun s -> { s with png = None; png_ready = false });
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
           | Some blob ->
               (match (S.cur st).png_url with
                | Some old -> Web_dom.revoke_object_url old
                | None -> ());
               let url =
                 Web_dom.create_object_url blob
               in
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
           | None -> ())
         "image/png";
       Js.Promise.resolve ())
      |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())
      |> ignore

let set_png_transparent (st : S.t Signal.state) =
  S.mutate st (fun s ->
      { s with png_transparent = not s.png_transparent });
  Runtime.flush ();
  export_png st

let pdf_export_supported = false
let export_pdf (_st : S.t Signal.state) = ()

let generation = ref 0

(* cljs reset-export-content! — refetch when tab/options change *)
let regen (st : S.t Signal.state) =
  let cur = S.cur st in
  incr generation;
  let request = !generation and graph = Runtime.repo () in
  let current () = request = !generation && graph = Runtime.repo () in
  S.mutate st (fun s -> { s with copied = false; content = None });
  match cur.fmt with
  | S.Png -> export_png st
  | S.Pdf -> (match cur.fmt with S.Pdf -> export_pdf st | _ -> ())
  | _ ->
      let p =
        match cur.fmt with
        | S.Text -> export_text cur
        | S.Opml | S.Html -> export_structured cur
        | S.Edn -> export_edn cur
        | S.Png | S.Pdf -> Js.Promise.resolve ""
      in
      (let* content = p in
      if current () then (
        S.mutate st (fun s -> { s with content = Some content });
        Runtime.flush ());
      Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
             if current () then (
               Ui_services.log_error ("Page export failed", error);
               Toast.error (I18n.t1 "ui/error-boundary-error" "page-export:failed"));
             Js.Promise.resolve ())
      |> ignore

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
        ~filename:(F.filename (Ui_services.time_now ()) "png")
        blob
  | S.Png, _, None -> ()
  | _, Some content, _ ->
      let ext =
        match cur.fmt with
        | S.Text -> "txt"
        | S.Opml -> "opml"
        | S.Html -> "html"
        | S.Edn -> "edn"
        | S.Pdf -> "pdf"
        | S.Png -> "png"
      in
      let mime =
        match cur.fmt with
        | S.Text -> "text/plain"
        | S.Opml -> "text/xml"
        | S.Html -> "text/html"
        | S.Edn -> "text/plain"
        | S.Pdf -> "application/pdf"
        | S.Png -> "image/png"
      in
      Web_dom.download_text
        ~filename:(F.filename (Ui_services.time_now ()) ext)
        ~mime content
  | _, None, _ -> ()
