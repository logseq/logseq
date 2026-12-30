(* Lazy-loaded CodeMirror ML editor adapter for the web host.

   This module is intentionally independent of Logseq editor actions. The
   stable lifecycle in code_mirror.ml loads it with a dynamic import so the
   editor runtime, grammars, and host renderer stay out of the main bundle. *)

module State = Codemirror_ml_state
module View = Codemirror_ml_view
module Editor = View.Editor_view
module Browser = Codemirror_ml_melange
module Dom = Browser.Dom
module Commands = Codemirror_ml_commands
module Language = Codemirror_ml_language.Language
module Indent = Codemirror_ml_language.Indent
module Editor_highlight = Codemirror_ml_language.Editor_highlight
module Close_brackets = Codemirror_ml_autocomplete.Closebrackets
module Lezer = Codemirror_ml_lezer_highlight.Highlight
module Native_modes = Logseq_native_modes
module D = Web_dom

type editor_options = {
  line_wrapping : bool;
  line_numbers : bool;
  read_only : bool;
  auto_close_brackets : bool;
  match_brackets : bool;
  style_active_line : bool;
  tab_size : int;
  indent_unit : int;
}

type compartments = {
  language : State.Compartment.t;
  line_wrapping : State.Compartment.t;
  line_numbers : State.Compartment.t;
  read_only : State.Compartment.t;
  close_brackets : State.Compartment.t;
  match_brackets : State.Compartment.t;
  active_line : State.Compartment.t;
  tab_size : State.Compartment.t;
  indent_unit : State.Compartment.t;
}

type resize_observer

type t = {
  mutable view : Editor.t option;
  root : Dom.element;
  scroller : Dom.element;
  content : Dom.element;
  compartments : compartments;
  mutable options : editor_options;
  mutable language : string;
  mutable suppress_change : bool;
  mutable composition_active : bool;
  mutable composition_dirty : bool;
  mutable calc_resize_observer : resize_observer option;
}

external callback :
  Js.Json.t -> string -> (t -> unit) Js.Undefined.t = "" [@@mel.get_index]

external new_resize_observer : (unit -> unit) -> resize_observer
  = "ResizeObserver" [@@mel.new]

external resize_observe : resize_observer -> Dom.element -> unit = "observe"
  [@@mel.send]

external resize_disconnect : resize_observer -> unit = "disconnect" [@@mel.send]

external textarea_value : Dom.element -> string = "value" [@@mel.get]

type rect
type edit_context

external element_closest : Dom.element -> string -> Dom.element option = "closest"
  [@@mel.send] [@@mel.return nullable]

external element_query : Dom.element -> string -> Dom.element option = "querySelector"
  [@@mel.send] [@@mel.return nullable]

external bounding_rect : Dom.element -> rect = "getBoundingClientRect" [@@mel.send]
external rect_width : rect -> float = "width" [@@mel.get]
external offset_width : Dom.element -> float = "offsetWidth" [@@mel.get]
external client_width : Dom.element -> float = "clientWidth" [@@mel.get]

external style_set_property : Dom.element -> string -> string -> unit = "setProperty"
  [@@mel.send] [@@mel.scope "style"]

external add_element_listener : Dom.element -> string -> (unit -> unit) -> unit
  = "addEventListener" [@@mel.send]

external edit_context_of_element : Dom.element -> edit_context option = "editContext"
  [@@mel.get] [@@mel.return null_undefined_to_opt]

external add_edit_context_listener : edit_context -> string -> (unit -> unit) -> unit
  = "addEventListener" [@@mel.send]

external set_element_property : Dom.element -> string -> 'a -> unit = ""
  [@@mel.set_index]

external local_storage_get : string -> string option = "getItem"
  [@@mel.scope "localStorage"] [@@mel.return nullable]

external document_element : Dom.element = "documentElement"
  [@@mel.scope "document"]

external class_list_contains : Dom.element -> string -> bool = "contains"
  [@@mel.send] [@@mel.scope "classList"]

let json_field json name = D.js_get json name

let json_string json name =
  Js.Json.decodeString (json_field json name)

let json_bool json name =
  Js.Json.decodeBoolean (json_field json name)

let json_int json name =
  match Js.Json.decodeNumber (json_field json name) with
  | Some value when Float.is_integer value && value > 0. -> Some (int_of_float value)
  | _ -> None

