(* Shared editing model for a block's rich-text source — pure functions,
   no platform code. The buffer is the exact db-stored string; all
   offsets are UNITS of the stored string — UTF-8 bytes under [Bytes]
   (native OCaml, test corpora), UTF-16 code units under [U16] (web,
   where db strings are already proper JS strings and DOM Range offsets
   count code units, so the conduit translates nothing). Semantics
   mirror Out's core/src/editor_view.ml, adapted to the db-version run
   layer in {!Edit_runs}.

   Selection endpoints snap to scalar boundaries. Arrows step by extended
   grapheme cluster. Deletion intentionally uses narrower units so macOS
   backspace can remove an Indic vowel sign without its consonant. *)

module E = Edit_runs

(* --- UTF-8 codepoint / cluster boundaries --------------------------------- *)

(* Unit mode ([units]) selects what one OCaml char position means:
   [Bytes] — UTF-8 encoded text (native OCaml, test corpora);
   [U16] — proper JS strings (web: Melange strings are UTF-16, so one
   "char" is one code unit and astral codepoints span two). *)
include Block_text

(* Built on the first arrow move, shared until the source changes. *)
let boundaries units source =
  let collect metric text =
    let offsets = Dynarray.create () in
    Dynarray.add_last offsets 0;
    Moji.Grapheme.iter metric
      (fun span -> Dynarray.add_last offsets (Moji.offset_to_int span.stop)) text;
    Dynarray.to_array offsets
  in
  match units with
  | Bytes -> collect Moji.Bytes (Ui_unicode.of_utf8 source)
  | U16 -> collect Moji.Units (Ui_unicode.of_string_lossy source)

let caret_positions units source off =
  let off = clamp_caret units source off in
  Seq.cons off (Array.to_seq (boundaries units source) |> Seq.drop_while (fun i -> i <= off))

let step offsets ~backward off =
  let last = Array.length offsets - 1 in
  let rec search lo hi =
    if lo >= hi then lo
    else
      let mid = (lo + hi) / 2 in
      if offsets.(mid) < off || (not backward && offsets.(mid) = off)
      then search (mid + 1) hi
      else search lo mid
  in
  let i = search 0 (last + 1) in
  offsets.(if backward then max 0 (i - 1) else min last i)

let next_off units source = step (boundaries units source) ~backward:false
let prev_off units source = step (boundaries units source) ~backward:true
let next_caret_off = next_off


(* --- word boundaries -------------------------------------------------------- *)

type cp_class = Space | Word | Punct

let cp_class u s i =
  let cp = decode_cp u s i in
  if cp >= 0x80 then Word (* non-ASCII counts as word, same as Out *)
  else
    match Char.chr cp with
    | ' ' | '\t' | '\n' | '\r' -> Space
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> Word
    | _ -> Punct

let is_hard_break s i = s.[i] = '\n' || s.[i] = '\r'

let skip_word_spaces ~stop_at_line_end u s off =
  let n = String.length s in
  let rec skip i =
    if i < n && cp_class u s i = Space
       && not (stop_at_line_end && is_hard_break s i)
    then skip (i + cp_len u s i)
    else i
  in
  skip off

let word_right ?(skip_trailing_space = false) u s off =
  let n = String.length s in
  let i =
    if skip_trailing_space then off else skip_word_spaces ~stop_at_line_end:false u s off in
  if i >= n then n
  (* Word-start movement treats each hard line ending as its own stop. *)
  else if skip_trailing_space && is_hard_break s i then
    if s.[i] = '\r' && i + 1 < n && s.[i + 1] = '\n' then i + 2 else i + 1
  else
    let cls = cp_class u s i in
    let rec go j =
      if j < n && cp_class u s j = cls
         && not (skip_trailing_space && is_hard_break s j)
      then go (j + cp_len u s j)
      else j
    in
    let stop = go i in
    if skip_trailing_space then skip_word_spaces ~stop_at_line_end:true u s stop
    else stop

