(* Export dialog body (.export) — actions that run the worker export
   endpoints and trigger real browser downloads (Blob + a[download]).
   Mirrors frontend/handler/export + components/export.cljs. *)

open Promise_ext
open Lui_elements

module T = I18n

(* worker invokes here stay Js.Promise while the Ui_services fs ops
   return Ui_task — task_of_promise bridges at the boundary *)
let task_of = Subs_state.task_of_promise

let ( let$ ) = Ui_task.bind

let export_name graph =
  let rec start i =
    if i < String.length graph && (graph.[i] = '/' || graph.[i] = '\\') then start (i + 1)
    else i in
  let offset = start 0 in
  String.sub graph offset (String.length graph - offset)
  |> String.map (function '/' | '\\' | ':' -> '_' | c -> c)

let secs () = int_of_float (Ui_services.time_now () /. 1000.)

let then_keep promise f =
  ignore (let* value = promise in f value; Js.Promise.resolve ())

let export_command kind uuid =
  let graph = Runtime.repo () in
  if graph <> "" then
    match kind, uuid with
    | ("block" | "page"), None ->
        Toast.warning (T.t (kind ^ "/not-found-warning"))
    | "dev/export-client-ops-sqlite", _ ->
        then_keep (Runtime.invoke1 "thread-api/export-client-ops-db-binary"
          (Wire.String graph)) (function
          | Wire.Binary data ->
              Ui_services.files_download_binary
                ~filename:(Printf.sprintf "%s_client_ops_%d.sqlite" (export_name (Graphs_ops.short_name graph)) (secs ()))
                ~mime:"application/octet-stream" data
          | _ -> Toast.error (T.t "export/error-unexpected"))
    | "dev/recompute-checksum", _ ->
        then_keep (Runtime.invoke1 "thread-api/recompute-checksum-diagnostics"
          (Wire.String graph)) (fun data ->
          Ui_services.files_download_text
            ~filename:(Printf.sprintf "%s_checksum_%d.edn" (export_name (Graphs_ops.short_name graph)) (secs ()))
            ~mime:"application/edn" (Edn.to_string data))
    | _ ->
        let target = match kind, uuid with
          | "block", Some uuid ->
              [Wire.kw "block-id", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]]
          | "page", Some uuid ->
              [Wire.kw "page-id", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]]
          | "graph-ontology", None -> []
          | _ -> invalid_arg ("export command: " ^ kind)
        in
        then_keep (Runtime.invoke2 "thread-api/export-edn" (Wire.String graph)
          (Wire.Map ((Wire.kw "export-type", Wire.Keyword kind) :: target)))
          (fun data ->
            match Wire.get data "export-edn-error" with
            | Some error -> Toast.error (Edn.to_string error)
            | None ->
                ignore (Ui_task.catch
                  (Ui_task.bind (Ui_services.clipboard_write_text (Edn.to_string data))
                    (fun () ->
                      Toast.success (T.t ("export/" ^ kind ^ "-data-copied"));
                      Ui_task.resolve ()))
                  (fun error ->
                    Ui_services.log_error_message (Printexc.to_string error);
                    Ui_task.resolve ())))