let positive_integer value default =
  match value with Some value when value > 0 -> value | _ -> default

let options_to_json (options : editor_options) =
  Js.Json.object_
    (Js.Dict.fromList
       [
         ("lineWrapping", Js.Json.boolean options.line_wrapping);
         ("lineNumbers", Js.Json.boolean options.line_numbers);
         ("readOnly", Js.Json.boolean options.read_only);
         ("autoCloseBrackets", Js.Json.boolean options.auto_close_brackets);
         ("matchBrackets", Js.Json.boolean options.match_brackets);
         ("styleActiveLine", Js.Json.boolean options.style_active_line);
         ("tabSize", Js.Json.number (float_of_int options.tab_size));
         ("indentUnit", Js.Json.number (float_of_int options.indent_unit));
       ])

let normalize_options json =
  let bool name default = Option.value (json_bool json name) ~default in
  {
    line_wrapping = bool "lineWrapping" true;
    line_numbers = bool "lineNumbers" true;
    read_only = bool "readOnly" false;
    auto_close_brackets = bool "autoCloseBrackets" true;
    match_brackets = bool "matchBrackets" false;
    style_active_line = bool "styleActiveLine" true;
    tab_size = positive_integer (json_int json "tabSize") 4;
    indent_unit = positive_integer (json_int json "indentUnit") 2;
  }

let bool_options_equal (left : editor_options) (right : editor_options) =
  left.line_wrapping = right.line_wrapping
  && left.line_numbers = right.line_numbers
  && left.read_only = right.read_only
  && left.auto_close_brackets = right.auto_close_brackets
  && left.match_brackets = right.match_brackets
  && left.style_active_line = right.style_active_line
  && left.tab_size = right.tab_size
  && left.indent_unit = right.indent_unit

let shortcut key =
  match View.Keymap.parse_shortcut key with
  | Ok shortcut -> shortcut
  | Error _ -> invalid_arg ("Invalid editor shortcut " ^ key)

let spaces count = State.Utf16.of_utf8 (String.make count ' ')

let option_extension editor name =
  let options = editor.options in
  match name with
  | `Line_wrapping ->
      if options.line_wrapping then Editor.line_wrapping else State.Extension.empty
  | `Line_numbers ->
      if options.line_numbers then View.Editor_gutter.line_numbers ()
      else State.Extension.empty
  | `Read_only ->
      State.Extension.group
        [
          State.Facet.of_ State.Editor_state.read_only_facet options.read_only;
          State.Facet.of_ Editor.editable (not options.read_only);
        ]
  | `Close_brackets ->
      if options.auto_close_brackets then
        State.Extension.group
          [
            Close_brackets.close_brackets ();
            State.Facet.of_ Editor.keymap Close_brackets.close_brackets_keymap;
          ]
      else State.Extension.empty
  | `Match_brackets ->
      if options.match_brackets then Editor_highlight.bracket_matching ()
      else State.Extension.empty
  | `Active_line ->
      if options.style_active_line then
        State.Extension.group
          [
            View.Editor_gutter.highlight_active_line ();
            View.Setup_highlight.highlight_active_line ();
          ]
      else State.Extension.empty
  | `Tab_size ->
      State.Facet.of_ State.Editor_state.tab_size_facet options.tab_size
  | `Indent_unit ->
      State.Facet.of_ Indent.indent_unit (spaces options.indent_unit)

let language_extension lang =
  match Native_modes.find_extension lang with
  | Some extension -> extension
  | None -> State.Extension.empty

let cm_class_highlighter =
  let open Lezer.Tags in
  Lezer.Highlighter.of_tags
    [
      ([ link ], "cm-link");
      ([ heading ], "cm-header");
      ([ emphasis ], "cm-em");
      ([ strong ], "cm-strong");
      ([ keyword ], "cm-keyword");
      ([ atom ], "cm-atom");
      ([ bool ], "cm-atom");
      ([ url ], "cm-link");
      ([ label_name ], "cm-variable-2");
      ([ inserted ], "cm-inserted");
      ([ deleted ], "cm-deleted");
      ([ literal ], "cm-atom");
      ([ string ], "cm-string");
      ([ number ], "cm-number");
      ([ regexp; escape; special string ], "cm-string-2");
      ([ variable_name ], "cm-variable");
      ([ local variable_name ], "cm-variable");
      ([ definition variable_name ], "cm-def");
      ([ special variable_name ], "cm-variable-2");
      ([ definition property_name ], "cm-property");
      ([ type_name ], "cm-type");
      ([ namespace ], "cm-builtin");
      ([ class_name ], "cm-type");
      ([ macro_name ], "cm-variable-2");
      ([ property_name ], "cm-property");
      ([ operator ], "cm-operator");
      ([ comment ], "cm-comment");
      ([ meta ], "cm-meta");
      ([ invalid ], "cm-error");
      ([ punctuation ], "cm-punctuation");
    ]

