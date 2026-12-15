(* CodeMirror 6 bindings + lifecycle for code-fence blocks — port of
   frontend.extensions.code. The lazy cm6_editor.mjs adapter owns the
   official @codemirror packages; this module owns Logseq's controlled-value,
   IME, focus, and editor-action semantics. *)

open Promise_ext
module D = Web_dom
module S = Editor_state
module A = Editor_actions
module Ops = Outliner_ops

(* Web CodeMirror owns its input callbacks directly. *)
let on_native_event _ ~name:_ ~value:_ ~key:_ = ()

type cm_module
type t

external raw_require : string -> Js.Json.t = "require"

external shim_load_cm_core : Js.Json.t -> cm_module Js.Promise.t
  = "loadCmCore" [@@mel.send]

external create_editor : cm_module -> D.el -> Js.Json.t -> t
  = "createEditor" [@@mel.send]

external get_value : t -> string = "getValue" [@@mel.send]
external set_value : t -> string -> unit = "setValue" [@@mel.send]
external destroy : t -> unit = "destroy" [@@mel.send]
external apply_options : t -> Js.Json.t -> unit = "applyOptions" [@@mel.send]
external cm_set_language : t -> string -> bool Js.Promise.t = "setLanguage" [@@mel.send]
external has_focus : t -> bool = "hasFocus" [@@mel.send]
external cm_focus : t -> unit = "focus" [@@mel.send]
external save : t -> unit = "save" [@@mel.send]
external refresh : t -> unit = "refresh" [@@mel.send]
external get_wrapper : t -> D.el = "getWrapperElement" [@@mel.send]
external get_input : t -> D.el = "getInputField" [@@mel.send]
external set_cursor_offset : t -> int -> unit = "setCursorOffset" [@@mel.send]
external selection_start : t -> int = "selectionStart" [@@mel.send]
external selection_end : t -> int = "selectionEnd" [@@mel.send]
external doc_length : t -> int = "docLength" [@@mel.send]
external language_names : cm_module -> string array = "languageNames" [@@mel.get]
external event_composing : D.ev -> bool = "isComposing" [@@mel.get]

external remove_listener : D.el -> string -> (D.ev -> unit) -> bool -> unit
  = "removeEventListener" [@@mel.send]

external window_obj : Js.Json.t = "window"
  [@@mel.scope "globalThis"]

(* codemirror packages touch document at load time, so they must not require
   under the node test runner. The whole editor is one lazy chunk fetched on
   first use; cm () is fail-fast and every call site sits behind ensure_core. *)
let cm_cache : cm_module option ref = ref None

let cm () : cm_module =
  match !cm_cache with
  | Some m -> m
  | None -> failwith "codemirror core not loaded"

let core_load =
  lazy
    (shim_load_cm_core (raw_require "lui-shims/lazy-assets")
     |> Js.Promise.then_ (fun m ->
            cm_cache := Some m;
            Web_dom.js_set window_obj "CodeMirror" m;
            Js.Promise.resolve ()))

let ensure_core () : unit Js.Promise.t = Lazy.force core_load

(* -- master-compatible editor options -- *)

type editor_options =
  { line_wrapping : bool
  ; line_numbers : bool
  ; read_only : bool
  ; auto_close_brackets : bool
  ; match_brackets : bool
  ; style_active_line : bool
  ; tab_size : int
  ; indent_unit : int
  }

let options_json o =
  Js.Json.object_
    (Js.Dict.fromList
       [ "lineWrapping", Js.Json.boolean o.line_wrapping
       ; "lineNumbers", Js.Json.boolean o.line_numbers
       ; "readOnly", Js.Json.boolean o.read_only
       ; "autoCloseBrackets", Js.Json.boolean o.auto_close_brackets
       ; "matchBrackets", Js.Json.boolean o.match_brackets
       ; "styleActiveLine", Js.Json.boolean o.style_active_line
       ; "tabSize", Js.Json.number (Float.of_int o.tab_size)
       ; "indentUnit", Js.Json.number (Float.of_int o.indent_unit)
       ])

let config_entries_of_model model =
  match Wire.get model.Model.graph_config "editor/extra-codemirror-options" with
  | Some (Wire.Map entries) -> entries
  | _ -> []

let config_entries () = config_entries_of_model (Runtime.model ())