let show_data command uuid =
  match uuid with
  | None -> Toast.warning (T.t (if command = "dev/show-page-data"
      then "page/not-found-warning" else "block/not-found-warning"))
  | Some uuid ->
      let graph = Runtime.repo () in
      let pull selector target = Runtime.invoke3 "thread-api/pull"
          (Wire.String graph) (Wire.String selector) target in
      let debug_data data =
        match data with
        | Wire.Map entries ->
            let extra =
              (match Wire.get data "block/properties" with
               | Some (Wire.Array pairs | Wire.List pairs) when pairs <> [] ->
                   let pairs = List.map (function
                       | Wire.Array [key; value] | Wire.List [key; value] -> key, value
                       | _ -> invalid_arg "block/properties requires key/value pairs") pairs in
                   [Wire.kw "block.debug/properties", Wire.Map pairs]
               | _ -> [])
              @ (match Wire.get data "block/refs" with
                 | Some (Wire.Array refs | Wire.List refs | Wire.Set refs) when refs <> [] ->
                     [Wire.kw "block.debug/refs", Wire.Array
                        (List.map (fun reference -> Option.value
                            (Wire.get reference "block/title") ~default:reference) refs)]
                 | _ -> []) in
            Wire.Map (entries @ extra)
        | _ -> data in
      ignore (let* target =
        if command = "dev/show-page-data" then
          let* block = pull "[:db/id {:block/page [:db/id]}]"
              (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]) in
          Js.Promise.resolve (Option.bind (Wire.get block "block/page")
              (fun page -> Wire.get page "db/id")
            |> fun page -> match page with Some id -> Some id | None -> Wire.get block "db/id")
        else Js.Promise.resolve (Some (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid])) in
        match target with
        | None -> Toast.warning (T.t "page/not-found-warning"); Js.Promise.resolve ()
        | Some target ->
            let* data = pull "[*]" target in
            let* data = if command = "dev/show-block-ast" then
                let title = match Wire.get data "block/title" with
                  | Some (Wire.String title) -> title
                  | _ -> invalid_arg "AST block requires a title" in
                let format = match Wire.get data "block/format" with
                  | None -> "markdown"
                  | Some (Wire.Keyword format | Wire.String format) -> format
                  | _ -> invalid_arg "AST block format must be a keyword or string" in
                Runtime.invoke3 "thread-api/parse-content-ast" (Wire.String graph)
                  (Wire.String format) (Wire.String title)
              else Js.Promise.resolve data in
            let prefix = "ID: " ^ Option.fold ~none:"nil" ~some:Edn.to_string
                (Wire.get data "db/id") ^ "\n" in
            let body = Edn.pretty (debug_data data) in
            Toast.code ~copy_first:(command = "dev/show-block-ast")
              ~prefix:(if command = "dev/show-block-ast" then "" else prefix) body;
            Ui_services.log_info body;
            Js.Promise.resolve ())

let with_graph ?(error_key="export/error-unexpected") f () =
  let graph = Runtime.repo () in
  (let* () = Js.Promise.resolve () in
   if graph = "" then failwith "Export requires an open graph";
   f graph)
  |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("Graph export failed", error);
       Toast.error (T.t error_key);
       Js.Promise.resolve ())

let download graph format =
  let extension = match format with `Sqlite -> "sqlite" | `Zip -> "zip" in
  let filename = Printf.sprintf "%s_%d.%s"
      (export_name (Graphs_ops.short_name graph)) (secs ()) extension in
  Graph_download.save ~graph ~filename format

let export_binary = with_graph (fun graph -> download graph `Sqlite)
let export_zip = with_graph ~error_key:"export/zip-error" (fun graph -> download graph `Zip)

let validation_has_errors validation =
  match Wire.get validation "errors" with
  | Some errors when errors <> Wire.Nil && errors <> Wire.Array []
                    && errors <> Wire.List [] && errors <> Wire.Map [] -> true
  | _ -> false

let repair_graph_before_export graph =
  ignore
    ((let* repair = Runtime.invoke1 "thread-api/validate-db" (Wire.String graph) in
      if validation_has_errors repair then Toast.error (T.t "export/validation-repair-failed")
      else Toast.success (T.t "export/validation-repair-success");
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
         Ui_services.log_error ("Graph validation repair failed", error);
         Toast.error (T.t "export/validation-repair-failed");
         Js.Promise.resolve ()))

let export_edn = with_graph (fun graph ->
  let* validation =
    Runtime.invoke2 "thread-api/validate-db" (Wire.String graph)
      (Wire.Map [ Wire.kw "fix", Wire.Bool false ])
  in
  if Rtc_error.is_error validation then failwith "Graph validation failed";
  if validation_has_errors validation then begin
    Dialogs_state.ask
      ~title:(T.t "export/validation-repair-title")
      ~desc:(T.t "export/validation-repair-required")
      ~destructive:false
      ~confirm_label:(T.t "export/validation-repair-action")
      ~on_confirm:(fun () -> repair_graph_before_export graph)
      ();
    Js.Promise.resolve ()
  end else
  let* w =
    Runtime.invoke2 "thread-api/export-edn" (Wire.String graph)
      (Wire.Map
         [ (Wire.kw "export-type", Wire.Keyword "graph")
         ; ( Wire.kw "graph-options"
           , Wire.Map [ (Wire.kw "include-timestamps?", Wire.Bool true) ] )
         ])
  in
  if Wire.get w "export-edn-error" <> None then failwith "Could not export the graph as EDN";
  let text = match w with
    | Wire.Map _ -> Edn.pretty w
    | _ -> failwith "Invalid EDN export response" in
  Ui_services.files_download_text
    ~filename:(Printf.sprintf "%s_%d.edn" (export_name graph) (secs ()))
    ~mime:"application/edn" text;
  Js.Promise.resolve ())