let cocoa_kill_ring = ref None

let cocoa_kill_to_line_end view =
  let state = Editor.state view in
  let main =
    State.Editor_selection.main (State.Editor_state.selection state)
  in
  let head = State.Selection_range.head main in
  let from, to_ =
    if not (State.Selection_range.is_empty main) then
      (State.Selection_range.from main, State.Selection_range.to_ main)
    else
      let block = Editor.line_block_at view head in
      let boundary = View.View_state.block_end block in
      if head < boundary then (head, boundary)
      else
        ( head,
          min
            (State.Text.length (State.Editor_state.doc state))
            (head + 1) )
  in
  let killed =
    if to_ > from then
      Some (State.Editor_state.slice_doc state ~from ~to_ ())
    else None
  in
  if Commands.Command_view.delete_to_line_end view then (
    (match killed with
     | Some text -> cocoa_kill_ring := Some text
     | None -> ());
    true)
  else false

let insert_text view text =
  let state = Editor.state view in
  if State.Editor_state.read_only state then false
  else (
    ignore
      (Editor.dispatch view
         (State.Editor_state.update state
            [
              State.Editor_state.replace_selection state
                (State.Change_set.String text);
              State.Transaction.spec ~scroll_into_view:true
                ~user_event:"input" ();
            ]));
    true)

let cocoa_yank view =
  match !cocoa_kill_ring with
  | None -> false
  | Some text -> insert_text view text

let cocoa_center_selection view =
  let state = Editor.state view in
  let range =
    State.Editor_selection.main (State.Editor_state.selection state)
  in
  let scroll_effect =
    Editor.scroll_into_view ~y:View.Scroll_target.Center range
  in
  ignore
    (Editor.dispatch view
       (State.Editor_state.update state
          [ State.Transaction.spec ~effects:[ scroll_effect ] () ]));
  true

let browser_utf16 value =
  Codemirror_ml_melange.Utf16.of_js_string value

let state_utf16 value =
  let browser = browser_utf16 value in
  State.Utf16.of_code_units (Codemirror_ml_melange.Utf16.to_code_units browser)

let js_string_of_state_utf16 value =
  match Codemirror_ml_melange.Utf16.of_code_units (State.Utf16.to_code_units value) with
  | Ok browser -> Codemirror_ml_melange.Utf16.to_js_string browser
  | Error _ -> invalid_arg "Invalid UTF-16 in CodeMirror document"

let get_value editor =
  State.Editor_state.doc (Editor.state (Option.get editor.view))
  |> State.Text.to_string |> js_string_of_state_utf16

let replace_document editor value =
  let state = Editor.state (Option.get editor.view) in
  let length = State.Text.length (State.Editor_state.doc state) in
  let insert = State.Change_set.String (state_utf16 value) in
  let changes = State.Change_set.Edit { from = 0; to_ = Some length; insert = Some insert } in
  Editor.dispatch_specs (Option.get editor.view) [ State.Transaction.spec ~changes () ]

let set_value editor value =
  editor.suppress_change <- true;
  Fun.protect
    ~finally:(fun () -> editor.suppress_change <- false)
    (fun () ->
       match replace_document editor value with
       | Ok () -> ()
       | Error _ -> invalid_arg "Could not replace the CodeMirror document")

let reconfigure editor compartment extension =
  let state_effect = State.Compartment.reconfigure compartment extension in
  match Editor.dispatch_specs (Option.get editor.view) [ State.Transaction.spec ~effects:[ state_effect ] () ] with
  | Ok () -> ()
  | Error _ -> invalid_arg "Could not reconfigure the CodeMirror editor"

