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
let save_request ?expected repo path content =
  let now_ms = Int64.of_float (Js.Date.now ()) in
  let file = Wire.Array [Wire.kw "file/path"; Wire.String path] in
  let modified = Wire.kw "file/last-modified-at", Wire.Date_ms now_ms in
  let metadata =
    [ Wire.kw "block/uuid", Wire.Uuid (Ui_services.env_random_uuid ())
    ; Wire.kw "file/path", Wire.String path
    ; Wire.kw "file/created-at", Wire.Date_ms now_ms
    ; modified ]
  in
  let tx = match expected with
    | None -> [Wire.Map ((Wire.kw "file/content", Wire.String content) :: metadata)]
    | Some previous ->
        (* Settings can write from another process before its notification
           arrives. Compare the raw file in the same transaction as the edit. *)
        let update = match previous with
          | Wire.Nil -> Wire.Map metadata
          | _ -> Wire.Map [Wire.kw "db/id", file; modified]
        in
        [ update
        ; Wire.Array [Wire.kw "db/cas"; file; Wire.kw "file/content"; previous; Wire.String content] ]
  in
  Runtime.invoke "thread-api/transact" [Wire.String repo; Wire.Array tx; Wire.Nil; Wire.Nil]
  |> Js.Promise.then_ (fun result ->
       if Rtc_error.is_error result then failwith "File transaction failed";
       Sdk_config.note_file_saved repo path content;
       Js.Promise.resolve ())

let save repo path content =
  if valid_file_content path content then
    ignore (save_request repo path content |> Js.Promise.catch (fun error ->
      Ui_services.log_error ("File save failed", error);
      Js.Promise.resolve ()))

(* Write outcome shown under the editor: the draft is never cleared on
   failure, so the status row offers an explicit retry of the latest
   draft instead of relying on the next blur commit. *)
type save_status =
  | Save_idle
  | Save_saving
  | Save_failed
  | Save_conflict of Wire.t

(* util/get-file-ext: text after the last dot *)
let file_ext path =
  match String.rindex_opt path '.' with
  | Some i -> String.sub path (i + 1) (String.length path - i - 1)
  | None -> ""

