(* Export dialog body (.export) — links that run the worker export
   endpoints and trigger real browser downloads (Blob + a[download]).
   Mirrors frontend/handler/export + components/export.cljs. *)

open Promise_ext
open Lui_elements

module T = I18n

(* worker invokes here stay Js.Promise while the Ui_services fs ops
   return Ui_task — task_of_promise bridges at the boundary *)
let task_of = Subs_state.task_of_promise

let ( let$ ) = Ui_task.bind

let repo () =
  match (Runtime.model ()).Model.repo with
  | Some r -> r
  | None -> "logseq_db_Demo"

let short_repo () =
  let r = repo () in
  let p = "logseq_db_" in
  if String.starts_with ~prefix:p r then
    String.sub r (String.length p) (String.length r - String.length p)
  else r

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
                ~filename:(Printf.sprintf "%s_client_ops_%d.sqlite" (export_name (short_repo ())) (secs ()))
                ~mime:"application/octet-stream" data
          | _ -> Toast.error (T.t "export/error-unexpected"))
    | "dev/recompute-checksum", _ ->
        then_keep (Runtime.invoke1 "thread-api/recompute-checksum-diagnostics"
          (Wire.String graph)) (fun data ->
          Ui_services.files_download_text
            ~filename:(Printf.sprintf "%s_checksum_%d.edn" (export_name (short_repo ())) (secs ()))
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

let export_binary () =
  let* w = Runtime.invoke1 "thread-api/export-db-binary" (Wire.String (repo ())) in
  match w with
  | Wire.Binary data ->
      Ui_services.files_download_binary
        ~filename:
          (Printf.sprintf "%s_%d.sqlite" (export_name (short_repo ())) (secs ()))
        ~mime:"application/octet-stream" data;
      Js.Promise.resolve ()
  | _ -> Js.Promise.resolve ()

let export_zip () =
  let graph = repo () in
  let filename = Printf.sprintf "%s_%d.zip" (export_name (short_repo ())) (secs ()) in
  (let* w = Runtime.invoke1 "thread-api/export-db-binary" (Wire.String graph) in
   match w with
   | Wire.Binary data ->
       let* assets = Asset_store.backup_entries ~repo:graph in
       let archive = Zip.build (("db.sqlite", data) :: assets) in
       Ui_services.files_download_binary ~filename ~mime:"application/zip" archive;
       Js.Promise.resolve ()
   | _ -> Js.Promise.reject (Failure "Could not export the database snapshot"))
  |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("Graph ZIP export failed", error);
       Toast.error (T.t "export/zip-error");
       Js.Promise.resolve ())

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

let export_edn () =
  let graph = repo () in
  let* validation =
    Runtime.invoke2 "thread-api/validate-db" (Wire.String graph)
      (Wire.Map [ Wire.kw "fix", Wire.Bool false ])
  in
  if validation_has_errors validation then begin
    Dialogs_state.ask
      ~title:(T.t "export/validation-repair-title")
      ~desc:(T.t "export/validation-repair-required")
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
  if Wire.get w "export-edn-error" <> None then Js.Promise.resolve () else
  let text =
    try Edn.pretty w with _ -> Transit.to_string w
  in
  Ui_services.files_download_text
    ~filename:(Printf.sprintf "%s_%d.edn" (export_name graph) (secs ()))
    ~mime:"application/edn" text;
  Js.Promise.resolve ()

let export_markdown () =
  let config = (Runtime.model ()).Model.graph_config in
  let indentation =
    match Wire.get config "export/bullet-indentation" with
    | None | Some (Wire.Keyword "tab") -> "\t"
    | Some (Wire.Keyword "two-spaces") -> "  "
    | Some (Wire.Keyword "four-spaces") -> "    "
    | Some (Wire.Keyword "eight-spaces") -> "        "
    | Some _ -> invalid_arg "Invalid export/bullet-indentation in graph config"
  in
  let* w =
    Runtime.invoke2 "thread-api/export-get-all-markdown-files"
      (Wire.String (repo ()))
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
      let zip_base = Printf.sprintf "%s_markdown_%d" (export_name (short_repo ())) (secs ()) in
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
            | _ -> None)
          pairs
      in
      let z = Zip.build files in
      Ui_services.files_download_binary
        ~filename:(zip_base ^ ".zip")
        ~mime:"application/zip" z;
      Js.Promise.resolve ()
  | _ -> Js.Promise.resolve ()

let export_transit () =
  let* w =
    Runtime.invoke1 "thread-api/export-get-debug-datoms"
      (Wire.String (repo ()))
  in
  let text =
    try Transit.to_string w with _ -> Edn.to_string w
  in
  Ui_services.files_download_text
    ~filename:
      (Printf.sprintf "%s-debug-datoms_%d.transit" (export_name (short_repo ()))
         (secs ()))
    ~mime:"application/transit+json" text;
  Js.Promise.resolve ()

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

