(* Native page export uses worker serializers and authorized host downloads. *)

open Promise_ext
module W = Wire
module S = Export_state
module F = Export_formats

let png_unavailable () =
  Toast.error (I18n.t1 "file/format-not-supported" "PNG")

let repo () =
  match !Runtime.current_repo with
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
  Js.Promise.resolve (Edn.pretty w)

let preview_path = ref ""

(* cljs get-image-blob — page export captures #main-content-container,
   a block export its top-level block. The native host re-lays out the
   retained subtree offscreen at the target's live width with
   virtualization disabled, paints and rasterizes it, then crops the
   target rect — matching the html2canvas fresh-layout semantics. *)
let png_export_supported = true

let export_png (st : S.t Signal.state) =
  S.mutate st (fun s ->
      { s with png = None; png_url = None; png_ready = false; png_bytes = None });
  Runtime.flush ();
  let cur = S.cur st in
  let target : Dom_ext.export_target =
    match cur.S.block_uuids with
    | u :: _ -> `Block u
    | [] -> `Page
  in
  match
    !Dom_ext.export_png_hook target ~transparent:cur.S.png_transparent
  with
  | Some (bytes, _w, _h) ->
      let path =
        Printf.sprintf "%s/logseq-export-preview-%d.png"
          (Filename.get_temp_dir_name ())
          (int_of_float (Js.Date.now ()))
      in
      let fd =
        Unix.openfile path [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600
      in
      let oc = Unix.out_channel_of_descr fd in
      output_string oc bytes;
      close_out oc;
      preview_path := path;
      S.mutate st (fun s ->
          { s with png_url = Some ("file://" ^ path); png_ready = true; png_bytes = Some bytes });
      Runtime.flush ()
  | None ->
      Toast.error (I18n.t1 "file/format-not-supported" "PNG")

let pdf_export_supported = Platform.is_mac ()

let export_pdf (st : S.t Signal.state) ~current (cur : S.t) =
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
      | Ok (Some bytes) ->
          S.mutate st (fun s -> { s with pdf_bytes = Some bytes });
          Runtime.flush ()
      | Ok None -> Toast.error (I18n.t1 "file/format-not-supported" "PDF")
      | Error error ->
          Ui_services.log_error ("Page export failed", error);
          Toast.error (I18n.t1 "ui/error-boundary-error" "page-export:failed"))

let set_png_transparent (st : S.t Signal.state) =
  S.mutate st (fun s ->
      { s with png_transparent = not s.png_transparent });
  Runtime.flush ();
  export_png st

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
  | S.Pdf -> export_pdf st ~current:(fun () -> current () && Dialogs_state.is_open "export-page") cur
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

let clipboard_write ~(fmt : S.fmt) (s : string) : unit Js.Promise.t =
  match fmt with
  | S.Html ->
      Subs_state.promise_of_task
        (Platform.clipboard_write_rich_text ~text:s ~html:s)
  | _ -> Host.clipboard_write s; Js.Promise.resolve ()

let copied_flash (st : S.t Signal.state) p =
  (let* _ = p in
  S.mutate st (fun s -> { s with copied = true });
  Runtime.flush ();
  ignore (Host.set_timeout (fun () ->
      S.mutate st (fun s -> { s with copied = false });
      Runtime.flush ()) 2000);
  Js.Promise.resolve ())
  |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())
  |> ignore

(* cljs :on-click #(copy-to-clipboard content) — e2e reads the textarea *)
let copy (st : S.t Signal.state) =
  match (S.cur st).content with
  | Some c -> copied_flash st (clipboard_write ~fmt:(S.cur st).fmt c)
  | None -> ()

(* same platform binary clipboard path as PDF area copy *)
let copy_png (st : S.t Signal.state) =
  match (S.cur st).S.png_bytes with
  | Some payload ->
      let task = Platform.clipboard_write_image_png (Bytes.of_string payload) in
      ignore
        (Ui_task.catch
           (Ui_task.bind task (fun () ->
              Toast.success (I18n.t "notification/copied");
              Ui_task.resolve ()))
           (fun _ -> Ui_task.resolve ()))
  | None -> ()

let save_to_file (st : S.t Signal.state) =
  let cur = S.cur st in
  match cur.fmt, cur.content with
  | S.Pdf, _ -> (
      match cur.S.pdf_bytes with
      | Some bytes ->
          let filename = F.filename (Ui_services.time_now ()) "pdf" in
          Ui_services.files_download_binary ~filename ~mime:"application/pdf" bytes
      | None -> ())
  | S.Png, _ -> (
      match cur.S.png_bytes with
      | Some bytes ->
          let filename = F.filename (Ui_services.time_now ()) "png" in
          Ui_services.files_download_binary ~filename ~mime:"image/png" bytes
      | None -> ())
  | _, None -> ()
  | fmt, Some content ->
      let ext, mime =
        match fmt with
        | S.Text -> "txt", "text/plain"
        | S.Opml -> "opml", "text/xml"
        | S.Html -> "html", "text/html"
        | S.Edn -> "edn", "application/edn"
        | S.Png | S.Pdf -> assert false
      in
      let filename = F.filename (Ui_services.time_now ()) ext in
      Ui_services.files_download_text ~filename ~mime content
