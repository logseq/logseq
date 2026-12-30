(* Document-level event handling for the outliner. LUI's dom-event channel
   cannot preventDefault and lacks caret/selection info, so the full key
   contract lives here in capture phase; dispatch is by event target:
   inside .editor-wrapper -> editing mode, else normal (block-select) mode.
   Non-editor controls retain their own activation and navigation keys. *)

module S = Editor_state
module A = Editor_actions

(* Ui_services.ev exposes key as an option; the handlers below compare
   against literal keys, so "" is the honest absence value *)
let ev_key ev = Option.value ~default:"" ev.Ui_services.key

let closest sel t =
  match t with Some el -> el.Ui_services.closest sel | None -> None

let is_editable_target t =
  match t with Some el -> el.Ui_services.editable () | None -> false

let readonly_block_target target =
  match closest ".ls-block" target with
  | Some row -> row.Ui_services.attr "data-editable" = Some "false"
  | None -> false

let block_edit_exclusions_except_links =
  Editor_selectors.block_edit_exclusions_except_links

let block_edit_exclusions = Editor_selectors.block_edit_exclusions

let ( let* ) p f = Js.Promise.then_ f p

let mods ev = ev.Ui_services.ctrl || ev.Ui_services.meta

let non_editor_control_target target =
  closest ".ed-input, .CodeMirror, .code-editor" target = None
  && (is_editable_target target
      || (closest "[tabindex=\"0\"]" target <> None
          && closest ".ls-block, .editor-wrapper" target = None)
      || closest
           "button, a[href], input, textarea, select, \
            [role='button'], [role='link'], [role='checkbox'], [role='radio'], \
            [role='switch'], [role='tab'], [role='slider'], [role='spinbutton'], \
            [role='combobox'], [role='textbox'], [role='listbox'], [role='option'], \
            [role='menu'], [role='menuitem'], [role='menuitemcheckbox'], [role='menuitemradio']"
           target <> None)

(* Master keeps the range shortcuts active when its selection toolbar has
   button focus. Other controls and toolbar activation keys stay local. *)
let selection_bar_arrow ev =
  ev.Ui_services.shift && not (mods ev || ev.Ui_services.alt)
  && (ev_key ev = "ArrowUp" || ev_key ev = "ArrowDown")
  && S.ready () && S.editing () = None && S.selection_active ()
  && (S.value ()).S.action_bar
  && not (is_editable_target ev.Ui_services.target)
  && closest "button" ev.Ui_services.target <> None
  && closest ".selection-action-bar" ev.Ui_services.target <> None

let selected_property_target target =
  S.ready () && S.selection_active () && S.editing () = None
  && match closest "button[data-field-editor-scope]" target with
     | Some button -> button.Ui_services.attr "data-field-editor-scope" = Some (S.selection_scope ())
     | None -> false

let control_target ev =
  non_editor_control_target ev.Ui_services.target && not (selection_bar_arrow ev || selected_property_target ev.target)

let control_owned_key ev =
  not (mods ev || ev.Ui_services.alt)
  && (control_target ev || closest ".CodeMirror" ev.Ui_services.target <> None)
  && (match ev_key ev with
      | "Enter" | " " | "Tab" | "Escape" | "Backspace" | "Delete"
      | "ArrowLeft" | "ArrowRight" | "ArrowUp" | "ArrowDown"
      | "Home" | "End" | "PageUp" | "PageDown" -> true
      | _ -> false)

let table_edit_control (target : Ui_services.el) =
  if target.Ui_services.attr "data-table-edit" = Some "true" then Some target
  else target.Ui_services.query "[data-table-edit]"

let checkbox_control (editor : Ui_services.el) =
  if editor.Ui_services.attr "type" = Some "checkbox"
     || editor.Ui_services.attr "role" = Some "checkbox"
  then Some editor
  else editor.Ui_services.query "input[type='checkbox'], [role='checkbox']"

let table_cell_edit_control target =
  match target.Ui_services.closest ".ls-table-cell" with
  | Some _ -> table_edit_control target
  | None -> None

let table_checkbox_control target =
  Option.bind (table_cell_edit_control target) checkbox_control

let table_navigation_key ev =
  not (mods ev || ev.Ui_services.alt)
  && Option.exists
       (fun target ->
         target.Ui_services.attr "data-table-keyboard-nav" = Some "true"
         && (List.mem (ev_key ev)
               ["ArrowLeft"; "ArrowRight"; "ArrowUp"; "ArrowDown"; "Enter"; "Escape"; "F2"]
             || ((ev_key ev = " " || ev_key ev = "Spacebar")
                 && table_checkbox_control target <> None)))
       ev.Ui_services.target

let property_navigation_key ev =
  not (mods ev || ev.Ui_services.alt)
  && List.mem (ev_key ev) ["ArrowUp"; "ArrowDown"; "ArrowLeft"; "ArrowRight"; "Enter"; " "]
  && Option.exists (fun target -> Option.is_some (target.Ui_services.attr "data-property-nav"))
       ev.Ui_services.target

let input_composing ev =
  ev.Ui_services.composing
  || (match S.editing () with
      | Some e -> Edit_model.composing e.S.model
      | None -> false)
  || Code_mirror.composition_active ev

let uuid_of_prefixed prefix id =
  let n = String.length prefix in
  if String.length id > n && String.sub id 0 n = prefix then
    Some (String.sub id n (String.length id - n))
  else None

(* while #ui__ac (autocomplete popup) is live the popup's own document
   keydown handler owns these keys — the editor listener runs first (it
   installs at module init), so without this guard Enter would split the
   block AND pick the popup item. Only a live ac counts: the popup
   element can still be mounting/unmounting, and an ac whose editor
   surface was remounted is stale — swallowing Enter then would eat the
   key with no visible item picked *)
let ac_popup_open () = Popups_state.ac_attached ()

(* Autocomplete handles activation/navigation; Tab is left to browser
   focus traversal while the editor action is active. *)
let ac_owned_key = function
  | "Enter" | "Escape" | "ArrowUp" | "ArrowDown" | "Tab" -> true
  | _ -> false

(* -- line-editing ops (cljs editor/clear-block, kill-line-before,
   forward/backward-word) — pure Edit_model transforms returned to
   the keymap; buffer publishing happens in apply_input -- *)


let word_separator = function ' ' | '\n' -> true | _ -> false

let forward_word_range (m : Edit_model.t) =
  let lo, _ = A.sel_span_of m in
  let n = String.length m.source in
  let rec skip i =
    if i < n && word_separator m.source.[i] then skip (i + 1) else i in
  let rec stop i =
    if i < n && not (word_separator m.source.[i]) then stop (i + 1) else i in
  let first = skip lo in
  first, stop first

let backward_word_position (m : Edit_model.t) =
  let lo, _ = A.sel_span_of m in
  let rec previous i =
    if i <= 0 then 0
    else if word_separator m.source.[i] then i else previous (i - 1) in
  let rec skip i =
    if i >= 0 && word_separator m.source.[i] then skip (i - 1) else i + 1 in
  match previous (lo - 1) with 0 -> 0 | i -> skip i

let move_shortcut_word ~backward (m : Edit_model.t) =
  let target = if backward then backward_word_position m else snd (forward_word_range m) in
  let target = Edit_model.snap_ref m target ~forward:(not backward) in
  Edit_model.select m ~anchor:target ~focus:target

let kill_word_range (m : Edit_model.t) lo hi first stop =
  let updated = Edit_model.delete_span m first stop in
  if updated.version = m.version then updated
  else
    let adjust pos = if pos > stop then pos - (stop - first)
      else if pos > first then first else pos in
    Edit_model.select updated ~anchor:(adjust lo) ~focus:(adjust hi)

let kill_word_forward (m : Edit_model.t) =
  let lo, hi = A.sel_span_of m in
  let first, last = forward_word_range m in
  let last = match Edit_model.atomic_starting_at m first with
    | Some run -> run.end_off | None -> last in
  let stop = if last < String.length m.source && word_separator m.source.[last]
    then last + 1 else last in
  kill_word_range m lo hi first stop

(* Mirror kill_word_forward's trailing-separator rule: at
   "one two| three" (caret on the space after the word) delete "two "
   → "one three". Edit_model.delete_word_backward stays word-only for
   Ctrl+Backspace. *)
let kill_word_backward (m : Edit_model.t) =
  let lo, hi = A.sel_span_of m in
  if lo <> hi then Edit_model.splice m lo hi ""
  else if m.Edit_model.caret <= 0 then m
  else
    let first =
      match Edit_model.atomic_ending_at m m.Edit_model.caret with
      | Some run -> run.start_off
      | None ->
          let start = backward_word_position m in
          (* backward_word_position can land on the separator before the
             word; advance so we delete the word itself, then optionally
             the trailing separator at the caret. *)
          if start < String.length m.Edit_model.source
             && word_separator m.Edit_model.source.[start]
          then start + 1
          else start
    in
    let stop = m.Edit_model.caret in
    let stop =
      if stop < String.length m.Edit_model.source
         && word_separator m.Edit_model.source.[stop]
      then stop + 1
      else stop
    in
    kill_word_range m lo hi first stop

(* kill from caret back to the start of the visual line *)
let kill_line_before (m : Edit_model.t) =
  let lo, _ = Edit_model.line_bounds m in
  Edit_model.delete_span m lo m.Edit_model.caret

(* kill from caret to the end of the visual line (readline ctrl+k);
   at the line end the kill swallows the line break itself *)
let kill_line_after (m : Edit_model.t) =
  if Edit_model.has_selection m then Edit_model.delete_forward m
  else
    let _, hi = Edit_model.line_bounds m in
    if m.Edit_model.caret < hi then
      Edit_model.delete_span m m.Edit_model.caret hi
    else Edit_model.delete_forward m

let kill_ring = ref ""

(* Cocoa ctrl+t: swap the unit before the caret with the unit after;
   at the buffer boundaries transpose the edge pair. The shared LUI
   helper owns the platform range calculation. *)
let transpose_chars (m : Edit_model.t) =
  if Edit_model.has_selection m then m
  else
    let src = m.Edit_model.source in
    let rec step move off =
      let stop = move off in
      if Edit_model.snap_ref m stop ~forward:false = stop then stop
      else step move stop
    in
    let prev = step (Edit_model.prev_off m.units src) in
    let next = step (Edit_model.next_off m.units src) in
    let caret = if m.caret = 0 then 0 else next (prev m.caret) in
    match Lui_text_editing.transpose_edit src ~caret ~prev ~next with
    | Some (lo, hi, replacement) -> Edit_model.splice m lo hi replacement
    | None -> m

let kill_to_paragraph_end (m : Edit_model.t) =
  match Edit_model.selection_range m with
  | Some (lo, hi) ->
      kill_ring := String.sub m.Edit_model.source lo (hi - lo);
      Edit_model.splice m lo hi ""
  | None ->
      (match Lui_text_editing.delete_to_paragraph_end_range m.Edit_model.source m.Edit_model.caret with
       | Some (lo, hi) ->
           let updated = Edit_model.delete_span m lo hi in
           if updated.version <> m.version then
             kill_ring := String.sub m.Edit_model.source lo (hi - lo);
           updated
       | None -> m)

(* macOS Cocoa editing commands inside the rich editor. Unlike app
   shortcuts, these are interpreted only when Command is absent; Shift
   extends movement selection through the shared command contract. *)
let apply_cocoa_editing_key ~conduit (kev : Edit_model.key_event)
    (m : Edit_model.t) =
  if not (Ui_services.env_is_mac ()) then None
  else
    match
      Lui_text_editing.cocoa_command ~shift:kev.shift
        ~key:(Shortcut_key.normalize kev.key)
        ~ctrl:kev.ctrl ~alt:kev.alt ~meta:kev.meta
    with
    | None -> None
    | Some command ->
        let select_to off =
          if kev.shift then
            Edit_model.select m
              ~anchor:(Option.value m.Edit_model.anchor ~default:m.Edit_model.caret)
              ~focus:off
          else
            let moved = Edit_model.select m ~anchor:off ~focus:off in
            { moved with Edit_model.anchor = None }
        in
        let vertical_steps dir m =
          let rec loop remaining cur =
            if remaining = 0 then cur
            else
              let next = Edit_input.vertical ~conduit ~extend:kev.shift cur dir in
              if next.Edit_model.caret = cur.Edit_model.caret
                 && next.Edit_model.anchor = cur.Edit_model.anchor
              then cur
              else loop (remaining - 1) next
          in
          loop 10 m
        in
        let result =
          match command with
          | Lui_text_editing.Move movement -> (
              match movement with
              | Lui_text_editing.Paragraph_start ->
                  select_to (fst (Lui_text_editing.paragraph_bounds m.Edit_model.source m.Edit_model.caret))
              | Lui_text_editing.Paragraph_end ->
                  select_to (snd (Lui_text_editing.paragraph_bounds m.Edit_model.source m.Edit_model.caret))
              | Lui_text_editing.Backward ->
                  Edit_model.move m Edit_model.Left ~extend:kev.shift
              | Lui_text_editing.Forward ->
                  Edit_model.move m Edit_model.Right ~extend:kev.shift
              | Lui_text_editing.Up ->
                  Edit_input.vertical ~conduit ~extend:kev.shift m Edit_model.Up
              | Lui_text_editing.Down ->
                  Edit_input.vertical ~conduit ~extend:kev.shift m Edit_model.Down
              | Lui_text_editing.Line_start ->
                  Edit_model.move m Edit_model.Home ~extend:kev.shift
              | Lui_text_editing.Line_end ->
                  Edit_model.move ~keep_end_row:true m Edit_model.End ~extend:kev.shift
              | Lui_text_editing.Word_backward ->
                  Edit_model.move m Edit_model.Word_left ~extend:kev.shift
              | Lui_text_editing.Word_forward ->
                  Edit_model.move m Edit_model.Word_right ~extend:kev.shift
              | Lui_text_editing.Page_down -> vertical_steps Edit_model.Down m
              | Lui_text_editing.Page_up -> vertical_steps Edit_model.Up m)
          | Lui_text_editing.Delete deletion -> (
              match deletion with
              | Lui_text_editing.Delete_backward
              | Lui_text_editing.Delete_backward_decomposing ->
                  Edit_model.delete_backward m
              | Lui_text_editing.Delete_forward -> Edit_model.delete_forward m
              | Lui_text_editing.Delete_word_backward -> Edit_model.delete_word_backward m
              | Lui_text_editing.Delete_to_paragraph_end -> kill_to_paragraph_end m)
          | Lui_text_editing.Transpose -> transpose_chars m
          | Lui_text_editing.Insert_line_break -> Edit_model.insert_text m "\n"
          | Lui_text_editing.Insert_newline_after_caret ->
              let inserted = Edit_model.insert_text m "\n" in
              Edit_model.move inserted Edit_model.Left ~extend:false
          | Lui_text_editing.Yank ->
              if !kill_ring = "" then m else Edit_model.insert_text m !kill_ring
          | Lui_text_editing.Center_selection -> m
        in
        Some result

(* cljs editor/clear-block *)
let clear_block (m : Edit_model.t) =
  Edit_model.splice m 0 (String.length m.Edit_model.source) ""

(* cljs autopair overtype: typing the closer that already sits at the
   caret skips it instead of inserting *)
let autopairs =
  [ "[", "]"; "{", "}"; "(", ")"; "`", "`"; "~", "~"
  ; "*", "*"; "_", "_"; "$", "$"; "^", "^"; "=", "="
  ; "/", "/"; "+", "+" ]

let overtype (m : Edit_model.t) text =
  let pos, _ = A.sel_span_of m in
  match m.pending_closer, text with
  | `Ref n, "]" ->
      { m with pending_closer = if n = 1 then `None else `Ref (n - 1) }
  | _ when
    text <> "`" && List.exists (fun (_, closer) -> closer = text) autopairs
    && pos < String.length m.Edit_model.source
    && Edit_model.decode_cp m.Edit_model.units m.Edit_model.source
         pos
       = Char.code text.[0] ->
      let c = pos + 1 in
      Edit_model.select m ~anchor:c ~focus:c
  | _ -> m

let delete_pair (m : Edit_model.t) =
  let pos = m.Edit_model.caret and src = m.Edit_model.source in
  if Edit_model.has_selection m || pos = 0 || pos = String.length src then m
  else
    let previous = Edit_model.prev_cp m.units src pos in
    let opener = String.sub src previous (pos - previous) in
    match List.assoc_opt opener ((":", ":") :: autopairs) with
    | Some closer when opener <> "/" && Str_util.starts_at src pos closer ->
        Edit_model.splice m previous (pos + String.length closer) ""
    | _ -> m

(* Master's dollar rule distinguishes the middle of an empty pair from
   the second character of an existing display-math closer. Backtick
   runs only open code if a matching closing run exists. *)
let closing_display_math_dollar source pos =
  let length = String.length source in
  let rec run_end mark i =
    if i < length && source.[i] = mark then run_end mark (i + 1) else i in
  let last_backticks = lazy (
    let positions = Hashtbl.create 4 in
    let rec collect i =
      match String.index_from_opt source i '`' with
      | None -> positions
      | Some start ->
          let stop = run_end '`' (start + 1) in
          Hashtbl.replace positions (stop - start) start;
          collect stop
    in
    collect 0) in
  let rec scan i code_width display_math =
    if i > pos || i >= length then false
    else
      match source.[i], code_width with
      | '`', Some width ->
          let stop = run_end '`' (i + 1) in
          scan stop (if stop - i = width then None else code_width) false
      | _, Some _ -> scan (i + 1) code_width false
      | '\\', None -> scan (i + 2) None display_math
      | '`', None ->
          let stop = run_end '`' (i + 1) in
          let width = stop - i in
          let opens_code = not display_math &&
            match Hashtbl.find_opt (Lazy.force last_backticks) width with
            | Some last -> i < last
            | None -> false in
          scan stop (if opens_code then Some width else None) display_math
      | '$', None ->
          let stop = run_end '$' (i + 1) in
          if pos < stop then display_math && pos = i + 1
          else
            let display_math = match stop - i with
              | 1 -> display_math
              | 2 -> not display_math
              | _ -> false in
            scan stop None display_math
      | _, None -> scan (i + 1) None display_math
  in
  scan 0 None false