let controller ~repo ~path (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let draft_st = Signal.state ctx.Lui_ui.ui_scheduler "" in
  let load_st = Signal.state ctx.Lui_ui.ui_scheduler Ui_effect.Loading in
  let is_config = path = Sdk_config.config_path in
  let saved = ref Wire.Nil in
  let as_text = function Wire.String s -> s | _ -> "" in
  let reads = Ui_effect.request () in
  let last_enqueued = ref "" in
  let save_serial = ref 0 in
  let writes = ref (Js.Promise.resolve ()) in
  let save_st = Signal.state ctx.Lui_ui.ui_scheduler Save_idle in
  let scope = ctx.Lui_ui.ui_scope in
  let draft () = Runtime.signal_get draft_st in
  let adopt revision raw =
    let content = as_text raw in
    saved := raw;
    last_enqueued := content;
    Runtime.signal_set save_st Save_idle;
    Runtime.signal_set draft_st content;
    Runtime.signal_set load_st (Ui_effect.Ready revision)
  in
  let load () =
    let revision = Ui_effect.issue reads in
    let initial = match Runtime.signal_get load_st with Ui_effect.Ready _ -> false | _ -> true in
    if initial then Runtime.signal_set load_st Ui_effect.Loading;
    Ui_effect.task ~scope
      (Subs_state.task_of_promise
         (Runtime.invoke2 "thread-api/get-file-content" (Wire.String repo) (Wire.String path)))
      ~ok:(fun raw ->
        if Ui_effect.is_current reads revision then
          match raw with
          | Wire.Nil | Wire.String _ ->
              if initial || (raw <> !saved && draft () = as_text !saved) then
                adopt revision raw
              else if draft () = as_text raw then begin
                saved := raw;
                last_enqueued := draft ();
                Runtime.signal_set save_st Save_idle
              end else if raw <> !saved then Runtime.signal_set save_st (Save_conflict raw)
              else (match Runtime.signal_get save_st with
                | Save_conflict _ -> Runtime.signal_set save_st Save_idle
                | _ -> ())
          | _ -> failwith "Expected file content")
      ~error:(fun e ->
        if Ui_effect.is_current reads revision then begin
          Ui_services.log_error ("File load failed", e);
          if initial then Runtime.signal_set load_st (Ui_effect.Failed e)
          else Runtime.signal_set save_st Save_failed
        end)
  in
  let on_edit s = Runtime.signal_set draft_st s in
  let commit_content ?overwrite content =
    let allowed = match Runtime.signal_get save_st with
      | Save_conflict raw -> overwrite = Some raw
      | _ -> overwrite = None && content <> !last_enqueued
    in
    if allowed && valid_file_content path content then begin
      ignore (Ui_effect.issue reads);
      incr save_serial;
      let serial = !save_serial in
      let current () = serial = !save_serial && Ui_effect.alive scope in
      last_enqueued := content;
      Runtime.signal_set save_st Save_saving;
      (* The worker can complete successive commits out of order. Run them
         in edit order so a late response cannot replace a newer draft. *)
      writes :=
        (!writes
         |> Js.Promise.then_ (fun () ->
              let expected = if is_config then Some (Option.value overwrite ~default:!saved) else None in
              save_request ?expected repo path content |> Js.Promise.then_ (fun () ->
                saved := Wire.String content;
                if current () then begin
                  Runtime.signal_set save_st Save_idle;
                  (* Reconcile notifications deferred while writes were queued. *)
                  if is_config then load ()
                end;
                Js.Promise.resolve ()))
         |> Js.Promise.catch (fun error ->
              if current () then begin
                last_enqueued := as_text !saved;
                Runtime.signal_set save_st Save_failed;
                if is_config then load ()
              end;
              Ui_services.log_error ("File save failed", error);
              Js.Promise.resolve ()))
    end
  in
  let commit_current () =
    commit_content (Runtime.signal_get draft_st)
  in
  if is_config || Lui_ui.host ctx = Lui_protocol.GenericHost then
    Editor_state.on_window_close ~scope (fun () ->
      commit_current ();
      let serial = !save_serial in
      !writes |> Js.Promise.then_ (fun () ->
        if serial = !save_serial && as_text !saved = draft () then
          Js.Promise.resolve ()
        else Js.Promise.reject (Failure "Graph file draft was not saved")));
  let save_status () =
    reactive
      (fun status ->
        match status with
        | Save_idle -> box ~key:"sv-idle" ~display:`none []
        | Save_saving ->
            row ~key:"sv-saving" ~gap:8 ~cross:`center
              [ text ~key:"sv-saving-t" ~as_:`Small
                  ~foreground:"var(--ls-secondary-text-color)"
                  ~value:(I18n.t "file/saving") [] ]
        | Save_conflict raw ->
            row ~key:"sv-conflict" ~gap:8 ~cross:`center
              [ text ~as_:`Small ~value:(I18n.t "file.config/changed") []
              ; Ui_components.button ~variant:`outline ~size:`sm
                  ~text:(I18n.t "file.config/discard-draft")
                  ~on_press:(fun _ -> adopt (Ui_effect.issue reads) raw) []
              ; Ui_components.button ~variant:`outline ~size:`sm
                  ~text:(I18n.t "file.config/overwrite")
                  ~on_press:(fun _ -> commit_content ~overwrite:raw (draft ())) [] ]
        | Save_failed ->
            row ~key:"sv-failed" ~gap:8 ~cross:`center
              [ text ~key:"sv-failed-t" ~as_:`Small
                  ~foreground:"var(--lx-danger-color)"
                  ~value:(I18n.t "ui/save-changes-error") []
              ; Ui_components.button ~key:"sv-retry" ~variant:`outline
                  ~size:`sm ~text:(I18n.t "file/retry")
                  ~on_press:(fun _ -> commit_current ()) [] ])
      (Signal.value save_st)
  in
  if is_config then begin
    let config = ref (Signal.get ms).graph_config in
    ignore (Signal.own scope (Signal.subscribe ~emit_initial:false ms (fun model ->
      if model.repo = Some repo && model.graph_config != !config then begin
        config := model.graph_config;
        if Runtime.signal_get save_st <> Save_saving then load ()
      end)))
  end;
  load ();
  let editor () =
    let ext = file_ext path in
    (* textarea ~text is an initial-value prop: mount once the async
       load lands so the fetched content seeds it (and fromTextArea
       then reads it into the CM doc) *)
    reactive
      (fun (status : int Ui_effect.load) ->
        match status with
        | Ui_effect.Ready revision ->
          scoped (fun editor_ctx ->
            let scope = editor_ctx.Lui_ui.ui_scope in
            ignore (Ui_effect.timeout ~scope 0 (fun () ->
              let dispose = Code_mirror.attach_file_editor ~on_change:on_edit
                ~on_commit:(fun content -> commit_content content) () in
              Signal.on_dispose scope dispose));
            row ~key:"ce" ~style_class:"code-editor" ~min_width:0 ~grow:1.
              [ Logseq_codemirror.file_editor ~key:("fe-" ^ string_of_int revision) ~uuid:path ~lang:ext
                  ~value:(draft ())
                  ~id:"ls-file-editor" ~style_class:"ls-file-textarea"
                  ~on_input:on_edit ~on_commit:commit_current () ])
        | Ui_effect.Failed _ ->
            row ~key:"ec" ~cross:`center ~gap:8
              [ text ~key:"fe-err" ~value:(I18n.t "file/load-error") []
              ; Ui_components.button ~variant:`outline ~size:`sm
                  ~text:(I18n.t "file/retry") ~on_press:(fun _ -> load ()) [] ]
        | Ui_effect.Loading ->
            text ~key:"ec-loading" ~value:(I18n.t "ui/loading") [])
      (Signal.value load_st)
  in
  (column ~key:"file" ~style_class:"ls-file-page page" ~padding:16 ~gap:12 ~grow:1.
     [ heading ~key:"ft" ~level:`h1 ~value:path ~style_class:"page-title" []
     ; editor ()
     ; save_status ()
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
      | Some (repo, path) -> controller ~repo ~path ms
      | None -> box ~key:"file" [])
    ms