let apply_options editor json =
  let next = normalize_options json in
  if not (bool_options_equal next editor.options) then begin
    editor.options <- next;
    let reconfig compartment name = State.Compartment.reconfigure compartment (option_extension editor name) in
    let effects =
      [
        reconfig editor.compartments.line_wrapping `Line_wrapping;
        reconfig editor.compartments.line_numbers `Line_numbers;
        reconfig editor.compartments.read_only `Read_only;
        reconfig editor.compartments.close_brackets `Close_brackets;
        reconfig editor.compartments.match_brackets `Match_brackets;
        reconfig editor.compartments.active_line `Active_line;
        reconfig editor.compartments.tab_size `Tab_size;
        reconfig editor.compartments.indent_unit `Indent_unit;
      ]
    in
    match Editor.dispatch_specs (Option.get editor.view) [ State.Transaction.spec ~effects () ] with
    | Ok () -> ()
    | Error _ -> invalid_arg "Could not apply CodeMirror options"
  end

let current_options editor = options_to_json editor.options

let set_read_only editor flag =
  apply_options editor
    (options_to_json { editor.options with read_only = flag })

let set_language_data editor lang =
  if lang = "" then begin
    Dom.remove_attribute editor.content "data-lang";
    Dom.remove_attribute editor.root "data-lang"
  end else begin
    Dom.set_attribute editor.content "data-lang" lang;
    Dom.set_attribute editor.root "data-lang" lang
  end

let set_language editor lang =
  editor.language <- lang;
  set_language_data editor lang;
  reconfigure editor editor.compartments.language (language_extension lang);
  Js.Promise.resolve (Native_modes.find lang <> None || lang = "")

let theme_class () =
  let dark = class_list_contains document_element "dark" in
  let radix =
    match local_storage_get "radix-color" with
    | Some value when value <> "null" && value <> "\"\"" && value <> "" -> true
    | _ -> false
  in
  (if radix then "cm-s-lsradix" else "cm-s-solarized")
  ^ if dark then " cm-s-dark" else " cm-s-light"

let calc_observer editor =
  match element_closest editor.root ".code-editor",
        element_closest editor.root ".ls-code-editor-wrap" with
  | Some code_editor, Some wrap -> (
      match element_query code_editor ".extensions__code-calc" with
      | Some output ->
          let sync () =
            let width = rect_width (bounding_rect output) in
            let scrollbar = offset_width code_editor -. client_width code_editor in
            style_set_property wrap "--calc-output-width" (Printf.sprintf "%gpx" width);
            style_set_property wrap "--calc-scrollbar-width" (Printf.sprintf "%gpx" scrollbar)
          in
          let observer = new_resize_observer (fun () -> sync ()) in
          resize_observe observer output;
          resize_observe observer code_editor;
          sync ();
          Some observer
      | None -> None)
  | _ -> None

let destroy editor =
  Option.iter resize_disconnect editor.calc_resize_observer;
  editor.calc_resize_observer <- None;
  (match Editor.destroy (Option.get editor.view) with
   | Ok () -> ()
   | Error _ -> invalid_arg "Could not destroy the CodeMirror editor");
  let node = Dom.node_of_element editor.root in
  match Dom.parent node with
  | Some parent -> ignore (Dom.remove_child parent node)
  | None -> ()

let focus editor = Editor.focus (Option.get editor.view)
let has_focus editor = Editor.has_focus (Option.get editor.view)
let get_input_field editor = editor.content
let get_wrapper_element editor = editor.root

let selection_main editor =
  State.Editor_selection.main (State.Editor_state.selection (Editor.state (Option.get editor.view)))

let selection_start editor = State.Selection_range.from (selection_main editor)
let selection_end editor = State.Selection_range.to_ (selection_main editor)

let doc_length editor =
  State.Text.length (State.Editor_state.doc (Editor.state (Option.get editor.view)))

let set_cursor_offset editor offset =
  let length = doc_length editor in
  let offset = max 0 (min length offset) in
  let selection = State.Editor_selection.single offset in
  match
    Editor.dispatch_specs (Option.get editor.view)
      [ State.Transaction.spec ~selection ~scroll_into_view:true () ]
  with
  | Ok () -> ()
  | Error _ -> invalid_arg "Could not move the CodeMirror cursor"

let is_composing editor = Editor.composing (Option.get editor.view)
let refresh editor = Editor.request_measure (Option.get editor.view)
let save (_ : t) = ()


