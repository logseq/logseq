(* File route — cljs components/file.cljs: #/file/<path> renders the
   graph file in a code editor (the settings "Edit config.edn" /
   "Edit custom.css" links land here).

   Content loads via thread-api/get-file-content. Like master's file-route
   CodeMirror, typing only updates the draft; the file is validated and
   written when the editor commits on blur or Escape. *)

open Lui_elements

let valid_file_content path content =
  if path <> Sdk_config.config_path then true
  else
    match Sdk_config.validate_config_content content with
    | _ -> true
    | exception (Edn.Parse_error _ | Invalid_argument _ | Sdk_config.Config_duplicate_key _ | Sdk_config.Config_schema_error _ as error) ->
        Sdk_config.report_config_error error;
        false

(* cljs set-file-content / config write shape: the file entity needs
   block/uuid + timestamps to pass transact validation *)
let save_request repo path content =
  if not (valid_file_content path content) then None
  else begin
    let now_ms = Int64.of_float (Js.Date.now ()) in
    Some
      (Runtime.invoke "thread-api/transact"
         [ Wire.String repo
         ; Wire.Array
             [ Wire.Map
                 [ (Wire.kw "block/uuid",
                    Wire.Uuid (Ui_services.env_random_uuid ()))
                 ; (Wire.kw "file/path", Wire.String path)
                 ; (Wire.kw "file/content", Wire.String content)
                 ; (Wire.kw "file/created-at", Wire.Date_ms now_ms)
                 ; (Wire.kw "file/last-modified-at", Wire.Date_ms now_ms) ] ]
         ; Wire.Nil
         ; Wire.Nil ]
       |> Js.Promise.then_ (fun _ ->
              Sdk_config.note_file_saved repo path content;
              Js.Promise.resolve ()))
  end

let save repo path content = ignore (save_request repo path content)

(* util/get-file-ext: text after the last dot *)
let file_ext path =
  match String.rindex_opt path '.' with
  | Some i -> String.sub path (i + 1) (String.length path - i - 1)
  | None -> ""

let controller ~repo ~path : t =
 Lui_elements.scoped (fun ctx ->
  let draft_st = Signal.state ctx.Lui_ui.ui_scheduler "" in
  let load_st = Signal.state ctx.Lui_ui.ui_scheduler Ui_effect.Loading in
  let last_saved = ref "" in
  let last_enqueued = ref "" in
  let save_serial = ref 0 in
  let write_tail = ref (Js.Promise.resolve ()) in
  let on_edit s = Runtime.signal_set draft_st s in
  let run_write serial content =
    try
      match save_request repo path content with
      | None -> Js.Promise.resolve ()
      | Some write ->
          write
          |> Js.Promise.then_ (fun _ ->
                 last_saved := content;
                 Js.Promise.resolve ())
          |> Js.Promise.catch (fun error ->
                 if serial = !save_serial then last_enqueued := !last_saved;
                 Ui_services.log_error ("File save failed", error);
                 Js.Promise.resolve ())
    with error ->
      if serial = !save_serial then last_enqueued := !last_saved;
      Ui_services.log_error ("File save failed", error);
      Js.Promise.resolve ()
  in
  let commit_content content =
    (* Native worker invokes are concurrent HTTP requests; keep this
       editor's writes in commit order so a revert cannot overtake the
       write it reverts. *)
    if content <> !last_enqueued && valid_file_content path content then begin
      incr save_serial;
      let serial = !save_serial in
      last_enqueued := content;
      write_tail :=
        (!write_tail
         |> Js.Promise.then_ (fun () -> run_write serial content))
    end
  in
  let commit_current () =
    commit_content (Signal.get (Signal.value draft_st))
  in
  Ui_effect.task ~scope:ctx.Lui_ui.ui_scope
    (Subs_state.task_of_promise
       (Runtime.invoke2 "thread-api/get-file-content"
          (Wire.String repo)
          (Wire.String path)))
    ~ok:(fun w ->
      (match w with
       | Wire.String s ->
           Runtime.signal_set draft_st s;
           last_saved := s;
           last_enqueued := s
       | _ -> ());
      Runtime.signal_set load_st (Ui_effect.Ready ());
      (* flush is deferred (scheduled, not synchronous): the textarea
         mounts on the next tick, so query it after that tick and hand
         it to CodeMirror once the lazy core chunk lands. On native this
         attach is a no-op because logseq-codemirror owns the surface. *)
      ignore
        (Ui_effect.timeout ~scope:ctx.Lui_ui.ui_scope 0 (fun () ->
             let dispose =
               Code_mirror.attach_file_editor ~on_change:on_edit
                 ~on_commit:commit_content ()
             in
             Signal.on_dispose ctx.Lui_ui.ui_scope dispose)))
    ~error:(fun e ->
      Runtime.signal_set load_st (Ui_effect.Failed e));
  let editor () =
    let ext = file_ext path in
    (* textarea ~text is an initial-value prop: mount once the async
       load lands so the fetched content seeds it (and fromTextArea
       then reads it into the CM doc) *)
    reactive
      (fun (load : unit Ui_effect.load) ->
        match load with
        | Ui_effect.Ready () ->
            (* cljs extensions__code > code-lang + code-editor > textarea *)
            row ~key:"ec" ~style_class:"extensions__code"
              ~grow:1.
              [ text ~key:"cl"
                  ~value:(String.lowercase_ascii ext)
                  ~style_class:"extensions__code-lang" []
              ; row ~key:"ce"
                  ~style_class:"code-editor"
                  ~grow:1.
                  ~data_attrs:[ ("style", "width:100%") ]
                  [ Logseq_codemirror.file_editor ~key:"fe" ~uuid:path
                      ~lang:ext
                      ~value:(Signal.get (Signal.value draft_st))
                      ~id:"ls-file-editor" ~style_class:"ls-file-textarea"
                      ~on_input:on_edit ~on_commit:commit_current () ]
              ]
        | Ui_effect.Failed e ->
            row ~key:"ec" ~style_class:"extensions__code" ~grow:1.
              [ text ~key:"fe-err" ~value:(Printexc.to_string e) [] ]
        | Ui_effect.Loading -> box ~key:"ec" ~grow:1. [])
      (Signal.value load_st)
  in
  (column ~key:"file" ~style_class:"ls-file-page page" ~padding:16 ~grow:1.
     [ heading ~key:"ft" ~level:`h1 ~value:path ~style_class:"page-title" []
     ; editor ()
     ]))

let view ~path (ms : Model.t Signal.signal) : t =
  let identity (model : Model.t) =
    match model.phase, model.repo, model.route with
    | Model.Ready, Some repo, Model.File current_path when current_path = path ->
        Some (repo, current_path)
    | _ -> None
  in
  reactive
    ~equal:(fun a b -> identity a = identity b)
    (fun model ->
      match identity model with
      | Some (repo, path) -> controller ~repo ~path
      | None -> box ~key:"file" [])
    ms