let config_value entries key =
  List.fold_left
    (fun found (k, v) ->
       match found with
       | Some _ -> found
       | None -> (
           match k with
           | Wire.Keyword s | Wire.String s | Wire.Symbol s when s = key -> Some v
           | _ -> None))
    None entries

let config_bool entries key =
  match config_value entries key with
  | Some (Wire.Bool b) -> Some b
  | _ -> None

let config_int entries key =
  match config_value entries key with
  | Some (Wire.Int n) -> Some n
  | Some (Wire.Float n) when Float.is_integer n && n > 0. -> Some (int_of_float n)
  | _ -> None

let normalize_lang = function
  | "edn" | "clj" | "cljc" | "cljs" | "clojurescript" -> "clojure"
  | l -> l

let lisp_like lang = List.mem lang [ "scheme"; "lisp"; "clojure"; "edn" ]

let configured_line_wrapping_entries entries ~lang =
  let lang = normalize_lang lang in
  lang <> "calc"
  && Option.value (config_bool entries "lineWrapping") ~default:true

let configured_line_wrapping_in_model model ~lang =
  configured_line_wrapping_entries (config_entries_of_model model) ~lang

(* Calc results are row-aligned with logical source lines; wrapping calc
   expressions would make one source line span a different number of visual
   rows than its single output cell. *)
let effective_options ~line_wrap_override ~lang ~surface_read_only
    ~ignore_user_read_only =
  let entries = config_entries () in
  let bool key default = Option.value (config_bool entries key) ~default in
  let int key default = Option.value (config_int entries key) ~default in
  { line_wrapping =
      lang <> "calc"
      && (match line_wrap_override with
          | Some value -> value
          | None -> bool "lineWrapping" true)
  ; line_numbers = bool "lineNumbers" true
  ; read_only =
      surface_read_only
      || ((not ignore_user_read_only) && bool "readOnly" false)
  ; auto_close_brackets = bool "autoCloseBrackets" true
  ; match_brackets = bool "matchBrackets" (lisp_like lang)
  ; style_active_line = bool "styleActiveLine" true
  ; tab_size = max 1 (int "tabSize" 4)
  ; indent_unit = max 1 (int "indentUnit" 2)
  }

(* cljs theme-name: lsradix when :ui/radix-color is set, else solarized.
   The JS adapter applies these classes at mount time. *)

(* -- instances keyed by mount identity; the block uuid stays semantic -- *)

type composition = { mutable cancelled : bool }

type block_instance =
  { uuid : string
  ; cm : t
  ; mutable committed : string
  ; mutable composition : composition option
  ; mutable composition_live : bool
  ; mutable synchronizing : bool
  ; mutable listeners : (D.el * string * (D.ev -> unit) * bool) list
  ; mutable lang : string
  ; mutable surface_read_only : bool
  ; ignore_user_read_only : bool
  ; mutable line_wrap_override : bool option
  ; mutable options : editor_options
  }

let instances : (string, block_instance) Hashtbl.t = Hashtbl.create 8
let line_wrap_overrides : (string, bool) Hashtbl.t = Hashtbl.create 4
let focused_instances : (string, string) Hashtbl.t = Hashtbl.create 4

let canonical_line_wrap_override ~lang value =
  if value = configured_line_wrapping_in_model (Runtime.model ()) ~lang then None
  else Some value

type file_owner =
  { mutable file_live : bool
  ; mutable file_editor : block_instance option
  }

let file_instance : file_owner option ref = ref None

let composition_sources : (unit -> bool) list ref = ref []

let register_composition_source source =
  composition_sources := source :: !composition_sources;
  fun () ->
    composition_sources :=
      List.filter (fun current -> current != source) !composition_sources

let focused_client el =
  D.el_is_connected el
  && (match D.active_element () with Some active -> active == el | None -> false)

let composition_active (ev : Ui_services.ev) =
  ev.composing
  || Hashtbl.fold
       (fun _ st active ->
         active || (st.composition_live
                    && D.el_is_connected (get_wrapper st.cm)
                    && focused_client (get_input st.cm)))
       instances false
  || (match !file_instance with
      | Some { file_live = true; file_editor = Some st } ->
          st.composition_live
          && D.el_is_connected (get_wrapper st.cm)
          && focused_client (get_input st.cm)
      | _ -> false)
  || List.exists (fun source -> source ()) !composition_sources

let with_model_update st f =
  let previous = st.synchronizing in
  st.synchronizing <- true;
  Fun.protect ~finally:(fun () -> st.synchronizing <- previous) f