let export_markdown = with_graph (fun graph ->
  let config = (Runtime.model ()).Model.graph_config in
  let indentation =
    match Wire.get config "export/bullet-indentation" with
    | None | Some (Wire.Keyword "tab") -> "\t"
    | Some (Wire.Keyword "two-spaces") -> "  "
    | Some (Wire.Keyword "four-spaces") -> "    "
    | Some (Wire.Keyword "eight-spaces") -> "        "
    | Some _ -> "\t"
  in
  let* w =
    Runtime.invoke2 "thread-api/export-get-all-markdown-files"
      (Wire.String graph)
      (Wire.Map [Wire.kw "export-bullet-indentation", Wire.String indentation])
  in
  match w with
  | Wire.Array pairs ->
      let strip_leading_slashes name =
        let n = String.length name in
        let rec first i = if i < n && name.[i] = '/' then first (i + 1) else i in
        let i = first 0 in
        String.sub name i (n - i)
      in
      let zip_base = Printf.sprintf "%s_markdown_%d" (export_name (Graphs_ops.short_name graph)) (secs ()) in
      let files =
        List.filter_map
          (fun p ->
            match p with
            | Wire.Array [ Wire.String name; Wire.String content ]
            | Wire.List [ Wire.String name; Wire.String content ] ->
                if String.trim content = "" then None
                else
                  Some
                    ( zip_base ^ "/" ^ strip_leading_slashes name
                    , Platform.encode_utf8_bytes content )
            | _ -> failwith "Invalid Markdown file")
          pairs
      in
      let z = Zip.build files in
      Ui_services.files_download_binary
        ~filename:(zip_base ^ ".zip")
        ~mime:"application/zip" z;
      Js.Promise.resolve ()
  | _ -> failwith "Invalid Markdown export response")

let export_transit = with_graph (fun graph ->
  let* w =
    Runtime.invoke1 "thread-api/export-get-debug-datoms"
      (Wire.String graph)
  in
  let text = match w with
    | Wire.Array (_ :: _) -> Transit.to_string w
    | _ -> failwith "Invalid debug datoms" in
  Ui_services.files_download_text
    ~filename:
      (Printf.sprintf "%s-debug-datoms_%d.transit" (export_name (Graphs_ops.short_name graph))
         (secs ()))
    ~mime:"application/transit+json" text;
  Js.Promise.resolve ())

(* MIME for embedded asset data URIs — the extension drives decoding,
   matching Asset_store.object_url. *)
let publishing_mime filename =
  let ext =
    match String.rindex_opt filename '.' with
    | Some i -> String.sub filename (i + 1) (String.length filename - i - 1)
    | None -> ""
  in
  match String.lowercase_ascii ext with
  | "png" -> "image/png"
  | "jpg" | "jpeg" -> "image/jpeg"
  | "gif" -> "image/gif"
  | "svg" -> "image/svg+xml"
  | "webp" -> "image/webp"
  | "avif" -> "image/avif"
  | "bmp" -> "image/bmp"
  | "ico" -> "image/x-icon"
  | "pdf" -> "application/pdf"
  | _ -> "application/octet-stream"

(* Embed the referenced public assets as data URIs so the single file works
   from an empty folder over file://. Only filenames in the worker's asset
   list are embedded — the worker computes it from the privacy-filtered db,
   so bytes of private assets never enter the export. *)
