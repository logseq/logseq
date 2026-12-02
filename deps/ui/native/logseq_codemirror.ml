(* ported from deps/ui/src/extension/logseq_codemirror.ml — adds the
   native profiles so logseq-codemirror registers on the native
   backends *)
(* logseq-codemirror extension — host-side CodeMirror embed.

   The web adapter owns the CodeMirror mount/unmount lifecycle (block
   role mounts the vendored CM5 on an interior textarea; query role
   builds the fake-CM contenteditable surface). On the native backends
   the extension shares its event schema with the OCaml host.

   Emits one event kind:
     cm-event {name: string (required), value/key: string (optional)} *)

open Lui_protocol
open Lui_elements

let identifier = "logseq-codemirror"

let web_profile =
  { Lui_protocol.profile_os = WebOS; Lui_protocol.profile_host = WebHost }


let native_profile =
  { Lui_protocol.profile_os = MacOS; Lui_protocol.profile_host = GenericHost }

let native_profiles =
  [ native_profile
  ; { Lui_protocol.profile_os = LinuxOS; Lui_protocol.profile_host = GenericHost }
  ; { Lui_protocol.profile_os = WindowsOS
    ; Lui_protocol.profile_host = GenericHost
    }
  ]

let schema =
  Lui_extension.component identifier
    (web_profile :: native_profiles)
    false (* interior is adapter-owned; no LUI children *)
    []
    [ Lui_extension.property "uuid" Lui_extension.StringScalar false None
    ; Lui_extension.property "lang" Lui_extension.StringScalar false None
    ; Lui_extension.property "value" Lui_extension.StringScalar false None
    ; Lui_extension.property "read-only" Lui_extension.BoolScalar false
        None
    ; Lui_extension.property "source-role" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "style-class" Lui_extension.StringScalar
        false None
    ; Lui_extension.property "accessibility-identifier"
        Lui_extension.StringScalar false None
    ]
    [ Lui_extension.event "cm-event"
        [ Lui_extension.event_field "name" Lui_extension.StringScalar
            true
        ; Lui_extension.event_field "value" Lui_extension.StringScalar
            false
        ; Lui_extension.event_field "key" Lui_extension.StringScalar
            false
        ]
    ]

let register registry =
  Lui_extension.register_component registry schema

let string_of_wire = function StringValue s -> s | _ -> ""

module Native = Codemirror_ml_native
module State = Codemirror_ml_state
module View = Codemirror_ml_view.Editor_view
module Decoration = Codemirror_ml_view.Decoration
module Commands = Codemirror_ml_commands
module Close_brackets = Codemirror_ml_autocomplete.Closebrackets
module Language = Codemirror_ml_language.Language
module Indent = Codemirror_ml_language.Indent
module Editor_fold = Codemirror_ml_language.Editor_fold
module Fold = Codemirror_ml_language.Fold
module Parse_worker = Language.Parse_worker
module Update = Codemirror_ml_view.View_update
module Textarea = Native.Textarea_host
module Ui = Lui_window.Ui
module Input = Lui_window.Input

type mount = {
  application : Lui_runtime.application;
  node : int;
  os : operating_system;
  uuid : string;
  lang : string;
  value : string;
  line_separator : string;
  read_only : bool;
  publish : string -> unit;
  mirror_source : string -> unit;
}

type mounted = {
  node : int;
  leaf : Lui_store.node;
  editor : Textarea.t;
  language : State.Compartment.t;
  sync_focus : unit -> unit;
  publish_change : string -> unit;
  fold_at_selection : unfold:bool -> bool;
  dispose : unit -> unit;
  binding : mount ref;
  autosave_revision : int option ref;
  mutable size : float * float;
  mutable revealed : (int * int * int * (float * float) * (float * float)) option;
  mutable highlighting : (Lezer_common.Tree.t * Native_code_highlight.span array) option;
  mutable folding : (string * unit State.Range_set.t * Native_code_folding.t option) option;
}

let mounts = ref []
let mounted_editors = Hashtbl.create 16

let accessibility_editor store node =
  match Hashtbl.find_opt mounted_editors node with
  | Some current
    when Option.exists (fun leaf -> leaf == current.leaf) (Lui_store.find_opt store node) ->
    Some current
  | _ -> None

let accessibility_snapshot store node =
  Option.map (fun current -> Textarea.snapshot current.editor, !(current.binding).read_only)
    (accessibility_editor store node)

let accessibility_fold ui store node ~unfold =
  match accessibility_editor store node with
  | Some current when current.fold_at_selection ~unfold ->
    Ui.sync_textarea ui store ~node;
    true
  | _ -> false