let restore_committed st =
  with_model_update st (fun () ->
      if get_value st.cm <> st.committed then set_value st.cm st.committed)

let cancel_composition st =
  match st.composition with
  | None -> ()
  | Some pending ->
      pending.cancelled <- true;
      restore_committed st

let refresh_instance_options st =
  let next =
    effective_options ~line_wrap_override:st.line_wrap_override ~lang:st.lang
      ~surface_read_only:st.surface_read_only
      ~ignore_user_read_only:st.ignore_user_read_only
  in
  if next <> st.options then begin
    st.options <- next;
    apply_options st.cm (options_json next)
  end

let release_instance instance_key =
  match Hashtbl.find_opt instances instance_key with
  | None -> ()
  | Some st ->
      Hashtbl.remove instances instance_key;
      Hashtbl.remove line_wrap_overrides instance_key;
      (match Hashtbl.find_opt focused_instances st.uuid with
       | Some focused when focused = instance_key ->
           Hashtbl.remove focused_instances st.uuid
       | _ -> ());
      List.iter
        (fun (el, name, f, capture) -> remove_listener el name f capture)
        st.listeners;
      st.listeners <- [];
      cancel_composition st;
      destroy st.cm

let block_instance instance_key =
  match Hashtbl.find_opt instances instance_key with
  | Some st when D.el_is_connected (get_wrapper st.cm) -> Some st
  | Some _ ->
      release_instance instance_key;
      None
  | None -> None

let current_instance instance_key c =
  match block_instance instance_key with
  | Some st when st.cm == c -> Some st
  | _ -> None

let keys_for_uuid uuid =
  Hashtbl.fold
    (fun instance_key st acc ->
       if st.uuid = uuid then instance_key :: acc else acc)
    instances []

let scope_of_element el =
  match D.el_closest el "[data-cid]" with
  | Some host -> Option.value (D.el_get_attr host "data-cid") ~default:"main"
  | None -> "main"

let instance_scope st = scope_of_element (get_wrapper st.cm)

let block_instance_for_uuid uuid =
  let keys = keys_for_uuid uuid in
  let scan () = keys |> List.find_map block_instance in
  let instance_in_scope scope =
    keys
    |> List.find_map (fun instance_key ->
           match block_instance instance_key with
           | Some st when instance_scope st = scope -> Some st
           | _ -> None)
  in
  match Hashtbl.find_opt focused_instances uuid with
  | Some instance_key -> block_instance instance_key
  | None -> (
      match S.editing () with
      | Some editing when editing.S.uuid = uuid ->
          instance_in_scope editing.S.scope
      | _ -> scan ())

let instance uuid =
  Option.map (fun st -> st.cm) (block_instance_for_uuid uuid)

