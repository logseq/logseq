(* Page export dialog state — mirrors cljs components/export.cljs
   export-blocks atoms: the active format tab plus the text-transform
   options persisted under :copy/export-block-text-* localStorage keys. *)

open Promise_ext

type fmt =
  | Text
  | Opml
  | Html
  | Png
  | Pdf
  | Edn

type pdf_status =
  | Pdf_idle
  | Pdf_loading
  | Pdf_ready
  | Pdf_error

type t =
  { page_uuid : string option
  ; page_db_id : int option
  ; block_uuids : string list
  ; has_top_level : bool
    (* cljs when-not (seq? top-level-uuids) gates the PNG tab *)
  ; fmt : fmt
  ; content : string option
  ; copied : bool
  ; indent_style : string
  ; remove_options : string list
  ; newline_after_block : bool
  ; open_blocks_only : bool
  ; level_lte : int option
  ; png : Webapi.Blob.t option
  ; png_url : string option
  ; png_transparent : bool
  ; png_ready : bool
  ; png_bytes : string option
  ; pdf_bytes : string option
  ; pdf_status : pdf_status
  ; pdf_preview_url : string option
  }

module Request = struct
  module W = Wire

  (* cljs export-common/get-content-config defaults. The date formatter is
     graph state, not a constant: master restores
     :logseq.property.journal/title-format before export callers read it. *)
  let default_date_formatter = "MMM do, yyyy"

  let date_formatter graph =
    let* w =
      Runtime.invoke3 "thread-api/pull" (W.String graph)
        (W.String "[:logseq.property.journal/title-format]")
        (W.Keyword "logseq.class/Journal")
    in
    Js.Promise.resolve
      (match W.get w "logseq.property.journal/title-format" with
       | Some (W.String s) -> s
       | _ -> default_date_formatter)

  let content_config_wire formatter =
    W.Map
      [ (W.kw "export-bullet-indentation", W.String "\t")
      ; (W.kw "date-formatter", W.String formatter)
      ; (W.kw "encode-highlight-as-mark?", W.Bool true)
      ; (W.kw "export-default-property-values-as-blocks?", W.Bool true) ]

  let fetch_content_config graph =
    let* formatter = date_formatter graph in
    Js.Promise.resolve (content_config_wire formatter)

  let format_uuids st =
    match st.block_uuids with
    | [] -> (
        match st.page_uuid with
        | Some u -> W.List [ W.Uuid u ]
        | None -> W.List [])
    | us -> W.List (List.map (fun u -> W.Uuid u) us)

  let format_options st =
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

  let blocks_args graph st format config =
    [ W.String graph
    ; format_uuids st
    ; W.Keyword format
    ; format_options st
    ; config ]

  let uuid_id u = W.List [ W.Keyword "block/uuid"; W.Uuid u ]

  let edn_options st =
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

  let edn_args graph st =
    [ W.String graph; edn_options st ]

  let edn_content ~serialize w =
    match W.get w "export-edn-error" with
    | Some (W.String message) -> Error message
    | Some error -> Error (Edn.to_string error)
    | None -> (match w with W.Map _ -> Ok (serialize w) | _ -> Error "Invalid EDN export response")

  let graph_or_fail graph =
    if graph = "" then failwith "Page export requires an open graph" else graph

  let export_blocks_as_format graph st format config =
    Runtime.invoke "thread-api/export-blocks-as-format"
      (blocks_args graph st format config)

  let string_content w =
    match w with
    | W.String text -> Js.Promise.resolve text
    | _ -> Js.Promise.reject (Failure "Invalid text export response")

  let export_text graph st =
    let valid_graph = graph_or_fail graph in
    let* config = fetch_content_config valid_graph in
    let* w = export_blocks_as_format valid_graph st "markdown" config in
    string_content w

  let export_structured graph st =
    let format =
      match st.fmt with
      | Opml -> "opml"
      | Html -> "html"
      | _ -> invalid_arg "export_structured expects OPML or HTML"
    in
    let valid_graph = graph_or_fail graph in
    let* config = fetch_content_config valid_graph in
    let* w = export_blocks_as_format valid_graph st format config in
    string_content w

  let export_edn graph st ~serialize =
    let valid_graph = graph_or_fail graph in
    let* w = Runtime.invoke "thread-api/export-edn" (edn_args valid_graph st) in
    match edn_content ~serialize w with
    | Ok content -> Js.Promise.resolve content
    | Error message -> Js.Promise.reject (Failure message)
end

let get = (fun k -> Ui_services.storage_get k)
let set = (fun k v -> Ui_services.storage_set k v)

let stored_or key dflt =
  match get key with Some v when v <> "" -> v | _ -> dflt

let stored_removals () =
  stored_or "copy/export-block-text-remove-options" ""
  |> String.split_on_char ','
  |> List.filter (fun s -> s <> "")

let stored_other () =
  let s = stored_or "copy/export-block-text-other-options" "" in
  let items = String.split_on_char ',' s in
  let find k =
    let p = k ^ "=" in
    let lp = String.length p in
    match
      List.find_opt
        (fun it ->
          String.length it > lp && String.sub it 0 lp = p)
        items
    with
    | Some it -> Some (String.sub it lp (String.length it - lp))
    | None -> None
  in
  ( find "newline-after-block" = Some "true"
  , find "open-blocks-only" = Some "true"
  , match find "keep-only-level<=N" with
    | Some "all" | None -> None
    | Some v -> ( match int_of_string_opt v with Some n -> Some n | None -> None)
  )