let embed_publishing_assets ~repo html asset_filenames =
  let public = Hashtbl.create (List.length asset_filenames) in
  List.iter (fun name -> Hashtbl.replace public ("../assets/" ^ name) name) asset_filenames;
  let embedded = Hashtbl.create 16 in
  let load name =
    match Hashtbl.find_opt embedded name with
    | Some url -> Js.Promise.resolve url
    | None ->
        let* data = Asset_store.read_asset ~repo ~name in
        let payload = String.init (Js.Typed_array.Uint8Array.length data)
            (fun i -> Char.chr (Js.Typed_array.Uint8Array.unsafe_get data i)) in
        let url = "data:" ^ publishing_mime name ^ ";base64," ^ Str_util.base64_encode payload in
        Hashtbl.add embedded name url;
        Js.Promise.resolve url
  in
  (* The HTML writer quotes attributes and escapes quotes in their values.
     Match entire URLs in one pass, leaving prose and filenames with a
     common prefix unchanged. *)
  let rec embed acc = function
    | attr :: url :: rest when (Str_util.ends_with attr " src=" || Str_util.ends_with attr " href=")
                               && Hashtbl.mem public url ->
        let* data_url = load (Hashtbl.find public url) in
        let attr = if Str_util.ends_with attr " href=" then
            String.sub attr 0 (String.length attr - 6) ^ " download href="
          else attr in
        embed (data_url :: attr :: acc) rest
    | part :: rest -> embed (part :: acc) rest
    | [] -> Js.Promise.resolve (String.concat "\"" (List.rev acc))
  in
  embed [] (String.split_on_char '"' html)

let export_html () =
  (let repo = Runtime.repo () in
   if repo = "" then failwith "Publishing requires an open graph";
   let* config = Sdk_config.read_config repo in
   let* w = Runtime.invoke2 "thread-api/build-publishing-html" (Wire.String repo)
     (Wire.Map
       [ Wire.Keyword "repo", Wire.String repo
       ; Wire.Keyword "repo-config", config
       ; Wire.Keyword "standalone?", Wire.Bool true ]) in
   let html = match Wire.get w "html" with
     | Some (Wire.String html) -> html
     | _ -> failwith "Publishing HTML missing" in
   let assets = match Wire.get w "asset-filenames" with
     | Some (Wire.Array assets) -> List.map (function
         | Wire.String name -> name
         | _ -> failwith "Publishing asset filename must be a string") assets
     | _ -> failwith "Publishing assets missing" in
   let* html = embed_publishing_assets ~repo html assets in
   Ui_services.files_download_binary ~filename:"index.html"
     ~mime:"text/html" (Platform.encode_utf8_bytes html);
   Js.Promise.resolve ())
  |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("Publishing export failed", error);
       Toast.error (T.t "export/public-pages-failed-error");
       Js.Promise.resolve ())

let muted = "var(--lx-gray-11, var(--ls-primary-text-color))"
let ink = "var(--lx-gray-12, var(--ls-secondary-text-color))"

let section_heading label =
  text ~font_size:"13px" ~line_height:"18px" ~font_weight:500
    ~foreground:muted ~value:(T.t label) []

let description_text =
  text ~font_size:"13px" ~line_height:"18px" ~font_weight:400 ~min_width:0
    ~white_space:`normal ~foreground:muted

let description value = description_text ~value []

let run_export ctx pending key export () =
  if Signal.get_state pending = None then begin
    Runtime.signal_set pending (Some key);
    then_keep (export ()) (fun () ->
      if Ui_effect.alive ctx.Lui_ui.ui_scope then Runtime.signal_set pending None)
  end

let full_backup ctx pending ms =
  let active = Signal.value pending in
  row ~accessibility_identifier:"ls-ex-backup" ~padding:14 ~corner_radius:10 ~gap:12
    ~background:"var(--lx-gray-03, hsl(var(--muted)))"
    ~flex_wrap:`wrap ~cross:`center ~min_width:0
    [ row ~gap:12 ~grow:6. ~min_width:180 ~cross:`center
        [ icon ~name:(`app "file-zip") ~point_size:30 ~foreground:ink []
        ; column ~gap:3 ~grow:1. ~min_width:0
            [ text ~value:(reactive (fun model ->
                  Option.fold ~none:"" ~some:Graphs_ops.short_name model.Model.repo) ms)
                ~font_size:"15px" ~font_weight:600 ~line_height:"20px"
                ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis ~foreground:ink []
            ; description (T.t "export.backup/zip-desc") ] ]
    ; Ui_components.button ~key:"ex-zip" ~grow:1. ~variant:`primary ~size:`sm ~height:34
        ~icon:(`app "download") ~disabled:(reactive Option.is_some active)
        ~text:(reactive (fun current ->
          T.t (if current = Some "ex-zip" then "export/creating-zip" else "export/download-zip")) active)
        ~on_press:(run_export ctx pending "ex-zip" export_zip) [] ]

