(* The native code conduit proposes source changes to the same OCaml
   buffer and debounced persistence path as the web CodeMirror adapter. *)

module W = Wire

let composition_active (ev : Ui_services.ev) = ev.composing

let on_native_event uuid ~name ~value ~key =
  if not (Ui_services.env_publishing ()) && uuid <> "" then
    match name, value with
    | "input", Some source ->
        Editor_actions.sync_buffer uuid source;
        Outliner_ops.schedule_save uuid source
    | "focus", _ ->
        (match Editor_state.editing () with
         | Some editing when editing.uuid = uuid -> ()
         | _ -> Editor_actions.enter_edit uuid (String.length (Editor_actions.model_title uuid)))
    | "blur", _ ->
        (* The raw-mode reenter unmounts the cm surface, which blurs it as a
           side effect; that blur must not exit the session it just created. *)
        (match Editor_state.editing () with
        | Some editing when editing.uuid = uuid
            && not (Editor_state.is_raw_code uuid
                    || !(Editor_state.pending_raw_reenter) = Some uuid) ->
            Editor_actions.blur_commit ()
        | _ -> ())
    | ("navigate-up" | "navigate-down"), _ ->
        (* The column in the destination follows the code editor's line. *)
        Option.iter (fun prefix ->
          let model = { (Edit_model.create prefix) with caret = String.length prefix } in
          ignore (Editor_actions.arrow_nav ~model uuid (name = "navigate-up")))
          key
    | "key", Some source ->
        (match key with
         | Some "Escape" ->
             (* Master: persist, arm raw-mode, re-enter the plain block editor
                at end (via exit_edit finish). A second Esc selects. *)
             Editor_actions.sync_buffer uuid source;
             Editor_state.pending_raw_reenter := Some uuid;
             Editor_actions.exit_edit ~select:false
         | Some "Shift-Enter" ->
             Editor_actions.sync_buffer uuid source;
             Editor_actions.insert_sibling_after ~force_sibling:true ~source uuid
         | _ -> ())
    | _ -> ()

(* Native block editors mount calc output inside the textarea-backed
   code-surface tree rather than a host-owned editor DOM. *)
let calc_results_in_tree () = true

let update_calc (_ : 'a) = ()

let focus_block ~caret uuid =
  let id = "edit-block-" ^ uuid in
  match Ui_services.dom_query ("#" ^ id) with
  | Some el when Option.is_some (el.Ui_services.attr "data-lang") ->
      (* A pointer focus already placed the caret before enter_edit ran. *)
      if not (Option.exists (fun active -> active.Ui_services.id () = id)
                (Ui_services.dom_active_element ())) then begin
        el.Ui_services.focus ();
        el.Ui_services.set_selection_range caret caret
      end;
      true
  | _ -> false

let install () =
  Editor_state.code_focus := focus_block;
  Editor_state.code_instance_live :=
    (fun uuid ->
      match Native_code_backend.current () with
      | Some backend -> backend.has_instance uuid
      | None -> false)

let copy_button ~instance_key =
  match Option.bind (Native_code_backend.current ())
          (fun backend -> backend.instance_source instance_key) with
  | Some source ->
      Platform.copy_to_clipboard source;
      let d = Js.Dict.empty () in
      Js.Dict.set d "msg"
        (Js.Json.string (I18n.t "notification/copied"));
      Js.Dict.set d "cls" (Js.Json.string "success");
      Dom_ext.dispatch_custom "ls:toast" (Js.Json.object_ d)
  | None -> ()

(* -- language picker (.code-block-actions .select-language) -- *)

let pick_lang uuid lang =
  ignore
    (Outliner_ops.apply_and_refresh
       [ Outliner_ops.set_block_property uuid
           "logseq.property.code/lang" (W.String lang) ])

(* Use the same mode names as the web picker, retaining the extra native
   grammars and the special lowercase calculator mode. *)
let language_catalog = lazy (
  let names = Native_code_backend.languages () @ ["Plain Text"; "calc"; "CSV"; "GraphQL"] in
  let by_name = Hashtbl.create (List.length names) in
  List.iter (fun name ->
    let key = String.lowercase_ascii name in
    if not (Hashtbl.mem by_name key) then Hashtbl.add by_name key name) names;
  by_name)

let language_label lang =
  Option.value (Hashtbl.find_opt (Lazy.force language_catalog) (String.lowercase_ascii lang))
    ~default:lang

let languages () =
  Hashtbl.to_seq (Lazy.force language_catalog) |> List.of_seq |> List.sort compare |> List.map snd

let open_lang_picker uuid =
  match
    Ui_services.dom_query ("#" ^ Editor_state.row_id
          ~scope:(Option.value (!Editor_state.focused_pane_scope ()) ~default:"main") uuid ^ " .select-language")
  with
  | Some anchor ->
      Views_popup.show_native_code_language_picker ~anchor
        ~languages:(languages ()) ~on_choose:(pick_lang uuid)
  | None -> ()

(* Line wrapping configuration is shared semantics; the native editor
   runtime applies it through compartment reconfiguration. *)
let configured_line_wrapping_in_model model ~lang =
  Code_mirror_options.configured_line_wrapping_in_model model ~lang

let set_line_wrap_override instance_key value =
  match Native_code_backend.current () with
  | Some backend -> backend.set_line_wrap_override ~instance_key value
  | None -> ()

(* file route: CM5 is web-only; logseq-codemirror owns the native editor
   surface and its blur submit contract. *)
let attach_file_editor ~on_change:_ ~on_commit:_ () = fun () -> ()