external set_editor_method : t -> string -> 'a -> unit = ""
  [@@mel.set_index]

let replay_input editor event =
  let view = Option.get editor.view in
  match event with
  | Edit_input.Insert text | Composition (Comp_end, text) ->
      ignore (insert_text view (state_utf16 text))
  | Key (event, _) ->
      let key = View.Keymap.key_of_utf16 (state_utf16 event.key) in
      let modifiers : View.Keymap.modifiers =
        { alt = event.alt; ctrl = event.ctrl; meta = event.meta; shift = event.shift } in
      ignore (Editor.run_scope_handlers view
        { key; modifiers; base_key = None; shifted_key = None; is_modifier = false })
  | Delete intent ->
      let open Commands.Command_descriptor in
      let run command = ignore (Commands.Command_view.find command view) in
      (match intent with
       | Edit_input.Del_backward -> run DeleteCharBackward
       | Del_forward -> run DeleteCharForward
       | Del_word_backward | Del_word_backward_with_line_stops -> run DeleteGroupBackward
       | Del_word_forward -> run DeleteGroupForward
       | Del_to_next_word_start -> run DeleteGroupForwardWin
       | Del_line_backward -> run DeleteLineBoundaryBackward
       | Del_line_forward -> run DeleteLineBoundaryForward
       | Del_selection ->
           if selection_start editor <> selection_end editor then
             ignore (insert_text view State.Utf16.empty))
  | _ -> invalid_arg "Unexpected source input"

let install_editor_api editor =
  set_editor_method editor "getValue" (fun () -> get_value editor);
  set_editor_method editor "replayInput" (replay_input editor);
  set_editor_method editor "setValue" (fun value -> set_value editor value);
  set_editor_method editor "destroy" (fun () -> destroy editor);
  set_editor_method editor "applyOptions" (fun options -> apply_options editor options);
  set_editor_method editor "setLanguage" (fun lang -> set_language editor lang);
  set_editor_method editor "hasFocus" (fun () -> has_focus editor);
  set_editor_method editor "focus" (fun () -> focus editor);
  set_editor_method editor "save" (fun () -> save editor);
  set_editor_method editor "refresh" (fun () -> refresh editor);
  set_editor_method editor "getWrapperElement" (fun () -> get_wrapper_element editor);
  set_editor_method editor "getInputField" (fun () -> get_input_field editor);
  set_editor_method editor "setCursorOffset" (fun offset -> set_cursor_offset editor offset);
  set_editor_method editor "selectionStart" (fun () -> selection_start editor);
  set_editor_method editor "selectionEnd" (fun () -> selection_end editor);
  set_editor_method editor "docLength" (fun () -> doc_length editor);
  set_editor_method editor "isComposing" (fun () -> is_composing editor);
  set_editor_method editor "currentOptions" (fun () -> current_options editor);
  set_editor_method editor "setReadOnly" (fun flag -> set_read_only editor flag)

let install_cm5_compat editor =
  let compat = Js.Json.object_ (Js.Dict.empty ()) in
  D.js_set compat "getValue" (fun () -> get_value editor);
  D.js_set compat "setValue" (fun value -> set_value editor value);
  D.js_set compat "focus" (fun () -> focus editor);
  D.js_set compat "hasFocus" (fun () -> has_focus editor);
  D.js_set compat "refresh" (fun () -> refresh editor);
  D.js_set compat "save" (fun () -> save editor);
  D.js_set compat "getInputField" (fun () -> get_input_field editor);
  D.js_set compat "getWrapperElement" (fun () -> get_wrapper_element editor);
  D.js_set compat "setOption" (fun name value ->
      if name = "readOnly" then set_read_only editor (value = true));
  D.js_set compat "getOption" (fun name -> D.js_get (current_options editor) name);
  set_element_property editor.root "CodeMirror" compat


let languageNames =
  Array.of_list ("Plain Text" :: Native_modes.names ())