let accessibility_edit ui store node (before : Textarea.snapshot) ?edit ~anchor ~head () =
  Option.bind (accessibility_editor store node) (fun current ->
    (* Like paste, explicit AT replacements bypass typing-only completion. *)
    match Textarea.propose current.editor ~revision:before.revision
            ~previous_text:before.text ?edit ~source:`Paste ~anchor ~head () with
    | Error _ -> None
    | Ok disposition ->
        current.publish_change before.text;
        Ui.sync_textarea ui store ~node;
        let after = Textarea.snapshot current.editor in
        if disposition.prevent_default
           || (Option.is_none edit && after.anchor = anchor && after.head = head)
        then Some after
        else None)

let projected_text node =
  Option.map (fun current -> (Textarea.snapshot current.editor).text)
    (Hashtbl.find_opt mounted_editors node)

let folding ~node text =
  match Hashtbl.find_opt mounted_editors node with
  | None -> None
  | Some current ->
      let source = (Textarea.snapshot current.editor).text in
      if source <> text then None
      else
        let folds = Fold.folded_ranges (View.state (Textarea.editor current.editor)) in
        match current.folding with
        | Some (cached_source, cached_folds, result)
          when cached_source == source && cached_folds == folds -> result
        | _ ->
            let result = Native_code_folding.project source folds in
            current.folding <- Some (source, folds, result);
            result

let highlighting ~node text =
  match Hashtbl.find_opt mounted_editors node with
  | None -> [||]
  | Some current when text <> (Textarea.snapshot current.editor).text -> [||]
  | Some current ->
      let tree = Language.syntax_tree (View.state (Textarea.editor current.editor)) in
      match current.highlighting with
      | Some (cached_tree, spans) when cached_tree == tree -> spans
      | _ ->
          let spans = Native_code_highlight.spans tree text in
          current.highlighting <- Some (tree, spans);
          spans

let has_focus ~node =
  match Hashtbl.find_opt mounted_editors node with
  | None -> false
  | Some current -> View.has_focus (Textarea.editor current.editor)

let bracket_marks ~node text =
  match Hashtbl.find_opt mounted_editors node with
  | None -> []
  | Some current ->
      let view = Textarea.editor current.editor in
      if not (View.has_focus view) || text <> (Textarea.snapshot current.editor).text then []
      else
        let state = View.state view in
        let doc = State.Editor_state.doc state in
        let length = State.Text.length doc in
        (* The web matchBrackets option only marks structural bracket glyphs. *)
        let is_bracket first last =
          last = first + 1 && first < length
          && (let offset, chunk = State.Text.chunk_at doc first in
              match State.Utf16.get chunk (first - offset) with
              | 0x28 | 0x29 | 0x5b | 0x5d | 0x7b | 0x7d -> true
              | _ -> false)
        in
        List.concat_map (fun source ->
          let set = match source with
            | View.Static set -> set
            | View.Dynamic get -> get view
          in
          let marks = ref [] in
          State.Range_set.between (Decoration.indexed_ranges set) ~from:0 ~to_:length
            (fun first last value ->
              if is_bracket first last then begin
                let attrs = Decoration.attributes (State.Range_value.payload value) in
                match List.assoc_opt "class" attrs with
                | Some "cm-matchingBracket" -> marks := (first, last, true) :: !marks
                | Some "cm-nonmatchingBracket" -> marks := (first, last, false) :: !marks
                | _ -> ()
              end;
              true);
          !marks) (State.Editor_state.facet state View.decorations)

let sync_window_focus () =
  Hashtbl.iter (fun _ editor -> editor.sync_focus ()) mounted_editors

let dispose_mounted () =
  Hashtbl.iter (fun _ editor -> editor.dispose ()) mounted_editors;
  Hashtbl.clear mounted_editors

let layout ~rect_of ~scale ~viewport_size ~focused =
  Hashtbl.fold (fun _ editor reveal ->
      let rect : Lui_scene.rect = rect_of editor.node in
      if rect.w <= 0. || rect.h <= 0. then reveal
      else begin
        let size = rect.w /. scale, rect.h /. scale in
        if editor.size <> size then begin
          let right, bottom = size in
          editor.size <- size;
          Textarea.resize editor.editor ~bounds:{ left = 0.; top = 0.; right; bottom }
        end;
        if editor.node <> focused then begin
          editor.revealed <- None;
          reveal
        end else begin
          let { Textarea.anchor; head; revision; _ } = Textarea.snapshot editor.editor in
          (* A content-sized textarea can keep its dimensions while its
             scroll viewport shrinks around the focused caret. *)
          let key = Some (revision, anchor, head, size, viewport_size) in
          let changed = key <> editor.revealed in
          editor.revealed <- key;
          reveal || changed
        end
      end) mounted_editors false

let clock : Native.Clock.t =
  let now_ms () = Int64.to_float (Mtime_clock.elapsed_ns ()) /. 1e6 in
  let timeout delay_ms callback =
    let id = Host.set_timeout callback (int_of_float (ceil delay_ms)) in
    fun () -> Host.clear_timeout id
  in
  { now_ms;
    request_frame = (fun callback -> timeout 16. (fun () -> callback (now_ms ())));
    set_timeout = (fun ~delay_ms callback -> timeout delay_ms callback) }

let keyboard_platform = function
  | MacOS -> Codemirror_ml_view.Keymap.Mac
  | WindowsOS -> Windows
  | LinuxOS -> Linux
  | _ -> Other

let document value = State.Text.of_string (State.Utf16.of_utf8 value)

let line_separator value =
  match String.index_opt value '\r', String.index_opt value '\n' with
  | Some cr, Some lf when lf = cr + 1 -> "\r\n"
  | Some cr, Some lf when cr < lf -> "\r"
  | Some _, None -> "\r"
  | _ -> "\n"

let editor_doc editor = State.Editor_state.doc (View.state (Textarea.editor editor))

let tab_command ~smart ~simulated_indent ~state ~dispatch =
  let module Editor_state = State.Editor_state in
  let module Editor_selection = State.Editor_selection in
  let module Selection_range = State.Selection_range in
  let module Text = State.Text in
  let module Utf16 = State.Utf16 in
  let module Change_set = State.Change_set in
  let selection = Editor_selection.main (Editor_state.selection state) in
  let empty = Selection_range.is_empty selection in
  if empty && not smart then Commands.Command_state.insert_tab ~state ~dispatch
  else
    let doc = Editor_state.doc state in
    let first = Text.line_bounds_at doc (Selection_range.from selection) in
    let last = Text.line_bounds_at doc (Selection_range.to_ selection) in
    let stop = if not empty && last.from = Selection_range.to_ selection
      then last.number - 1 else last.number in
    let updated = Hashtbl.create 8 in
    let context = Indent.Indent_context.create state
        ~override_indentation:(Hashtbl.find_opt updated) in
    let has_language = Option.is_some (Editor_state.facet state Language.language) in
    let previous_indent (line : Text.line) =
      if line.number = 1 then 0
      else Indent.Indent_context.line_indent context (Text.line_bounds doc (line.number - 1)).from
    in
    let leading_indent text =
      let rec scan i =
        if i < Utf16.length text && Indent.Text.is_ecmascript_whitespace (Utf16.get text i)
        then scan (i + 1)
        else i
      in
      scan 0
    in
    let caret = ref (Selection_range.head selection) in
    let rec edits number acc =
      if number > stop then List.rev acc
      else
        let line = Text.line doc number in
        let length = leading_indent line.text in
        let indent_end = line.from + length in
        if empty then caret := max !caret indent_end;
        let columns =
          (* CM5 keeps selected blank lines empty, but indents the caret line. *)
          if not empty && indent_end = line.to_ then Some 0
          else if not smart then Some (Indent.Indent_context.line_indent context line.from
                                       + Commands.Command_state.indentation_width state)
          else if not has_language then Some (previous_indent line)
          else
            let indent = match simulated_indent with
              | Some _ -> simulated_indent
              | None -> Indent.get_indentation context line.from
            in
            match indent with
            | None when empty -> Some (previous_indent line)
            | _ -> indent
        in
        let acc = match columns with
          | None -> acc
          | Some columns ->
              let indent = Indent.state_indent_string state ~columns in
              if Utf16.equal (Utf16.sub line.text 0 length) indent then acc
              else begin
                Hashtbl.replace updated line.from columns;
                Change_set.Edit { from = line.from; to_ = Some indent_end
                                ; insert = Some (Change_set.String indent) } :: acc
              end
        in
        edits (number + 1) acc
    in
    let changes = Editor_state.changes state (Change_set.Specs (edits first.number [])) in
    let map = Change_set.map_pos changes ~assoc:1 in
    let next =
      if empty then Editor_selection.single (map !caret)
      else
        let from = Selection_range.from selection in
        let from = if from = first.from then Change_set.map_pos changes ~assoc:(-1) from
          else map from in
        let to_ = map (Selection_range.to_ selection) in
        if Selection_range.anchor selection < Selection_range.head selection then
          Editor_selection.single ~head:to_ from
        else Editor_selection.single ~head:from to_
    in
    if not (Change_set.is_empty changes)
       || not (Editor_selection.equal next (Editor_state.selection state) ()) then
      dispatch (Editor_state.update state
        [State.Transaction.spec ~changes:(Change_set.Set changes) ~selection:next
           ~user_event:"input.indent" ~scroll_into_view:empty ()]);
    true

let expand_empty_brackets =
  (* The web close-brackets addon expands [] and {} on Enter. *)
  let square = State.Utf16.of_utf8 "[]" in
  let curly = State.Utf16.of_utf8 "{}" in
  let command ~state ~dispatch =
    let doc = State.Editor_state.doc state in
    let inside_pair range =
      State.Selection_range.is_empty range
      && let pos = State.Selection_range.head range in
         let pair = State.Text.slice_string doc ~from:(pos - 1) ~to_:(pos + 1) () in
         State.Utf16.equal pair square || State.Utf16.equal pair curly
    in
    let ranges = State.Editor_selection.ranges (State.Editor_state.selection state) in
    List.for_all inside_pair ranges
    && Commands.Command_state.insert_newline_and_indent ~state ~dispatch
  in
  Commands.Command_view.of_state command

let indent_newline =
  let command ~state ~dispatch =
    let module Transaction = State.Transaction in
    let module Editor_state = State.Editor_state in
    let selection = State.Editor_selection.main (Editor_state.selection state) in
    let simulated_indent =
      if State.Selection_range.is_empty selection then
        let pos = State.Selection_range.head selection in
        (* Python and other indentation services can distinguish a new
           line from reindenting an existing blank line. *)
        Indent.get_indentation (Indent.Indent_context.create ~simulate_break:pos state) pos
      else None
    in
    (* Keep the break and its indentation in the same typing transaction. *)
    Commands.Command_state.insert_newline ~state ~dispatch:(fun newline ->
      let changes = ref (Transaction.changes newline) in
      let next_selection = ref (Transaction.new_selection newline) in
      ignore (tab_command ~smart:true ~simulated_indent ~state:(Transaction.state newline)
        ~dispatch:(fun indent ->
          changes := State.Change_set.compose !changes (Transaction.changes indent);
          next_selection := Transaction.new_selection indent));
      dispatch (Editor_state.update state
        [Transaction.spec ~changes:(State.Change_set.Set !changes) ~selection:!next_selection
           ~user_event:"input.type" ~scroll_into_view:true ()]))
  in
  Commands.Command_view.of_state command

let unfold_effects folds ~from ~to_ should_unfold =
  let effects = ref [] in
  State.Range_set.between folds ~from ~to_ (fun first last _ ->
    if should_unfold first last then
      effects := State.State_effect.of_ Fold.unfold_effect { from = first; to_ = last }
        :: !effects;
    true);
  !effects

let unfold_placeholder ~node ~first =
  match Hashtbl.find_opt mounted_editors node with
  | None -> ()
  | Some current ->
      let source = (Textarea.snapshot current.editor).text in
      let from =
        State.Utf16.length (State.Utf16.of_utf8 (String.sub source 0 first))
      in
      let view = Textarea.editor current.editor in
      let folds = Fold.folded_ranges (View.state view) in
      let stop = ref from in
      State.Range_set.between folds ~from ~to_:from (fun a b _ ->
        if a = from then stop := max !stop b;
        true);
      if !stop > from then begin
        let unfold = State.State_effect.of_ Fold.unfold_effect { from; to_ = !stop } in
        ignore (View.dispatch_specs view [State.Transaction.spec ~effects:[unfold] ()])
      end

let line_count node =
  Option.map (fun current -> State.Text.lines (editor_doc current.editor))
    (Hashtbl.find_opt mounted_editors node)

let storage_text (mount : mount) editor text =
  if mount.line_separator = "\n" then text
  else
    let line_separator = State.Utf16.of_utf8 mount.line_separator in
    State.Utf16.to_utf8 (State.Text.slice_string (editor_doc editor) ~line_separator ())

let connect_editor (mount : mount) ui store ~node ~leaf ~window_focused ~with_entry
    ~invalidate ~invalidate_layout ~pending_autosave_revision =
  let { os; value; read_only; _ } = mount in
  let doc = document value in
  let selection = State.Editor_selection.single (State.Text.length doc) in
  let language = State.Compartment.create () in
  let worker = ref None in
  let update change =
    let before = Update.start_state change and after = Update.state change in
    if Fold.folded_ranges before != Fold.folded_ranges after then begin
      Option.iter (fun current -> current.revealed <- None)
        (Hashtbl.find_opt mounted_editors node);
      invalidate_layout node
    end;
    if Language.syntax_tree before != Language.syntax_tree after
       || Update.focus_changed change
       || (Update.selection_set change
           && State.Editor_state.facet after View.decorations <> [])
    then invalidate node;
    Option.iter (fun worker ->
      Parse_worker.update worker ~doc_changed:(Update.doc_changed change)
        ~selection_set:(Update.selection_set change);
      if Update.focus_changed change then Parse_worker.focus worker) !worker
  in
  let extensions = State.Extension.group
      [ State.Facet.of_ State.Editor_state.read_only_facet read_only
      ; Commands.History.history ()
      ; State.Facet.of_ State.Editor_state.transaction_extender (fun tr ->
          (* Keep subsequent typing separate from paste, as in the web editor. *)
          if State.Transaction.is_user_event tr "input.paste" then
            Some { added_effects = [];
                   added_annotations =
                     [State.Annotation.of_ Commands.History.isolate_history After] }
          else None)
      ; Close_brackets.close_brackets ()
      ; State.Compartment.of_ language (Native_code_highlight.extension mount.lang)
      ; State.Facet.of_ View.update_listener update
      ; State.Facet.of_ View.keymap
          (Commands.Command_view.history_keymap @ Editor_fold.fold_keymap
           @ Close_brackets.close_brackets_keymap) ]
  in
  let editor = Textarea.create ~clock ~doc ~selection ~extensions
      ~keyboard_platform:(keyboard_platform os)
      ~bounds:{ left = 0.; top = 0.; right = 1.; bottom = 1. } () in
  let revision = ref 0 in
  let autosave_revision = ref None in
  let binding = ref mount in
  let content_focused = ref false in
  let view = Textarea.editor editor in
  let state () = View.state view in
  let parse_worker = Parse_worker.create
      { state;
        viewport = (fun () ->
          Lezer_common.Range.make ~from:0 ~to_:(State.Text.length (State.Editor_state.doc (state ()))));
        has_focus = (fun () -> !content_focused && window_focused ());
        now_ms = clock.now_ms;
        input_pending = None;
        schedule_idle = (fun ~min_pause_ms ~max_pause_ms:_ callback ->
          clock.set_timeout ~delay_ms:min_pause_ms
            (fun () -> callback (Some { time_remaining_ms = (fun () -> 10.) })));
        dispatch = (fun spec ->
          let state = state () in
          let specs =
            if State.Editor_state.facet state View.decorations = [] then [spec]
            else
              (* The pinned matcher recomputes on an explicit selection.
                 Retain it while publishing the newly parsed tree. *)
              let selection = State.Editor_state.selection state in
              let annotations =
                [State.Annotation.of_ State.Transaction.add_to_history false] in
              [spec; State.Transaction.spec ~selection ~annotations ()]
          in
          match View.dispatch_specs view specs with
          | Ok () -> ()
          | Error _ -> failwith "Could not publish the native CodeMirror syntax tree");
        report_error = (fun error ->
          Printf.eprintf "CodeMirror parser: %s\n%!" (Printexc.to_string error)); }
  in
  worker := Some parse_worker;
  let sync_focus () =
    Textarea.set_focus editor ~content_focused:!content_focused
      ~window_focused:(window_focused ()) in
  let publish_change previous =
    let next = (Textarea.snapshot editor).text in
    if previous <> next then begin
      let mount = !binding in
      let source = storage_text mount editor next in
      with_entry (fun () ->
        let before = pending_autosave_revision mount.uuid in
        mount.publish source;
        let after = pending_autosave_revision mount.uuid in
        autosave_revision := if before = after then None else after)
    end in
  let key_down ~repeat (mods : Input.mods) ?base_key key =
    Textarea.key_down editor
      { key; base_key
      ; shifted_key = None; physical_key = None; legacy_code = None
      ; modifiers = { alt = mods.alt; ctrl = mods.ctrl; meta = mods.meta;
                      shift = mods.shift }
      ; is_modifier = false; repeat; composing = None }
  in
  let character_key_down ~repeat mods base character =
    let utf16_key text = Native.Input.Character (State.Utf16.of_utf8 text) in
    key_down ~repeat mods ~base_key:(utf16_key base) (utf16_key character)
  in
  let keep_caret_visible () =
    let state = state () in
    let selection = State.Editor_selection.main (State.Editor_state.selection state) in
    let anchor = State.Selection_range.anchor selection in
    let head = State.Selection_range.head selection in
    let folds = Fold.folded_ranges state in
    let move_out offset =
      let start = ref offset in
      State.Range_set.between folds ~from:offset ~to_:offset
        (fun first last _ ->
          if first < offset && offset < last then start := min first !start;
          true);
      !start
    in
    let next_head = move_out head and next_anchor = move_out anchor in
    if next_head <> head || next_anchor <> anchor then begin
      let selection = State.Editor_selection.single ~head:next_head next_anchor in
      ignore (View.dispatch_specs view
          [State.Transaction.spec ~selection ()])
    end
  in
  let fold_key_down (mods : Input.mods) ~unfold =
    let base, shifted = if unfold then "]", "}" else "[", "{" in
    let outcome =
      character_key_down ~repeat:false mods base (if mods.shift then shifted else base)
    in
    if outcome.prevent_default then keep_caret_visible ();
    outcome.prevent_default
  in
  let fold_at_selection ~unfold =
    fold_key_down { Input.mods_none with ctrl = true; shift = true } ~unfold
  in
  let unfold_at_delete_boundary key =
    let state = state () in
    let selection = State.Editor_selection.main (State.Editor_state.selection state) in
    let head = State.Selection_range.head selection in
    if head <> State.Selection_range.anchor selection then false
    else
      let effects = unfold_effects (Fold.folded_ranges state) ~from:head ~to_:head
          (fun first last -> if key = Input.Backspace then last = head else first = head) in
      match effects with
      | [] -> false
      | effects ->
          ignore (View.dispatch_specs view [State.Transaction.spec ~effects ()]);
          true
  in
  let move_across_display key (mods : Input.mods) =
    let snapshot = Textarea.snapshot editor in
    match folding ~node snapshot.text with
    | None -> false
    | Some folded ->
        let shown = Native_code_folding.text folded in
        let offset = Native_code_folding.to_display folded snapshot.head in
        let dest =
          if mods.ctrl || mods.meta then
            let first, last = Lui_query.line_bounds shown offset in
            if key = Input.Arrow_left then first else last
          else if key = Input.Arrow_left then Lui_query.word_left shown offset
          else Lui_query.word_right shown offset
        in
        let head = Native_code_folding.to_source folded dest in
        let anchor = if mods.shift then snapshot.anchor else head in
        ignore (Textarea.propose editor ~revision:snapshot.revision
            ~previous_text:snapshot.text ~anchor ~head ());
        true
  in
  let controller : Ui.textarea_controller =
    { snapshot = (fun () ->
        let snapshot = Textarea.snapshot editor in
        revision := snapshot.revision;
        { text = snapshot.text;
          selection = { anchor = snapshot.anchor; head = snapshot.head } })
    ; propose = (fun { previous_text; edit; selection = { anchor; head }; source } ->
        let before = (Textarea.snapshot editor).text in
        let edit = Option.map (fun { Lui_event_payloads.from_; to_; insert } ->
            { Textarea.from = from_; to_; insert }) edit in
        ignore (Textarea.propose editor ~revision:!revision ~previous_text
            ?edit ~source ~anchor ~head ());
        publish_change before)
    ; focus_changed = (fun focused -> content_focused := focused; sync_focus ())
    ; key_down = (fun key (mods : Input.mods) ~repeat ->
        match key with
        | Input.Other (28 | 29 as scancode) when mods.ctrl || mods.meta ->
          let character = if scancode = 28 then "y" else "z" in
          let shifted = if mods.shift then String.uppercase_ascii character else character in
          let previous = (Textarea.snapshot editor).text in
          let outcome = character_key_down ~repeat mods character shifted in
          publish_change previous;
          outcome.prevent_default
        | Input.Other (47 | 48 as scancode) when mods.ctrl || mods.meta ->
          not repeat && fold_key_down mods ~unfold:(scancode = 48)
        | (Input.Arrow_left | Input.Arrow_right) when mods.ctrl || mods.meta || mods.alt ->
            move_across_display key mods
        | Input.Tab when not (read_only || mods.ctrl || mods.meta || mods.alt) ->
            let previous = (Textarea.snapshot editor).text in
            ignore (Commands.Command_view.of_state
              (tab_command ~smart:mods.shift ~simulated_indent:None) view);
            publish_change previous;
            true
        | Input.Return when not (read_only || mods.shift || mods.ctrl || mods.meta || mods.alt) ->
            let previous = (Textarea.snapshot editor).text in
            let handled = expand_empty_brackets view || indent_newline view in
            if handled then publish_change previous;
            handled
        | (Input.Backspace | Input.Delete) when not read_only ->
            if unfold_at_delete_boundary key then true
            else if key = Input.Backspace then begin
              let previous = (Textarea.snapshot editor).text in
              let outcome = key_down ~repeat mods (Native.Input.Named "Backspace") in
              publish_change previous;
              outcome.prevent_default
            end else false
        | _ -> false)
    }
  in
  let cancel = Ui.register_textarea ui store ~node controller in
  let dispose () =
    Parse_worker.destroy parse_worker;
    cancel ();
    ignore (Textarea.destroy editor)
  in
  { node; leaf; editor; language; sync_focus; publish_change; fold_at_selection;
    dispose; binding; autosave_revision;
    size = (1., 1.); revealed = None; highlighting = None; folding = None }

let model_diff_config = Codemirror_merge.Diff.config ~scan_limit:500 ()

let sync_model_text ui store (current : mounted) value =
  let module Diff = Codemirror_merge.Diff in
  let module Text = State.Text in
  let view = Textarea.editor current.editor in
  let state = View.state view in
  let doc = State.Editor_state.doc state and next = document value in
  if not (Text.equal doc next) then begin
    (* Exclude unchanged spans so folds and selection map across the refresh. *)
    let { Diff.changes = edits; _ } =
      Diff.diff ~config:model_diff_config (Text.to_string doc) (Text.to_string next) in
    let specs = List.map (fun { Diff.from_a; to_a; from_b; to_b } ->
      State.Change_set.Edit
        { from = from_a; to_ = Some to_a;
          insert = Some (State.Change_set.Text (Text.slice next ~from:from_b ~to_:to_b ())) })
      edits in
    let changes = State.Editor_state.changes state (State.Change_set.Specs specs) in
    let mapping = State.Change_set.desc changes in
    let annotations = [ State.Annotation.of_ State.Transaction.add_to_history false ] in
    let refresh effects =
      State.Editor_state.update state
        [State.Transaction.spec ~changes:(State.Change_set.Set changes) ~effects ~annotations ()]
    in
    let updated = refresh [] in
    let valid_boundary first last =
      let next_state = State.Transaction.state updated in
      let from = State.Change_desc.map_pos mapping ~assoc:1 first in
      let to_ = State.Change_desc.map_pos mapping ~assoc:(-1) last in
      let line = Text.line_bounds_at next from in
      let end_line = Text.line_bounds_at next to_ in
      let upto = min (Text.length next) (end_line.to_ + 1) in
      let tree = Language.ensure_syntax_tree ~timeout_ms:5. next_state upto in
      Fold.foldable ?tree next_state ~line_start:line.from ~line_end:line.to_
      = Some { Fold.from; to_ }
    in
    (* Reveal edits to hidden text. At a boundary, preserve the fold
       when the updated syntax still offers the same range. *)
    let folds = Fold.folded_ranges state in
    let effects = List.concat_map (fun { Diff.from_a; to_a; _ } ->
      unfold_effects folds ~from:from_a ~to_:to_a (fun first last ->
        (first < to_a && from_a < last)
        || (from_a <> to_a && (first = to_a || from_a = last)
            && not (valid_boundary first last)))) edits in
    let effects = State.State_effect.map_effects effects mapping in
    let transaction = if effects = [] then updated else refresh effects in
    match View.dispatch view transaction with
    | Ok () -> Ui.sync_textarea ui store ~node:current.node
    | Error _ -> failwith "Could not synchronize the mounted CodeMirror document"
  end

let connect_mounted ?(invalidate = fun _ -> ()) ?(invalidate_layout = fun _ -> ())
    ?(pending_autosave_revision = fun _ -> None)
    ~application ui store ~window_focused ~with_entry =
  let desired = Hashtbl.create 16 in
  List.iter (fun mount ->
    if mount.application == application then begin
      let node = Lui_runtime.canonical_node application mount.node in
      match Lui_store.find_opt store node with
      | Some leaf when Lui_store.node_kind leaf = "textarea" ->
        if not (Hashtbl.mem desired node) then Hashtbl.add desired node (mount, leaf)
      | _ -> ()
    end) !mounts;
  Hashtbl.filter_map_inplace (fun node current ->
    match Hashtbl.find_opt desired node with
    | Some (mount, leaf)
      when current.leaf == leaf &&
           (!(current.binding)).uuid = mount.uuid &&
           (!(current.binding)).read_only = mount.read_only -> Some current
    | _ -> current.dispose (); None) mounted_editors;
  Hashtbl.iter (fun node (mount, leaf) ->
    match Hashtbl.find_opt mounted_editors node with
    | None -> Hashtbl.add mounted_editors node
        (connect_editor mount ui store ~node ~leaf ~window_focused ~with_entry
           ~invalidate ~invalidate_layout ~pending_autosave_revision)
    | Some current ->
      let previous = !(current.binding) in
      if previous != mount then begin
        current.binding := mount;
        if mount.lang <> previous.lang then begin
          let reconfigure = State.Compartment.reconfigure current.language
              (Native_code_highlight.extension mount.lang) in
          let view = Textarea.editor current.editor in
          let folds = Fold.folded_ranges (View.state view) in
          let unfold = unfold_effects folds ~from:0 ~to_:(State.Range_set.length folds)
              (fun _ _ -> true) in
          match View.dispatch_specs view
              [State.Transaction.spec ~effects:(reconfigure :: unfold) ()] with
          | Ok () -> ()
          | Error _ -> failwith "Could not change the native CodeMirror language"
        end;
        let snapshot = Textarea.snapshot current.editor in
        let text = storage_text mount current.editor snapshot.text in
        if mount.value <> text then begin
          (* Only the pane that queued the pending save has newer local input.
             Fenced blocks persist a wrapped title, so use the save revision. *)
          let has_pending_local_edit () =
            match !(current.autosave_revision) with
            | None -> false
            | Some revision ->
                let pending = ref false in
                with_entry (fun () ->
                  pending := pending_autosave_revision mount.uuid = Some revision);
                !pending
          in
          if previous.value <> mount.value
             && not (has_pending_local_edit ())
          then sync_model_text ui store current mount.value
          else begin
            Ui.sync_textarea ui store ~node;
            with_entry (fun () -> mount.mirror_source text; Host.enqueue (fun () -> ()))
          end
        end
      end) desired

let mount_editor context node ~uuid ~lang ~value ~read_only ~publish ~mirror_source =
  let application = context.Lui_ui.ui_application in
  let os = context.Lui_ui.ui_profile.profile_os in
  let mount =
    { application; node; os; uuid; lang; value; line_separator = line_separator value;
      read_only; publish; mirror_source } in
  mounts := mount :: !mounts;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    mounts := List.filter (fun current -> current != mount) !mounts)

(* [cm ~source_role ...] — source_role is "block" or "query". on_event
   receives the decoded cm-event fields: ~name, ~value, ~key.

   The SDL host connects mounted block textareas to CodeMirror. Calc output
   follows accepted editor revisions as a sibling in the retained tree.
   Query sources use the extension contract. *)
let extension_cm ?key ?(uuid = "") ?(lang = "") ?(value = "")
    ?(read_only = false) ?(source_role = "block") ?(id = "")
    ?(style_class = "") ?on_event () : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let node = Lui_ui.extension context identifier in
  Option.iter (Lui_ui.key context node) key;
  Lui_ui.extension_property context node "uuid" (StringValue uuid);
  if lang <> "" then
    Lui_ui.extension_property context node "lang" (StringValue lang);
  Lui_ui.extension_property context node "value" (StringValue value);
  if read_only then
    Lui_ui.extension_property context node "read-only" (BoolValue true);
  Lui_ui.extension_property context node "source-role"
    (StringValue source_role);
  if id <> "" then
    Lui_ui.extension_property context node "accessibility-identifier"
      (StringValue id);
  if style_class <> "" then
    Lui_ui.extension_property context node "style-class"
      (StringValue style_class);
  Option.iter
    (fun handler ->
      Lui_ui.on_event context node (fun raw ->
          match raw with
          | ExtensionEvent (_, ident, "cm-event", values)
            when ident = identifier ->
              let field name =
                Option.map string_of_wire (String_map.find_opt name values)
              in
              handler ~name:(Option.value (field "name") ~default:"")
                ~value:(field "value") ~key:(field "key")
          | _ -> ()))
    on_event;
  (match parent with
   | Some p -> Lui_ui.append context p node
   | None -> ());
  node)

let cm ?key ?(uuid = "") ?(lang = "") ?(value = "") ?(read_only = false)
    ?(source_role = "block") ?(id = "") ?(style_class = "") ?on_event ()
    : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  if source_role <> "block" then
    Lui_elements.mount context ?parent (extension_cm ?key ~uuid ~lang ~value ~read_only ~source_role ~id
      ~style_class ?on_event ())
  else
    let native = Lui_ui.host context = GenericHost in
    let source = Signal.state context.Lui_ui.ui_scheduler value in
    let accessibility_identifier =
      if id <> "" then Some id
      else if uuid <> "" then Some ("edit-block-" ^ uuid)
      else None
    in
    let style_class = if style_class = "" then None else Some style_class in
    let publish next =
      Signal.set source next;
      Option.iter (fun handler -> handler ~name:"input" ~value:(Some next) ~key:None)
        on_event in
    let data_attrs =
      ("data-lang", lang) ::
      (if native then [ ("data-native-code-editor", "true") ] else [])
    in
    let editor =
      Lui_elements.textarea ?key ~grow:1.0 ~text:value ~read_only
        ?accessibility_identifier ?style_class
        ~data_attrs ~on_input:publish
        ~on_navigation_key:(fun nav ->
          if nav.key = "Enter" && nav.shift then
            match on_event with
            | Some handler ->
                handler ~name:"key" ~value:(Some (Signal.get_state source))
                  ~key:(Some "Shift-Enter")
            | None -> ())
        []
    in
    match parent with
    | Some p ->
        let node = Lui_elements.mount context ?parent:(Some p) editor in
        if native then begin
          Lui_ui.focus_shadow context node "none";
          Lui_ui.font_family context node "Fira Code, Monaco, Menlo, Consolas, monospace";
          Lui_ui.font_size context node "14px";
          Lui_ui.line_height context node "1.45";
          mount_editor context node ~uuid ~lang ~value ~read_only
            ~mirror_source:(fun next -> Signal.set source next)
            ~publish:(fun next -> publish next; Host.enqueue (fun () -> ()))
        end;
        if lang = "calc" then begin
          let output =
            reactive
              (fun source ->
                let source =
                  if String.contains source '\r' then
                    State.Utf16.to_utf8 (State.Text.to_string (document source))
                  else source
                in
                Render_calc.output_el source)
              (Signal.value source)
          in
          ignore (Lui_elements.mount context ?parent:(Some p) output)
        end;
        p
    | None -> invalid_arg "logseq-codemirror block surface requires a parent")
