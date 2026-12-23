(* CM5 editing semantics shared by the web and native adapters. *)
module State = Codemirror_ml_state
module Commands = Codemirror_ml_commands
module Language = Codemirror_ml_language.Language
module Indent = Codemirror_ml_language.Indent
module View = Codemirror_ml_view.Editor_view

let indent_command mode ~simulated_indent ~state ~dispatch =
  let module Editor_state = State.Editor_state in
  let module Editor_selection = State.Editor_selection in
  let module Selection_range = State.Selection_range in
  let module Text = State.Text in
  let module Utf16 = State.Utf16 in
  let module Change_set = State.Change_set in
  let selection = Editor_selection.main (Editor_state.selection state) in
  let empty = Selection_range.is_empty selection in
  if empty && mode = `Tab then Commands.Command_state.insert_tab ~state ~dispatch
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
          else if mode <> `Smart then
            let current = Indent.Indent_context.line_indent context line.from in
            let unit = Commands.Command_state.indentation_width state in
            Some (if mode = `Less then max 0 (current - unit) else current + unit)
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
      ignore (indent_command `Smart ~simulated_indent ~state:(Transaction.state newline)
        ~dispatch:(fun indent ->
          changes := State.Change_set.compose !changes (Transaction.changes indent);
          next_selection := Transaction.new_selection indent));
      dispatch (Editor_state.update state
        [Transaction.spec ~changes:(State.Change_set.Set !changes) ~selection:!next_selection
           ~user_event:"input.type" ~scroll_into_view:true ()]))
  in
  Commands.Command_view.of_state command

let single_range state =
  match State.Editor_selection.ranges (State.Editor_state.selection state) with
  | [_] -> true
  | _ -> false

let indent mode view =
  let state = View.state view in
  if State.Editor_state.read_only state then false
  else
    let command =
      if single_range state then indent_command mode ~simulated_indent:None
      else match mode with
        | `Smart -> Commands.Command_state.indent_selection
        | `Tab -> Commands.Command_state.insert_tab
        | `More -> Commands.Command_state.indent_more
        | `Less -> Commands.Command_state.indent_less
    in
    Commands.Command_view.of_state command view

let newline ~auto_close_brackets view =
  let state = View.state view in
  if State.Editor_state.read_only state then false
  else if single_range state then (auto_close_brackets && expand_empty_brackets view) || indent_newline view
  else Commands.Command_view.of_state Commands.Command_state.insert_newline_and_indent view