let create_editor textarea spec =
  let options_json = json_field spec "options" in
  let initial_options = normalize_options options_json in
  let initial_language = Option.value (json_string spec "lang") ~default:"" in
  let compartments = {
    language = State.Compartment.create ();
    line_wrapping = State.Compartment.create ();
    line_numbers = State.Compartment.create ();
    read_only = State.Compartment.create ();
    close_brackets = State.Compartment.create ();
    match_brackets = State.Compartment.create ();
    active_line = State.Compartment.create ();
    tab_size = State.Compartment.create ();
    indent_unit = State.Compartment.create ();
  } in
  let textarea_node = Dom.node_of_element textarea in
  let document =
    match Dom.owner_document textarea_node with
    | Some document -> document
    | None -> invalid_arg "CodeMirror textarea is not owned by a document"
  in
  let root = Dom.create_element document "div" in
  let scroller = Dom.create_element document "div" in
  let content = Dom.create_element document "div" in
  Dom.append_child (Dom.node_of_element root) (Dom.node_of_element scroller);
  Dom.append_child (Dom.node_of_element scroller) (Dom.node_of_element content);
  (match Dom.parent textarea_node with
   | Some parent ->
       Dom.insert_before parent (Dom.node_of_element root) ~before:(Some textarea_node);
       Dom.remove_child parent textarea_node
   | None -> invalid_arg "CodeMirror textarea is not attached to a parent element");
  let dom_root =
    match Dom.root (Dom.node_of_element root) with
    | Some root -> root
    | None -> invalid_arg "CodeMirror host is not rooted in a document"
  in
  let hosted = Browser.Editor_host.bind_retained ~root:dom_root ~editor:root ~scroller ~content () in
  let self : t option ref = ref None in
  let run_callback name view =
    match !self with
    | Some editor when not (Editor.composing view) ->
        (match Js.Undefined.toOption (callback spec name) with
         | Some f -> f editor; true
         | None -> false)
    | _ -> false
  in
  let custom_keymap =
    State.Facet.of_ Editor.keymap
      [
        Editor.key_binding ~key:(shortcut "Escape") ~run:(run_callback "onEscape") ();
        Editor.key_binding ~key:(shortcut "Shift-Enter") ~run:(Commands.Command_view.find Commands.Command_descriptor.InsertNewline) ();
      ]
  in
  let mac_cocoa_keymap =
    let emacs =
      List.map
        (fun binding ->
           Commands.Command_view.binding
             { binding with
               Commands.Command_descriptor.key = None;
               mac = binding.Commands.Command_descriptor.key })
        Commands.Command_descriptor.emacs_style_keymap
    in
    let binding key run ~shift =
      Editor.key_binding ~mac:(shortcut key) ~run ~shift ()
    in
    State.Facet.of_ Editor.keymap
      ([
         binding "Ctrl-ArrowLeft" Commands.Command_view.cursor_line_boundary_left
           ~shift:Commands.Command_view.select_line_boundary_left;
         binding "Ctrl-ArrowRight" Commands.Command_view.cursor_line_boundary_right
           ~shift:Commands.Command_view.select_line_boundary_right;
         Editor.key_binding ~mac:(shortcut "Ctrl-k") ~run:cocoa_kill_to_line_end ();
         Editor.key_binding ~mac:(shortcut "Ctrl-y") ~run:cocoa_yank ();
         Editor.key_binding ~mac:(shortcut "Ctrl-l") ~run:cocoa_center_selection ();
         Editor.key_binding ~mac:(shortcut "Ctrl-Enter")
           ~run:(Commands.Command_view.find Commands.Command_descriptor.InsertNewline) ();
       ]
       @ emacs)
  in
  let isolate_paste transaction =
    if State.Transaction.is_user_event transaction "input.paste" then
      Some
        {
          State.Editor_state.added_effects = [];
          added_annotations =
            [ State.Annotation.of_ Commands.History.isolate_history Commands.History.After ];
        }
    else None
  in
  let editor_holder : t option ref = ref None in
  let with_editor f =
    match !editor_holder with Some editor -> f editor | None -> ()
  in
  let update_listener update =
    if View.View_update.doc_changed update then
      with_editor (fun editor ->
          if not editor.suppress_change then
            if editor.composition_active || Editor.composing (Option.get editor.view) then
              editor.composition_dirty <- true
            else
              match Js.Undefined.toOption (callback spec "onChange") with
              | Some f -> f editor
              | None -> ())
  in
  let dom_handler name =
    ( name,
      fun _view _event ->
        with_editor (fun editor ->
            match Js.Undefined.toOption (callback spec ("on" ^ String.capitalize_ascii name)) with
            | Some f -> f editor
            | None -> ());
        false )
  in
  let initial = {
    view = None;
    root;
    scroller;
    content;
    compartments;
    options = initial_options;
    language = initial_language;
    suppress_change = false;
    composition_active = false;
    composition_dirty = false;
    calc_resize_observer = None;
  } in
  let extensions =
    State.Extension.group
      [
        State.Facet.of_ Editor.editor_attributes
          (Editor.Static_attributes [ ("class", "CodeMirror " ^ theme_class ()) ]);
        mac_cocoa_keymap;
        custom_keymap;
        Commands.History.history ();
        View.Draw_selection.extension ();
        View.Setup_pointer.drop_cursor ();
        View.Setup_highlight.highlight_special_chars ();
        State.Facet.of_ State.Editor_state.allow_multiple_selections true;
        State.Facet.of_ State.Editor_state.transaction_extender isolate_paste;
        Indent.indent_on_input ();
        Editor_highlight.syntax_highlighting_lezer cm_class_highlighter;
        State.Compartment.of_ compartments.language (language_extension initial_language);
        State.Compartment.of_ compartments.line_wrapping (option_extension initial `Line_wrapping);
        State.Compartment.of_ compartments.line_numbers (option_extension initial `Line_numbers);
        State.Compartment.of_ compartments.read_only (option_extension initial `Read_only);
        State.Compartment.of_ compartments.close_brackets (option_extension initial `Close_brackets);
        State.Compartment.of_ compartments.match_brackets (option_extension initial `Match_brackets);
        State.Compartment.of_ compartments.active_line (option_extension initial `Active_line);
        State.Compartment.of_ compartments.tab_size (option_extension initial `Tab_size);
        State.Compartment.of_ compartments.indent_unit (option_extension initial `Indent_unit);
        State.Facet.of_ Editor.content_attributes
          (Editor.Static_attributes [ ("tabindex", "-1") ]);
        State.Facet.of_ Editor.update_listener update_listener;
        Editor.event_handlers [ dom_handler "focus"; dom_handler "blur" ];
        State.Facet.of_ Editor.keymap
          ([ Commands.Command_view.indent_with_tab ]
           @ Commands.Command_view.default_keymap
           @ Commands.Command_view.history_keymap);
      ]
  in
  let initial_text = textarea_value textarea in
  let doc = State.Change_set.String (state_utf16 initial_text) in
  let view = Editor.create ~host:hosted.host ~doc ~extensions () in
  initial.view <- Some view;
  let editor = initial in
  self := Some editor;
  editor_holder := Some editor;
  hosted.attach view;
  Option.iter
    (fun id -> Dom.set_attribute content "id" id)
    (json_string spec "id");
  set_language_data editor initial_language;

  let note_composition_start _ =
    if not editor.composition_active then begin
      editor.composition_active <- true;
      match Js.Undefined.toOption (callback spec "onCompositionStart") with
      | Some f -> f editor
      | None -> ()
    end
  in
  let note_composition_end _ =
    if editor.composition_active then begin
      editor.composition_active <- false;
      match Js.Undefined.toOption (callback spec "onCompositionEnd") with
      | Some f -> f editor
      | None -> ()
    end;
    if editor.composition_dirty then begin
      editor.composition_dirty <- false;
      if not editor.suppress_change then
        match Js.Undefined.toOption (callback spec "onChange") with
        | Some f -> f editor
        | None -> ()
    end
  in
  add_element_listener content "compositionstart" note_composition_start;
  add_element_listener content "compositionend" note_composition_end;
  (match edit_context_of_element content with
   | Some edit_context ->
       add_edit_context_listener edit_context "compositionstart" note_composition_start;
       add_edit_context_listener edit_context "compositionend" note_composition_end
   | None -> ());

  install_editor_api editor;
  install_cm5_compat editor;
  if initial_language = "calc" then
    editor.calc_resize_observer <- calc_observer editor;
  editor

(* JavaScript-facing names consumed by code_mirror.ml. *)
let createEditor = create_editor
let getValue = get_value
let setValue = set_value
let applyOptions = apply_options
let setLanguage = set_language
let getInputField = get_input_field
let getWrapperElement = get_wrapper_element
let selectionStart = selection_start
let selectionEnd = selection_end
let docLength = doc_length
let setCursorOffset = set_cursor_offset
let isComposing = is_composing
let hasFocus = has_focus

let currentOptions = current_options
let setReadOnly = set_read_only