(* Exit paths must not read the editor's mutable document. *)
let live_value uuid =
  if S.is_raw_code uuid then None
  else Option.map (fun st -> st.committed) (block_instance_for_uuid uuid)

(* installed as the code-block focus provider: focus() then place the cursor;
   a click that already focused the editor keeps the native cursor position *)
let focus_block ~caret uuid =
  if S.is_raw_code uuid then false
  else match instance uuid with
  | Some c ->
      if has_focus c then true
      else begin
        cm_focus c;
        if has_focus c then begin
          set_cursor_offset c caret;
          true
        end
        else false
      end
  | None -> false

(* -- editor event handlers -- *)

(* Esc: persist, arm raw-mode, then re-enter the plain block editor at end
   (via exit_edit finish). A second Esc selects. *)
let on_escape instance_key uuid =
  match block_instance instance_key with
  | Some st when st.composition = None ->
      A.sync_buffer uuid st.committed;
      Editor_state.pending_raw_reenter := Some uuid;
      A.exit_edit ~select:false
  | _ -> ()

(* Shift-Enter: save + insert a sibling block *)
let on_shift_enter instance_key uuid =
  match block_instance instance_key with
  | Some st when st.composition = None ->
      A.insert_sibling_after ~force_sibling:true ~source:st.committed uuid
  | _ -> ()

(* Web CodeMirror owns its output DOM directly; calc output is not part of
   the retained LUI tree. *)
let calc_results_in_tree () = false

let update_calc c =
  match D.el_closest (get_wrapper c) ".extensions__code" with
  | Some wrap -> (
      match D.el_query wrap ".extensions__code-calc" with
      | Some res ->
          D.el_replace_children res;
          List.iter
            (fun line ->
              D.el_append_child res
                (D.h ~cls:"extensions__code-calc-output-line" ~text:line
                   ~attrs:["style", "white-space:pre;line-height:1.45rem;height:1.45rem"]
                   ()))
            (Render_calc.results (get_value c))
      | None -> ())
  | None -> ()

let on_change ?on_input instance_key uuid c =
  match current_instance instance_key c with
  | Some st when not st.synchronizing && st.composition = None ->
      let v = get_value c in
      if v <> st.committed then begin
        st.committed <- v;
        match on_input with
        | Some publish -> publish v
        | None ->
            A.sync_buffer uuid v;
            Ops.schedule_save uuid v;
            update_calc c
      end
  | _ -> ()

let on_cm_blur instance_key uuid c =
  match current_instance instance_key c with
  | None -> ()
  | Some st ->
      (match Hashtbl.find_opt focused_instances uuid with
       | Some focused when focused = instance_key ->
           Hashtbl.remove focused_instances uuid
       | _ -> ());
      st.composition_live <- false;
      cancel_composition st;
      (match S.editing () with
       | Some e when e.S.uuid = uuid && e.S.scope = instance_scope st -> A.blur_commit ()
       | _ -> ())

let on_cm_focus instance_key uuid c =
  match current_instance instance_key c with
  | None -> ()
  | Some st ->
      Hashtbl.replace focused_instances uuid instance_key;
      (match S.editing () with
       | Some e when e.S.uuid = uuid && e.S.scope = instance_scope st -> ()
       | _ -> A.enter_edit ~scope:(instance_scope st) uuid (String.length (A.model_title uuid)))

let composing_key st ev =
  st.composition <> None || event_composing ev || D.ev_key_code ev = 229

let at_start c = selection_start c = 0
let at_end c = selection_end c = doc_length c

(* Capture-phase wrapper keydown: CM6 keymap commands move the caret before
   bubble listeners run, so document-boundary checks must observe the pre-key
   selection. Only keys consumed here are stopped before the editor. *)
let wrapper_keydown_capture instance_key uuid c ev =
  match current_instance instance_key c with
  | None -> ()
  | Some st when composing_key st ev -> ()
  | Some _ -> (
      let key = D.ev_key ev in
      let consume () =
        D.ev_prevent_default ev;
        D.ev_stop_propagation ev
      in
      match (key, D.ev_ctrl ev || D.ev_meta ev, D.ev_shift ev) with
      | "ArrowLeft", false, false ->
          if at_start c then begin consume (); ignore (A.arrow_nav uuid true) end
      | "ArrowRight", false, false ->
          if at_end c then begin consume (); ignore (A.arrow_nav uuid false) end
      | "ArrowUp", false, false ->
          if at_start c then begin consume (); ignore (A.arrow_nav uuid true) end
      | "ArrowDown", false, false ->
          if at_end c then begin consume (); ignore (A.arrow_nav uuid false) end
      | _ -> ())

let wrapper_keydown_bubble instance_key c ev =
  match current_instance instance_key c with
  | Some _ -> D.ev_stop_propagation ev
  | None -> ()

let wrapper_pointerdown _uuid ev =
  D.ev_stop_propagation ev;
  if S.selection_active () then
    S.set (fun st ->
        { st with
          S.selected = S.String_set.empty
        ; action_bar = false
        })

(* -- mount -- *)

let make_spec ~id ~lang ~options ?on_escape ?on_shift_enter ?on_change
    ?on_composition_start ?on_composition_end ?on_focus ?on_blur () =
  let dict = Js.Dict.empty () in
  Js.Dict.set dict "id" (Js.Json.string id);
  Js.Dict.set dict "lang" (Js.Json.string lang);
  Js.Dict.set dict "options" (options_json options);
  let spec = Js.Json.object_ dict in
  Option.iter (fun f -> Web_dom.js_set spec "onEscape" f) on_escape;
  Option.iter (fun f -> Web_dom.js_set spec "onShiftEnter" f) on_shift_enter;
  Option.iter (fun f -> Web_dom.js_set spec "onChange" f) on_change;
  Option.iter
    (fun f -> Web_dom.js_set spec "onCompositionStart" f)
    on_composition_start;
  Option.iter
    (fun f -> Web_dom.js_set spec "onCompositionEnd" f)
    on_composition_end;
  Option.iter (fun f -> Web_dom.js_set spec "onFocus" f) on_focus;
  Option.iter (fun f -> Web_dom.js_set spec "onBlur" f) on_blur;
  spec

let listen st el name capture f =
  D.el_listen el name f capture;
  st.listeners <- (el, name, f, capture) :: st.listeners

let composition_start current st =
  if current () then begin
    cancel_composition st;
    st.composition_live <- true;
    st.composition <- Some { cancelled = false }
  end

let composition_end current st =
  if current () then
    match st.composition with
    | Some pending ->
        st.composition_live <- false;
        if pending.cancelled then restore_committed st;
        st.composition <- None
    | None -> ()

let mount ?(read_only = false) ?query ~instance_key uuid textarea =
  let lang =
    normalize_lang
      (Option.value (D.el_get_attr textarea "data-lang") ~default:"")
  in
  release_instance instance_key;
  let line_wrap_override =
    match Hashtbl.find_opt line_wrap_overrides instance_key with
    | Some value ->
        let canonical = canonical_line_wrap_override ~lang value in
        (match canonical with
         | Some value -> Hashtbl.replace line_wrap_overrides instance_key value
         | None -> Hashtbl.remove line_wrap_overrides instance_key);
        canonical
    | None -> None
  in
  let options =
    effective_options ~line_wrap_override ~lang ~surface_read_only:read_only
      ~ignore_user_read_only:false
  in
  let id = Option.value (D.el_get_attr textarea "id") ~default:("edit-block-" ^ uuid) in
  (* The callbacks receive the live editor handle from the JS adapter, so no
     partially initialized OCaml instance is exposed during construction. *)
  let in_outline f c =
    if current_instance instance_key c <> None then f instance_key uuid
  in
  let escape, shift_enter, input, focus =
    match query with
    | None -> in_outline on_escape, Some (in_outline on_shift_enter), None,
              Some (on_cm_focus instance_key uuid)
    | Some (publish, flush) ->
        (fun c -> if current_instance instance_key c <> None then flush ()),
        None, Some publish, None
  in
  let spec =
    make_spec ~id ~lang ~options ~on_escape:escape ?on_shift_enter:shift_enter
      ~on_change:(on_change ?on_input:input instance_key uuid)
      ~on_composition_start:(fun c ->
        match current_instance instance_key c with
        | Some st ->
            composition_start
              (fun () -> current_instance instance_key c <> None)
              st
        | None -> ())
      ~on_composition_end:(fun c ->
        match current_instance instance_key c with
        | Some st ->
            composition_end
              (fun () -> current_instance instance_key c <> None)
              st
        | None -> ())
      ?on_focus:focus
      ~on_blur:(fun c -> on_cm_blur instance_key uuid c)
      ()
  in
  let c = create_editor (cm ()) textarea spec in
  let st =
    { uuid
    ; cm = c
    ; committed = get_value c
    ; composition = None
    ; composition_live = false
    ; synchronizing = false
    ; listeners = []
    ; lang
    ; surface_read_only = read_only
    ; ignore_user_read_only = false
    ; line_wrap_override
    ; options
    }
  in
  Hashtbl.replace instances instance_key st;
  if Option.is_none query then
    listen st (get_wrapper c) "keydown" true
      (wrapper_keydown_capture instance_key uuid c);
  listen st (get_wrapper c) "keydown" false
    (wrapper_keydown_bubble instance_key c);
  listen st (get_wrapper c) "pointerdown" false (fun ev ->
      if current_instance instance_key c <> None then wrapper_pointerdown uuid ev);
  if lang = "calc" then
    D.request_animation_frame (fun () ->
        if current_instance instance_key c <> None then update_calc c);
  save c;
  refresh c;
  ignore (cm_set_language c lang)

(* live read-only toggle for the extension's read-only prop *)
let set_read_only instance_key flag =
  match block_instance instance_key with
  | Some st ->
      if flag then cancel_composition st;
      st.surface_read_only <- flag;
      refresh_instance_options st
  | None -> ()

let set_controlled_value instance_key value =
  match block_instance instance_key with
  | Some st when st.committed <> value
              || (st.composition = None && get_value st.cm <> value) ->
      cancel_composition st;
      st.committed <- value;
      with_model_update st (fun () -> set_value st.cm value);
      update_calc st.cm
  | _ -> ()

let set_language instance_key lang =
  let lang = normalize_lang lang in
  match block_instance instance_key with
  | None -> ()
  | Some st ->
      st.lang <- lang;
      refresh_instance_options st;
      ignore (cm_set_language st.cm lang)

(* sync-editor-code!: a title written by another path is pushed into an
   unfocused editor *)
let sync_titles (_st : S.t) =
  Hashtbl.iter
    (fun instance_key st ->
      match S.find st.uuid with
      | Some b ->
          let code = b.Model.block_title in
          if (not (has_focus st.cm)) && get_value st.cm <> code
             && D.el_is_connected (get_wrapper st.cm)
          then set_controlled_value instance_key code
      | None -> ())
    instances

let refresh_all_options () =
  Hashtbl.iter (fun _ st -> refresh_instance_options st) instances;
  match !file_instance with
  | Some { file_live = true; file_editor = Some st } -> refresh_instance_options st
  | _ -> ()

let sync_model model =
  sync_titles model;
  refresh_all_options ()

let editor_watch : unit Signal.signal option ref = ref None
let model_watch : unit Signal.signal option ref = ref None

let ensure_watch () =
  (match !editor_watch with
   | Some _ -> ()
   | None ->
       if S.ready () then
         editor_watch := Some (Signal.map sync_model (S.signal ())));
  match !model_watch with
  | Some _ -> ()
  | None ->
      (try
         model_watch :=
           Some
             (Signal.map
                (fun (_ : Model.t) -> refresh_all_options ())
                (Runtime.model_signal ()))
       with Invalid_argument _ -> ())

(* Lazy mounts are deduplicated until the core chunk arrives. *)
let pending_mounts : (string, string * D.el) Hashtbl.t = Hashtbl.create 4

let mount_async ?query ~instance_key uuid el =
  ensure_watch ();
  if block_instance instance_key = None
     && not (Hashtbl.mem pending_mounts instance_key)
  then begin
    Hashtbl.replace pending_mounts instance_key (uuid, el);
    ignore
      (ensure_core ()
       |> Js.Promise.then_ (fun () ->
              (match Hashtbl.find_opt pending_mounts instance_key with
               | Some (pending_uuid, pending) when pending == el ->
                   Hashtbl.remove pending_mounts instance_key;
                   if block_instance instance_key = None && D.el_is_connected el
                   then
                     mount ?query ~instance_key
                       ~read_only:(D.el_get_attr el "readonly" <> None)
                       pending_uuid el
               | _ -> ());
              Js.Promise.resolve ()))
  end

let unmount instance_key =
  Hashtbl.remove pending_mounts instance_key;
  Hashtbl.remove line_wrap_overrides instance_key;
  release_instance instance_key

(* Temporary per-instance wrapping overrides are memory-only. Returning to
   the configured value removes the override so later config edits still apply. *)
let set_line_wrap_override instance_key value =
  match block_instance instance_key with
  | Some st ->
      let canonical = canonical_line_wrap_override ~lang:st.lang value in
      st.line_wrap_override <- canonical;
      (match canonical with
       | Some value -> Hashtbl.replace line_wrap_overrides instance_key value
       | None -> Hashtbl.remove line_wrap_overrides instance_key);
      refresh_instance_options st
  | None -> Hashtbl.replace line_wrap_overrides instance_key value

(* -- language picker (.code-block-actions .select-language) -- *)

let pick_lang uuid lang =
  ignore
    (let* () = ensure_core () in
     ignore
       (Ops.apply_and_refresh
          [ Ops.set_block_property uuid "logseq.property.code/lang"
              (Wire.String lang) ]);
     Js.Promise.resolve ())

let open_lang_picker uuid =
  ignore
    (let* () = ensure_core () in
     (match
        Ui_services.dom_query ("#ls-block-" ^ uuid ^ " .select-language")
      with
      | Some button ->
          Views_popup.show_code_language_picker ~anchor:button
            ~languages:(Array.to_list (language_names (cm ())))
            ~on_choose:(pick_lang uuid)
      | None -> ());
     Js.Promise.resolve ())

(* .code-block-actions copy button: clipboard + "Copied!" notification *)
let copy_button uuid =
  match instance uuid with
  | Some c ->
      ignore
        (Ui_task.bind (Ui_services.clipboard_write_text (get_value c)) (fun () ->
         Runtime.send
           (Action.Toast_push
              { Model.toast_id = 0
              ; toast_key = None
              ; toast_duration = None
              ; toast_code = None
              ; toast_text = I18n.t "notification/copied"
              ; toast_kind = "success"
              });
         Ui_task.resolve ()))
  | None -> ()

(* File editors share committed-document semantics with code blocks, but
   publish through the file controller rather than block saves. *)

let current_file_instance owner c =
  match !file_instance with
  | Some current when current == owner && owner.file_live ->
      (match owner.file_editor with
       | Some st when st.cm == c && D.el_is_connected (get_wrapper c) -> Some st
       | _ -> None)
  | _ -> None

let dispose_file owner =
  if owner.file_live then begin
    owner.file_live <- false;
    (match !file_instance with
     | Some current when current == owner -> file_instance := None
     | _ -> ());
    match owner.file_editor with
    | Some st ->
        owner.file_editor <- None;
        List.iter
          (fun (el, name, f, capture) -> remove_listener el name f capture)
          st.listeners;
        st.listeners <- [];
        cancel_composition st;
        destroy st.cm
    | None -> ()
  end

let editing_config_file () =
  match Runtime.route () with
  | Model.File path when path = Sdk_config.config_path -> true
  | _ -> false

let mount_file ~owner ~on_change ~on_commit textarea =
  let lang =
    normalize_lang
      (Option.value (D.el_get_attr textarea "data-lang") ~default:"")
  in
  let ignore_user_read_only = editing_config_file () in
  let options =
    effective_options ~line_wrap_override:None ~lang ~surface_read_only:false ~ignore_user_read_only
  in
  let publish c =
    match current_file_instance owner c with
    | Some st when not st.synchronizing && st.composition = None ->
        let value = get_value c in
        if value <> st.committed then begin
          st.committed <- value;
          on_change value
        end
    | _ -> ()
  in
  let commit c =
    match current_file_instance owner c with
    | Some _ ->
        publish c;
        on_commit (get_value c)
    | None -> ()
  in
  let id = Option.value (D.el_get_attr textarea "id") ~default:"ls-file-editor" in
  let spec =
    make_spec ~id ~lang ~options
      ~on_escape:(fun c -> commit c)
      ~on_change:(fun c -> publish c)
      ~on_composition_start:(fun c ->
        match current_file_instance owner c with
        | Some st ->
            composition_start
              (fun () -> current_file_instance owner c <> None)
              st
        | None -> ())
      ~on_composition_end:(fun c ->
        match current_file_instance owner c with
        | Some st ->
            composition_end
              (fun () -> current_file_instance owner c <> None)
              st
        | None -> ())
      ~on_blur:(fun c ->
        match current_file_instance owner c with
        | Some st ->
            st.composition_live <- false;
            cancel_composition st;
            commit c
        | None -> ())
      ()
  in
  let c = create_editor (cm ()) textarea spec in
  let st =
    { uuid = ""
    ; cm = c
    ; committed = get_value c
    ; composition = None
    ; composition_live = false
    ; synchronizing = false
    ; listeners = []
    ; lang
    ; surface_read_only = false
    ; ignore_user_read_only
    ; line_wrap_override = None
    ; options
    }
  in
  owner.file_editor <- Some st;
  listen st (get_wrapper c) "keydown" false (fun _ev ->
      if current_file_instance owner c <> None then D.ev_stop_propagation _ev);
  save c;
  refresh c;
  ignore (cm_set_language c lang)

let mount_file_async ~owner ~on_change ~on_commit el =
  ignore
    (ensure_core ()
     |> Js.Promise.then_ (fun () ->
            if owner.file_live && D.el_is_connected el then
              mount_file ~owner ~on_change ~on_commit el;
            Js.Promise.resolve ()))

(* file_view calls this after the flush that mounts its textarea; native has
   no browser CodeMirror adapter so its twin is a no-op *)
let attach_file_editor ~on_change ~on_commit () =
  ensure_watch ();
  Option.iter dispose_file !file_instance;
  let owner = { file_live = true; file_editor = None } in
  file_instance := Some owner;
  (match D.el_query D.document_el ".ls-file-page .code-editor textarea" with
   | Some el -> mount_file_async ~owner ~on_change ~on_commit el
   | None -> ());
  fun () -> dispose_file owner

let installed = ref false

let install () =
  if not !installed then begin
    installed := true;
    S.code_buffer_of := live_value;
    S.code_focus := focus_block;
    ()
  end