let word_left ?(line_endings = `Cross) u s off =
  let hard_stop p = line_endings <> `Cross && is_hard_break s p in
  let rec skip_spaces i =
    if i <= 0 then 0
    else
      let p = prev_cp u s i in
      if cp_class u s p = Space && not (hard_stop p)
      then skip_spaces p else i
  in
  let i = skip_spaces off in
  if i <= 0 then 0
  else
    let p = prev_cp u s i in
    if hard_stop p then
      (* Movement stops at the line start. Deletion can consume the line
         ending when the caret is already there. *)
      if line_endings = `Stay_on_line || i < off then i
      else if s.[p] = '\n' && p > 0 && s.[p - 1] = '\r' then p - 1
      else p
    else
      let cls = cp_class u s p in
      let rec go j =
        if j <= 0 then 0
        else
          let p = prev_cp u s j in
          if cp_class u s p = cls then go p else j
      in
      go i

(* Double-click selection is local to the clicked script. Only send the
   adjacent CJK text to the host dictionary, even in a very large block. *)
let selection_class u s i =
  let cp = decode_cp u s i in
  if (cp >= 0x3040 && cp <= 0x30ff) || (cp >= 0x3400 && cp <= 0x9fff)
     || (cp >= 0xf900 && cp <= 0xfaff) || (cp >= 0x20000 && cp <= 0x323af)
  then `Cjk
  else if (cp >= 0x2000 && cp <= 0x206f) || (cp >= 0x3000 && cp <= 0x303f)
       || (cp >= 0xff01 && cp <= 0xff0f) || (cp >= 0xff1a && cp <= 0xff20)
       || (cp >= 0xff3b && cp <= 0xff40) || (cp >= 0xff5b && cp <= 0xff65)
       || (cp >= 0x2600 && cp <= 0x27bf) || (cp >= 0x1f000 && cp <= 0x1faff)
  then `Cluster
  else `Text (cp_class u s i)

let word_bounds ?segment u s off =
  let n = String.length s in
  if n = 0 then 0, 0 else
  let offsets = boundaries u s in
  let previous = step offsets ~backward:true and next = step offsets ~backward:false in
  let off = clamp_caret u s off in
  let off = if off = n then previous n
    else previous (next off) in
  let cls = selection_class u s off in
  let rec left i =
    if i = 0 then i else
    let p = previous i in
    if selection_class u s p = cls then left p else i
  in
  let rec right i =
    if i < n && selection_class u s i = cls then right (next i) else i
  in
  match cls, segment with
  | `Cluster, _ | `Cjk, None -> off, next off
  | `Cjk, Some segment ->
      let lo, hi = left off, right off in
      let a, b = segment (String.sub s lo (hi - lo)) (off - lo) in
      if a < 0 || a > off - lo || b <= off - lo || b > hi - lo then
        invalid_arg "Word segment must contain its hit";
      lo + a, lo + b
  | `Text _, _ -> left off, right off

(* --- model ------------------------------------------------------------------ *)

type t =
  { source : string           (* flat projection for runs, LUI and persistence *)
  ; document : Block_document.t
  ; stops : int array option ref
  ; version : int             (* bumped on every buffer change *)
  ; runs : E.run list         (* display runs over [source] *)
  ; markup : bool             (* false keeps source text literal in the editor *)
  ; units : units             (* what offsets count — see above *)
  ; caret : int               (* focus end; unit offset, codepoint-aligned *)
  ; folded_entry : bool      (* keep the read layout through pointer entry, dragging and typing *)
  ; caret_upstream : bool     (* use the preceding row at a shared wrap offset *)
  ; anchor : int option       (* selection anchor; None = collapsed *)
  ; pending_closer : Block_pairs.pending
  ; pointer_anchor_upstream : bool option  (* row affinity at the start of a drag *)
  ; composition : (int * int) option
      (* IME marked range. Contract: composing text is NOT in [source];
         (start, stop) tracks where the marked text would sit so the
         view can underline it. Cleared on commit/cancel and on any
         buffer mutation. *)
  ; composition_text : string
  ; lines : (int * int) list
      (* visual line unit ranges [start, stop). Populated from '\n'
         breaks by default; the host overwrites via [set_lines] with
         wrapped-line ranges measured on the rendered run nodes. *)
  ; vertical_goal_x : int option
      (* transient horizontal goal for consecutive vertical caret moves;
         geometry units are host pixels and the value is never persisted *)
  ; dirty : (int * int * int) option
      (* dirty-span hint for the view's incremental line pass:
         Some (pos, deleted_len, inserted_len) from the last [splice]
         (offsets against the new source), None when the buffer changed
         non-locally (set_source) or only [lines] moved (set_lines). *)
  }

(* default line table: '\n'-separated source lines, '\n' itself belongs
   to the line it terminates *)
let lines_of_source s =
  let n = String.length s in
  let rec go lo acc =
    match Str_util.index_from s lo "\n" with
    | Some i -> go (i + 1) ((lo, i) :: acc)
    | None -> List.rev ((lo, n) :: acc)
  in
  go 0 []

let is_uuid_tag cls = List.mem "ed-tag-ref" (String.split_on_char ' ' cls)

let is_block_ref (r : E.run) =
  r.kind = E.Atomic && List.mem "ed-block-ref" (String.split_on_char ' ' r.cls)

let editable_page_ref (r : E.run) =
  r.kind = E.Atomic && r.page_ref_range = None
  && List.mem "ed-page-ref" (String.split_on_char ' ' r.cls)

let snap_ref m off ~forward =
  let rec find = function
    | [] -> off
    | (r : E.run) :: rest ->
        if r.start_off >= off then off
        else if off < r.end_off && (is_block_ref r || is_uuid_tag r.cls) then
          if forward then r.end_off else r.start_off
        else find rest
  in
  find m.runs

let next_word_start m =
  let target = word_right ~skip_trailing_space:true m.units m.source m.caret in
  let target = clamp_caret m.units m.source target in
  let snapped = snap_ref m target ~forward:true in
  (* Snapping past a collapsed reference can expose a new separator. *)
  if snapped > target then skip_word_spaces ~stop_at_line_end:true m.units m.source snapped
  else snapped

(* Plugins and CodeMirror address the logical document in UTF-16. Reject
   partial scalars instead of retargeting a plugin edit to nearby text. *)
let host_offset units source target =
  let n = String.length source in
  if target < 0 || target > n then None else
  match units with
  | U16 -> if target < n && is_cont U16 source target then None else Some target
  | Bytes ->
      let rec walk i pos =
        if pos = target then Some i
        else if i = n || pos > target then None
        else
          let width = cp_len Bytes source i in
          walk (i + width) (pos + if width = 4 then 2 else 1)
      in
      walk 0 0

let offset_of_utf16 m target = host_offset m.units m.source target

let with_selection ?(keep_folded = false) m ~caret ~anchor =
  let document = Block_document.select m.units m.source m.document ~anchor ~caret in
  let same_point = caret = m.caret && Option.value m.anchor ~default:caret = caret
    && Option.value anchor ~default:caret = caret in
  let folded_entry = m.folded_entry && (keep_folded || same_point) in
  { m with document; caret; anchor; folded_entry }

let rebuild m transaction source ~caret ~anchor ~dirty =
  let document = Codemirror_ml_state.Transaction.state transaction in
  let next =
    { m with source; document; stops = ref None; version = m.version + 1
    ; runs = Block_syntax.runs document source
    ; folded_entry = m.folded_entry && Option.is_some dirty
    ; caret; caret_upstream = false; anchor; pending_closer = `None
    ; pointer_anchor_upstream = None; composition = None; composition_text = ""
    ; lines = lines_of_source source; vertical_goal_x = None; dirty }
  in
  let next_caret = snap_ref next caret ~forward:true in
  let anchor = Option.map (fun off -> snap_ref next off ~forward:(off > caret)) anchor in
  with_selection next ~caret:next_caret ~anchor

let create ?(markup = true) ?(units = Bytes) source =
  let document = Block_document.create ~markup units source in
  { source; document
  ; stops = ref None
  ; version = 0
  ; runs = Block_syntax.runs document source
  ; markup
  ; units
  ; caret = 0
  ; folded_entry = false
  ; caret_upstream = false
  ; anchor = None
  ; pending_closer = `None; pointer_anchor_upstream = None
  ; composition = None
  ; composition_text = ""
  ; lines = lines_of_source source
  ; vertical_goal_x = None
  ; dirty = None
  }

let set_markup m markup =
  if m.markup = markup then m
  else
    let document = Block_document.configure markup m.document in
    let next =
      { m with markup; document; pending_closer = `None
      ; runs = Block_syntax.runs document m.source
      ; lines = lines_of_source m.source; vertical_goal_x = None }
    in
    let caret = snap_ref next next.caret ~forward:true in
    let anchor = Option.map (fun off ->
      if off = next.caret then caret
      else snap_ref next off ~forward:(off > caret)) next.anchor in
    with_selection next ~caret ~anchor

(* External replacement preserves offsets in the unchanged prefix/suffix. *)
let set_source m source =
  let old_len = String.length m.source and new_len = String.length source in
  let limit = min old_len new_len in
  let rec prefix i =
    if i < limit && m.source.[i] = source.[i] then prefix (i + 1) else i
  in
  let prefix = prefix 0 in
  let rec suffix i =
    if i < limit - prefix
       && m.source.[old_len - i - 1] = source.[new_len - i - 1]
    then suffix (i + 1) else i
  in
  let suffix = suffix 0 in
  let remap off =
    let off =
      if off < prefix then off
      else if off >= old_len - suffix then off + new_len - old_len
      else min off (new_len - suffix)
    in
    clamp_caret m.units source off
  in
  let caret = remap m.caret in
  let anchor = Option.map remap m.anchor in
  let transaction = Block_document.replace m.units m.source m.document 0 old_len source in
  rebuild m transaction source ~caret ~anchor ~dirty:None

let selection_range m =
  match m.anchor with
  | Some a when a <> m.caret ->
      Some (min a m.caret, max a m.caret)
  | _ -> None

let has_selection m = Option.is_some (selection_range m)

(* --- line geometry -----------------------------------------------------------
   Line membership is unit-range arithmetic over [lines]; the host owns
   actual line breaking and feeds wrapped ranges back via [set_lines]. *)

let rec shared_line_end off = function
  | (_, hi) :: ((next, _) :: _ as rest) ->
      if hi < off then shared_line_end off rest else hi = off && next = off
  | _ -> false

(* wrapped ranges replace the line table wholesale — no dirty span to
   preserve, the view falls back to a full pass *)
let set_lines m lines =
  if m.dirty = None && m.lines = lines then m
  else { m with lines; dirty = None
       ; caret_upstream = m.caret_upstream && shared_line_end m.caret lines }

(* A hard line has its own end offset. At a soft wrap the next row
   shares that offset with the preceding row. *)
let caret_line m =
  let rec go i = function
    | [] -> max 0 (List.length m.lines - 1)
    | (_, hi) :: ((next, _) :: _ as tl)
      when m.caret = hi && hi = next && not m.caret_upstream ->
        go (i + 1) tl
    | (lo, hi) :: _ when m.caret >= lo && m.caret <= hi -> i
    | _ :: tl -> go (i + 1) tl
  in
  go 0 m.lines

let first_line m = caret_line m = 0
let last_line m = caret_line m = List.length m.lines - 1

let line_bounds_at m off =
  let rec go = function
    | [] -> None
    | (_, hi) :: ((next, _) :: _ as tl) when off = hi && hi = next -> go tl
    | (lo, hi) :: _ when off >= lo && off <= hi -> Some (lo, hi)
    | _ :: tl -> go tl
  in
  match go m.lines with
  | Some b -> b
  | None -> (0, String.length m.source)

let line_bounds m =
  match List.nth_opt m.lines (caret_line m) with
  | Some b -> b
  | None -> (0, String.length m.source)

(* --- reveal ------------------------------------------------------------------
   Typora rule: delimiters show grey and atomic runs expand to raw
   source while the caret (or an active selection) touches their reveal
   range. *)

let in_reveal ?(include_start = true) m (lo, hi) =
  let inside off = (off > lo || (include_start && off = lo)) && off < hi in
  match m.anchor, m.pointer_anchor_upstream with
  | Some anchor, Some _ -> inside anchor
  | _ ->
      inside m.caret ||
      (match selection_range m with
       | Some (s, e) -> s < hi && e > lo
       | None -> false)

let delim_shown m (r : E.run) =
  (* An upstream caret at the opening edge still belongs to the row
     before the construct. A selection inside it can still reveal it. *)
  let upstream = Option.value m.pointer_anchor_upstream ~default:m.caret_upstream in
  r.kind = E.Delim && not m.folded_entry && in_reveal ~include_start:(not upstream) m r.reveal

(* Opening the source must not displace the glyph that was hit. Keep
   the same layout during a drag so the pointer tracks the same text. *)
let at_read_hit m =
  if List.exists (delim_shown m) m.runs then {m with folded_entry = true}
  else m

let atomic_expanded m (r : E.run) =
  r.kind = E.Atomic
  && not (is_uuid_tag r.cls)
  && not (is_block_ref r)
  && (editable_page_ref r || in_reveal m r.reveal)

(* A pointer cannot split a page delimiter or leave half of a collapsed
   link selected. Keyboard moves still reach each editable character. *)
let pointer_offset ?(extend = false) m off =
  (* A margin hit can include a zero-width delimiter. Keep the moving
     edge inside the markup when the drag started inside it. *)
  let off =
    if not (extend && m.folded_entry) then off
    else
      let anchor = Option.value m.anchor ~default:m.caret in
      (* Resolve outer delimiters first, including nested closers. *)
      let adjust edge (r : E.run) =
        let lo, hi = r.reveal in
        if r.kind <> E.Delim || anchor <= lo || anchor >= hi then edge
        else if edge = hi && r.end_off = hi then r.start_off
        else if edge = lo && r.start_off = lo then r.end_off
        else edge in
      List.fold_left adjust off (if off > anchor then List.rev m.runs else m.runs) in
  match List.find_opt (fun (r : E.run) ->
    r.kind = E.Atomic && r.start_off < off && off < r.end_off) m.runs with
  | Some r when editable_page_ref r ->
      max (r.start_off + 2) (min (r.end_off - 2) off)
  | Some r when extend && not (atomic_expanded m r) ->
      if Option.value m.anchor ~default:m.caret <= r.start_off then r.end_off
      else r.start_off
  | _ -> off

let revealed_delims m =
  List.filter (delim_shown m) m.runs

(* --- structural signature ----------------------------------------------------
   Skip-rebuild token for the view: changes only when the run splitting
   changes — typing inside a Plain run keeps it stable (offsets and
   text are intentionally excluded), caret/selection never enter it. *)

let shape m =
  let run_t (r : E.run) =
    match r.kind with
    | E.Plain -> "p" ^ r.cls
    | E.Delim -> "d" ^ r.cls
    | E.Atomic -> "a" ^ r.cls ^ ":" ^ r.display
  in
  String.concat "|" (List.map run_t m.runs)

(* --- mutations ---------------------------------------------------------------- *)

(* replace source[lo, hi) with [text]; caret lands at end of insert.
   [text] must share [source]'s unit representation — the conduit hands
   over host text already in the model's units. *)
let edit_range m lo hi =
  let lo = clamp_caret m.units m.source lo
  and hi = clamp_caret m.units m.source hi in
  let lo, hi = min lo hi, max lo hi in
  if lo = hi then
    let off = snap_ref m lo ~forward:true in off, off
  else snap_ref m lo ~forward:false, snap_ref m hi ~forward:true

let splice m lo hi text =
  let lo, hi = edit_range m lo hi in
  let transaction = Block_document.replace m.units m.source m.document lo hi text in
  let source = Block_document.project m.units m.source lo hi transaction in
  let inserted = String.length text in
  rebuild m transaction source ~caret:(lo + inserted) ~anchor:None
    ~dirty:(Some (lo, hi - lo, inserted))

(* Commands own their selection in the resulting document. Convert offsets
   only at the host boundary and publish the edit once, including its caret. *)
let apply_command m transaction =
  let module Cm = Codemirror_ml_state in
  let offset source doc pos =
    if m.units = Bytes && String.length source = Cm.Text.length doc then pos
    else match host_offset m.units source pos with
    | Some n -> n
    | None -> invalid_arg "Block command split a scalar"
  in
  let selection = Cm.Editor_selection.main (Cm.Transaction.new_selection transaction) in
  let doc = Cm.Transaction.new_doc transaction in
  let current = Cm.Editor_state.doc m.document in
  let changes = Cm.Transaction.changes transaction in
  let first = ref None and last = ref (0, 0) in
  Cm.Change_set.iter_changed_ranges changes (fun a b c d ->
    if !first = None then first := Some (a, c);
    last := (b, d));
  match !first with
  | None ->
      with_selection { m with document = Cm.Transaction.state transaction }
        ~caret:(offset m.source doc (Cm.Selection_range.head selection))
        ~anchor:(Some (offset m.source doc (Cm.Selection_range.anchor selection)))
  | Some (start, from) ->
      let stop, to_ = !last in
      let lo = offset m.source current start and hi = offset m.source current stop in
      let text = Block_document.decode m.units (Cm.Text.slice doc ~from ~to_ ()) in
      let source = Block_document.splice m.source lo hi text in
      let caret = offset source doc (Cm.Selection_range.head selection) in
      let anchor = offset source doc (Cm.Selection_range.anchor selection) in
      let anchor =
        if anchor <> caret || caret <> lo + String.length text then Some anchor else None in
      rebuild m transaction source ~caret ~anchor
        ~dirty:(Some (lo, hi - lo, String.length text))

let run m (command : Codemirror_ml_state.Editor_state.command) =
  let result = ref m in
  let dispatch tr = result := apply_command m tr in
  ignore (command ~state:m.document ~dispatch);
  !result

let run_command id m =
  if Option.is_some m.composition then m else
  match Block_commands.find m.document id with
  | None -> m
  | Some command -> run m command

let close_reference m at =
  match Block_completion.get m.document with
  | Some rules when Option.is_none m.composition && at >= 0 && at <= String.length m.source ->
      run m (rules.close_reference ~at:(Block_document.position m.units m.source m.document at))
  | _ -> m

let complete m lo hi text ~back =
  match Block_completion.get m.document with
  | None -> m
  | Some _ when Option.is_some m.composition -> m
  | Some rules ->
      let lo, hi = edit_range m lo hi in
      let pos = Block_document.position m.units m.source m.document in
      let text = Block_document.encode m.units text in
      run m (rules.replace ~from:(pos lo) ~to_:(pos hi) ~text ~back)

let complete_block m source ~caret =
  match Block_completion.get m.document with
  | Some rules when Option.is_none m.composition ->
      let text = Block_document.encode m.units source in
      let length = Codemirror_ml_state.Utf16.length text in
      let caret = clamp_caret m.units source caret in
      let head = Block_text.position m.units source ~length caret in
      let to_ = Codemirror_ml_state.Text.length (Codemirror_ml_state.Editor_state.doc m.document) in
      run m (rules.replace ~from:0 ~to_ ~text ~back:(length - head))
  | _ -> m

let insert_text m text =
  match selection_range m with
  | Some (lo, hi) -> splice m lo hi text
  | None -> splice m m.caret m.caret text

(* atomic run whose boundary the caret sits on, for unit deletes *)
let atomic_ending_at m off =
  List.find_opt
    (fun (r : E.run) -> r.kind = E.Atomic && r.end_off = off)
    m.runs

let atomic_starting_at m off =
  List.find_opt
    (fun (r : E.run) -> r.kind = E.Atomic && r.start_off = off)
    m.runs

(* Reveal a concealed delimiter before a deletion crosses it. *)
let delete_span m lo hi =
  if m.folded_entry && List.exists (fun (r : E.run) ->
      r.kind = E.Delim && r.start_off < hi && lo < r.end_off
      && in_reveal m r.reveal) m.runs
  then { m with folded_entry = false }
  else splice m lo hi ""

let caret_step ~backward m =
  let offsets =
    match !(m.stops) with
    | Some offsets -> offsets
    | None ->
        let offsets = boundaries m.units m.source in
        m.stops := Some offsets;
        offsets
  in
  step offsets ~backward m.caret

(* Keep the editor's scalar deletion for Indic scripts, including vowel
   signs. Navigation and transposition still use the whole grapheme. *)
let deletion_target ~backward m =
  let pos = if backward then prev_cp m.units m.source m.caret else m.caret in
  let indic i =
    let cp = decode_cp m.units m.source i in
    cp >= 0x0900 && cp <= 0x0DFF
  in
  if backward && pos > 0 && decode_cp m.units m.source pos = 0x200D
     && indic (prev_cp m.units m.source pos) then
    prev_cp m.units m.source pos
  else if indic pos then
    if backward then pos else pos + cp_len m.units m.source pos
  else caret_step ~backward m

(* NB: a caret strictly inside an atomic run deletes raw text —
   the run is already expanded to raw source there; the unit delete
   applies only when the caret sits on the run's boundary *)

let delete_backward m =
  match selection_range m with
  | Some (lo, hi) -> splice m lo hi ""
  | None -> (
      if m.caret <= 0 then m
      else
        match atomic_ending_at m m.caret with
        | Some r -> splice m r.start_off r.end_off ""
        | None ->
          delete_span m (deletion_target ~backward:true m) m.caret)

let delete_forward m =
  match selection_range m with
  | Some (lo, hi) -> splice m lo hi ""
  | None -> (
      let n = String.length m.source in
      if m.caret >= n then m
      else
        match atomic_starting_at m m.caret with
        | Some r -> splice m r.start_off r.end_off ""
        | None ->
          delete_span m m.caret (deletion_target ~backward:false m))

let delete_word_backward ?(separate_line_endings = false) m =
  match selection_range m with
  | Some (lo, hi) -> splice m lo hi ""
  | None -> (
      if m.caret <= 0 then m
      else
        match atomic_ending_at m m.caret with
        | Some r -> splice m r.start_off r.end_off ""
        | None ->
          let line_endings = if separate_line_endings then `Consume else `Cross in
          let target = word_left ~line_endings m.units m.source m.caret in
          delete_span m target m.caret)

let delete_word_forward ?(to_next_word_start = false) m =
  match selection_range m with
  | Some (lo, hi) -> splice m lo hi ""
  | None -> (
      let n = String.length m.source in
      if m.caret >= n then m
      else
        let target =
          match atomic_starting_at m m.caret with
          | Some r when to_next_word_start ->
              skip_word_spaces ~stop_at_line_end:true m.units m.source r.end_off
          | Some r -> r.end_off
          | None when to_next_word_start -> next_word_start m
          | None -> word_right m.units m.source m.caret
        in
        delete_span m m.caret target)

(* --- caret movement ----------------------------------------------------------- *)

type dir =
  | Left | Right | Up | Down
  | Home | End | Doc_start | Doc_end
  | Word_left | Word_left_in_line | Word_right | Next_word_start

let move_target m d ~extend =
  match d with
  | Left -> (
      (* plain arrow collapses selection to its left edge; shift+arrow
         steps the focus like native editors *)
      match selection_range m with
      | Some (lo, _) when not extend -> lo
      | _ -> caret_step ~backward:true m)
  | Right -> (
      match selection_range m with
      | Some (_, hi) when not extend -> hi
      | _ -> caret_step ~backward:false m)
  | Word_left -> word_left m.units m.source m.caret
  | Word_left_in_line -> word_left ~line_endings:`Stay_on_line m.units m.source m.caret
  | Word_right -> word_right m.units m.source m.caret
  | Next_word_start -> next_word_start m
  | Home -> fst (line_bounds m)
  | End -> snd (line_bounds m)
  | Doc_start -> 0
  | Doc_end -> String.length m.source
  | Up | Down -> m.caret (* host resolves vertical moves via
                          caret-rect/offset-at — see set_lines *)

let clear_vertical_goal m =
  if m.vertical_goal_x = None then m else { m with vertical_goal_x = None }

let set_vertical_goal m x = { m with vertical_goal_x = Some x }

let move ?(keep_end_row = false) m d ~extend =
  let target = move_target m d ~extend in
  let caret =
    match d with
    | Next_word_start -> target
    | _ ->
        snap_ref m (clamp_caret m.units m.source target)
          ~forward:(match d with
            | Right | Word_right | End | Doc_end | Down -> true
            | _ -> false)
  in
  let anchor =
    if extend then Some (Option.value m.anchor ~default:m.caret)
    else None
  in
  let caret_upstream = keep_end_row && d = End && caret = target
                       && shared_line_end caret m.lines in
  { (with_selection m ~caret ~anchor) with caret_upstream; pending_closer = `None; pointer_anchor_upstream = None; vertical_goal_x = None }

let select ?(upstream = false) ?(pointer_selection = false) m ~anchor ~focus =
  let caret = snap_ref m (clamp_caret m.units m.source focus) ~forward:(focus > anchor) in
  (* The caller knows the hit row even when the line table is still pending. *)
  let anchor = Some (snap_ref m (clamp_caret m.units m.source anchor) ~forward:(anchor > focus)) in
  { (with_selection ~keep_folded:pointer_selection m ~caret ~anchor) with
    pending_closer = `None
  ; pointer_anchor_upstream =
      if pointer_selection then Some (Option.value m.pointer_anchor_upstream ~default:m.caret_upstream)
      else None
  ; caret_upstream = upstream && caret = focus
  ; vertical_goal_x = None
  }

let select_all m =
  { (with_selection m ~anchor:(Some 0) ~caret:(String.length m.source)) with
    pending_closer = `None; pointer_anchor_upstream = None
  ; caret_upstream = false; vertical_goal_x = None }

let fullwidth_opener m text =
  Option.bind (Block_pairs.get m.document) (fun rules ->
    let lo, hi = Option.value (selection_range m) ~default:(m.caret, m.caret) in
    rules.fullwidth_opener ~source:m.source ~lo ~hi text)

let normalize_fullwidth_ref ~insert_end m =
  if has_selection m then m else
  match Block_pairs.get m.document with
  | None -> m
  | Some rules ->
      match rules.fullwidth_ref ~source:m.source ~caret:m.caret ~insert_end with
      | None -> m
      | Some (start, stop) -> complete m start stop "[[]]" ~back:2

let type_text ~popup m text =
  if Option.is_some m.composition then m else
  match Block_pairs.get m.document with
  | None -> insert_text m text
  | Some rules ->
      let lo, hi = match selection_range m with
        | Some range -> range
        | None -> m.caret, m.caret in
      match rules.classify ~source:m.source ~lo ~hi ~pending:m.pending_closer ~popup text with
      | Consume pending_closer -> { m with pending_closer }
      | Skip -> select m ~anchor:(lo + 1) ~focus:(lo + 1)
      | (Literal | Wrap _) as action ->
          let next = match action with
            | Literal -> insert_text m text
            | Wrap command -> run m command
            | _ -> assert false in
          let pending_closer = rules.after_input ~source:next.source ~lo ~hi ~caret:next.caret ~wrapped:(action <> Literal) text in
          if pending_closer = next.pending_closer then next else { next with pending_closer }

(* --- IME composition -----------------------------------------------------------
   Contract: the conduit does NOT insert marked text into [source];
   the model tracks the virtual [start, stop) range the marked text
   will occupy. The view splices a preview over the original selection;
   only [composition_commit] replaces that selection in [source]. *)

let composing m = Option.is_some m.composition
let composition_range m = m.composition

(* Keep the committed source and selection intact until compositionend.
   A cancelled composition must not delete the selected text. *)
let composition_begin m off =
  let off =
    match selection_range m with
    | Some (lo, _) -> lo
    | None -> clamp_caret m.units m.source off
  in
  { m with composition = Some (off, off); composition_text = "" }

let composition_update m ~text =
  match m.composition with
  | Some (start, _) ->
      { m with composition = Some (start, start + String.length text)
             ; composition_text = text }
  | None -> m

let composition_commit m text =
  match m.composition with
  | Some _ when text = "" ->
      { m with composition = None; composition_text = "" }
  | Some (start, _) ->
      let stop = match selection_range m with Some (_, hi) -> hi | None -> start in
      splice m start stop text
  | None -> insert_text m text

let composition_cancel m = { m with composition = None; composition_text = "" }

(* The view paints preedit text without publishing it to block/title. *)
let display_model m =
  match m.composition with
  | Some (start, stop) when m.composition_text <> "" ->
      let hi = match selection_range m with Some (_, hi) -> hi | None -> start in
      let preview = splice m start hi m.composition_text in
      { preview with composition = Some (start, stop) }
  | _ -> m

(* --- keymap --------------------------------------------------------------------
   [key_event -> edit_action]; the platform conduit collects raw keys
   (DOM key names: "ArrowLeft", "Backspace", "Enter", ...), the model
   decides. Structural intents (SplitBlock, Merge_prev, Indent, Outdent)
   are returned for the caller to route to the db tx layer — [apply]
   leaves them alone. *)

type key_event =
  { key : string; shift : bool; alt : bool; meta : bool; ctrl : bool
  ; synthetic : bool }

let key_ev ?(shift = false) ?(alt = false) ?(meta = false)
    ?(ctrl = false) ?(synthetic = false) key =
  { key; shift; alt; meta; ctrl; synthetic }

type delete_kind =
  | D_backward | D_forward
  | D_word_backward | D_word_forward
  | D_selection

type edit_action =
  | Pass
  | Caret_move of dir
  | Select_move of dir
  | Select_all
  | Clear_selection
  | Delete of delete_kind
  | Insert_text of string
  | SplitBlock            (* caller: split block at caret via db tx *)
  | Merge_prev            (* backspace at offset 0 — merge into prev *)
  | Indent | Outdent
  | Cancel

let keymap m ev : edit_action =
  if composing m then Pass (* IME owns keys while a composition is live *)
  else
    let cmd = ev.meta || ev.ctrl in
    let mv d = if ev.shift then Select_move d else Caret_move d in
    match ev.key with
    | "ArrowLeft" ->
        mv (if ev.alt then Word_left else if ev.meta then Home else Left)
    | "ArrowRight" ->
        mv (if ev.alt then Word_right else if ev.meta then End else Right)
    | "ArrowUp" -> mv (if ev.meta then Doc_start else Up)
    | "ArrowDown" -> mv (if ev.meta then Doc_end else Down)
    | "Home" -> mv (if ev.meta then Doc_start else Home)
    | "End" -> mv (if ev.meta then Doc_end else End)
    | "Backspace" ->
        if has_selection m then Delete D_selection
        else if ev.alt then Delete D_word_backward
        else if m.caret = 0 && not (ev.shift || cmd) then Merge_prev
        else Delete D_backward
    | "Delete" ->
        if has_selection m then Delete D_selection
        else if ev.alt then Delete D_word_forward
        else Delete D_forward
    | "Enter" -> if ev.shift || cmd then Pass else SplitBlock
    | "Tab" -> if ev.shift then Outdent else Indent
    | "Escape" -> Cancel
    | "a" | "A" when cmd -> Select_all
    | _ -> Pass

(* apply the buffer-local actions; routed intents are identity here *)
let apply m a =
  match a with
  | Caret_move (Up | Down) | Select_move (Up | Down) -> m (* host *)
  | Caret_move d -> move m d ~extend:false
  | Select_move d -> move m d ~extend:true
  | Select_all -> select_all m
  | Clear_selection -> { (with_selection m ~caret:m.caret ~anchor:None) with pending_closer = `None; pointer_anchor_upstream = None }
  | Delete D_backward -> delete_backward m
  | Delete D_forward -> delete_forward m
  | Delete D_word_backward -> delete_word_backward m
  | Delete D_word_forward -> delete_word_forward m
  | Delete D_selection -> (
      match selection_range m with
      | Some (lo, hi) -> splice m lo hi ""
      | None -> m)
  | Insert_text t -> insert_text m t
  | SplitBlock | Merge_prev | Indent | Outdent | Cancel | Pass -> m

let handle_key m ev : t * edit_action =
  let a = keymap m ev in
  (apply m a, a)