(* cljs [:a {:href "#" :on-click prevent-default}] — an action label,
   not a navigation link, so it maps to pressable text, not `link` *)
let link ~key label_ desc on_click =
  column ~key
    (text ~key:(key ^ "-a") ~font_size:"1rem" ~line_height:"1.5rem"
       ~foreground:"var(--lx-accent-11)" ~font_weight:500 ~value:label_
       ~on_press:(fun _ -> ignore (on_click ()))
       []
     :: (if desc = "" then []
         else
           [ Ui_components.with_props [Ui_components.Prop.opacity 0.7]
               (paragraph ~key:(key ^ "-d") ~font_size:"0.875rem"
               ~line_height:"1.25rem" ~margin_top:8 ~margin_bottom:0
               ~foreground:"var(--ls-primary-text-color)"
               ~value:desc []) ]))

(* cljs components/export.cljs auto-backup — File System Access folder
   picker, folder name persisted under :logseq.kv/graph-backup-folder,
   hourly writes of <graph-dir>/db.sqlite with the old file rotated into
   <graph-dir>/backups/. *)

let backup_folder_key = "logseq.kv/graph-backup-folder"

let handle_ref : Ui_services.fs_dir option ref = ref None

let interval_ref : int option ref = ref None

let folder_sig : string option Signal.state option ref = ref None

let folder_st ctx =
  match !folder_sig with
  | Some s -> s
  | None ->
      let s = Signal.state ctx.Lui_ui.ui_scheduler None in
      folder_sig := Some s;
      s

let set_folder ctx v =
  Signal.set (folder_st ctx) v;
  Runtime.flush ()

let kv_transact tx =
  Runtime.invoke "thread-api/transact"
    [ Wire.String (repo ()); Wire.Array tx; Wire.Nil; Wire.Nil ]

let write_kv name =
  kv_transact
    [ Wire.Map
        [ (Wire.kw "db/ident", Wire.Keyword backup_folder_key)
        ; (Wire.kw "kv/value", Wire.String name) ] ]

let retract_kv () =
  kv_transact
    [ Wire.Array
        [ Wire.Keyword "db/retractEntity"; Wire.Keyword backup_folder_key ]
    ]