let defaults () =
  let nl, ob, lvl = stored_other () in
  { page_uuid = None
  ; page_db_id = None
  ; block_uuids = []
  ; has_top_level = false
  ; fmt = Text
  ; content = None
  ; copied = false
  ; indent_style = stored_or "copy/export-block-text-indent-style" "dashes"
  ; remove_options = stored_removals ()
  ; newline_after_block = nl
  ; open_blocks_only = ob
  ; level_lte = lvl
  ; png = None
  ; png_url = None
  ; png_transparent = false
  ; png_ready = false
  ; png_bytes = None
  ; pdf_bytes = None
  ; pdf_status = Pdf_idle
  ; pdf_preview_url = None
  }

let persist st =
  set "copy/export-block-text-indent-style" st.indent_style;
  set "copy/export-block-text-remove-options"
    (String.concat "," st.remove_options);
  let lvl =
    match st.level_lte with None -> "all" | Some n -> string_of_int n
  in
  set "copy/export-block-text-other-options"
    (Printf.sprintf "newline-after-block=%b,open-blocks-only=%b,keep-only-level<=N=%s"
       st.newline_after_block st.open_blocks_only lvl)

(* Identity stashed by the opener when the dialog opens — page_menu
   arms a page, the block context menu arms block uuids (already
   filtered to top-level roots, cljs get-top-level-uuids). *)
type pending_target =
  | Pending_page of string * int option * bool
  | Pending_blocks of string list

let pending : pending_target option ref = ref None

let arm uuid db_id ~has_top_level =
  pending := Some (Pending_page (uuid, db_id, has_top_level))

let arm_blocks uuids = pending := Some (Pending_blocks uuids)

include State_cell.Make (struct
  type nonrec t = t
  let name = "export"
end)

let st ctx = get_or_init ctx.Lui_ui.ui_scheduler (defaults ())

(* synchronous mirror of the state cell — Signal.update only queues a
   publish, so Signal.get_state in the same tick (open_ -> regen, tab
   rows at mount, set_fmt -> regen) would read the pre-update record *)
let cur_ref : t option ref = ref None

let cur st =
  match !cur_ref with Some c -> c | None -> Signal.get_state st

let mutate st f =
  let next = f (cur st) in
  cur_ref := Some next;
  Signal.update st (fun _ -> next)

let open_ ctx =
  (* the opener arms `pending` before open_dialog; the dialog body may
     re-run after that first mount, so a consumed (None) pending must
     NOT reset the armed target — otherwise the dialog falls back to an
     empty export (PNG tab + blank preview) *)
  match !pending with
  | None -> ()
  | Some target ->
      pending := None;
      let st = st ctx in
      let uuid, db_id, block_uuids, has_top_level =
        match target with
        | Pending_page (u, d, tl) -> (Some u, d, [], tl)
        | Pending_blocks us -> (None, None, us, us <> [])
      in
      mutate st (fun s ->
          { s with
            page_uuid = uuid
          ; page_db_id = db_id
          ; block_uuids = block_uuids
          ; has_top_level
          ; fmt = Text
          ; content = None
          ; copied = false
          ; png = None
          ; png_url = None
          ; png_transparent = false
          ; png_ready = false
          ; png_bytes = None
          ; pdf_bytes = None
          ; pdf_status = Pdf_idle
          ; pdf_preview_url = None });
      Runtime.flush ()

(* A single dialog owns the in-flight request and any host preview. *)
let generation = ref 0
let preview_cleanup = ref None
let own_preview cleanup = preview_cleanup := Some cleanup

let dispose_preview () =
  incr generation;
  let cleanup = !preview_cleanup in
  preview_cleanup := None;
  Option.iter (fun release -> release ()) cleanup

let regenerate ~serialize ~png ~pdf st =
  dispose_preview ();
  let request = !generation and graph = Runtime.repo () in
  let current () = request = !generation && graph = Runtime.repo () in
  let visible () = current () && Dialogs_state.is_open "export-page" in
  mutate st (fun s -> { s with copied = false; content = None; png = None;
    png_url = None; png_bytes = None; png_ready = false; pdf_bytes = None;
    pdf_preview_url = None; pdf_status = Pdf_idle });
  let state = cur st in
  match state.fmt with
  | Png -> png st ~current:visible
  | Pdf -> pdf st ~current:visible state
  | Text | Opml | Html | Edn ->
      (let* () = Js.Promise.resolve () in
       let* content = match state.fmt with
         | Text -> Request.export_text graph state
         | Opml | Html -> Request.export_structured graph state
         | Edn -> Request.export_edn graph state ~serialize
         | Png | Pdf -> assert false in
       if current () then (
         mutate st (fun s -> { s with content = Some content });
         Runtime.flush ());
       Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
             if current () then (
               Ui_services.log_error ("Page export failed", error);
               Toast.error (I18n.t1 "ui/error-boundary-error" "page-export:failed"));
             Js.Promise.resolve ())
      |> ignore

let save_text state =
  match state.content with
  | None -> ()
  | Some content ->
      let ext, mime =
        match state.fmt with
        | Text -> "txt", "text/plain"
        | Opml -> "opml", "text/xml"
        | Html -> "html", "text/html"
        | Edn -> "edn", "application/edn"
        | Png | Pdf -> invalid_arg "Expected a text export"
      in
      let filename = Export_filename.filename (Ui_services.time_now ()) ext in
      Ui_services.files_download_text ~filename ~mime content