let insert_autopair (m : Edit_model.t) text =
  let lo, hi = A.sel_span_of m in
  let insert () =
    let updated = Edit_model.insert_text m text in
    let stop = lo + String.length text in
    if updated.caret = stop + 2 && Str_util.starts_at updated.source stop "]]" then
      { updated with pending_closer = `Ref 2 }
    else updated in
  let selected = String.sub m.source lo (hi - lo) in
  let selected_nonblank = String.trim selected <> "" in
  let pair closer =
    let selected = if selected_nonblank then selected else "" in
    let stop = if selected_nonblank then hi else lo in
    let updated = Edit_model.splice m lo stop (text ^ selected ^ closer) in
    Edit_model.select updated ~anchor:(lo + String.length text)
      ~focus:(lo + String.length text + String.length selected)
  in
  if text = "$" && not selected_nonblank then
    if Str_util.starts_at m.source lo "$"
       && (not (Str_util.starts_at m.source (lo - 1) "$")
           || closing_display_math_dollar m.source lo)
    then overtype m text
    else
      let paired = pair "$" in
      if lo = 0 && hi = 0 then { paired with pending_closer = `Leading_dollar }
      else paired
  else
    let skipped = overtype m text in
    if skipped != m then skipped
    else if List.mem text [ "*"; "^"; "_"; "="; "+"; "/" ] && not selected_nonblank
         || Popups_state.ac_open () then insert ()
    else
      match List.assoc_opt text autopairs with
      | None -> insert ()
      | Some closer ->
          let pos = lo in
          let prev = if pos = 0 then ' ' else m.source.[pos - 1] in
          if text = "(" && not selected_nonblank
             && not (List.mem prev [ ' '; '\n'; ']'; '(' ])
          then Edit_model.insert_text m text
          else if text = "`" && pos < String.length m.source
                  && m.source.[pos] = '`' && prev <> '`' then
            Edit_model.select m ~anchor:(pos + 1) ~focus:(pos + 1)
          else pair closer

(* paste clipboard text into the editing block at the caret as a single
   block (cljs editor/paste-text-in-one-block-at-point) *)
let paste_text_at_caret uuid =
  ignore (A.paste_clipboard_text uuid)


(* -- editor-mode keys -- *)

(* Shared key naming keeps recording and command dispatch consistent. *)
let shortcut_key_str = Shortcut_key.normalize
let shortcut_key = Shortcut_key.of_event
let shift_held = Shortcut_key.shift_held

(* route through the hash so the router runs its full pipeline —
   Navigate_to + load_route + history. A bare Navigate_to commit skips
   the fetch (empty Journals/All-pages) and loses the history entry *)
let encode_uri_component = (fun s -> Ui_services.uri_encode_component s)

let nav r =
  let h =
    match r with
    | Model.Home -> "#/"
    | Model.Journals -> "#/all-journals"
    | Model.All_pages -> "#/all-pages"
    | Model.All_graphs -> "#/graphs"
    | Model.Settings -> "#/settings"
    | Model.Plugins -> "#/plugins"
    | Model.Login -> "#/login"
    | Model.Import -> "#/import"
    | Model.Bug_report -> "#/bug-report"
    | Model.Bug_report_clipboard -> "#/bug-report-tool/clipboard-data-inspector"
    | Model.Page t -> "#/page/" ^ encode_uri_component t
    | Model.Page_block (page, block_route_name) ->
        "#/page/" ^ encode_uri_component page
        ^ "/block/" ^ encode_uri_component block_route_name
    | Model.Block_zoom u -> "#/page/" ^ u
    | Model.File p -> "#/file/" ^ encode_uri_component p
    | Model.Plugin_page id -> "#/plugin/" ^ encode_uri_component id
    | Model.Library -> "#/page/Library"
    | Model.Not_found _ -> ""
  in
  if h <> "" then (
    Runtime.mark_nav ();
    Ui_services.nav_set_hash (Runtime.nav_hash h);
    (* an identical hash fires no hashchange — still let resolve run so
       the same-route refresh path loads data *)
    Ui_services.dom_dispatch "ls:navigate");
  true

(* cljs shortcut dispatch for chords already bound in commands_data
   (⌘⇧F favorite, ⌥⇧C contents, …): run the shared command table entry
   so palette and keymap stay on one code path *)
let run_cid = Cmdk_state.dispatch_id