let backup_notify ok =
  match ok with
  | `unchanged -> Toast.success (T.t "export/no-updates-since-last-export")
  | `written -> Toast.success (T.t "export/backup-successful")
  | `err -> Toast.error (T.t "export/db-backup-error")

let backup_now () : [ `unchanged | `written | `err ] Ui_task.t =
  match !handle_ref with
  | None -> Ui_task.resolve `err
  | Some dir ->
      let repo_name = short_repo () in
      Ui_task.catch
        (let$ graph_dir = dir.Ui_services.get_dir repo_name in
         let$ backups = graph_dir.Ui_services.get_dir "backups" in
         let$ fh = graph_dir.Ui_services.get_file "db.sqlite" in
         let$ f = fh.Ui_services.fh_file () in
         let$ fbin = f.Ui_services.file_binary () in
         let$ w =
           task_of
             (Runtime.invoke1 "thread-api/export-db-binary"
                (Wire.String (repo ())))
         in
         match w with
         | Wire.Binary data ->
             if fbin = data then Ui_task.resolve `unchanged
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
               Ui_task.resolve `written
         | _ -> Ui_task.resolve `err)
        (fun _ ->
          (* access expired — repick like cljs verifyPermission *)
          Ui_task.resolve `err)

let auto_backup_interval () =
  (match !interval_ref with
   | Some i -> Ui_services.timers_clear_interval i
   | None -> ());
  interval_ref :=
    Some
      (Ui_services.timers_interval
         (fun () ->
           ignore
             (Ui_task.bind (backup_now ()) (fun r ->
                  backup_notify r;
                  Ui_task.resolve ())))
         (60 * 60 * 1000))

let choose_folder ctx =
  ignore
    (Ui_task.catch
       (let$ dir = Ui_services.files_show_dir_picker () in
        handle_ref := Some dir;
        let$ _ = task_of (write_kv dir.Ui_services.dir_name) in
        set_folder ctx (Some dir.Ui_services.dir_name);
        auto_backup_interval ();
        Ui_task.resolve ())
       (fun _ -> Ui_task.resolve ()))

let clear_folder ctx =
  handle_ref := None;
  (match !interval_ref with
   | Some i -> Ui_services.timers_clear_interval i; interval_ref := None
   | None -> ());
  ignore
    (Ui_task.bind (task_of (retract_kv ())) (fun _ ->
         set_folder ctx None;
         Ui_task.resolve ()))

let load_folder ctx =
  try
    (let* w =
       Runtime.invoke "thread-api/get-key-value"
         [ Wire.String (repo ()); Wire.Keyword backup_folder_key ]
     in
     (match w with
      | Wire.String name ->
          Signal.set (folder_st ctx) (Some name);
          Runtime.flush ()
      | _ -> ());
     Js.Promise.resolve ())
    |> Js.Promise.catch (fun _ -> Js.Promise.resolve ())
    |> ignore
  with _ -> ()

let auto_backup ctx =
  column ~key:"ab" ~gap:16
    [ Ui_components.with_props [Ui_components.Prop.opacity 0.5]
        (text ~key:"ab-h" ~font_weight:500 ~value:(T.t "export.backup/schedule") [])
    ; (if not (Ui_services.files_dir_picker_supported ()) then
         box ~key:"ab-na"
           [ text ~key:"ab-na-s"
               (* the dict text embeds a cljs {{component}} link slot —
                  native renders its inner caption plainly *)
               ~value:
                 (if String.starts_with ~prefix:"Logseq Native/" (Ui_services.env_user_agent ()) then
                    T.t "export.backup/automatic-native-desc"
                  else
                    T.t "export.backup/unsupported-desc"
                    |> I18n.replace_all ~pat:"{{" ~rep:""
                    |> I18n.replace_all ~pat:"}}" ~rep:"")
               [] ]
       else
         let folder_sig = Signal.value ((folder_st ctx)) in
         Logseq_el.fragment
           [ Lui_elements.if_
               ~test:
                 (Logseq_el.own ctx
                    (Signal.map (fun f -> f <> None) folder_sig))
               (column ~key:"ab-in" ~gap:16
                  [ row ~key:"ab-row" ~gap:4 ~cross:`center
                      ~data_attrs:[ ("style", "font-size:0.875rem") ]
                      [ Ui_components.with_props [Ui_components.Prop.opacity 0.5]
                          (text ~key:"ab-l" ~value:(T.t "export.backup/folder") [])
                      ; text ~key:"ab-n"
                          ~value:(reactive (function
                            | Some name -> name | None -> "")
                            folder_sig)
                          []
                      ; Ui_components.icon_button ~key:"ab-x" ~size:`icon ~icon:(`app "x") ~variant:`ghost
                          ~autofocus:true
                          ~style_class:"ui__button as-ghost"
                          ~label:(T.t "export.backup/cancel")
                          ~on_press:(fun _ -> clear_folder ctx)
                          [] ]
                  ; Ui_components.with_props [Ui_components.Prop.opacity 0.5]
                      (text ~key:"ab-note" ~font_size:"0.875rem" ~line_height:"1.25rem"
                        ~value:(T.t "export.backup/hourly-note") [])
                  ; Ui_components.button ~key:"ab-go"
                      ~variant:`primary
                      ~text:(T.t "export.backup/backup-now")
                      ~on_press:(fun _ ->
                        ignore
                          (Ui_task.bind (backup_now ()) (fun r ->
                               backup_notify r;
                               Ui_task.resolve ()));
                        auto_backup_interval ()) [] ])
           ; Lui_elements.if_
               ~test:
                 (Logseq_el.own ctx
                    (Signal.map (fun f -> f = None) folder_sig))
               (column ~key:"ab-in" ~gap:16
                  [ Ui_components.button ~key:"ab-set"
                      ~autofocus:true
                      ~variant:`primary
                      ~text:(T.t "export.backup/set-folder-first")
                      ~on_press:(fun _ -> choose_folder ctx) []
                   ; Ui_components.with_props [Ui_components.Prop.opacity 0.5]
                       (text ~key:"ab-note" ~font_size:"0.875rem" ~line_height:"1.25rem"
                         ~value:(T.t "export.backup/hourly-note") []) ])
           ])
    ]

let body (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  load_folder ctx;
  (column ~key:"export" ~style_class:"export"
    [ Ui_components.page_heading ~key:"ex-h" ~margin_bottom:32
        ~value:(T.t "export/title") ()
    ; column ~key:"ex-list" ~style_class:"ls-ex-list" ~gap:16
        ~margin_left:4
        ([ link ~key:"ex-db" (T.t "export/sqlite-db") (T.t "export.backup/sqlite-desc")
             export_binary
         ; link ~key:"ex-zip" (T.t "export/zip") (T.t "export.backup/zip-desc")
             export_zip
         ; link ~key:"ex-edn" (T.t "export/db-edn") (T.t "export/edn-desc") export_edn
         ; link ~key:"ex-md" (T.t "export/markdown") "" export_markdown
         ; (if Daemon_client.is_electron () then
              link ~key:"ex-html" (T.t "export/public-pages") "" export_html
            else Logseq_el.fragment [])
         ; link ~key:"ex-tr" (T.t "export/debug-transit-file")
             (T.t "export/debug-transit-desc") export_transit
         ]
        @
        (* cljs web only shows the auto-backup section (hr + schedule) on
           the web platform, which this build always is *)
        [ column ~key:"ab-wrap"
            [ divider ~key:"ex-hr" ~orientation:`horizontal []
            ; auto_backup ctx
            ]
        ])
    ]))