let export_row ctx pending ~key glyph format title desc export =
  let active = Signal.value pending in
  Ui_components.with_props
    [Ui_components.Prop.height_auto; Ui_components.Prop.white_space `normal]
    (Ui_components.button ~key ~text:"" ~label:(T.t title) ~variant:`ghost ~gap:12 ~main:`start
       ~cross:`center ~min_width:0 ~padding_vertical:11 ~padding_horizontal:8
       ~disabled:(reactive Option.is_some active)
       ~on_press:(run_export ctx pending key export)
       [ icon ~name:(Icons.name_ref glyph) ~point_size:19 ~foreground:muted []
       ; row ~grow:1. ~min_width:0 ~gap:2 ~flex_wrap:`wrap ~cross:`center
           [ text ~value:format ~min_width:96 ~font_size:"14px" ~font_weight:500
               ~line_height:"20px" ~white_space:`normal ~foreground:ink []
           ; text ~min_width:148 ~grow:1. ~font_size:"13px" ~line_height:"18px"
               ~white_space:`normal ~foreground:muted ~font_weight:400
               ~value:(reactive (fun current ->
                 T.t (if current = Some key then "export/exporting" else desc)) active) [] ]
       ; icon ~point_size:16 ~foreground:muted ~name:(`app "download") [] ])

(* A folder name persisted in a graph cannot authorize a filesystem write.
   Keep the live directory grant and its timer together for this graph session. *)
type backup = {
  graph : string;
  dir : Ui_services.fs_dir;
  scope : Signal.scope;
  mutable writing : bool;
}

let folder_sig : backup option Signal.state option ref = ref None

let folder_st ctx =
  match !folder_sig with
  | Some state -> state
  | None ->
      let state = Signal.state ctx.Lui_ui.ui_scheduler None in
      folder_sig := Some state;
      state

let clear_folder state =
  Option.iter (fun backup -> Signal.dispose_scope backup.scope) (Signal.get_state state);
  Signal.set state None

let current backup =
  Ui_effect.alive backup.scope && Runtime.repo () = backup.graph

let backup_notify ok =
  match ok with
  | `unchanged -> Toast.success (T.t "export/no-updates-since-last-export")
  | `written -> Toast.success (T.t "export/backup-successful")
  | `err -> Toast.error (T.t "export/db-backup-error")

let write_backup backup =
  let dir = backup.dir in
  let repo_name = Graphs_ops.short_name backup.graph in
  Ui_task.catch
    (let$ graph_dir = dir.Ui_services.get_dir repo_name in
     let$ backups = graph_dir.Ui_services.get_dir "backups" in
     let$ fh = graph_dir.Ui_services.get_file "db.sqlite" in
     let$ f = fh.Ui_services.fh_file () in
     let$ fbin = f.Ui_services.file_binary () in
     if not (current backup) then Ui_task.resolve `err else
     let$ data = task_of (Graphs_ops.snapshot backup.graph) in
     if not (current backup) then Ui_task.resolve `err
     else if fbin = data then Ui_task.resolve `unchanged
     else
       let$ () =
         if f.Ui_services.file_size > 0. then
           fh.Ui_services.fh_move backups
             (Printf.sprintf "%.0f.db.sqlite"
                (Ui_services.time_now ()))
         else Ui_task.resolve ()
       in
       let$ fh2 = graph_dir.Ui_services.get_file "db.sqlite" in
       let$ wr = fh2.Ui_services.fh_writable () in
       let$ () = wr.Ui_services.w_write data in
       let$ () = wr.Ui_services.w_close () in
       let$ () = Ui_task.catch (backups.Ui_services.truncate_old_versions ())
         (fun error ->
           Ui_services.log_error ("Graph backup pruning failed", error);
           Ui_task.resolve ()) in
       Ui_task.resolve `written)
    (fun _ ->
      (* access expired — repick like cljs verifyPermission *)
      Ui_task.resolve `err)


let backup_now backup =
  if current backup && not backup.writing then begin
    backup.writing <- true;
    ignore (Ui_task.bind (write_backup backup) (fun result ->
        backup.writing <- false;
        if current backup then backup_notify result;
        Ui_task.resolve ()))
  end

let choose_folder ctx state =
  let graph = Runtime.repo () in
  if graph <> "" then
    Ui_effect.task ~scope:ctx.Lui_ui.ui_scope (Ui_services.files_show_dir_picker ())
      ~error:(fun _ -> ())
      ~ok:(fun dir ->
        if Runtime.repo () = graph then begin
          clear_folder state;
          let scope = Signal.scope "graph-backup" in
          let backup = { graph; dir; scope; writing = false } in
          Signal.set state (Some backup);
          ignore (Signal.own scope (Signal.subscribe ~emit_initial:false
            (Runtime.model_signal ()) (fun model ->
              if model.Model.repo <> Some graph then clear_folder state)));
          ignore (Ui_effect.interval ~scope (60 * 60 * 1000) (fun () -> backup_now backup));
          Runtime.flush ()
        end)

let auto_backup ctx =
  if not (Ui_services.files_dir_picker_supported ()) then
    column ~gap:4
      [ section_heading "export.backup/schedule"
      ; (if Settings_state.supports_automatic_backups () then begin
           Settings_state.ensure ctx;
           description_text ~value:(reactive (fun _ ->
             if Settings_state.automatic_backups () then T.t "export.backup/automatic-native-desc"
             else T.t "export.backup/automatic-native-off") (Settings_state.signal ())) []
         end else
           description (T.t "export.backup/unsupported-desc"
             |> I18n.replace_all ~pat:"{{" ~rep:""
             |> I18n.replace_all ~pat:"}}" ~rep:"")) ]
  else
    let state = folder_st ctx in
    column ~gap:8 ~min_width:0
      [ row ~gap:12 ~flex_wrap:`wrap ~cross:`center ~main:`space_between
          [ column ~gap:4 ~min_width:180 ~grow:6.
              [ section_heading "export.backup/schedule"
              ; description (T.t "export.backup/hourly-note") ]
          ; reactive (function
              | None ->
                  Ui_components.button ~key:"ab-set" ~grow:1. ~variant:`outline ~size:`sm ~height:32
                    ~icon:(`app "folder") ~text:(T.t "export.backup/set-folder-first")
                    ~on_press:(fun () -> choose_folder ctx state) []
              | Some backup ->
                  Ui_components.button ~key:"ab-go" ~grow:1. ~variant:`outline ~size:`sm ~height:32
                    ~text:(T.t "export.backup/backup-now")
                    ~on_press:(fun () -> backup_now backup) [])
              (Signal.value state) ]
      ; if_ ~test:(reactive Option.is_some (Signal.value state))
          (row ~gap:6 ~min_width:0 ~cross:`center
             [ text ~value:(T.t "export.backup/folder") ~font_size:"13px" ~foreground:muted []
             ; text ~value:(reactive (function Some backup -> backup.dir.dir_name | None -> "")
                 (Signal.value state)) ~font_size:"13px" ~min_width:0 ~grow:1.
                 ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis []
             ; Ui_components.icon_button ~key:"ab-x" ~size:`icon ~icon:(`app "x") ~variant:`ghost
                 ~label:(T.t "export.backup/cancel")
                 ~on_press:(fun () -> clear_folder state; Runtime.flush ()) [] ]) ]

let body (ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
    let pending = Signal.state ctx.ui_scheduler None in
    let action = export_row ctx pending in
    column ~key:"export" ~style_class:"export" ~gap:16 ~min_width:0
      [ full_backup ctx pending ms
      ; column ~style_class:"ls-ex-list" ~gap:2 ~min_width:0
          ([ section_heading "export/other-formats"
           ; action ~key:"ex-md" "markdown" "Markdown" "export/markdown" "export/markdown-desc" export_markdown
           ; action ~key:"ex-db" "database" "SQLite" "export/sqlite-db" "export.backup/sqlite-desc" export_binary
           ; action ~key:"ex-edn" "braces" "EDN" "export/db-edn" "export/edn-desc" export_edn ]
           @ (if Daemon_client.is_electron () then
                [action ~key:"ex-html" "world" "HTML" "export/public-pages" "export/public-pages-desc" export_html]
              else [])
           @ [action ~key:"ex-tr" "bug" "Transit" "export/debug-transit-file" "export/debug-transit-desc" export_transit])
      ; divider ~orientation:`horizontal ~margin:0 []
      ; auto_backup ctx ])