(* editor/follow-link: the link construct around the caret — [[title]],
   [text](url) or a bare http(s):// token *)
let link_at_caret buf pos =
  let n = String.length buf in
  let index_from pat from =
    let pl = String.length pat in
    let rec go i =
      if i + pl > n then -1
      else if String.sub buf i pl = pat then i
      else go (i + 1)
    in
    if from > n then -1 else go (max from 0)
  in
  let rindex pat from =
    let pl = String.length pat in
    let rec go i =
      if i < 0 then -1
      else if String.sub buf i pl = pat then i
      else go (i - 1)
    in
    go (min from (n - pl))
  in
  (* inner text of the nearest open..close pair bracketing the caret *)
  let between openp closep =
    match rindex openp pos with
    | o when o < 0 -> None
    | o -> (
        let c = index_from closep (o + String.length openp) in
        if c >= 0 && pos <= c + String.length closep then
          Some
            (String.trim
               (String.sub buf (o + String.length openp)
                  (c - o - String.length openp)))
        else None)
  in
  match between "[[" "]]" with
  | Some t when t <> "" ->
      (match String.index_opt t ']' with
       | Some close when close + 1 < String.length t && t.[close + 1] = '[' ->
           let target = String.sub t 0 close in
           if Str_util.starts_with_ci target "http://"
              || Str_util.starts_with_ci target "https://"
           then Some (`Url target)
           else Some (`Page t)
       | _ -> Some (`Page t))
  | _ -> (
      let md =
        match rindex "[" pos with
        | o when o < 0 -> None
        | o -> (
            let p_open = index_from "](" o in
            if p_open < 0 then None else
            match Str_util.markdown_destination buf (p_open + 2) with
            | Some (url, stop) when pos <= stop + 1 -> Some url
            | _ -> None)
      in
      match md with
      | Some u when u <> "" -> Some (`Url u)
      | _ -> (
          let is_break c = c = ' ' || c = '\n' || c = '\t' in
          let l = ref pos and r = ref pos in
          while !l > 0 && not (is_break buf.[!l - 1]) do
            decr l
          done;
          while !r < n && not (is_break buf.[!r]) do
            incr r
          done;
          let tok = String.sub buf !l (!r - !l) in
          if
            String.length tok > 8
            && (String.sub tok 0 7 = "http://"
               || String.sub tok 0 8 = "https://")
          then Some (`Url tok)
          else if String.length tok > 1 && tok.[0] = '#' then
            let tag = String.sub tok 1 (String.length tok - 1) in
            if Str_util.starts_with_ci tag "[[" && Str_util.ends_with tag "]]"
            then Some (`Page (String.sub tag 2 (String.length tag - 4)))
            else Some (`Page tag)
          else None))

let follow_link (m : Edit_model.t) =
  match link_at_caret m.Edit_model.source m.Edit_model.caret with
  | Some (`Page t) ->
      ignore (nav (Model.Page t))
  | Some (`Url u) -> Ui_services.env_open_url u
  | None -> ()

let perf_keys =
  lazy
    (match Sys.getenv_opt "LOGSEQ_PERF" with Some _ -> true | None -> false)

(* whole buffer is one selection *)
let whole_selected (m : Edit_model.t) =
  let lo, hi = A.sel_span_of m in
  lo = 0 && hi = String.length m.Edit_model.source

(* Match master's normal-text formatting; retain whitespace-only behavior. *)
let wrap_model (m : Edit_model.t) marker =
  let s, e = A.sel_span_of m in
  let ml = String.length marker in
  let selected = String.sub m.Edit_model.source s (e - s) in
  let blank = s <> e && String.trim selected = "" in
  let lo, hi =
    if blank then s, e
    else
      let rec left i =
        if i < e && m.source.[i] = ' ' then left (i + 1) else i in
      let rec right i =
        if i > s && m.source.[i - 1] = ' ' then right (i - 1) else i in
      left s, right e
  in
  let inner = if blank then selected else String.trim selected in
  if not blank && Str_util.starts_at m.source (lo - ml) marker
     && Str_util.starts_at m.source hi marker then
    Edit_model.select (Edit_model.splice m (lo - ml) (hi + ml) inner)
      ~anchor:(lo - ml) ~focus:(hi - ml)
  else
    let updated = Edit_model.splice m lo hi (marker ^ inner ^ marker) in
    if lo = hi || blank then
      Edit_model.select updated ~anchor:(lo + ml) ~focus:(hi + ml)
    else updated

let insert_link_model (m : Edit_model.t) =
  let lo, hi = A.sel_span_of m in
  let selected = String.sub m.source lo (hi - lo) in
  let content, forward =
    if selected = "" then "[]()", 1
    else if A.is_url selected then Str_util.markdown_link ~label:"" selected, 1
    else "[" ^ selected ^ "]()", String.length selected + 3
  in
  let updated = Edit_model.splice m lo hi content in
  Edit_model.select updated ~anchor:(lo + forward) ~focus:(lo + forward)

(* up/down inside the editing model: alt/meta+shift moves the block, mod
   collapses, boundary arrows leave the buffer *)
let move_block_chord ~key ~shift ~alt ~meta ~ctrl =
  match key with
  | "ArrowUp" | "ArrowDown" ->
      let id = if key = "ArrowUp" then "editor/move-block-up" else "editor/move-block-down" in
      Keymap_data.matches_key id ~key ~meta ~ctrl ~shift ~alt
  | _ -> false

type vertical_outcome =
  | Vertical_inside
  | Vertical_noop
  | Vertical_navigate of string
  | Vertical_title of string

let edit_arrows ~route ~conduit uuid (kev : Edit_model.key_event)
    (m : Edit_model.t) =
  let up = kev.Edit_model.key = "ArrowUp" in
  if move_block_chord ~key:kev.key ~shift:kev.shift ~alt:kev.alt ~meta:kev.meta ~ctrl:kev.ctrl then (
    A.move_blocks_up_down ~uuid up;
    Edit_model.clear_vertical_goal m, Vertical_inside)
  else if kev.meta || kev.ctrl then (
    (* cljs mod+up / mod+down collapse/expand the block's children *)
    A.collapse_expand ~collapse:up ();
    Edit_model.clear_vertical_goal m, Vertical_inside)
  else if kev.alt && not kev.shift then (
    A.shift_arrow_select up;
    Edit_model.clear_vertical_goal m, Vertical_inside)
  else if not (kev.shift || kev.alt) && Edit_model.has_selection m then (
    let lo, hi = A.sel_span_of m in
    let caret = if up then lo else hi in
    Edit_model.select m ~anchor:caret ~focus:caret, Vertical_inside)
  else
    let first = Edit_model.first_line m in
    let last = Edit_model.last_line m in
    if kev.shift then
      (* shift+arrow on a boundary row crosses into block selection *)
      if (up && first) || ((not up) && last) then (
        (match S.editing () with
         | Some _ -> A.shift_arrow_select up
         | None -> A.extend_selection up);
        Edit_model.clear_vertical_goal m, Vertical_noop)
      else
        Edit_input.handle ~route ~conduit m (Edit_input.Key (kev, false)),
        Vertical_inside
    else if (if up then first else last) then (
      let m = Edit_model.clear_vertical_goal m in
      match A.arrow_nav ~model:m uuid up with
      | Some (A.Arrow_nav_block target) -> m, Vertical_navigate target
      | Some (A.Arrow_nav_title target) -> m, Vertical_title target
      | None when Option.exists (fun e -> e.S.uuid = uuid) (S.editing ()) ->
          (* At the outer edge, stay in the editor and move to the buffer
             boundary. A property control or footer takes focus instead. *)
          let caret = if up then 0 else String.length m.source in
          if m.caret = caret then m, Vertical_noop
          else Edit_model.select m ~anchor:caret ~focus:caret, Vertical_inside
      | None -> m, Vertical_noop)
    else
      Edit_input.handle ~route ~conduit m (Edit_input.Key (kev, false)),
      Vertical_inside

let windows_native = Sys.win32 && Sys.backend_type = Sys.Native

let windows_ctrl_horizontal (key : Edit_model.key_event) =
  windows_native && (key.key = "ArrowLeft" || key.key = "ArrowRight")
  && key.ctrl && not (key.meta || key.alt)

let windows_paragraph_selection (key : Edit_model.key_event) =
  windows_native && (key.key = "ArrowUp" || key.key = "ArrowDown")
  && key.ctrl && key.shift && not (key.meta || key.alt)

let vertical_text_key (key : Edit_model.key_event) =
  (key.key = "ArrowUp" || key.key = "ArrowDown")
  && (not (key.meta || key.alt || key.ctrl) || windows_paragraph_selection key)

let visual_line_key (key : Edit_model.key_event) =
  (key.key = "Home" || key.key = "End")
  && not (key.meta || key.alt || key.ctrl)

(* the Logseq layer of the editing keymap. Returns the model the key
   produces: buffer ops build it with pure Edit_model transforms, ops
   outside the buffer run their side effect and return [m]; keys the
   layer doesn't own fall through to Edit_input.handle *)
(* the hardcoded editing-mode zoom default survives only while the
   customizable zoom-in binding still carries a mod+. chord — binding
   table entries are already canonical *)
let zoom_in_binding_live () =
  match Keymap_data.effective_shortcut "editor/zoom-in" with
  | Commands_data.Binds bindings ->
      List.exists
        (fun binding ->
          List.exists
            (fun chord -> chord = "mod+." || chord = "mod+shift+.")
            (String.split_on_char ' ' binding))
        bindings
  | _ -> false

let between_code_fences (m : Edit_model.t) =
  not (Edit_model.has_selection m)
  && Str_util.starts_at m.source m.caret "```"
  && (m.caret + 3 = String.length m.source || m.source.[m.caret + 3] = '\n')
  &&
  let start = match String.rindex_from_opt m.source (m.caret - 1) '\n' with
    | None -> 0
    | Some i -> i + 1 in
  let header = String.trim (String.sub m.source start (m.caret - start)) in
  Str_util.starts_with header "```" && not (String.contains_from header 3 '`')

let with_menu_anchor popup ~current ~element targets open_menu =
  let epoch = !(popup.Popups_state.cm_epoch) in
  let rec find = function
    | [] -> ()
    | target :: rest ->
        match element target with
        | None -> find rest
        | Some row ->
            let bounds = Ui_task.bind (Ui_services.dom_measure_element row)
              (fun rect -> Ui_task.resolve (Some rect)) in
            let bounds = Ui_task.catch bounds (fun _ -> Ui_task.resolve None) in
            ignore (Ui_task.bind bounds (fun bounds ->
              if current () && !(popup.cm_epoch) = epoch
                 && Option.exists (fun active -> active == popup) !Popups_state.active then
                (match bounds with
                 | Some (x, y, w, h) when w > 0. && h > 0. && row.connected () ->
                     open_menu target ~ax:(x +. w /. 2.) ~atop:y ~abot:(y +. h)
                 | _ -> find rest);
              Ui_task.resolve ()))
  in
  find targets

let menu_row ~scope ~host uuid =
  let original = if host = uuid then None else Some host in
  Ui_services.dom_query_all ("#ls-block-" ^ uuid)
  |> List.find_opt (fun row ->
    row.Ui_services.attr "data-originalblockid" = original
    && S.selection_owner_scope (A.scope_of_el row) = S.selection_owner_scope scope)

let open_edit_context_menu uuid =
  match S.editing (), !Popups_state.active with
  | Some e, Some popup when e.S.uuid = uuid ->
      let current () = Option.exists (fun live -> live.S.epoch == e.S.epoch) (S.editing ()) in
      let editor = "editor-edit-block-" ^ uuid in
      let element = function
        | `Row ->
            let host, scope = S.original_owner_in_scope ~scope:e.S.scope uuid in
            menu_row ~scope ~host uuid
        | `Editor -> Ui_services.dom_by_id editor
      in
      let targets = if S.is_draft e then [`Editor] else [`Row; `Editor] in
      with_menu_anchor popup ~current ~element targets
        (fun _ -> Popups_state.open_cm_edit ~keyboard:true popup ~scope:e.S.scope ~block_id:uuid)
  | _ -> ()

let edit_context_menu_key (key : Edit_model.key_event) =
  Shortcut_key.context_menu ~key:key.key ~alt:key.alt ~shift:key.shift
    ~meta:key.meta ~ctrl:key.ctrl

let edit_key ~route ~conduit ~repeat ?vertical_outcome uuid
    (kev : Edit_model.key_event) (m : Edit_model.t) =
  let key = kev.Edit_model.key in
  let shift = kev.shift and meta = kev.meta and ctrl = kev.ctrl in
  let primary =
    if Ui_services.env_is_mac () then meta && not ctrl else meta || ctrl
  in
  let defer () =
    Edit_input.handle ~route ~conduit m (Edit_input.Key (kev, repeat))
  in
  let cocoa_editing = lazy (apply_cocoa_editing_key ~conduit kev m) in
  if Edit_model.composing m then m
  else if edit_context_menu_key kev then (
    if not repeat then open_edit_context_menu uuid;
    m)
  else if ac_popup_open () && ac_owned_key key then m
  else if visual_line_key kev then
    let direction = if key = "Home" then Edit_model.Home else Edit_model.End in
    Edit_model.move ~keep_end_row:true m direction ~extend:shift
  else if windows_native && ctrl && not (meta || kev.alt)
          && (key = "Home" || key = "End") then
    let direction = if key = "Home" then Edit_model.Doc_start else Edit_model.Doc_end in
    Edit_model.move m direction ~extend:shift
  else if windows_ctrl_horizontal kev then
    let direction =
      if key = "ArrowLeft" then Edit_model.Word_left_in_line
      else Edit_model.Next_word_start
    in
    Edit_model.move m direction ~extend:shift
  else if windows_paragraph_selection kev then
    let dir = if key = "ArrowUp" then Edit_model.Up else Edit_model.Down in
    Edit_input.vertical ~by_paragraph:true ~conduit ~extend:true m dir
  else if key = "Backspace" && meta && not (ctrl || kev.alt)
          && Ui_services.env_is_mac () then
    let intent = if Edit_model.has_selection m then Edit_input.Del_selection
      else Edit_input.Del_line_backward in
    Edit_input.handle ~route ~conduit m (Edit_input.Delete intent)
  else if ctrl && not (meta || kev.alt) && not (Ui_services.env_is_mac ())
          && (key = "Backspace" || key = "Delete") then
    let intent =
      if key = "Backspace" then
        if windows_native && not shift then Edit_input.Del_word_backward_with_line_stops
        else Edit_input.Del_word_backward
      else if windows_native && not shift then Edit_input.Del_to_next_word_start
      else Edit_input.Del_word_forward
    in
    Edit_input.handle ~route ~conduit m (Edit_input.Delete intent)
  else if Lazy.force cocoa_editing <> None then
    Option.get (Lazy.force cocoa_editing)
  else if (match S.editing () with Some e -> e.S.uuid = uuid && S.is_draft e | None -> false) then
    (match key with
     | "Enter" when shift -> Edit_model.insert_text m "\n"
     | "Enter" -> A.submit_draft uuid; m
     | "Escape" -> route.Edit_input.cancel (); m
     | "Backspace" when not (primary || kev.alt) ->
         let paired = delete_pair m in if paired != m then paired else defer ()
     | _ -> match shortcut_key_str key with
       | "b" when primary && not shift -> wrap_model m "**"
       | "i" when primary && not shift -> wrap_model m "*"
       | "s" when primary && shift -> wrap_model m "~~"
       | "h" when primary && shift -> wrap_model m "=="
       | "l" when primary && not shift -> insert_link_model m
       | "v" when primary && shift -> paste_text_at_caret uuid; m
       | "z" | "y" when primary -> m
       | _ -> defer ())
  else
    match key with
    | "Enter" when primary && not shift ->
        (* cljs editor/cycle-todo — mod+enter never splits *)
        Editor_commands.cycle_todo uuid;
        m
    | "Enter" when primary && shift -> m
    | "Enter" when not kev.alt && between_code_fences m ->
        let inserted = Edit_model.insert_text m "\n\n" in
        Edit_model.select inserted ~anchor:(m.caret + 1) ~focus:(m.caret + 1)
    | "Enter" when shift ->
        if Settings_state.doc_mode_newline () then
          Edit_input.handle ~route ~conduit m (Edit_input.Key ({kev with shift = false}, repeat))
        else Edit_model.insert_text m "\n"
    | "Enter" when Settings_state.doc_mode_newline () -> Edit_model.insert_text m "\n"
    | "Enter" ->
        (if Lazy.force perf_keys then
           Printf.eprintf "PERF kdown-split uuid=%s\n%!" uuid);
        defer () (* keymap -> SplitBlock -> route.split_block *)
    | "Backspace" when not (primary || kev.alt) ->
        let paired = delete_pair m in
        if paired != m then paired else defer ()
    | "Tab" | "Escape" | "Backspace" -> defer ()
    | "Delete" when not (shift || meta || ctrl || kev.alt) ->
        let s, e = A.sel_span_of m in
        if s = e && e = String.length m.Edit_model.source then (
          A.merge_next uuid;
          m)
        else defer ()
    | "ArrowUp" | "ArrowDown" ->
        let m', outcome = edit_arrows ~route ~conduit uuid kev m in
        (match vertical_outcome with
         | Some outcome_ref -> outcome_ref := outcome
         | None -> ());
        m'
    | "ArrowLeft" | "ArrowRight"
      when (not shift) && (not meta) && (not ctrl) && (not kev.alt) ->
        let s, e = A.sel_span_of m in
        let len = String.length m.Edit_model.source in
        if kev.key = "ArrowLeft" && s = 0 && e = 0 then (
          A.arrow_edge uuid true;
          m)
        else if kev.key = "ArrowRight" && s = len && e = len then (
          A.arrow_edge uuid false;
          m)
        else defer ()
    | _ -> (
        (* cljs shortcut tables key on the unshifted key plus modifier
           flags — same normalization the DOM path used *)
        match shortcut_key_str key with
        (* Non-mac ctrl edit keys — before the mod cases: mods ⊃ ctrl.
           On macOS the shared Cocoa mapper owns the standard control
           editing chords above. *)
        | "l" when ctrl && not meta && not (Ui_services.env_is_mac ()) -> clear_block m
        | "u" when ctrl && not meta -> kill_line_before m
        | "w" when ctrl && not meta -> kill_word_forward m
        | "b" when ctrl && shift && not (Ui_services.env_is_mac ()) ->
            move_shortcut_word ~backward:true m
        | "f" when ctrl && shift && not (Ui_services.env_is_mac ()) ->
            move_shortcut_word ~backward:false m
        | "n" when ctrl && not meta && not (Ui_services.env_is_mac ()) ->
            ignore (A.arrow_nav uuid false);
            m
        | "p" when ctrl && not meta && not (Ui_services.env_is_mac ()) ->
            ignore (A.arrow_nav uuid true);
            m
        | "z" when primary ->
            (if shift then A.redo () else A.undo ());
            m
        | "y" when primary ->
            A.redo ();
            m
        | "a" when primary && not shift ->
            (* cljs editor/select-parent — only when the whole buffer is
               selected does mod+a leave editing for the block *)
            if whole_selected m then (
              A.exit_edit ~select:true;
              m)
            else defer () (* keymap mod+a -> Select_all *)
        | "b" when primary && not shift -> wrap_model m "**"
        | "i" when primary && not shift -> wrap_model m "*"
        | "s" when primary && shift -> wrap_model m "~~"
        | "h" when primary && shift -> wrap_model m "=="
        | ";" when primary && not shift ->
            A.toggle_children_collapse ();
            m
        | "e" when meta && shift ->
            (* editor/copy-embed *)
            A.copy_embed uuid;
            m
        | "." when primary && zoom_in_binding_live () ->
            (* editor/zoom-in: mod+. and mod+shift+. both zoom — on
               non-mac ctrl is the primary modifier and does not fold
               into meta inside the editing keymap. The case is a
               hardcoded default: it must die when the user customizes
               the binding away, same as the chord layer's
               blocked_default. *)
            A.zoom_to uuid;
            m
        | "a" when meta && shift ->
            A.select_all ();
            m
        | "a" when meta ->
            A.select_parent ();
            m
        | "o" when primary && not shift ->
            follow_link m;
            m
        | "l" when meta && not shift ->
            insert_link_model m
        | "c" when primary && shift ->
            A.copy_selection_text ~plain:true ();
            m
        | "v" when primary && shift ->
            (* cljs editor/paste-text-in-one-block-at-point *)
            paste_text_at_caret uuid;
            m
        | _ -> defer ())

(* -- global shortcut chords (cljs modules/shortcut/config.cljs) --

   The cljs KeyboardShortcutHandler tracks stroke sequences ("g j",
   "mod+c mod+c", ...) over document keydowns; a complete sequence runs
   the bound command id. Commands fall into cljs categories:

   - editor-global / global-prevent-default: fire in editing AND
     non-editing contexts (search, undo, ...)
   - global-non-editing-only: fire only when the target is not an
     editable element (the g/t/p/c letter chords live here)

   Binding strings come from the same table the cmdk embeds
   (Commands_data.table), so every cljs binding resolves to the same
   command id and dispatches through Cmdk_state.dispatch_id. *)

(* The recorder stores Command as meta. Resolve aliases just as Keymap
   does, then use the same modifier names as stroke_of and plugin bindings. *)
let binding_strokes binding =
  Keymap_data.strokes ~mac:(Ui_services.env_is_mac ()) binding
  |> List.map (fun stroke ->
       match List.rev (String.split_on_char '+' stroke) with
       | key :: ms -> Shortcut_key.canonical_stroke ms key
       | [] -> stroke)

(* (binding stroke sequence, command id) — one row per binding.
   Uses dispatch_items so handler-only shortcuts (master registers them
   outside Keymap categories) still participate in chord matching. *)
let chord_table () =
    Keymap_data.dispatch_items () |> Keymap_data.unique_rows
    |> List.concat_map
       (fun (row : Keymap_data.row) ->
          let cid = Keymap_data.command_id row.title in
          match Keymap_data.handler row, Keymap_data.effective_shortcut cid with
          | ("auto-complete" | "pdf" | "system-global"), _ -> []
          | _, Commands_data.Binds bs ->
              List.map (fun b -> binding_strokes b, cid) bs
          | _ -> [])

let cached_chords = ref (-1, [])

let current_chords () =
  let revision, table = !cached_chords in
  if revision = Keymap_data.revision () then (table, false)
  else begin
    let table = chord_table () in
    cached_chords := (Keymap_data.revision (), table);
    (table, true)
  end

let chord_seq : string list ref = ref []
let chord_ms : float ref = ref 0.
let cancel_pending_chord () = chord_seq := []

(* Closure KeyboardShortcutHandler SEQUENCE_TIMEOUT *)
let chord_window_ms = 1000.

let rec is_prefix xs ys =
  match xs, ys with
  | [], _ -> true
  | x :: xt, y :: yt -> x = y && is_prefix xt yt
  | _ -> false

let modified_tab_chord ~shift =
  let mods = if shift then ["ctrl"; "shift"] else ["ctrl"] in
  let stroke = Shortcut_key.canonical_stroke mods "tab" in
  let table, changed = current_chords () in
  if changed then cancel_pending_chord ();
  let pending = !chord_seq <> [] && Ui_services.time_now () -. !chord_ms <= chord_window_ms in
  let candidate = !chord_seq @ [stroke] in
  List.exists (fun (sequence, _) ->
      is_prefix [stroke] sequence || (pending && is_prefix candidate sequence)) table

let binding_has_stroke stroke binding =
  List.mem stroke (binding_strokes binding)

let binding_known stroke =
  let table, _ = current_chords () in
  List.exists
    (fun (sequence, _) -> List.exists (( = ) stroke) sequence)
    table

let default_binding_known stroke =
  let shortcuts =
    if Ui_services.env_is_mac () then Keymap_data.default_shortcuts
    else Keymap_data.non_mac_default_shortcuts
  in
  Keymap_data.Command_map.fold
    (fun _ binding found ->
       found
       ||
       match binding with
       | Keymap_data.Binds bindings ->
           List.exists (binding_has_stroke stroke) bindings
       | Keymap_data.Unbound | Keymap_data.Disabled -> false)
    shortcuts false

(* cljs shortcut/core code->key-name-map — KeyboardEvent.code fallback
   when a modifier is held (Closure/macOS Option corruption, Ctrl+[ →
   Escape on some hosts). *)
let code_key_name code =
  match code with
  | "BracketLeft" -> Some "open-square-bracket"
  | "BracketRight" -> Some "close-square-bracket"
  | "Space" -> Some "space"
  | "Enter" -> Some "enter"
  | "Tab" -> Some "tab"
  | "Backspace" -> Some "backspace"
  | "Delete" -> Some "delete"
  | "Escape" -> Some "escape"
  | "ArrowUp" -> Some "up"
  | "ArrowDown" -> Some "down"
  | "ArrowLeft" -> Some "left"
  | "ArrowRight" -> Some "right"
  | "Semicolon" -> Some ";"
  | "Equal" -> Some "="
  | "Minus" -> Some "-"
  | "Quote" -> Some "'"
  | "Backquote" -> Some "`"
  | "Backslash" -> Some "\\"
  | "Comma" -> Some ","
  | "Period" -> Some "."
  | "Slash" -> Some "/"
  | c when String.length c = 4 && String.starts_with ~prefix:"Key" c ->
      Some (String.lowercase_ascii (String.sub c 3 1))
  | c when String.length c = 6 && String.starts_with ~prefix:"Digit" c ->
      Some (String.sub c 5 1)
  | _ -> None

(* a keydown's canonical stroke token, matching the binding-table format
   ("mod+k", "shift+/", "g", "ctrl+space", ...) *)
let stroke_of ev =
  match ev_key ev with
  | "Control" | "Meta" | "Alt" | "Shift" | "CapsLock" | "Dead" -> None
  | _ ->
      let raw_key = String.lowercase_ascii (ev_key ev) in
      let ascii_alnum c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') in
      let layout_key = String.length raw_key = 1 && ascii_alnum raw_key.[0] in
      let ascii_symbol =
        String.length raw_key = 1
        && (let c = raw_key.[0] in c >= ' ' && c <= '~' && not (ascii_alnum c))
      in
      let shifted_digit_symbol =
        match raw_key with
        | "!" | "@" | "#" | "$" | "%" | "^" | "&" | "*" | "(" | ")" -> true
        | _ -> false
      in
      let mods_held = ev.Ui_services.ctrl || ev.Ui_services.meta
        || ev.Ui_services.alt || shift_held ev in
      let physical_key =
        if mods_held && not layout_key then
          Option.bind (ev.Ui_services.detail "code") code_key_name
        else None in
      let from_key =
        match shortcut_key ev with
        | "arrowup" -> "up"
        | "arrowdown" -> "down"
        | "arrowleft" -> "left"
        | "arrowright" -> "right"
        | " " -> "space"
        | "[" -> "open-square-bracket"
        | "]" -> "close-square-bracket"
        | k -> k
      in
      let key =
        (* terminal legacy: Ctrl/Meta+[ arrives as Escape with no code on
           some hosts — only remap when the mod key that owns go/backward
           is held. A real Escape key keeps its physical Escape code. *)
        let missing_code =
          match ev.Ui_services.detail "code" with
          | None | Some "" -> true
          | Some _ -> false
        in
        if (from_key = "escape" || from_key = "esc")
           && missing_code
           && (ev.Ui_services.ctrl || ev.Ui_services.meta)
           && not ev.Ui_services.alt && not (shift_held ev)
        then "open-square-bracket"
        else from_key
      in
      let ms =
        (if shift_held ev then [ "shift" ] else [])
        @ (if ev.Ui_services.alt then [ "alt" ] else [])
        @ (if ev.Ui_services.ctrl then [ "ctrl" ] else [])
        @ (if ev.Ui_services.meta then [ "meta" ] else [])
      in
      let stroke_for = Shortcut_key.canonical_stroke ms in
      let semantic = stroke_for key in
      match physical_key with
      | None -> Some semantic
      | Some physical when physical = key -> Some semantic
      | Some physical ->
          let physical_stroke = stroke_for physical in
          let physical_alnum =
            String.length physical = 1 && ascii_alnum physical.[0]
          in
          let direct_layout_recovery =
            physical_alnum && ((not ascii_symbol) || shifted_digit_symbol)
          in
          (* Letters and shifted number-row symbols use layout-independent
             recovery. Punctuation is character-first when that character
             has a binding; otherwise the physical key can expose an
             otherwise unreachable binding (for example Russian Ctrl+[). *)
          if direct_layout_recovery then Some physical_stroke
          else if binding_known semantic || default_binding_known semantic
          then Some semantic
          else if binding_known physical_stroke then Some physical_stroke
          else Some semantic

let title_tab_traversal ev =
  ev_key ev = "Tab" && not (mods ev || ev.Ui_services.alt)
  && S.selection_scope () = "main"
  && (let selected = S.selected () in
      match S.String_set.choose_opt selected with
      | Some uuid ->
          S.String_set.equal selected (S.String_set.singleton uuid)
          && A.anchor_is_page_title uuid
      | None -> false)

(* gate per cljs category: editor/* ids are owned by the per-mode key
   paths (on_editor_key / on_normal_key) — the chord layer only needs
   them when a sequence crosses into chords those paths can't see;
   while editing, non-editor commands still fire (global-prevent-default)
   except the non-editing-only set *)
let chord_may_run ~target ~control ~title_tab editing cid =
  if (cid = "go/backward" || cid = "go/forward")
     && closest ".CodeMirror, .code-editor" target <> None
  then false
  else if editing && (cid = "editor/copy" || cid = "editor/cut") then false
  else if cid = "editor/indent" || cid = "editor/outdent" then
    not control && (S.editing () <> None || !S.pending_focus <> None
                    || (S.selection_active () && not title_tab))
  else if control && cid = "editor/select-all-blocks" then false
  else if cid = "editor/select-parent" then
    not control
    && (match S.editing () with
    | Some e ->
        not (S.is_draft e)
        && not (is_editable_target target && closest ".editor-wrapper" target = None)
    | None -> not editing)
  else if cid = "editor/add-comment" then
    (* cljs registers add-comment under both block-editing-only and
       global-non-editing-only (selection). Keymap lists the latter;
       allow the editing path here so ctrl+space works while editing. *)
    not control
    && (Option.is_some (S.editing ())
        || not (S.String_set.is_empty (S.selected ()))
        || editing)
  else
  match Keymap_data.command_handler cid with
  | Some "block-editing-only" -> not control && Option.is_some (S.editing ())
  | Some "global-non-editing-only" -> not editing
  | Some "editor-global" ->
      (not control || not (String.starts_with ~prefix:"editor/" cid))
      && (not editing || Option.is_some (S.editing ()))
  | Some handler -> Keymap_data.global_handler handler
  | None -> false

let palette_open () =
  match !Cmdk_state.latest_st with
  | Some st -> (Cmdk_state.get st).Cmdk_state.open_
  | None -> false

let navigated_page_menu = ref None

let page_menu_navigated () =
  match !navigated_page_menu, (Runtime.model ()).Model.page_menu with
  | Some previous, Some current -> previous == current
  | _ -> false

let page_menu_items selector =
  Ui_services.dom_query_all selector
  |> List.filter (fun item -> item.Ui_services.closest "[inert], :disabled" = None)

let page_menu_key ev =
  match (Runtime.model ()).Model.page_menu, ev_key ev with
  | Some (_, _, _, app, _), ("ArrowDown" | "ArrowUp" | "Home" | "End" as key)
    when not (ev.Ui_services.default_prevented || ev.Ui_services.composing
              || ev.Ui_services.meta || ev.Ui_services.ctrl || ev.Ui_services.alt) ->
      let selector = if app then ".ls-dots-menu" else ".ls-context-menu-content" in
      let items = page_menu_items
        (selector ^ " [role='menuitem']:not([aria-disabled='true'])") in
      let count = List.length items in
      if count = 0 then false else begin
        let active = Ui_services.dom_active_element () in
        let index_of active = List.mapi (fun index item -> index, item) items
          |> List.find_opt (fun (_, item) ->
            Option.fold ~none:false ~some:item.Ui_services.contains active)
          |> Option.map fst in
        let current = match index_of active with
          | Some index -> index
          | None when app ->
              (match List.rev (page_menu_items
                (selector ^ " [role='menuitem']:not([aria-disabled='true']):not([data-menu-tail])")) with
               | last :: _ -> Option.value (index_of (Some last)) ~default:(-1)
               | [] -> -1)
          | None -> -1 in
        let index = match key with
          | "Home" -> 0 | "End" -> count - 1
          | "ArrowDown" -> (current + 1) mod count
          | _ -> if current < 0 then count - 1 else (current + count - 1) mod count in
        (List.nth items index).Ui_services.focus ();
        navigated_page_menu := (Runtime.model ()).Model.page_menu;
        ev.Ui_services.prevent_default ();
        ev.Ui_services.stop_immediate ();
        true
      end
  | _ -> false

let typing_text ev =
  Shortcut_key.text_event ev
  && (is_editable_target ev.Ui_services.target
      || closest ".ed-input, .CodeMirror, .code-editor, .cp__cmdk-search-input" ev.target <> None
      || (Option.is_some (S.editing ()) && not (palette_open ())))

(* Cocoa editing owns unmodified Control chords inside editable text.
   Keep the document-level shortcut table from consuming them before the
   input/editor handler sees the key. *)
let cocoa_editing_key ev =
  Ui_services.env_is_mac ()
  && (match Lui_text_editing.cocoa_command ~shift:ev.Ui_services.shift
        ~key:(Shortcut_key.normalize (Option.value ev.Ui_services.key ~default:""))
        ~ctrl:ev.Ui_services.ctrl ~alt:ev.Ui_services.alt ~meta:ev.Ui_services.meta with
      | Some _ -> true
      | None -> false)

(* Overlay listeners and the active pane get navigation first. Do not
   interpret the same key again against the last document selection. *)
let local_navigation ev =
  match ev_key ev with
  | "ArrowLeft" | "ArrowRight" | "ArrowUp" | "ArrowDown"
  | "Home" | "End" | "PageUp" | "PageDown" ->
      Popups_state.any_open ()
      || closest "[role='dialog'], [role='menu'], dialog, popover, context-menu" ev.target <> None
      || (not (mods ev || ev.alt) && S.editing () = None &&
          Option.exists (fun scope -> Option.is_none (S.outliner_blocks_in_scope scope))
            (!S.focused_pane_scope ()))
  | _ -> false

let on_global_key ev =
  if page_menu_key ev then ()
  else if Option.exists (fun r -> r.S.code_input <> None) !S.pending_focus
          && not (is_editable_target ev.target) then cancel_pending_chord ()
  else if !Runtime.editor_popup_open && (ev_key ev = "Enter" || ev_key ev = "Escape") then
    cancel_pending_chord ()
  else if ev.Ui_services.default_prevented || input_composing ev || local_navigation ev
     || closest ".pswp" ev.Ui_services.target <> None
     || control_owned_key ev || table_navigation_key ev || property_navigation_key ev
     || typing_text ev
  then cancel_pending_chord ()
  else if cocoa_editing_key ev
     && (is_editable_target ev.Ui_services.target
         || closest ".ed-input, .CodeMirror, .code-editor, .cp__cmdk-search-input" ev.target <> None
         || S.editing () <> None)
  then cancel_pending_chord ()
  else
    match stroke_of ev with
    | None -> ()
    | Some stroke ->
        begin
          let tbl, changed = current_chords () in
          if changed then chord_seq := [];
          let now = Ui_services.time_now () in
          let seq =
            if now -. !chord_ms > chord_window_ms then [] else !chord_seq
          in
          let single = [ stroke ] in
          let cand = seq @ single in
          let editing =
            is_editable_target (ev.Ui_services.target)
            || S.editing () <> None
          in
          let control = control_target ev in
          let title_tab = title_tab_traversal ev in
          let tbl = List.filter (fun (binding, cid) ->
            (is_prefix cand binding || is_prefix single binding)
            && chord_may_run ~target:ev.Ui_services.target ~control
                 ~title_tab:(title_tab && binding = single) editing cid) tbl in
          let autocomplete = ac_popup_open () and palette = palette_open () in
          let tbl = if autocomplete || palette then
              List.filter (function
                | _, ("tabs/close" | "window/close") -> true
                | _, ("go/search" | "command-palette/toggle") -> palette && not autocomplete
                | _ -> false) tbl
            else tbl in
          let dispatch cid =
            if (cid = "editor/up" || cid = "editor/down")
               && S.ready () && not editing && not (S.selection_active ()) then
              Option.iter (fun el ->
                let scope = A.scope_of_el el in
                Option.iter (A.select_footer ~scope) (el.Ui_services.attr "data-parentblockid"))
                (closest ".block-add-button" ev.target);
            let yield_to_editor =
              match cid, S.editing () with
              | "editor/select-parent", Some e -> not (whole_selected e.S.model)
              | _ -> false
            in
            if not yield_to_editor then begin
              ev.Ui_services.prevent_default ();
              ev.Ui_services.stop_immediate ();
              if ev.Ui_services.repeat && (cid = "tabs/close" || cid = "window/close") then ()
              else if cid = "go/search" && palette_open () then
                ()
              else if cid = "editor/select-parent" then
                (match S.editing () with
                 | Some _ -> A.exit_edit ~select:true
                 | None -> A.select_parent ())
              else if cid = "editor/add-comment" then
                (* cljs comments-handler/add-comment-to-current-context! *)
                Comments.add_comment ()
              else if (cid = "editor/indent" || cid = "editor/outdent")
                      && A.split_input_pending ()
              then
                A.enqueue_after_structure (fun () ->
                  Cmdk_state.dispatch_id cid)
              else if not
                (cid = "ui/toggle-settings" && stroke = "mod+,"
                 && Settings_state.consume_menu_open_shortcut ())
              then Cmdk_state.dispatch_id cid
            end
          in
          match List.find_opt (fun (s, _) -> s = cand) tbl with
          | Some (_, cid) ->
              dispatch cid;
              (* a stroke that is also a chord prefix keeps tracking —
                 cljs "mod+c" fires copy AND stays armed for
                 "mod+c mod+c" / "mod+c mod+s" *)
              if List.exists (fun (s, _) -> is_prefix cand s && s <> cand) tbl
              then begin
                chord_seq := cand;
                chord_ms := now
              end
              else chord_seq := []
          | None ->
              if
                List.exists
                  (fun (s, _) -> is_prefix cand s && s <> cand)
                  tbl
              then begin
                chord_seq := cand;
                chord_ms := now
              end
              else begin
                chord_seq := [];
                (* the dead sequence's last stroke may itself complete or
                   start a binding ("t" then "x" — "x" alone could bind) *)
                match List.find_opt (fun (s, _) -> s = single) tbl with
                | Some (_, cid) -> dispatch cid
                | None ->
                    if
                      List.exists
                        (fun (s, _) -> List.hd s = stroke && List.length s > 1)
                        tbl
                    then begin
                      chord_seq := single;
                      chord_ms := now
                    end
                    else if
                      (* mod+shift+arrow is text selection while editing —
                         the editor owns it no matter what a plugin bound *)
                      not (editing
                           && List.mem "shift"
                                (String.split_on_char '+' stroke)
                           && (String.ends_with ~suffix:"+left" stroke
                               || String.ends_with ~suffix:"+right" stroke
                               || String.ends_with ~suffix:"+up" stroke
                               || String.ends_with ~suffix:"+down" stroke))
                      && not (autocomplete || palette)
                      && Plugin_host.fire_shortcut_chord stroke then begin
                      (* a plugin shortcut claimed the dead stroke —
                         host bindings always win because this only runs
                         when nothing in the host table matched or armed *)
                      ev.Ui_services.prevent_default ();
                      ev.Ui_services.stop_immediate ()
                    end
              end
        end

(* -- normal-mode keys (block selection) -- *)

let blocked_default ~control ev =
  if not (Keymap_data.has_custom_shortcuts ()) || control || input_composing ev
     || ac_popup_open () || typing_text ev then false
  else match stroke_of ev with
  | None -> false
  | Some stroke ->
      let editing = is_editable_target ev.Ui_services.target || Option.is_some (S.editing ()) in
      let title_tab = title_tab_traversal ev in
      Keymap_data.current_items () |> Keymap_data.unique_rows
      |> List.exists (fun row ->
          let cid = Keymap_data.command_id row.Keymap_data.title in
          let contains = function
            | Commands_data.Binds bindings ->
                List.exists (fun binding ->
                    binding_strokes binding = [stroke]) bindings
            | _ -> false
          in
          Keymap_data.custom row && contains (Keymap_data.default_shortcut cid)
          && not (contains (Keymap_data.effective_shortcut cid))
          && chord_may_run ~target:ev.Ui_services.target ~control ~title_tab editing cid)

let quick_add_shortcut ~key ~meta ~ctrl ~shift ~alt =
  let matches id = Keymap_data.matches_key id ~key ~meta ~ctrl ~shift ~alt in
  matches "editor/quick-add" ||
  (Keymap_data.quick_capture_enabled () && matches Keymap_data.quick_capture_id &&
   Dialogs_state.ready () && Dialogs_state.is_top "quick-add")

let open_selection_context_menu () =
  Option.iter (fun popup ->
    let selection = S.selection_state () in
    let scope = selection.S.selection_scope in
    let uuids = A.selected_uuids () in
    let current () =
      let live = S.selection_state () in
      live.selected == selection.selected && live.selected_hosts == selection.selected_hosts
      && live.selection_scope = scope && live.editing = None
    in
    let element uuid =
      let host, owner = S.selected_owner_in_scope ~scope uuid in
      menu_row ~scope:owner ~host uuid
    in
    with_menu_anchor popup ~current ~element uuids (fun block_id ->
      Popups_state.open_cm ~keyboard:true popup ~scope ~block_id ~multi:(List.length uuids >= 2)))
    !Popups_state.active

let on_normal_key ev =
  let key = ev_key ev in
  let shift = shift_held ev
  and alt = ev.Ui_services.alt
  and meta = ev.Ui_services.meta in
  let selected () = S.selection_active () in
  let move = move_block_chord ~key ~shift ~alt ~meta ~ctrl:ev.Ui_services.ctrl in
  match key with
  | _ when not (S.String_set.is_empty (S.selected ()))
           && (Shortcut_key.context_menu ~key ~alt ~shift ~meta ~ctrl:ev.Ui_services.ctrl
               || (key = "m" && not (mods ev || alt || shift))) ->
      ev.Ui_services.prevent_default ();
      ev.Ui_services.stop_immediate ();
      if not ev.Ui_services.repeat then open_selection_context_menu ()
  | "Backspace" | "Delete" when selected () ->
      ev.Ui_services.prevent_default ();
      A.delete_selection ()
  | " " when ev.Ui_services.ctrl && selected () ->
      (* cljs ctrl+space = add-comment on the selection — also covered by
         the chord table; keep the selection-mode path explicit *)
      ev.Ui_services.prevent_default ();
      Comments.add_comment ()
  | "ArrowUp" when alt && not shift ->
      (* editor/select-block-up *)
      ev.Ui_services.prevent_default ();
      A.extend_selection true
  | "ArrowDown" when alt && not shift ->
      (* editor/select-block-down *)
      ev.Ui_services.prevent_default ();
      A.extend_selection false
  | "ArrowUp" when move ->
      ev.Ui_services.prevent_default ();
      A.move_blocks_up_down true
  | "ArrowDown" when move ->
      ev.Ui_services.prevent_default ();
      A.move_blocks_up_down false
  | "ArrowUp" when mods ev && not shift ->
      (* cljs mod+up collapses one level / the selection *)
      ev.Ui_services.prevent_default ();
      A.collapse_expand ~collapse:true ()
  | "ArrowDown" when mods ev && not shift ->
      (* cljs mod+down expands one level / the selection *)
      ev.Ui_services.prevent_default ();
      A.collapse_expand ~collapse:false ()
  | "ArrowUp" when shift ->
      ev.Ui_services.prevent_default ();
      A.extend_selection true
  | "ArrowDown" when shift ->
      ev.Ui_services.prevent_default ();
      A.extend_selection false
  | "ArrowUp" when selected () ->
      ev.Ui_services.prevent_default ();
      A.move_selection_focus true
  | "ArrowDown" when selected () ->
      ev.Ui_services.prevent_default ();
      A.move_selection_focus false
  | "Tab" when title_tab_traversal ev ->
      (* Let Tab leave the title so the next key belongs to the newly
         focused control. Return can still reopen a selected title. *)
      A.clear_selection ()
  | "Tab" when selected () && not (mods ev || alt) ->
      ev.Ui_services.prevent_default ();
      A.indent_or_outdent ~indent:(not shift)
  | "Enter" when mods ev ->
      ev.Ui_services.prevent_default ();
      Editor_cmds.cycle_todos (A.selected_uuids ())
  | "Enter" when not shift -> (
      match closest ".block-add-button" (ev.Ui_services.target) with
      | Some _ -> ()
      | None -> (
          if selected () then (
              ev.Ui_services.prevent_default ();
              A.open_selected_block ~at_end:true ())))
  | "Escape" when not (mods ev) && not alt && not shift ->
      (* One Escape clears the selection together with its action bar.
         Modified Escape is a distinct chord (or a corrupted host report
         for one), not the unmodified binding. *)
      A.clear_selection ()
  | "?" | "/" when shift ->
      (* cljs shift+/ (:ui/toggle-help, global-non-editing-only) toggles
         the help menu popup. Native hosts keep `key` unshifted and
         expose `?` as keyChar. Respect removal of the default binding. *)
      let default_enabled =
        match Keymap_data.effective_shortcut "ui/toggle-help" with
        | Commands_data.Binds bindings ->
            List.exists
              (fun binding ->
                binding_strokes binding = [ "shift+/" ])
              bindings
        | _ -> false
      in
      if default_enabled then begin
        ev.Ui_services.prevent_default ();
        Handbook.open_help ()
      end
  | _ -> (
      match shortcut_key ev with
      | "a" when mods ev && shift ->
          (* cljs mod+shift+a = select-all-blocks *)
          ev.Ui_services.prevent_default ();
          A.select_all ()
      | "a" when mods ev ->
          (* cljs mod+a = select-parent *)
          ev.Ui_services.prevent_default ();
          A.select_parent ()
      | ";" when mods ev && not shift ->
          ev.Ui_services.prevent_default ();
          A.toggle_children_collapse ()
      | "z" when mods ev ->
          ev.Ui_services.prevent_default ();
          if shift then A.redo () else A.undo ()
      | "y" when mods ev ->
          ev.Ui_services.prevent_default ();
          A.redo ()
      | "c" when ev.Ui_services.meta ->
          (* editor/copy and copy-text share the text-copy path *)
          ev.Ui_services.prevent_default ();
          run_cid "editor/copy"
      | "x" when ev.Ui_services.meta && not shift ->
          ev.Ui_services.prevent_default ();
          run_cid "editor/cut"
      | _ when quick_add_shortcut ~key:(shortcut_key ev) ~meta
                 ~ctrl:ev.Ui_services.ctrl ~shift ~alt ->
          ev.Ui_services.prevent_default ();
          A.quick_add ()
      | _ -> ())

(* a key whose target is this block's conduit input — the sink's own
   listener emits the Edit_input event on the same keydown, so the
   document-level dispatch must leave it alone *)
let targets_block_editor uuid target =
  match target with
  | Some el -> (
      match closest ".ed-input" (Some el) with
      | Some inp -> inp.Ui_services.attr "data-block-id" = Some uuid
      | None -> false)
  | None -> false

(* the conduit input of a different block — a stale sink from the
   previous editing surface can still be mounted while its replacement
   is being built; keystrokes into it would write the wrong block *)
let is_other_block_editor uuid target =
  match target with
  | Some el -> (
      match closest ".ed-input" (Some el) with
      | Some inp -> (
          match inp.Ui_services.attr "data-block-id" with
          | Some u -> u <> uuid
          | None -> false)
      | None -> false)
  | _ -> false

(* Recognize typed prefixes before autopairing. The first dollar already
   inserted its closer, so the second keystroke consumes the empty pair. *)
let block_prefix uuid (model : Edit_model.t) inserted =
  let lo, hi = A.sel_span_of model in
  let number = "1. " in
  let size = String.length number in
  let display kind stop =
    match S.find uuid with
    | Some { Model.block_display_type = None; _ } ->
        Some (stop, "", kind)
    | _ -> None in
  if Edit_model.composing model then None
  else match inserted with
    | ">" | "> " when lo = 0 && hi = 0 -> display `Quote 0
    | " " when lo = 1 && hi = 1 && model.source.[0] = '>' -> display `Quote 1
    | "$$" when lo = 0 && hi = 0 -> display `Math 0
    | "$" when lo = 1 && hi = 1 && model.pending_closer = `Leading_dollar ->
        display `Math 2
    | _ when lo < size && String.length inserted >= size - lo
             && not (String.starts_with ~prefix:number model.source)
             && String.sub model.source 0 lo ^ String.sub inserted 0 (size - lo) = number ->
        (match S.find uuid with
         | Some block when not (A.ordered_block block || Outliner_ops.is_source_block block) ->
             let consumed = size - lo in
             Some (hi, String.sub inserted consumed (String.length inserted - consumed), `Number)
         | _ -> None)
    | _ -> None

(* Keep editing the mounted buffer during an optimistic splice. Only
   structural operations that join the same commit queue can bypass its
   ordered replay path. *)
let local_input_during_split uuid ev =
  match S.editing () with
  | Some e when e.S.uuid = uuid ->
      let m = e.S.model in
      let lo, hi = A.sel_span_of m in
      let len = String.length m.Edit_model.source in
      (match ev with
       | Edit_input.Insert _ | Edit_input.Delete _ | Edit_input.Composition _
       | Edit_input.Pointer _ | Edit_input.Dblclick _ -> true
       | Edit_input.Key (k, _) ->
           (match k.Edit_model.key with
            | "Enter" ->
                not (k.meta || k.ctrl) && not (ac_popup_open ())
                && (k.shift <> Settings_state.doc_mode_newline ()
                    || A.can_split_optimistically uuid)
            | "Home" | "End" -> true
            | "Backspace" -> lo > 0 || hi > lo
                || (not (k.meta || k.ctrl || k.alt || k.shift) && A.can_backspace_optimistically uuid)
            | "Delete" -> hi < len || hi > lo
            | "ArrowLeft" -> lo > 0 || hi > lo || k.shift || k.meta || k.ctrl || k.alt
            | "ArrowRight" -> hi < len || hi > lo || k.shift || k.meta || k.ctrl || k.alt
            | "a" when k.meta || k.ctrl -> not (whole_selected m)
            | "b" | "i" when (k.meta || k.ctrl) && not k.shift -> true
            | key -> String.length key = 1 && not (k.meta || k.ctrl || k.alt))
       | Edit_input.Focus | Edit_input.Blur | Edit_input.Menu _ -> false)
  | _ -> false

let ignore_pending_insert_key uuid = function
  | Edit_input.Key ({Edit_model.key = "Backspace"; meta = false; ctrl = false; alt = false; _}, _)
    when A.split_input_pending () ->
      (match S.editing () with
       | Some editing ->
           let lo, hi = A.sel_span_of editing.S.model in
           editing.S.uuid <> uuid && editing.S.buffer = editing.S.base && lo = 0 && hi = 0
       | None -> false)
  | _ -> false

(* Native conduits answer geometry requests asynchronously. Keep later
   input in physical order while a caret move waits for measurement,
   so a following character is inserted at the new caret. *)
type vertical_phase =
  | Vmeasuring
  | Vnoop
  | Vnavigate of string
  | Vtitle of string
  | Vdraining

type vertical_retry =
  { vr_uuid : string
  ; vr_scope : string
  ; vr_epoch : int ref
  ; vr_event : Edit_input.event
  ; vr_caret : int
  ; vr_queue : Edit_input.event Queue.t
  ; mutable vr_active : bool
  ; mutable vr_phase : vertical_phase
  ; mutable vr_text_expected : int
  ; mutable vr_title_target : string option
  }

let pending_vertical : vertical_retry option ref = ref None

let quick_add_key_event (key : Edit_model.key_event) =
  not key.synthetic
  && not (Shortcut_key.is_text ~key:key.key ~meta:key.meta ~ctrl:key.ctrl ~alt:key.alt)
  && quick_add_shortcut ~key:(shortcut_key_str key.key) ~meta:key.meta
    ~ctrl:key.ctrl ~shift:key.shift ~alt:key.alt

let same_vertical_session p e =
  e.S.uuid = p.vr_uuid && e.S.scope = p.vr_scope && e.S.epoch == p.vr_epoch

let vertical_ordered_input = function
  | Edit_input.Key _ | Edit_input.Insert _ | Edit_input.Delete _
  | Edit_input.Composition _ -> true
  | Edit_input.Focus | Edit_input.Blur | Edit_input.Pointer _
  | Edit_input.Dblclick _ | Edit_input.Menu _ -> false

let vertical_ignorable_key = function
  | Edit_input.Key
      ({ Edit_model.key; meta = false; ctrl = false; alt = false; _ }, _)
    when String.length key = 1 ->
      (* Native printable keydown is only the keyboard half of text input;
         the following insert event carries the actual character. Replaying
         both through the transaction would double the ordering work and can
         interleave the text half of the next physical key. *)
      true
  | _ -> false

let queue_vertical_input p ev =
  if vertical_ignorable_key ev then begin
    p.vr_text_expected <- p.vr_text_expected + 1;
    true
  end
  else if vertical_ordered_input ev then begin
    (match ev with
     | Edit_input.Insert _ when p.vr_text_expected > 0 ->
         p.vr_text_expected <- p.vr_text_expected - 1
     | _ -> ());
    Queue.add ev p.vr_queue;
    true
  end
  else false

let intercept_vertical_standalone_input target ev =
  match !pending_vertical with
  | Some p when p.vr_active && p.vr_title_target = Some target ->
      queue_vertical_input p ev
  | _ -> false

let () =
  Edit_view.intercept_standalone_input := intercept_vertical_standalone_input

(* Non-mac text controls use horizontal Ctrl arrows for word movement.
   Ctrl+Shift vertical arrows extend text selection, with a separate
   paragraph selection path in Windows native blocks. *)
let normalize_nonmac_key (key : Edit_model.key_event) =
  match key.Edit_model.key with
  | "ArrowLeft" | "ArrowRight"
    when key.ctrl && not (key.meta || key.alt || windows_ctrl_horizontal key) ->
      { key with ctrl = false; alt = true }
  | "ArrowUp" | "ArrowDown"
    when key.shift && key.ctrl && not (key.meta || key.alt || windows_paragraph_selection key) ->
      { key with ctrl = false }
  | _ -> key

let rec finish_vertical p =
  if p.vr_active then begin
    p.vr_active <- false;
    (match !pending_vertical with
     | Some current when current == p -> pending_vertical := None
     | _ -> ());
    let queued = Queue.fold (fun acc ev -> ev :: acc) [] p.vr_queue |> List.rev in
    Queue.clear p.vr_queue;
    let title_input =
      match p.vr_title_target with
      | Some target -> Edit_view.standalone_input target
      | None -> None
    in
    match title_input with
    | Some input -> List.iter input queued
    | None -> (
        match S.editing () with
        | Some _ ->
            List.iter
              (fun ev -> apply_input ?frame:!S.active_frame p.vr_uuid ev)
              queued
        | None ->
            if queued <> [] then
              Ui_services.log_error "queued editor input cancelled after its editing context ended")
  end

and vertical_target_ready target =
  (* Once the target editing session exists, the normal focus/structure
     queues already preserve input order. Waiting for them here would
     serialize one vertical transaction behind the next key for the
     whole structural commit without adding ordering safety. *)
  match S.editing () with
  | Some e -> e.S.uuid = target
  | None -> false

and vertical_title_ready target =
  match Edit_view.standalone_input target with
  | Some _ -> Editor_sink.is_focused target
  | None -> false

and vertical_ready_now p =
  match p.vr_phase with
  | Vnoop -> true
  | Vdraining -> p.vr_text_expected = 0
  | Vnavigate target -> (
      match S.editing () with
      | Some e2 -> e2.S.uuid = target && vertical_target_ready target
      | None -> false)
  | Vtitle target -> vertical_title_ready target
  | Vmeasuring -> false

and complete_vertical p =
  if p.vr_text_expected > 0 then begin
    p.vr_phase <- Vdraining;
    retry_vertical p 4
  end else finish_vertical p

and retry_vertical p attempts =
  if p.vr_active then
    if attempts <= 0 then finish_vertical p
    else
      ignore
        (Ui_services.timers_timeout
           (fun () ->
             if p.vr_active then
               match p.vr_phase with
               | Vdraining ->
                   if p.vr_text_expected = 0 then finish_vertical p
                   else retry_vertical p (attempts - 1)
               | Vnoop -> complete_vertical p
               | Vnavigate target -> (
                   match S.editing () with
                   | Some e2 when e2.S.uuid = target && vertical_target_ready target ->
                       complete_vertical p
                   | _ -> retry_vertical p (attempts - 1))
               | Vtitle target ->
                   if vertical_title_ready target then complete_vertical p
                   else retry_vertical p (attempts - 1)
               | Vmeasuring -> (
                   match S.editing () with
                   | Some e2 when same_vertical_session p e2 ->
                       apply_input ?frame:!S.active_frame ~vertical_retry:true
                         p.vr_uuid p.vr_event;
                       (match p.vr_phase with
                        | Vnoop -> complete_vertical p
                        | Vnavigate _ | Vtitle _ -> retry_vertical p 120
                        | Vdraining -> retry_vertical p (attempts - 1)
                        | Vmeasuring -> (
                            match S.editing () with
                            | Some after when same_vertical_session p after
                                 && after.S.model.Edit_model.caret <> p.vr_caret ->
                                complete_vertical p
                            | Some _ ->
                                retry_vertical p (attempts - 1)
                            | None -> finish_vertical p))
                   | _ -> finish_vertical p))
           16)

and start_vertical_phase uuid scope epoch ev caret phase =
  let p =
    { vr_uuid = uuid; vr_scope = scope; vr_epoch = epoch; vr_event = ev
    ; vr_caret = caret; vr_queue = Queue.create (); vr_active = true
    ; vr_phase = phase; vr_text_expected = 0
    ; vr_title_target = (match phase with Vtitle target -> Some target | _ -> None) }
  in
  pending_vertical := Some p;
  retry_vertical p (match phase with Vnavigate _ | Vtitle _ -> 120 | _ -> 30)

and start_vertical uuid scope epoch ev caret =
  start_vertical_phase uuid scope epoch ev caret Vmeasuring

and cancel_pending_vertical () =
  match !pending_vertical with
  | Some p when p.vr_active -> finish_vertical p
  | _ -> ()

(* every Edit_input event for the open block editor lands here: the
   Logseq keymap owns the commands first, Edit_input handles the rest,
   and buffer changes schedule the debounced save plus popup matching *)
and apply_input ?frame ?(vertical_retry = false) uuid ev =
  let quick_add_key =
    match ev with
    | Edit_input.Key (key, _) -> quick_add_key_event key
    | _ -> false
  in
  if quick_add_key then
    (* Match the physical key before platform editing normalization rewrites
       it (for example Ctrl+Left into Alt+Left for word movement). The
       document chord layer yields while autocomplete is open, and the same
       stroke submits Quick Add from its dialog. *)
    A.quick_add ()
  else
  let physical_input = ev in
  let ev =
    match ev with
    | Edit_input.Key (key, repeat)
      when not (Ui_services.env_is_mac ()) ->
        let normalized = normalize_nonmac_key key in
        if normalized == key then ev
        else Edit_input.Key (normalized, repeat)
    | _ -> ev
  in
  let queued_vertical, settle_vertical =
    match ev with
    | Edit_input.Focus | Edit_input.Blur -> false, None
    | _ -> (
    match !pending_vertical, vertical_retry with
    | Some p, false when p.vr_active ->
        (* Replaying the queue can start another measurement. Route the
           incoming key through that new transaction after draining. *)
        if vertical_ready_now p && p.vr_text_expected = 0 then false, Some p
        else if queue_vertical_input p ev then true, None
        else false, Some p
    | _ -> false, None)
  in
  if queued_vertical then ()
  else if settle_vertical <> None then begin
    Option.iter finish_vertical settle_vertical;
    apply_input ?frame uuid physical_input
  end else
  (* Popup-owned keys must yield before the structure queue. Replaying
     Enter after autocomplete has closed would split the block even
     though that physical key already chose a command. *)
  if (match ev with
      | Edit_input.Key (key, _) -> ac_popup_open () && ac_owned_key key.Edit_model.key
      | _ -> false)
  then ()
  else
  (* Enter splits are ordered through the optimistic split queue and must
     not be swallowed. Backspace from an old sink may still erase buffered
     typing, but cannot merge the untouched row. *)
  if ignore_pending_insert_key uuid ev then ()
  else
  if (match S.editing () with
      | Some e when S.is_draft e -> e.S.uuid <> uuid
          || (match e.S.owner with S.Explicit_draft owner -> not owner#current | _ -> false)
      | _ -> false) then ()
  else
  (* Retarget a retired sink before enqueueing a shadow. Otherwise the
     same event could leave two shadows when it re-enters on the live UUID. *)
  let uuid, frame = match S.editing (), ev with
    | Some e, (Edit_input.Insert _ | Edit_input.Composition _
              | Edit_input.Delete _ | Edit_input.Key _) when e.S.uuid <> uuid ->
        e.S.uuid, !S.active_frame
    | _ -> uuid, frame in
  match ev, S.editing () with
  | Edit_input.Key ({ Edit_model.key = "Escape"; _ }, _), Some editing
    when not (S.is_draft editing)
         && A.initial_click_pending uuid && !S.pending_focus_actions = [] ->
      A.with_escape_edit_exit (fun () ->
        A.flush_edit ();
        if not editing.S.submit_on_enter then A.select_single_in ~scope:editing.S.scope uuid;
        S.notify_edit_exit ~scope:editing.scope uuid)
  | _ ->
  let real_input = match ev with
    | Edit_input.Insert _ | Edit_input.Composition _ | Edit_input.Delete _
    | Edit_input.Key _ | Edit_input.Pointer _ | Edit_input.Dblclick _ -> true
    | _ -> false
  in
  if real_input && not vertical_retry
     && (A.initial_click_pending uuid
         || (!S.pending_focus_actions <> [] && not !A.drain_gate)) then begin
    let context = Runtime.repo (), Runtime.route () in
    let before = S.editing () in
    S.pending_focus_actions :=
      S.make_focus_action S.Focus_action_input (fun () ->
        (match S.editing () with
         | Some current when context = (Runtime.repo (), Runtime.route ())
                             && S.replay_current before (Some current) ->
             apply_input ~vertical_retry ?frame:!S.active_frame current.S.uuid ev
         | _ -> Ui_services.log_error "queued editor input cancelled after its editing context ended");
        S.Focus_replay_consumed)
      :: !S.pending_focus_actions;
    Runtime.flush ()
  end else begin
  (* Blur remains immediate; cancel composition again after older queued
     composition updates, which have not reached the model yet. *)
  (match ev, frame, !S.active_frame with
   | Edit_input.Blur, Some current, Some active when current == active -> A.note_focus_blur uuid
   | Edit_input.Blur, None, _ -> A.note_focus_blur uuid
   | _ -> ());
  (match ev with
   | Edit_input.Blur when A.initial_click_pending uuid && !S.pending_focus_actions <> [] ->
       let before = S.editing () in
       S.pending_focus_actions :=
         S.make_focus_action S.Focus_action_control (fun () ->
           (match S.editing () with
            | Some current when S.replay_current before (Some current) ->
                A.update_model current.S.uuid Edit_model.composition_cancel
            | Some _ -> ()
            | None -> ());
           S.Focus_replay_consumed)
         :: !S.pending_focus_actions
   | _ -> ());
  let caret_frame = match frame with Some _ -> frame | None -> !S.active_frame in
  Option.iter
    (fun frame -> Edit_view.notify_caret_input uuid (Signal.value frame) ev)
    caret_frame;
  let before = S.editing () in
  let prefix = match ev, before with
    | Edit_input.Insert text, Some e when e.S.uuid = uuid && not (S.is_draft e) ->
        block_prefix uuid e.S.model text
    | (Edit_input.Key ({key="Backspace"; ctrl=false; meta=false; alt=false; shift=false; _}, _)
       | Edit_input.Delete Edit_input.Del_backward), Some e
      when e.S.uuid = uuid && e.S.model.pending_closer = `Quote_space ->
        Some (0, ">", `Undo_quote)
    | _ -> None in
  let local = S.structure_pending () && Option.is_none prefix && A.optimistic_split_input_ready ()
              && !S.pending_edit_real = 0
              && local_input_during_split uuid ev in
  let context = Runtime.repo (), Runtime.route () in
  let enqueue ~real f =
    let queued_at = Ui_services.time_now () in
    let kind = match ev with
      | Edit_input.Key (key, _) -> "key-" ^ key.Edit_model.key
      | Edit_input.Insert _ -> "insert"
      | Edit_input.Pointer _ -> "pointer"
      | Edit_input.Dblclick _ -> "double-click"
      | Edit_input.Delete _ -> "delete"
      | Edit_input.Composition _ -> "composition"
      | Edit_input.Menu _ -> "menu"
      | Edit_input.Focus -> "focus"
      | Edit_input.Blur -> "blur" in
    if real then
      Ui_services.perf_mark (Printf.sprintf "editor:queued kind=%s block=%s depth=%d"
        kind uuid (!S.pending_edit_real + 1));
    (* A queued merge targets the original boundary. If Tab reparents
       the empty row first, replaying it would delete the new child. *)
    let still_applies =
      match ev, before with
      | Edit_input.Key ({Edit_model.key = "Backspace"; meta = false; ctrl = false; alt = false; _}, _),
        Some e when e.S.buffer = "" ->
          let previous = S.prev_sibling ~scope:e.S.scope e.S.uuid in
          (fun current ->
            current.S.buffer <> "" || current.S.uuid <> e.S.uuid ||
            match previous, S.find_parent_in_scope ~scope:current.S.scope current.S.uuid with
            | Some sibling, Some (Some parent, _) -> sibling.Model.block_uuid <> parent.Model.block_uuid
            | _ -> true)
      | _ -> (fun _ -> true) in
    let replay () =
        if real then
          Ui_services.perf_mark (Printf.sprintf "editor:replay kind=%s block=%s wait=%.1fms"
            kind uuid (Ui_services.time_now () -. queued_at));
        if context = (Runtime.repo (), Runtime.route ()) then
          match S.editing () with
          | Some e when S.replay_current before (Some e) && still_applies e -> f e
          | Some _ -> ()
          | None -> () in
    if real then A.enqueue_after_structure replay
    else S.enqueue_edit_action ~real:false replay
  in
  (* Optimistic splits own their recovery log. Other in-flight edits
     retain the epoch shadow, which replays only onto a restored session. *)
  let must_wait ev =
    if local then false else
    match ev with
    | Edit_input.Focus | Edit_input.Blur -> false
    | Edit_input.Insert _ when Option.is_some prefix -> true
    | (Edit_input.Insert _ | Edit_input.Composition _
      | Edit_input.Pointer _ | Edit_input.Dblclick _) as ev' -> (
        match S.editing () with
        | Some e when !S.pending_edit_real = 0 ->
            let epoch = e.S.epoch in
            enqueue ~real:false (fun e2 ->
                if not (e2.S.epoch == epoch) then
                  apply_input ?frame:!S.active_frame e2.S.uuid ev');
            false
        | _ -> true)
    | _ -> true
  in
  if S.structure_pending () && must_wait ev
  then enqueue ~real:true (fun e -> apply_input ~vertical_retry ?frame:!S.active_frame e.S.uuid ev)
  else match S.editing () with
  | Some e when e.S.uuid = uuid -> (
      if local && not vertical_retry then (
        incr S.optimistic_input_seq;
        let context = Runtime.repo (), Runtime.route () in
        let before = S.editing () in
        let replay () =
          if context = (Runtime.repo (), Runtime.route ()) then
            match S.editing () with
            | Some current when S.replay_current before (Some current) ->
                apply_input ~vertical_retry ?frame:!S.active_frame current.S.uuid ev
            | Some _ -> ()
            | None -> () in
        (* A boundary Backspace only makes sense against the optimistic
           inserted row. If that insert is rejected, replaying it onto the
           restored source row would delete source text the user never
           targeted. Typed content still replays in order; only the
           structural key is omitted from failure recovery. *)
        let recovery_replayable =
          match ev, before with
          | Edit_input.Key ({Edit_model.key = "Backspace"; meta = false; ctrl = false; alt = false; _}, _),
            Some editing ->
              let lo, hi = A.sel_span_of editing.S.model in
              not (editing.S.uuid = uuid && lo = 0 && hi = 0)
          | _ -> true
        in
        if recovery_replayable then
          S.optimistic_input_replay := (!S.optimistic_input_seq, replay) :: !S.optimistic_input_replay);
      (* Focus/Blur/Menu are lifecycle emits, not input — counting them
         makes last_edit_input_ms jump past every request_focus arm, so
         the stale-caret gate in apply_focus would never let the stored
         (or click-hit-tested) caret land *)
      (match ev with
       | Edit_input.Focus | Edit_input.Blur | Edit_input.Menu _ -> ()
       | _ -> if not vertical_retry then S.note_input ());
      let route = A.route_of uuid in
      let conduit, conduit_mounted =
        match Editor_sink.conduit uuid with
        | Some conduit -> conduit, true
        | None -> Edit_input.no_conduit, false
      in
      (* Visual-line hit testing is needed for line navigation/deletion, not for
         every inserted character. On web it reads the already rendered
         surface; the host paints the caret after the content flush. *)
      let measured_lines =
        match ev with
        | Edit_input.Key ({ Edit_model.key = "ArrowUp" | "ArrowDown" | "Home" | "End"; _ }, _)
          when not (Edit_model.composing e.S.model) ->
            A.measure_lines e.S.model conduit
        | Edit_input.Key ({ Edit_model.key = "Backspace"; meta = true; _ }, _)
          when Ui_services.env_is_mac () && not (Edit_model.composing e.S.model) ->
            A.measure_lines e.S.model conduit
        | _ -> None
      in
      let m0 =
        match measured_lines with
        | Some ranges -> Edit_model.set_lines e.S.model ranges
        | None -> e.S.model
      in
      (* The newline-only fallback cannot identify a soft-wrapped row. *)
      let defer_measured_key =
        match ev with
        | Edit_input.Key (kev, _)
          when (vertical_text_key kev
                || (visual_line_key kev && m0.source <> ""))
               && conduit_mounted && conduit.Edit_input.async_measurement
               && Ui_services.env_edit_units () = `Bytes
               && not (Edit_model.composing e.S.model) ->
            measured_lines = None
        | _ -> false
      in
      (match ev with
       | Edit_input.Key (kev, _) ->
           let modified = kev.meta || kev.ctrl || kev.alt || kev.shift in
           (* Capture the live pre-key caret as :editor/start-pos before
              navigation moves it. Autosave clears start-pos; without this,
              End/Home would record default 0 and indent-undo would jump
              to the block start. Leave the unset fallback for txs with
              no recorded navigation. *)
           let capture_nav_start () =
             S.note_editor_start_pos_from_arrow e.S.model.Edit_model.caret;
             S.record_history_start ~force:true e
           in
           (match kev.Edit_model.key with
            | "ArrowLeft" | "ArrowRight" | "ArrowUp" | "ArrowDown" when modified ->
                capture_nav_start ()
            | "Home" | "End" | "PageUp" | "PageDown" when not vertical_retry ->
                capture_nav_start ()
            | _ -> ())
       | _ -> ());
      let vertical_outcome = ref Vertical_inside in
      let m' =
        match ev with
        | _ when prefix = Some (0, ">", `Undo_quote) -> Edit_model.insert_text m0 ">"
        | Edit_input.Key _ when defer_measured_key -> m0
        | Edit_input.Key (kev, repeat) ->
            (* A measured line edge can resolve without moving the caret. *)
            if vertical_retry && visual_line_key kev then
              vertical_outcome := Vertical_noop;
            edit_key ~route ~conduit ~repeat ~vertical_outcome uuid kev m0
        | Edit_input.Insert text | Edit_input.Composition (Comp_end, text)
          when m0.Edit_model.markup && (text = {js|【|js} || text = {js|（|js})
               && Edit_model.has_selection m0 && not (Popups_state.ac_open ()) ->
            let lo, hi = A.sel_span_of m0 in
            if String.trim (String.sub m0.source lo (hi - lo)) = "" then
              Edit_input.handle ~route ~conduit m0 ev
            else insert_autopair (Edit_model.composition_cancel m0)
              (if text = {js|【|js} then "[" else "(")
        | Edit_input.Insert text ->
            (match prefix with
             | Some (0, "", `Quote) when text = ">" ->
                 { m0 with pending_closer = `Quote_space }
             | Some (stop, replacement, _) -> Edit_model.splice m0 0 stop replacement
             | None when m0.pending_closer = `Quote_space && text = " " ->
                 { m0 with pending_closer = `None }
             | None -> insert_autopair m0 text)
        | Edit_input.Blur when S.is_draft e && Edit_model.composing m0 -> m0
        | Edit_input.Delete Edit_input.Del_backward ->
            let paired = delete_pair m0 in
            if paired != m0 then paired else Edit_input.handle ~route ~conduit m0 ev
        | _ -> Edit_input.handle ~route ~conduit m0 ev
      in
      (* IME preedit belongs to the host. Normalize committed brackets
         before publishing the buffer, scheduling a save or opening search. *)
      let m' = match ev with
        | Edit_input.Insert text | Edit_input.Composition (Comp_end, text)
          when (Str_util.ends_with text {js|【|js} || Str_util.ends_with text {js|】|js})
               && Popups_state.accepts_fullwidth_ref ()
               && m0.Edit_model.markup ->
            let insert_end = fst (A.sel_span_of m0) + String.length text in
            Edit_model.normalize_fullwidth_ref ~insert_end m'
        | _ -> m' in
      let typed_code_fence =
        not (S.is_draft e)
        && (match ev with
            | Edit_input.Insert _ | Edit_input.Composition (Comp_end, _) -> true
            | _ -> false)
        && (m'.Edit_model.source = "```" || m'.Edit_model.source = "``````")
      in
      let m' =
        if typed_code_fence then Edit_model.set_source m' "" else m'
      in
      (match !vertical_outcome, vertical_retry, !pending_vertical with
       | Vertical_noop, true, Some p when p.vr_active ->
           p.vr_phase <- Vnoop
       | Vertical_navigate target, true, Some p
         when p.vr_active ->
           p.vr_phase <- Vnavigate target
       | Vertical_title target, true, Some p
         when p.vr_active ->
           p.vr_phase <- Vtitle target;
           p.vr_title_target <- Some target
       | _ -> ());
      (match !vertical_outcome with
       | Vertical_navigate target when not vertical_retry && conduit.Edit_input.async_measurement ->
           start_vertical_phase uuid e.S.scope e.S.epoch ev m0.Edit_model.caret
             (Vnavigate target)
       | Vertical_title target when not vertical_retry && conduit.Edit_input.async_measurement ->
           start_vertical_phase uuid e.S.scope e.S.epoch ev m0.Edit_model.caret
             (Vtitle target)
       | _ -> ());
      (* A caret-only move can measure the unchanged runs before flushing.
         Publish model and overlay together instead of two DOM batches. *)
      (match frame with
       | Some fr when Ui_services.env_edit_units () = `U16 && m'.source == m0.source
                      && Edit_view.reveal_dirty m0 m' = []
                      && (match S.editing () with
                          | Some current -> current.S.epoch == e.S.epoch && current.S.scope = e.S.scope
                          | None -> false) ->
           if A.refresh_overlay ~frame:fr ~model:m' ~flush:false uuid then
             S.premeasured_model := Some m'
       | _ -> ());
      (* Compare against the session model before line measurement;
         refresh_lines may have derived m0 without publishing it. A structural op that settled mid-dispatch (e.g. merge_next on a
         synchronously-drained native promise) already wrote a newer
         model — republishing m' here would push the stale buffer back
         over the committed merge *)
      A.update_model uuid (fun m_cur -> if m_cur == e.S.model then m' else m_cur);
      (match S.editing () with
       | Some live when typed_code_fence && live.S.epoch == e.S.epoch && live.S.model == m' ->
           Editor_commands.upsert_type_block ~exit:true ~caret:0 uuid "code"
       | _ -> ());
      Option.iter (fun (_, _, kind) ->
        (* Queue focus first so subsequent input uses the new block type. *)
        enqueue ~real:true (fun live -> A.request_focus live.S.uuid live.S.model.caret);
        A.run_structure ~restore:(Some e)
          (Outliner_ops.apply_block_prefix uuid kind m'.source) (fun () -> ())) prefix;
      (match ev, S.editing () with
       (* A pointer establishes a new editing position just like plain
          arrow motion. Replace any pre-navigation undo cursor. *)
       | (Edit_input.Pointer _ | Edit_input.Dblclick _ | Edit_input.Key
           ({ Edit_model.key = "ArrowLeft" | "ArrowRight" | "ArrowUp" | "ArrowDown"
            ; meta = false; ctrl = false; alt = false; shift = false; _ }, _)), Some current
         when current.S.epoch == e.S.epoch ->
           S.note_editor_start_pos_from_arrow current.S.model.Edit_model.caret;
           S.record_history_start ~force:true current
       | _ -> ());
      (match ev with
       | Edit_input.Blur when S.is_draft e ->
           A.schedule_blur_commit ~keep:(fun () ->
             let target = Ui_services.dom_active_element () in
             A.draft_contains_target target
             || Option.fold ~none:false ~some:Popups_state.inside target) ()
       | _ -> ());
      (match ev with
       | Edit_input.Key (kev, _)
         when (defer_measured_key || vertical_text_key kev)
              && Ui_services.env_edit_units () = `Bytes && not vertical_retry
              && m'.Edit_model.caret = m0.Edit_model.caret
              && m'.Edit_model.anchor = m0.Edit_model.anchor
              && (defer_measured_key
                  || (if windows_paragraph_selection kev then
                        m0.caret <> (if kev.key = "ArrowUp" then 0 else String.length m0.source)
                      else if kev.key = "ArrowUp" then not (Edit_model.first_line m0)
                      else not (Edit_model.last_line m0)))
              && not (S.selection_active ()) ->
           start_vertical uuid e.S.scope e.S.epoch ev m0.Edit_model.caret
       | _ -> ());
      if m'.Edit_model.source <> m0.source then begin
        if Option.is_none prefix && not (S.is_draft e) then Outliner_ops.schedule_save uuid m'.Edit_model.source;
        Popups_state.on_model_input ~before:m0 ~deleted:
          (match ev with
           | Edit_input.Delete _
           | Edit_input.Key ({key = "Backspace" | "Delete"; _}, _) -> true
           | _ -> false)
          uuid
      end;
      match frame, S.editing () with
      | Some fr, Some live
        when Ui_services.env_paints_caret () && live.S.epoch == e.S.epoch
             && live.S.scope = e.S.scope && live.S.uuid = uuid
             && not (A.needs_measured_overlay live.S.model) ->
          (* Host caret geometry follows the emitted model props. Clear any
             previous selection overlay without a measurement round trip. *)
          ignore (A.refresh_overlay ~frame:fr uuid)
      | Some fr, Some live
        when Ui_services.env_edit_units () = `Bytes
             && live.S.epoch == e.S.epoch && live.S.scope = e.S.scope
             && live.S.uuid = uuid -> (
          (* State publication schedules a flush. Apply the content and
             run spans before reading geometry, then paint the overlay
             in this same input task. *)
          Runtime.flush_now ();
          let conduit' = A.conduit_of uuid in
          let m2 = A.refresh_lines m' conduit' in
          if m2 != m' then
            (* apply only the measured line ranges onto the CURRENT
               model — the flush above can re-enter (focus landing ->
               set_caret) and publish a newer model; a wholesale
               `fun _ -> m2` would resurrect this event's stale caret *)
            A.update_model uuid (fun m ->
                Edit_model.set_lines m m2.Edit_model.lines);
          let overlay_ready = A.refresh_overlay ~frame:fr ~flush:false uuid in
          Runtime.flush_now ();
          (* A measure taken mid-layout/remount can come back without a
             caret rect, and a cold async selection measurement can come
             back empty before the host surfaces are ready. Keep
             re-measuring until the overlay is complete (same recovery
             apply_focus uses). *)
          if not overlay_ready then begin
            let rec retry_caret n =
              if n > 0 then
                ignore
                  (Ui_services.timers_timeout
                     (fun () ->
                       match S.editing () with
                    | Some current when current.S.uuid = uuid
                                        && current.S.scope = e.S.scope
                                        && current.S.epoch == e.S.epoch ->
                        if not (A.refresh_overlay uuid) then
                          retry_caret (n - 1)
                    | _ -> ())
                     40)
            in
            retry_caret 25
          end)
      | _ -> ())
  | _ -> ()
  end

let () =
  A.drain_navigation_input := cancel_pending_vertical;
  S.surface_input := (fun frame uuid input -> apply_input ~frame uuid input);
  Editor_sink.key_passthrough := (fun uuid key ->
    key = "Tab" && S.editing_uuid () = Some uuid && ac_popup_open ());
  Editor_sink.key_prevent_default := (fun key ->
    edit_context_menu_key key || quick_add_key_event key)

(* translate a DOM keydown into the Edit_input event the conduit would
   have emitted for it *)
let dispatch_command cid =
  let update f = match S.editing () with
    | Some editing ->
        let before = editing.S.model in
        A.update_model editing.S.uuid f;
        (match S.editing () with
         | Some current when current.S.uuid = editing.S.uuid
              && current.S.model.Edit_model.source <> before.Edit_model.source ->
             Outliner_ops.schedule_save current.S.uuid current.S.model.Edit_model.source;
             Popups_state.on_model_input ~before ~deleted:false current.S.uuid
         | _ -> ())
    | None -> ()
  in
  let input key = Option.iter (fun editing ->
      apply_input ?frame:!S.active_frame editing.S.uuid
        (Edit_input.Key (Edit_model.key_ev ~synthetic:true key, false))) (S.editing ())
  in
  match S.editing (), cid with
  | _, "editor/copy-page-url" ->
      Page_ops.copy_url (Option.bind !Runtime.current_page (fun page -> page.Model.page_uuid))
  | Some editing, ("editor/move-block-up" | "editor/move-block-down")
    when S.is_draft editing -> ()
  | editing, ("editor/move-block-up" | "editor/move-block-down") ->
      let uuid = Option.map (fun editing -> editing.S.uuid) editing in
      A.move_blocks_up_down ?uuid (cid = "editor/move-block-up")
  | editing, ("editor/collapse-block-children" | "editor/expand-block-children") ->
      (match editing with
       | Some e -> A.update_model e.S.uuid Edit_model.clear_vertical_goal
       | None -> ());
      A.collapse_expand ~collapse:(cid = "editor/collapse-block-children") ()
  | editing, "editor/toggle-block-children" ->
      (match editing with
       | Some e -> A.update_model e.S.uuid Edit_model.clear_vertical_goal
       | None -> ());
      A.toggle_children_collapse ()
  | editing, ("editor/select-up" | "editor/select-down") ->
      let up = cid = "editor/select-up" in
      (match editing with
       | Some editing ->
           apply_input ?frame:!S.active_frame editing.S.uuid
             (Edit_input.Key
                (Edit_model.key_ev ~shift:true
                   (if up then "ArrowUp" else "ArrowDown"), false))
       | None -> A.extend_selection up)
  | _, ("editor/select-block-up" | "editor/select-block-down") ->
      A.shift_arrow_select (cid = "editor/select-block-up")
  | Some editing, ("editor/up" | "editor/down" | "editor/left" | "editor/right") ->
      let key = match cid with
        | "editor/up" -> "ArrowUp" | "editor/down" -> "ArrowDown"
        | "editor/left" -> "ArrowLeft" | _ -> "ArrowRight"
      in
      (* Web shortcuts bypass the surface event handler and its synchronous
         flush. Publish the measured caret with the movement in one pass. *)
      let move () = apply_input ?frame:!S.active_frame editing.S.uuid
          (Edit_input.Key (Edit_model.key_ev key, false)) in
      if Ui_services.env_edit_units () = `U16 then Runtime.publish_together move
      else move ()
  | Some _, "editor/insert-link" -> update insert_link_model
  | Some editing, "editor/follow-link" ->
      follow_link editing.S.model
  | Some editing, "editor/zoom-in" -> A.zoom_to editing.S.uuid
  | _, "editor/zoom-out" ->
      if not (Settings_state.consume_menu_open_shortcut ()) then A.zoom_out ()
  | Some editing, "editor/copy-embed" ->
      A.copy_embed editing.S.uuid
  | Some editing, "editor/paste-text-in-one-block-at-point" -> paste_text_at_caret editing.S.uuid
  | _, "editor/new-block" -> input "Enter"
  | _, "editor/backspace" -> input "Backspace"
  | _, "editor/delete" -> input "Delete"
  | Some _, "editor/escape-editing" -> A.exit_edit ~select:true
  | _, "editor/new-line" ->
      Option.iter (fun editing ->
          apply_input ?frame:!S.active_frame editing.S.uuid
            (Edit_input.Key ({(Edit_model.key_ev "Enter") with shift = true}, false))) (S.editing ())
  | _, "editor/bold" -> update (fun model -> wrap_model model "**")
  | _, "editor/italics" -> update (fun model -> wrap_model model "*")
  | _, "editor/strike-through" -> update (fun model -> wrap_model model "~~")
  | _, "editor/highlight" -> update (fun model -> wrap_model model "==")
  | Some _, "editor/insert-youtube-timestamp" ->
      (match !(Runtime.video_timestamp) () with
       | Runtime.No_video | Runtime.Player_pending ->
           Toast.warning (I18n.t "youtube/player-not-ready")
       | Runtime.Playback_time seconds ->
           update (fun model -> Edit_model.insert_text model
             (Printf.sprintf "{{youtube-timestamp %d}} " seconds)))
  | _, "editor/clear-block" -> update clear_block
  | _, "editor/kill-line-before" -> update kill_line_before
  | _, "editor/kill-line-after" -> update kill_line_after
  | _, "editor/backward-kill-word" -> update kill_word_backward
  | _, "editor/forward-kill-word" -> update kill_word_forward
  | _, "editor/backward-word" ->
      update (move_shortcut_word ~backward:true)
  | _, "editor/forward-word" ->
      update (move_shortcut_word ~backward:false)
  | _, "editor/beginning-of-block" ->
      update (fun model -> Edit_model.move model Edit_model.Doc_start ~extend:false)
  | _, "editor/end-of-block" ->
      update (fun model -> Edit_model.move model Edit_model.Doc_end ~extend:false)
  | None, ("editor/up" | "editor/down") ->
      A.move_selection_focus (cid = "editor/up")
  | None, ("editor/left" | "editor/right")
      when not (S.String_set.is_empty (S.selection_state ()).selected) ->
      A.open_selected_block ~at_end:(cid = "editor/right") ()
  | _ -> ()

let pending_event ev : Edit_input.event option =
  let kev =
    { Edit_model.key = ev_key ev
    ; shift = shift_held ev
    ; alt = ev.Ui_services.alt
    ; meta = ev.Ui_services.meta
    ; ctrl = ev.Ui_services.ctrl
    ; synthetic = false
    }
  in
  match kev.key with
  | key
    when String.length key = 1
         && (not (ev.Ui_services.composing))
         && not (mods ev || ev.Ui_services.alt) ->
      (* `key` is a DOM-style name — on native hosts it's the physical
         (unshifted) key, while key_char carries the real glyph; without
         it a Shift-typed char lands lowercase during the remount gap *)
      Some (Edit_input.Insert
              (Option.value ev.Ui_services.key_char ~default:key))
  | _ -> Some (Edit_input.Key (kev, ev.Ui_services.repeat))

(* a structure op (split/merge/…) remounts the editing sink only after
   its apply+refresh resolves; keystrokes arriving in that window still
   target the previous block's mounted input (or <body>) even though
   editing state says we're mid-edit. cljs flushes the DOM
   synchronously so it never sees this window — run the key through the
   model directly; the surface repaints when the sink remounts *)
let on_pending_focus_key ev e =
  ev.Ui_services.prevent_default ();
  ev.Ui_services.stop_propagation ();
  (match pending_event ev with
   | Some ev' -> apply_input e.S.uuid ev'
   | None -> ());
  (* run ops this key queued right away — same-task readers (a second
     nav, the racing replay) must see their effect *)
  A.drain_pending_focus_actions ()

(* .block-content blockid under the latest primary mousedown + when it
   landed + the editing uuid that mousedown replaced. The click that
   runs enter_edit dispatches asynchronously, so a key typed in that gap
   falls to on_normal_key and dies — on the web the click handler
   enters edit synchronously first. Keys that outrun the pending edit
   replay into the landed block instead. *)
let last_block_mousedown : (string * float * string) ref = ref ("", 0.0, "")

(* A key can physically arrive while the mouse is still down, before the
   click event that starts enter_edit. At that point none of the editor-entry
   markers exist yet, so the race is keyed by whether the click half of the
   press has arrived as well as by asynchronous entry progress. *)
let last_block_click_seen = ref false

(* Successful entries close permanently when their edit session exits. This
   latch is also armed below the first time a post-click race is observed
   with no entry serialization left; later unrelated structure work must not
   resurrect a race whose entry is already over. *)
let last_block_race_closed = ref false

let () =
  S.on_edit_exit (fun ~scope:_ uuid ->
      let (u, _, stale) = !last_block_mousedown in
      if u = uuid || (u = "*" && uuid <> stale) then
        last_block_race_closed := true)

let racing_edit_uuid () =
  let (u, t, stale) = !last_block_mousedown in
  (* The gap stays open while the press has not produced its click yet,
     and after that only while the mousedown's own enter_edit is still
     making progress: while the replaced record (or no record) is still
     the editing one, keys belong to the incoming block. Once the entry
     finishes, is superseded, or is cancelled — including Escape after a
     landed edit — later keys are normal-mode input again, not text
     racing toward a dead click. *)
  let e = S.editing_uuid () in
  let gap_open =
    (stale <> "" && e = Some stale)
    || (stale = "" && e = None)
    || e = Some u
  in
  let entry_markers =
    Option.is_some !S.pending_focus
    || Option.is_some !S.structure_owner
    || not (Queue.is_empty S.pending_edit_actions)
    || (u = "*" && !S.add_block_entry_in_flight)
    || List.exists
         (fun action -> action.S.focus_action_kind = S.Focus_action_entry)
         !S.pending_focus_actions
  in
  let press_pending = not !last_block_click_seen in
  let entry_in_flight = press_pending || entry_markers in
  if !last_block_click_seen && not entry_markers then
    last_block_race_closed := true;
  if u <> "" && not !last_block_race_closed
     && (press_pending || gap_open) && entry_in_flight
     && Ui_services.time_now () -. t < 5000.0
  then Some u
  else None

(* replay [ev] through the remount-window handler once the mousedown's
   own enter_edit lands. A specific-uuid replay waits for that uuid;
   the add-button wildcard ("*") waits for an edit on ANY block other
   than the one the mousedown blurred — replaying into the dying record
   would write keystrokes over a block the user never opened. A record
   that never seeded its buffer (title_for_edit still pending) shows
   base=buffer="" while the model holds a title — replaying into it
   would commit the bare key over the block's real text, so drop the
   key instead. The queued action re-queues itself while the click is
   still racing so an unrelated drain can't drop it; once the click's
   entry is over — or immediately if it never started — the key is
   dropped like a normal-mode shortcut miss. *)
let queue_racing_key ev uuid =
  ev.Ui_services.stop_propagation ();
  let (_, _, stale) = !last_block_mousedown in
  let replay e =
    if
      e.S.base = "" && e.S.buffer = ""
      && String.trim (A.display_title e.S.uuid) <> ""
    then () (* unseeded record — dropping beats corrupting the title *)
    else on_pending_focus_key ev e
  in
  let rec action () =
    match S.editing () with
    | Some e when e.S.uuid = uuid ->
        replay e;
        S.Focus_replay_consumed
    | Some e when uuid = "*" && e.S.uuid <> stale ->
        replay e;
        S.Focus_replay_consumed
    | _ ->
        (match racing_edit_uuid () with
         | Some current when current = uuid ->
             (* Only the current click's entry may keep this key waiting.
                A later mousedown supersedes the race; without that identity
                check every refresh of the five-second window kept dead
                actions alive indefinitely. *)
             S.enqueue_focus_action_first
               (S.make_focus_action S.Focus_action_racing_key action);
             S.Focus_replay_waiting
         | _ -> S.Focus_replay_consumed)
  in
  S.pending_focus_actions :=
    S.make_focus_action S.Focus_action_racing_key action
    :: !S.pending_focus_actions

let pending_drag_move : Ui_services.ev option ref = ref None

let drag_cancel () =
  pending_drag_move := None;
  Block_drag_session.cancel ()

let drag_reset () =
  pending_drag_move := None;
  Block_drag_session.reset ()

let arm_drag (ev : Ui_services.ev) =
  match ev.target, closest ".bullet-container" ev.target with
  | Some hit, Some el ->
      (match el.Ui_services.attr "data-blockid" with
       | Some u when S.find u <> None ->
           let source = S.drag_owner ~scope:(A.scope_of_el hit) u in
           Block_drag_session.arm ~source ~x:ev.x ~y:ev.y
       | _ -> ())
  | _ -> ()

let native_drag_target (ev : Ui_services.ev) source =
  if readonly_block_target ev.target then None, false
  else
    match ev.target, closest ".ls-block" ev.target with
    | Some hit, Some row ->
        Block_drag_session.target_at ~source ~hit ~row ~x:ev.x ~y:ev.y
    | _ -> None, false

let move_native_drag (ev : Ui_services.ev) =
  Option.iter (fun source ->
    let target, pending = native_drag_target ev source in
    Block_drag_session.move ~x:ev.x ~y:ev.y ~target;
    pending_drag_move :=
      if pending && Block_drag_session.preview () <> None then Some ev else None)
    (Block_drag_session.source ())

let on_native_pointermove (ev : Ui_services.ev) =
  if not (Block_drag_session.ready ()) || ev.buttons land 1 = 0 then drag_cancel ()
  else move_native_drag ev

let on_native_node_rect () =
  match Block_drag_session.preview (), !pending_drag_move with
  | Some _, Some ev ->
      if Block_drag_session.ready () then move_native_drag ev else drag_cancel ()
  | _ -> ()

let on_native_pointerup (ev : Ui_services.ev) =
  if ev.button = 0 then begin
    pending_drag_move := None;
    if not (Block_drag_session.ready ()) then drag_cancel ()
    else
      Option.iter (fun source ->
        let target, _ = native_drag_target ev source in
        Block_drag_session.drop ~alt:ev.alt target)
        (Block_drag_session.source ())
  end

let consume_drag_click () =
  pending_drag_move := None;
  Block_drag_session.consume_click ()

let on_keydown ev =
  if Ui_services.env_native_drag () && ev_key ev = "Escape" then drag_cancel ();
  if table_navigation_key ev then begin
    (* F2 is outside the standard LUI navigation keys. Activate the same
       editor as a pointer press, leaving links and row actions alone.
       Checkbox cells enter editing by focusing their control; Space then
       toggles it without first opening the row editor. *)
    if ev_key ev = "F2" then
      Option.iter (fun (editor : Ui_services.el) ->
        ev.prevent_default ();
        ev.stop_immediate ();
        match checkbox_control editor with
        | Some checkbox -> checkbox.focus ()
        | None -> editor.click ())
        (Option.bind ev.target table_cell_edit_control)
  end else if property_navigation_key ev then () else
  let control = control_target ev in
  if blocked_default ~control ev then begin
    ev.Ui_services.prevent_default ();
    ev.Ui_services.stop_immediate ()
  end else
  let palette_shortcut =
    mods ev && not ev.Ui_services.alt
    && (match String.lowercase_ascii (ev_key ev) with
        | "k" -> not ev.Ui_services.shift
        | "m" -> ev.Ui_services.shift
        | _ -> false)
  in
  if input_composing ev || Ui_services.env_publishing () || palette_open ()
     || palette_shortcut
     || closest ".pswp" ev.Ui_services.target <> None
     || closest ".ls-comment-box, .ls-comment-reply-placeholder" ev.Ui_services.target <> None
     || (match ev.Ui_services.target with
         | Some target -> Popups_state.inside target
         | None -> false)
  then ()
  else begin
  (if Lazy.force perf_keys then
     Printf.eprintf "PERF kdown key=%s editing=%s ac=%b\n%!" (ev_key ev)
       (match S.editing () with Some e -> e.S.uuid | None -> "-")
       (ac_popup_open ()));
  if S.ready () then begin
    (* During a focus handoff, the pending-editor route would stop
       propagation before autocomplete's document listener sees Enter. *)
    if ac_popup_open () && ac_owned_key (ev_key ev) then ()
    else if Editor_commands.popup_key ~key:(ev_key ev) ~shift:ev.shift
         ~inside:(fun () ->
           closest "#date-time-picker" ev.Ui_services.target <> None)
         ~prevent_default:(fun () -> ev.prevent_default (); ev.stop_immediate ())
    then
      (if Lazy.force perf_keys then
         Printf.eprintf "PERF kdown-ate popup_key key=%s\n%!" (ev_key ev))
    else if control || local_navigation ev then ()
    else
      let target = ev.Ui_services.target in
      (* CodeMirror surfaces (fenced-code editor, query source editor)
         own their keys — Esc/arrows/Tab go through the editor's own
         listeners, never the block-editor dispatch. On the native host
         no inner .CodeMirror div exists, so the emitted .code-editor
         wrap around the mount is the guard ancestor instead. *)
      match closest ".CodeMirror, .code-editor" target with
      | Some _ -> ()
      | None -> (
          (* property value textareas own their key handling
             (properties_value.ml) — the block-editor dispatch below must
             leave their keys alone *)
          match closest ".property-value-container" target with
          | Some _ when closest ".ed-input" target = None && not (selected_property_target target) -> ()
          | _ -> (
          match (S.editing (), !S.pending_focus) with
          | None, Some ({ S.code_input = Some input; _ } as request)
            when not (is_editable_target target)
                 && not (Option.exists (( <> ) request.focus_uuid) (racing_edit_uuid ())) ->
              let consume next =
                ev.prevent_default ();
                ev.stop_immediate ();
                request.code_input <- Some next
              in
              (match pending_event ev with
               | Some (Edit_input.Insert glyph) -> consume (Edit_model.insert_text input glyph)
               | Some (Edit_input.Key (key, _)) ->
                   (match Edit_model.handle_key input key with
                    | _, SplitBlock -> consume (Edit_model.insert_text input "\n")
                    | _, Pass | _, Cancel -> on_normal_key ev
                    | next, _ -> consume next)
               | _ -> ())
          | Some e, Some request
            when e.S.uuid = request.S.focus_uuid
                 && not (targets_block_editor request.S.focus_uuid target) -> (
              match (ev_key ev, racing_edit_uuid ()) with
              | key, Some u
                when u <> e.S.uuid
                     && (String.length key = 1 || key = "Enter"
                         || key = "Backspace" || key = "Tab")
                     && (not (ev.Ui_services.composing))
                     && not (mods ev || ev.Ui_services.alt) ->
                  (* a click on a different block is mid-dispatch: the
                     press belongs to the block being entered, not the
                     one still marked editing *)
                  ev.Ui_services.prevent_default ();
                  queue_racing_key ev u
              | _ -> on_pending_focus_key ev e)
          | Some e, _
            when (not (targets_block_editor e.S.uuid target))
                 && (is_other_block_editor e.S.uuid target
                    || not (is_editable_target target)) -> (
              match (ev_key ev, racing_edit_uuid ()) with
              | key, Some u
                when u <> e.S.uuid
                     && (String.length key = 1 || key = "Enter"
                         || key = "Backspace" || key = "Tab")
                     && (not (ev.Ui_services.composing))
                     && not (mods ev || ev.Ui_services.alt) ->
                  (* a click on a different block is mid-dispatch: the
                     press belongs to the block being entered, not the
                     one still marked editing *)
                  ev.Ui_services.prevent_default ();
                  queue_racing_key ev u
              | _ ->
                  (* pending_focus was consumed on a node the following
                     refresh replaced (or focus otherwise failed to
                     land): editing still says mid-edit but the press
                     arrived at <body>. Re-arm pending focus on the
                     editing block and route the key through the
                     remount-window handler. *)
                  A.request_focus e.S.uuid (A.caret_of e.S.uuid);
                  on_pending_focus_key ev e)
          | _ -> (
          match S.editing_uuid () with
          | Some uuid when targets_block_editor uuid target ->
              (* the sink's own listener emits the conduit event for
                 this key — nothing to do at document level *)
              ()
          | Some uuid when mods ev || ev.Ui_services.alt -> (
              (* the window-level keyMonitor forwards editing-mode chords
                 with no target (AppKit never maps mod+. etc. to a
                 doCommandBy selector, so the sink's own emit path never
                 sees them). While a block is being edited they still
                 belong to the editor — run the editing keymap on the
                 model. Modifier chords only: an unbound plain key whose
                 target is not this block's conduit belongs to the global
                 keymap, not the editing buffer — otherwise every browse
                 keystroke ("g h", "t l", ...) writes into whatever block
                 still has editing state. *)
              match pending_event ev with
              | Some ev' -> apply_input uuid ev'
              | None -> ())
          | Some _ -> ()
          | None ->
              (* a stale conduit input that was unmounted by the previous
                 key (e.g. Shift+Arrow exiting edit mode) can still
                 receive the follow-up keydown before focus moves; route
                 it through the normal handler so selection-extension
                 keys aren't swallowed *)
              let stale_block_editor =
                match target with
                | Some el ->
                    Option.is_some
                      (closest ".ed-input" (Some el))
                    && Option.is_some
                         (closest ".ls-block" target)
                    && closest ".ls-page-title" target = None
                | _ -> false
              in
              if stale_block_editor then on_normal_key ev
              else if is_editable_target target then ()
              else
                (match (ev_key ev, racing_edit_uuid ()) with
                | key, Some u
                  when (String.length key = 1 || key = "Enter"
                          || key = "Backspace" || key = "Tab")
                       && (not (ev.Ui_services.composing))
                       && not (mods ev || ev.Ui_services.alt) ->
                    ev.Ui_services.prevent_default ();
                    queue_racing_key ev u
                | _ -> on_normal_key ev))))
  end

(* -- clipboard events -- *)

  end

let editing_clipboard_target uuid target =
  match target with
  | Some el -> (
      match closest ".ed-input" (Some el) with
      | Some inp -> inp.Ui_services.attr "data-block-id" = Some uuid
      | None -> false)
  | None -> false

(* copy/cut/paste whose real DOM Range sits on the rendered .ed-r runs —
   the event targets the selection's container inside .block-editor
   rather than the conduit input; only one editing surface exists at a
   time *)
let editing_block_target target =
  match target with
  | Some el -> Option.is_some (closest ".block-editor" (Some el))
  | None -> false

(* Clipboard events in block-selection mode target the selected rows or
   the document body rather than an editing conduit. Text inputs keep their
   native paste behavior. *)
let selection_clipboard_target target =
  S.editing () = None && S.selection_active () && not (is_editable_target target)

(* Match copy/cut: a non-collapsed model selection materializes a DOM
   Range on the rendered .ed-r runs, so the paste event targets
   .block-editor rather than the conduit .ed-input. Without this,
   URL-over-selection paste is a no-op and the caret stays at 0. *)
let on_paste ev =
  if Paste_capture.dispatch ev then () else
  if Ui_services.env_publishing () then () else begin
  if S.ready () then
    let editor_target =
      match S.editing () with
      | Some e ->
          editing_clipboard_target e.S.uuid (ev.Ui_services.target)
          || editing_block_target (ev.Ui_services.target)
      | None -> false
    in
    let selection_target = selection_clipboard_target ev.Ui_services.target in
    if editor_target && ev.Ui_services.has_files then begin
      ev.Ui_services.prevent_default ();
      ev.Ui_services.stop_immediate ();
      !(A.upload_file_snapshots) ev.Ui_services.files
    end else if editor_target || selection_target then
      let cached = !(S.clipboard) in
      let text = ev.Ui_services.clipboard_get "text/plain"
      and html = ev.Ui_services.clipboard_get "text/html"
      and logseq = ev.Ui_services.clipboard_get "application/logseq" in
      let saved = { ev with Ui_services.clipboard_get =
          (function "text/plain" -> text | "text/html" -> html
            | "application/logseq" -> logseq | _ -> "") } in
      if S.structure_pending () then (
        ev.Ui_services.prevent_default ();
        ev.Ui_services.stop_immediate ();
        let context = Runtime.repo (), Runtime.route () in
        let current =
          if selection_target then A.paste_session_current ()
          else
            let before = S.editing () in
            fun () -> S.replay_current before (S.editing ())
        in
        A.enqueue_after_structure (fun () ->
            if context = (Runtime.repo (), Runtime.route ()) && current () then
              A.paste_from_clipboard ~cached saved))
      else A.paste_from_clipboard ~cached saved

(* a clipboard event aimed at the open editor's conduit input or its
   visual selection inside .block-editor *)
  end

let on_copy ev =
  if S.ready () then
    match S.editing () with
    | Some e
      when editing_clipboard_target e.S.uuid (ev.Ui_services.target)
           || editing_block_target (ev.Ui_services.target) -> (
        (* cljs copy-current-block-ref: a collapsed selection inside an
           editing block copies [[uuid]]; a non-collapsed selection
           copies the selected buffer text — the source slice, not the
           browser's DOM serialization (which would leak .ed-pad ZWSPs
           and pill display labels) *)
        let lo, hi = A.sel_span e.S.uuid in
        ev.Ui_services.clipboard_set "text/plain"
          (if lo = hi then "[[" ^ e.S.uuid ^ "]]"
           else String.sub e.S.buffer lo (hi - lo));
        ev.Ui_services.prevent_default ())
    | Some _ -> ()
    | None when not (is_editable_target ev.Ui_services.target) ->
        (match Ui_services.dom_selection_copy () with
         | Some text ->
             ev.clipboard_set "text/plain" text;
             ev.prevent_default ()
         | None -> A.copy_selection ev)
    | None -> ()

let on_cut ev =
  if Ui_services.env_publishing () then () else begin
  if S.ready () then
    match S.editing () with
    | Some e
      when editing_clipboard_target e.S.uuid (ev.Ui_services.target)
           || editing_block_target (ev.Ui_services.target) -> (
        let lo, hi = A.sel_span e.S.uuid in
        ev.Ui_services.prevent_default ();
        if lo <> hi then (
          ignore (A.cut_editing_text e.S.uuid)))
    | Some _ -> ()
    | None -> if not (is_editable_target ev.Ui_services.target) then A.cut_selection ev

  end

let on_click ev =
  last_block_click_seen := true;
  if consume_drag_click () then begin
    ev.Ui_services.prevent_default ();
    ev.Ui_services.stop_immediate ()
  end
  else begin
    drag_reset ();
    (* armed-but-unmoved pointer down = a plain click *)
    (* a block-range drag ends with a click on the anchor row — the
       gesture already produced a selection, the click must not open
       the anchor's editor *)
    if Block_selection.consume_suppress () then ev.Ui_services.stop_immediate ()
    else begin
      let target = ev.Ui_services.target in
      let enter_row_edit ~scope uuid caret =
        (* Comments areas render as panel chrome plus composer/comment controls.
           Their backing block has no editable row title, so generic row clicks
           must never turn it into an edit session. *)
        match S.find uuid with
        | Some block when Comments_ops.is_comments_area block
                          || S.title_too_long uuid block -> ()
        | _ -> A.enter_edit ~scope uuid caret
      in
      match closest ".block-add-button" target with
  | Some _ -> ()
  | None ->
      if S.ready () then
        (
        match closest ".block-control" target with
        | Some el ->
            if el.Ui_services.attr "data-collapse-owned" = Some "true" then ()
            else (
              ev.Ui_services.prevent_default ();
              match uuid_of_prefixed "control-" (el.Ui_services.id ()) with
              | Some u ->
                  A.exit_edit ~select:false;
                  A.toggle_collapse ~scope:(A.scope_of_el el) u
              | None -> ())
        | None -> (
            match closest ".block-children-left-border" target with
            | Some _ -> ()
            | None -> (
                match closest ".bullet-container" target with
                | Some el -> (
                    match uuid_of_prefixed "dot-" (el.Ui_services.id ()) with
                    | Some u ->
                        (* the wrapping a.bullet-link-wrap's default
                           hash navigation would push a second history
                           entry, leaving history.back() stuck on the
                           zoom route *)
                        ev.Ui_services.prevent_default ();
                        if Page_navigation.tab_modifier ~ctrl:ev.ctrl ~meta:ev.meta then
                          Page_navigation.open_ref_in_tab u
                        else if ev.Ui_services.shift then Layout_state.open_beside u
                        else A.zoom_to u
                    | None -> ())
                | None -> (
                    (* capture listener fires before the query shell's own
                       handlers; interactive targets inside the view (the
                       .ls-query-setting and add-filter buttons, result
                       links, .query-table cells, the .view-action-type
                       display-type select — a div trigger, not a button)
                       are the view's controls, not an edit request —
                       elsewhere in .block-content the click opens the
                       title editor like cljs *)
                    match
                      closest block_edit_exclusions target
                    with
                    | Some _ -> ()
                    | None when readonly_block_target target -> ()
                    | None -> (
                        match closest ".ls-comments-label" target with
                        | Some _ ->
                            (* The localized Comments header is static UI chrome,
                               not a click-to-edit rendering of the area title. *)
                            ()
                        | None -> (
                            match closest ".ls-comment-submit" target with
                            | Some el -> (
                                match el.Ui_services.attr "data-area-uuid" with
                                | Some u -> Comments_ops.submit u
                                | None -> ())
                            | None -> (
                                match
                                  closest ".ls-comment-delete" target
                                with
                                | Some el -> (
                                    match
                                      el.Ui_services.attr "data-comment-uuid"
                                    with
                                    | Some u -> Comments_ops.delete u
                                    | None -> ())
                                | None -> (
                                    match
                                      closest "a.page-ref" target
                                    with
                                    | Some _ ->
                                        (* page-ref navigation happens in the
                                           document-level listener; the editor
                                           only has to not enter edit *)
                                        ()
                                    | None -> (
                                        match
                                          closest ".block-content"
                                            target
                                        with
                                        | Some el
                                          when Block_selection.shift_page_title_uuid ev <> None
                                               || el.Ui_services.attr "data-edit-scope" = None
                                               && closest ".ls-page-title" target <> None ->
                                            (* The title owns its clicks, but nested property
                                               blocks have their own editing scope. *)
                                            ()
                                        | Some el -> (
                                            match
                                              el.Ui_services.attr "data-blockid"
                                            with
                                            | Some u ->
                                                (* scope by container: the
                                                   same block can render in
                                                   main and the sidebar; only
                                                   the tree where the click
                                                   landed mounts the editor *)
                                                let scope = A.scope_of_el el in
                                                let title = A.model_title u in
                                                if ev.Ui_services.detail "afterBlockTitle" = Some "true"
                                                   && not (String.contains title '\n')
                                                then begin
                                                  (* Blank space after the read title belongs to its
                                                     end even when the edit surface is wider. *)
                                                  S.click_point := None;
                                                  enter_row_edit ~scope u (-1)
                                                end
                                                else enter_row_edit ~scope u (String.length title)
                                            | None -> ())
                                        | None -> (
                                            (* web parity: .block-content
                                               carries style width:100% so
                                               it spans the row's content
                                               band — native hosts keep the
                                               div's intrinsic width and
                                               clicks in the row's trailing
                                               space miss it. The same band
                                               on every host is
                                               .block-main-container (the
                                               controls/bullets inside it are
                                               matched above), so fall back
                                               to the enclosing .ls-block's
                                               blockid *)
                                            match
                                              closest
                                                ".block-main-container"
                                                target
                                            with
                                            | None -> ()
                                            | Some _ -> (
                                                match
                                                  closest ".ls-block"
                                                    target
                                                with
                                                | None -> ()
                                                | Some el -> (
                                                    match
                                                      el.Ui_services.attr
                                                        "data-blockid"
                                                    with
                                                    | Some u ->
                                                        let scope = A.scope_of_el el in
                                                        enter_row_edit ~scope
                                                          u
                                                          (String.length
                                                             (A.model_title
                                                                u))
                                                    | None ->
                                                        ()))))))))))))
    end
  end

(* -- ls:editor-insert channel (autocomplete pick: replace the typed
   trigger range with the chosen text) -- *)

let detail_num ev name =
  Option.bind (ev.Ui_services.detail name) float_of_string_opt

let on_editor_insert ev =
  if S.ready () then
    match S.editing () with
    | Some e -> (
        match
          ( ev.Ui_services.detail "text"
          , detail_num ev "from"
          , detail_num ev "to" )
        with
        | Some text, Some from, Some to_ ->
            let n = String.length e.S.buffer in
            let f = Int.max 0 (Int.min (int_of_float from) n) in
            let t = Int.max f (Int.min (int_of_float to_) n) in
            let back =
              Option.value
                (Option.map int_of_float (detail_num ev "back"))
                ~default:0
            in
            let caret = f + String.length text - back in
            A.update_model e.S.uuid (fun m ->
                Edit_model.select
                  (Edit_model.splice m f t text)
                  ~anchor:caret ~focus:caret);
            Outliner_ops.schedule_save e.S.uuid
              (A.live_buffer e.S.uuid)
        | _ -> ())
    | None -> ()

(* -- ls:editor-command channel is owned by editor_commands.ml -- *)
(* clicking outside the editor commits the buffer; clicks inside the
   autocomplete/context-menu popups keep editing — the apply action
   refocuses the sink input (cljs keeps the block in edit mode) *)
let on_mousedown (ev : Ui_services.ev) =
  if Ui_services.env_publishing () then () else begin
  (* A primary press anywhere supersedes a pending vertical measurement.
     Inputs already queued behind that key still precede the press in
     physical order; later input starts from the pressed location. *)
  if ev.Ui_services.button = 0 then
    (match !pending_vertical with
     | Some p when p.vr_active -> finish_vertical p
     | _ -> ());
  (* A new press also clears an unconsumed click from a canceled drag. *)
  drag_reset ();
  let readonly = readonly_block_target ev.Ui_services.target in
  if Ui_services.env_native_drag () && S.ready () && not readonly
     && ev.Ui_services.button = 0 && ev.Ui_services.buttons land 1 <> 0
  then arm_drag ev;
  if S.ready () then begin
    (* record which block's content the pointer went down on — including
       outside any block (clears the record) — and the editing uuid the
       mousedown is about to replace, so wildcard replays never write
       into that dying record. Mirrors the interactive exclusions
       on_click applies before enter_edit. *)
    let stale =
      match S.editing () with Some e -> e.S.uuid | None -> ""
    in
    let now = Ui_services.time_now () in
    last_block_mousedown :=
      (if readonly then ("", now, stale) else match
         closest
           "button, a, input, audio, video, details, summary, \
            sup.fn, [contenteditable=true], .cloze, \
            .cloze-revealed, .query-table, .image-resize, \
            .view-action-type, .ui-fenced-code-editor, \
            .asset-container, .video-embed-shell, .video-embed-frame, \
            .video-embed-resize-handle, .ls-comment-row"
           ev.Ui_services.target
       with
       | Some _ -> ("", now, stale)
       | None -> (
           match closest ".block-content" ev.Ui_services.target with
           | Some el ->
               ( Option.value (el.Ui_services.attr "data-blockid")
                   ~default:""
               , now, stale )
           | None -> (
               (* the add-block row appends a block then enters edit —
                  its uuid doesn't exist yet, so record a wildcard that
                  replays into the next edit landing *)
               match
                   closest ".block-add-button" ev.Ui_services.target
               with
               | Some _ -> ("*", now, stale)
               | None -> (
                   (* row padding lands inside .ls-block but outside
                      .block-content — the block it belongs to is still
                      the edit the click is about to start *)
                   match closest ".ls-block" ev.Ui_services.target with
                   | Some el ->
                       ( Option.value
                           (uuid_of_prefixed "ls-block-"
                              (el.Ui_services.id ()))
                           ~default:""
                       , now, stale )
                   | None -> ("", now, stale)))));
    last_block_click_seen := false;
    last_block_race_closed := false;
    (match !last_block_mousedown with
     (* Zoom can reopen the same UUID. The bullet is outside its text runs. *)
     | _ when closest ".bullet-container" ev.Ui_services.target <> None ->
         S.click_point := None
     | u, _, stale when u <> "" && u <> "*"
                        && (u <> stale || closest ".editor-wrapper" ev.Ui_services.target = None) ->
         let read_hit =
           let detail = ev.Ui_services.detail in
           let int name = Option.bind (detail name) int_of_string_opt in
           match detail "mathSourceTex", detail "mathSourceDisplay",
                 int "mathSourceOccurrence", int "mathSourceCount", int "mathSourceOffset" with
           | Some tex, Some display, Some occurrence, Some count, Some offset ->
               Some (S.Math_hit
                 Edit_runs.{tex; display = display = "true"; occurrence; count; offset})
           | _ -> Option.map (fun offset -> S.Text_hit { offset; source = A.display_title u })
                    (int "readSourceOffset")
         in
         S.click_point :=
           Some (u, now, ev.Ui_services.x, ev.Ui_services.y, read_hit);
         (* A later press in the same multi-click sequence supersedes the
            still-pending first press geometry, matching what a mounted
            editor does when the second press lands in a different word. *)
         (match !S.pending_focus, S.editing () with
          | Some request, Some editing
            when request.S.focus_uuid = u && editing.S.uuid = u
                 && Option.is_some request.S.focus_click ->
              request.S.focus_click <- Some (now, ev.Ui_services.x, ev.Ui_services.y)
          | _ -> ())
     | _ -> S.click_point := None);
    if S.editing () <> None then
    match
      closest ".editor-wrapper, .ui-fenced-code-editor"
        ev.Ui_services.target
    with
    | Some _ -> ()
    | None -> (
        match ev.Ui_services.target with
        | Some el when Popups_state.inside el -> ()
        | _ ->
            if Editor_commands.click_guard () then ()
            else if not (A.draft_contains_target ev.Ui_services.target) then begin
              (* A native press can open an editor before its queued
                 mousedown reaches this handler. Keep the editor opened by
                 that same control, including the add-block row whose whole
                 purpose is to stage the new editing surface and the matching
                 field occurrence. *)
              let activating_editor =
                match S.editing () with
                | None -> false
                | Some e ->
                    let matches selector attr value =
                      match closest selector ev.Ui_services.target with
                      | Some el -> el.Ui_services.attr attr = Some value
                      | None -> false
                    in
                    closest ".block-add-button" ev.Ui_services.target <> None
                    || (matches ".block-content" "data-blockid" e.S.uuid
                        && matches ".block-content" "data-edit-scope" e.S.scope)
                    || (match closest "[data-field-editor-scope]" ev.Ui_services.target with
                        | Some field ->
                            field.Ui_services.attr "data-field-editor-scope" = Some e.S.scope
                            && Option.for_all ((=) e.S.uuid) (field.attr "data-field-editor-uuid")
                        | None -> false)
              in
              if not activating_editor then A.schedule_blur_commit ()
            end)
  end

(* -- drag & drop (cljs components/block.cljs on-drag-start/
   block-drag-over/block-drop) -- *)

(* block drags run through the dnd-kit DragDropManager (Block_dnd). The
   document listeners below cover what the manager cannot see:

   - a native HTML5 dragstart on a [draggable] bullet would cancel the
     sensor activation and replay the old path, so it is suppressed;
     this listener installs before any pointerdown, meaning it runs
     ahead of the sensor's own document dragstart binding and hides the
     event from it via stopImmediatePropagation
   - OS file drops never produce a dnd-kit operation; keep the cljs
     handle-data-transfer-drop! "Files" branch as a native path *)

  end

let on_dragstart ev =
  if Ui_services.env_publishing () then () else begin
  match closest ".bullet-container" (ev.Ui_services.target) with
  | Some _ ->
      ev.Ui_services.prevent_default ();
      ev.Ui_services.stop_immediate ()
  | None -> ()

  end

let on_file_dragover (ev : Ui_services.ev) =
  if ev.Ui_services.has_files then ev.Ui_services.prevent_default ()

let installed = State_cell.Once.make ()

let install_once () =
  State_cell.Once.run installed (fun () ->
    List.iter (fun name ->
      Ui_services.dom_on_document_event ~capture:true name
        Runtime.observe_appearance_buttons)
      ["pointerdown"; "pointermove"; "pointerup"];
    if Ui_services.env_native_drag () then
      List.iter (fun name ->
        Ui_services.dom_on_document_event ~capture:true name
          Runtime.observe_appearance_buttons) ["keydown"; "keyup"];
    Ui_services.dom_on_document_event ~capture:true "keydown" on_global_key;
    Ui_services.dom_on_document_event ~capture:true "keydown" on_keydown;
    Ui_services.dom_on_document_event ~capture:true "paste" on_paste;
    Ui_services.dom_on_document_event ~capture:true "copy" on_copy;
    Ui_services.dom_on_document_event ~capture:true "cut" on_cut;
    Ui_services.dom_on_document_event ~capture:true "click" on_click;
    Ui_services.dom_on_document_event ~capture:true "mousedown"
      on_mousedown;
    if Ui_services.env_native_drag () then begin
      Ui_services.dom_on_document_event ~capture:true "pointermove"
        on_native_pointermove;
      Ui_services.dom_on_document_event ~capture:true "pointerup"
        on_native_pointerup;
      Ui_services.dom_on_document_event ~capture:true "pointercancel"
        (fun _ -> drag_cancel ());
      Ui_services.dom_on_document_event ~capture:true "blur"
        (fun _ -> drag_cancel ());
      Ui_services.dom_on_window_event "blur" (fun _ -> drag_cancel ())
    end;
    Ui_services.dom_on_document_event ~capture:true "ls:editor-insert"
      on_editor_insert;
    Ui_services.dom_on_document_event ~capture:true "dragstart" on_dragstart;
    Ui_services.dom_on_document_event ~capture:true "dragover"
      on_file_dragover;
    (* the file-drop listener is web-only (native drops arrive through
       platform_event "file-drop") — js_app installs it *)
    Block_dnd.install ();
    (* pointer-driven range selection (cljs block/selection.cljs) *)
    Ui_services.dom_on_document_event ~capture:true "pointerdown"
      (fun ev ->
        if
          not (Ui_services.env_publishing ()) && S.ready ()
          (* capture-phase listener fires before the CM wrapper's
             stopPropagation — fenced-code clicks must not start a
             block range selection (cljs clears selection instead) *)
          && closest ".ui-fenced-code-editor" (ev.Ui_services.target)
             = None
        then Block_selection.pointerdown ev);
    Ui_services.dom_on_document_event ~capture:true "pointermove"
      (fun ev -> if not (Ui_services.env_publishing ()) && S.ready () then Block_selection.pointermove ev);
    Ui_services.dom_on_document_event ~capture:true "pointerup"
      Block_selection.pointerup)
