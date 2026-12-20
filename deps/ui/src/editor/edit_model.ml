(* Shared editing model for a block's rich-text source — pure functions,
   no platform code. The buffer is the exact db-stored string; all
   offsets are UNITS of the stored string — UTF-8 bytes under [Bytes]
   (native OCaml, test corpora), UTF-16 code units under [U16] (web,
   where db strings are already proper JS strings and DOM Range offsets
   count code units, so the conduit translates nothing). Semantics
   mirror Out's core/src/editor_view.ml, adapted to the db-version run
   layer in {!Edit_runs}.

   UTF-8 stepping level: every caret/selection/insert/delete operation
   clamps and steps on codepoint boundaries. Caret arrow movement treats
   common grapheme clusters as one unit — combining marks, variation
   selectors, emoji skin-tone modifiers, tag characters, ZWJ sequences,
   regional-indicator (flag) pairs and UAX #29 SpacingMark vowel signs.
   Prepend is not modeled. Deletion intentionally keeps the platform's
   narrower unit behavior for Indic vowel signs, matching macOS text
   controls. *)

module E = Edit_runs

(* --- UTF-8 codepoint / cluster boundaries --------------------------------- *)

(* Unit mode ([units]) selects what one OCaml char position means:
   [Bytes] — UTF-8 encoded text (native OCaml, test corpora);
   [U16] — proper JS strings (web: Melange strings are UTF-16, so one
   "char" is one code unit and astral codepoints span two). *)
type units = Block_document.units = Bytes | U16

(* does the unit at i continue a codepoint that started before it —
   UTF-8 continuation byte, or UTF-16 low surrogate *)
let is_cont u s i =
  let b = Char.code s.[i] in
  match u with
  | Bytes -> b land 0xC0 = 0x80
  | U16 -> b >= 0xDC00 && b <= 0xDFFF

(* unit length of the codepoint starting at i; malformed leading units
   decode as length 1 so stepping never loops *)
let cp_len u s i =
  let b = Char.code s.[i] in
  match u with
  | Bytes ->
    if b < 0x80 || b < 0xC2 then 1
    else if b < 0xE0 then 2
    else if b < 0xF0 then 3
    else if b < 0xF8 then 4
    else 1
  | U16 ->
    if b >= 0xD800 && b <= 0xDBFF && i + 1 < String.length s then 2
    else 1

let decode_cp u s i =
  let n = String.length s in
  let b = Char.code s.[i] in
  match u with
  | Bytes ->
    let cont k =
      if i + k < n then Char.code s.[i + k] land 0x3F else 0
    in
    if b < 0x80 || b < 0xC2 then b
    else if b < 0xE0 then (b land 0x1F) lsl 6 lor cont 1
    else if b < 0xF0 then
      (b land 0x0F) lsl 12 lor (cont 1 lsl 6) lor cont 2
    else if b < 0xF8 then
      (b land 0x07) lsl 18 lor (cont 1 lsl 12) lor (cont 2 lsl 6)
      lor cont 3
    else b
  | U16 ->
    if b >= 0xD800 && b <= 0xDBFF && i + 1 < n then
      0x10000 + ((b - 0xD800) lsl 10) + (Char.code s.[i + 1] - 0xDC00)
    else b

(* start offset of the codepoint whose last unit is at/left of c - 1 *)
let prev_cp u s c =
  let i = ref (c - 1) in
  while !i > 0 && is_cont u s !i do
    decr i
  done;
  !i

(* UAX #29 Grapheme_Cluster_Break=SpacingMark ranges (Unicode 16).
   Indic vowel signs such as U+093F occupy their own codepoint but must not
   acquire a caret boundary after their consonant base. *)
let spacing_mark_ranges = [|
  (0x903, 0x903); (0x93B, 0x93B); (0x93E, 0x940); (0x949, 0x94C);
  (0x94E, 0x94F); (0x982, 0x983); (0x9BF, 0x9C0); (0x9C7, 0x9C8);
  (0x9CB, 0x9CC); (0xA03, 0xA03); (0xA3E, 0xA40); (0xA83, 0xA83);
  (0xABE, 0xAC0); (0xAC9, 0xAC9); (0xACB, 0xACC); (0xB02, 0xB03);
  (0xB40, 0xB40); (0xB47, 0xB48); (0xB4B, 0xB4C); (0xBBF, 0xBBF);
  (0xBC1, 0xBC2); (0xBC6, 0xBC8); (0xBCA, 0xBCC); (0xC01, 0xC03);
  (0xC41, 0xC44); (0xC82, 0xC83); (0xCBE, 0xCBE); (0xCC1, 0xCC1);
  (0xCC3, 0xCC4); (0xCF3, 0xCF3); (0xD02, 0xD03); (0xD3F, 0xD40);
  (0xD46, 0xD48); (0xD4A, 0xD4C); (0xD82, 0xD83); (0xDD0, 0xDD1);
  (0xDD8, 0xDDE); (0xDF2, 0xDF3); (0xE33, 0xE33); (0xEB3, 0xEB3);
  (0xF3E, 0xF3F); (0xF7F, 0xF7F); (0x1031, 0x1031); (0x103B, 0x103C);
  (0x1056, 0x1057); (0x1084, 0x1084); (0x17B6, 0x17B6); (0x17BE, 0x17C5);
  (0x17C7, 0x17C8); (0x1923, 0x1926); (0x1929, 0x192B); (0x1930, 0x1931);
  (0x1933, 0x1938); (0x1A19, 0x1A1A); (0x1A55, 0x1A55); (0x1A57, 0x1A57);
  (0x1A6D, 0x1A72); (0x1B04, 0x1B04); (0x1B3E, 0x1B41); (0x1B82, 0x1B82);
  (0x1BA1, 0x1BA1); (0x1BA6, 0x1BA7); (0x1BE7, 0x1BE7); (0x1BEA, 0x1BEC);
  (0x1BEE, 0x1BEE); (0x1C24, 0x1C2B); (0x1C34, 0x1C35); (0x1CE1, 0x1CE1);
  (0x1CF7, 0x1CF7); (0xA823, 0xA824); (0xA827, 0xA827); (0xA880, 0xA881);
  (0xA8B4, 0xA8C3); (0xA952, 0xA952); (0xA983, 0xA983); (0xA9B4, 0xA9B5);
  (0xA9BA, 0xA9BB); (0xA9BE, 0xA9BF); (0xAA2F, 0xAA30); (0xAA33, 0xAA34);
  (0xAA4D, 0xAA4D); (0xAAEB, 0xAAEB); (0xAAEE, 0xAAEF); (0xAAF5, 0xAAF5);
  (0xABE3, 0xABE4); (0xABE6, 0xABE7); (0xABE9, 0xABEA); (0xABEC, 0xABEC);
  (0x11000, 0x11000); (0x11002, 0x11002); (0x11082, 0x11082); (0x110B0, 0x110B2);
  (0x110B7, 0x110B8); (0x1112C, 0x1112C); (0x11145, 0x11146); (0x11182, 0x11182);
  (0x111B3, 0x111B5); (0x111BF, 0x111BF); (0x111CE, 0x111CE); (0x1122C, 0x1122E);
  (0x11232, 0x11233); (0x112E0, 0x112E2); (0x11302, 0x11303); (0x1133F, 0x1133F);
  (0x11341, 0x11344); (0x11347, 0x11348); (0x1134B, 0x1134C); (0x11362, 0x11363);
  (0x113B9, 0x113BA); (0x113CA, 0x113CA); (0x113CC, 0x113CD); (0x11435, 0x11437);
  (0x11440, 0x11441); (0x11445, 0x11445); (0x114B1, 0x114B2); (0x114B9, 0x114B9);
  (0x114BB, 0x114BC); (0x114BE, 0x114BE); (0x114C1, 0x114C1); (0x115B0, 0x115B1);
  (0x115B8, 0x115BB); (0x115BE, 0x115BE); (0x11630, 0x11632); (0x1163B, 0x1163C);
  (0x1163E, 0x1163E); (0x116AC, 0x116AC); (0x116AE, 0x116AF); (0x1171E, 0x1171E);
  (0x11726, 0x11726); (0x1182C, 0x1182E); (0x11838, 0x11838); (0x11931, 0x11935);
  (0x11937, 0x11938); (0x11940, 0x11940); (0x11942, 0x11942); (0x119D1, 0x119D3);
  (0x119DC, 0x119DF); (0x119E4, 0x119E4); (0x11A39, 0x11A39); (0x11A57, 0x11A58);
  (0x11A97, 0x11A97); (0x11C2F, 0x11C2F); (0x11C3E, 0x11C3E); (0x11CA9, 0x11CA9);
  (0x11CB1, 0x11CB1); (0x11CB4, 0x11CB4); (0x11D8A, 0x11D8E); (0x11D93, 0x11D94);
  (0x11D96, 0x11D96); (0x11EF5, 0x11EF6); (0x11F03, 0x11F03); (0x11F34, 0x11F35);
  (0x11F3E, 0x11F3F); (0x1612A, 0x1612C); (0x16F51, 0x16F87);
|]

let in_ranges ranges cp =
  let rec search lo hi =
    if lo > hi then false
    else
      let mid = (lo + hi) / 2 in
      let first, last = ranges.(mid) in
      if cp < first then search lo (mid - 1)
      else if cp > last then search (mid + 1) hi
      else true
  in
  search 0 (Array.length ranges - 1)

(* codepoints that glue onto the preceding base in a cluster *)
let is_extender cp =
  (cp >= 0x0300 && cp <= 0x036F)       (* combining diacriticals *)
  || (cp >= 0x1AB0 && cp <= 0x1AFF)    (* combining marks ext. *)
  || (cp >= 0x1DC0 && cp <= 0x1DFF)
  || (cp >= 0x20D0 && cp <= 0x20FF)    (* combining marks for symbols *)
  || (cp >= 0xFE00 && cp <= 0xFE0F)    (* variation selectors *)
  || (cp >= 0xFE20 && cp <= 0xFE2F)
  || (cp >= 0x1F3FB && cp <= 0x1F3FF)  (* emoji skin-tone modifiers *)
  || (cp >= 0xE0020 && cp <= 0xE007F)  (* tag chars (subdivision flags) *)

let is_caret_extender cp = is_extender cp || in_ranges spacing_mark_ranges cp

let zwj = 0x200D

let is_ri cp = cp >= 0x1F1E6 && cp <= 0x1F1FF (* regional indicators *)

(* next caret position: one grapheme-ish cluster forward.
   ZWJ simplification: UAX #29 GB11 joins only Extended_Pictographic
   pairs across a ZWJ; here a ZWJ glues any two surrounding codepoints,
   which over-merges only on hand-typed stray ZWJs. *)
let next_off u s off =
  let n = String.length s in
  if off >= n then n
  else
    let i = ref (off + cp_len u s off) in
    if is_ri (decode_cp u s off) then (
      (* flags come in pairs: absorb at most one more RI *)
      if !i < n && is_ri (decode_cp u s !i) then
        i := !i + cp_len u s !i)
    else (
      let more = ref true in
      while !more && !i < n do
        let cp = decode_cp u s !i in
        if is_extender cp then i := !i + cp_len u s !i
        else if cp = zwj && !i + cp_len u s !i < n then (
          (* ZWJ joins the following codepoint into this cluster *)
          i := !i + cp_len u s !i;
          if !i < n then i := !i + cp_len u s !i)
        else more := false
      done);
    !i

(* count consecutive regional-indicator codepoints ending exactly at c *)
let count_ri_before u s c =
  let rec go p k =
    if p <= 0 then k
    else
      let q = prev_cp u s p in
      if is_ri (decode_cp u s q) then go q (k + 1)
      else k
  in
  go c 0

(* Caret navigation uses full grapheme-ish boundaries. Deletion keeps the
   platform's narrower unit behavior: macOS removes a trailing Indic vowel
   sign without also removing its consonant, but arrows must never stop
   between the two. *)
let next_caret_off u s off =
  let n = String.length s in
  if off >= n then n
  else
    let i = ref (off + cp_len u s off) in
    if is_ri (decode_cp u s off) then (
      if !i < n && is_ri (decode_cp u s !i) then
        i := !i + cp_len u s !i)
    else (
      let more = ref true in
      while !more && !i < n do
        let cp = decode_cp u s !i in
        if is_caret_extender cp then i := !i + cp_len u s !i
        else if cp = zwj && !i + cp_len u s !i < n then (
          i := !i + cp_len u s !i;
          if !i < n then i := !i + cp_len u s !i)
        else more := false
      done);
    !i

let prev_caret_off u s off =
  if off <= 0 then 0
  else
    let rec back c =
      if c <= 0 then 0
      else
        let cp_c = decode_cp u s c in
        if is_caret_extender cp_c || cp_c = zwj then back (prev_cp u s c)
        else
          let p = prev_cp u s c in
          let cp_p = decode_cp u s p in
          if cp_p = zwj then back p
          else if is_ri cp_p && count_ri_before u s c land 1 = 1 then back p
          else c
    in
    back (prev_cp u s off)

(* previous caret position: one cluster backward. A boundary at [c] is
   cluster-internal iff the codepoint STARTING at c is an extender or a
   ZWJ, or the codepoint ENDING at c is a ZWJ or an RI completing an
   odd-count RI run (flags pair left-to-right). *)
let prev_off u s off =
  if off <= 0 then 0
  else
    let rec back c =
      if c <= 0 then 0
      else
        let cp_c = decode_cp u s c in
        if is_extender cp_c || cp_c = zwj then back (prev_cp u s c)
        else
          let p = prev_cp u s c in
          let cp_p = decode_cp u s p in
          if cp_p = zwj then back p
          else if is_ri cp_p && count_ri_before u s c land 1 = 1 then
            back p
          else c
    in
    back (prev_cp u s off)

(* clamp to [0, len] and snap back to a codepoint boundary *)
let clamp_caret u s off =
  let n = String.length s in
  let off = max 0 (min n off) in
  if off < n && is_cont u s off then prev_cp u s off else off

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
  let off = clamp_caret u s off in
  let off = if off = n then prev_caret_off u s n
    else prev_caret_off u s (next_caret_off u s off) in
  let cls = selection_class u s off in
  let rec left i =
    if i = 0 then i else
    let p = prev_caret_off u s i in
    if selection_class u s p = cls then left p else i
  in
  let rec right i =
    if i < n && selection_class u s i = cls then right (next_caret_off u s i) else i
  in
  match cls, segment with
  | `Cluster, _ | `Cjk, None -> off, next_caret_off u s off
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
  ; version : int             (* bumped on every buffer change *)
  ; runs : E.run list         (* display runs over [source] *)
  ; units : units             (* what offsets count — see above *)
  ; caret : int               (* focus end; unit offset, codepoint-aligned *)
  ; folded_entry : bool      (* keep the read layout through pointer entry, dragging and typing *)
  ; caret_upstream : bool     (* use the preceding row at a shared wrap offset *)
  ; anchor : int option       (* selection anchor; None = collapsed *)
  ; pending_ref_closers : int  (* overtype remaining brackets after a UUID snaps the caret forward *)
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
let offset_of_utf16 m target =
  let n = String.length m.source in
  if target < 0 || target > n then None else
  match m.units with
  | U16 -> if target < n && is_cont U16 m.source target then None else Some target
  | Bytes ->
      let rec walk i pos =
        if pos = target then Some i
        else if i = n || pos > target then None
        else
          let width = cp_len Bytes m.source i in
          walk (i + width) (pos + if width = 4 then 2 else 1)
      in
      walk 0 0

let with_selection ?(keep_folded = false) m ~caret ~anchor =
  let document = Block_document.select m.units m.source m.document ~anchor ~caret in
  let same_point = caret = m.caret && Option.value m.anchor ~default:caret = caret
    && Option.value anchor ~default:caret = caret in
  let folded_entry = m.folded_entry && (keep_folded || same_point) in
  { m with document; caret; anchor; folded_entry }

let rebuild m transaction source ~caret ~anchor ~dirty =
  let document = Codemirror_ml_state.Transaction.state transaction in
  let next =
    { m with source; document; version = m.version + 1; runs = E.runs source
    ; folded_entry = m.folded_entry && Option.is_some dirty
    ; caret; caret_upstream = false; anchor; pending_ref_closers = 0
    ; pointer_anchor_upstream = None; composition = None; composition_text = ""
    ; lines = lines_of_source source; vertical_goal_x = None; dirty }
  in
  let next_caret = snap_ref next caret ~forward:true in
  let anchor = Option.map (fun off -> snap_ref next off ~forward:(off > caret)) anchor in
  with_selection next ~caret:next_caret ~anchor

let create ?(units = Bytes) source =
  { source
  ; document = Block_document.create units source
  ; version = 0
  ; runs = E.runs source
  ; units
  ; caret = 0
  ; folded_entry = false
  ; caret_upstream = false
  ; anchor = None
  ; pending_ref_closers = 0; pointer_anchor_upstream = None
  ; composition = None
  ; composition_text = ""
  ; lines = lines_of_source source
  ; vertical_goal_x = None
  ; dirty = None
  }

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
      List.fold_left (fun edge (r : E.run) ->
        let lo, hi = r.reveal in
        if r.kind <> E.Delim || anchor <= lo || anchor >= hi then edge
        else if edge = hi && r.end_off = hi then r.start_off
        else if edge = lo && r.start_off = lo then r.end_off
        else edge) off m.runs in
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
let splice m lo hi text =
  let lo = clamp_caret m.units m.source lo
  and hi = clamp_caret m.units m.source hi in
  let lo, hi = min lo hi, max lo hi in
  let lo, hi =
    if lo = hi then
      let off = snap_ref m lo ~forward:true in (off, off)
    else (snap_ref m lo ~forward:false, snap_ref m hi ~forward:true)
  in
  let transaction = Block_document.replace m.units m.source m.document lo hi text in
  let source = Block_document.project m.units m.source lo hi transaction in
  let inserted = String.length text in
  rebuild m transaction source ~caret:(lo + inserted) ~anchor:None
    ~dirty:(Some (lo, hi - lo, inserted))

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

(* Both character and word deletion can reach a hidden delimiter.
   The first press exposes it without changing the document. *)
let delete_span m lo hi =
  if m.folded_entry && List.exists (fun (r : E.run) ->
      r.kind = E.Delim && r.start_off < hi && lo < r.end_off
      && in_reveal m r.reveal) m.runs
  then { m with folded_entry = false }
  else splice m lo hi ""

let delete_backward m =
  match selection_range m with
  | Some (lo, hi) -> splice m lo hi ""
  | None -> (
      if m.caret <= 0 then m
      else
        match atomic_ending_at m m.caret with
        | Some r -> splice m r.start_off r.end_off ""
        | None ->
          delete_span m (prev_off m.units m.source m.caret) m.caret)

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
          delete_span m m.caret (next_off m.units m.source m.caret))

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
      | _ -> prev_caret_off m.units m.source m.caret)
  | Right -> (
      match selection_range m with
      | Some (_, hi) when not extend -> hi
      | _ -> next_caret_off m.units m.source m.caret)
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
  { (with_selection m ~caret ~anchor) with caret_upstream; pending_ref_closers = 0; pointer_anchor_upstream = None; vertical_goal_x = None }

let select ?(upstream = false) ?(pointer_selection = false) m ~anchor ~focus =
  let caret = snap_ref m (clamp_caret m.units m.source focus) ~forward:(focus > anchor) in
  (* The caller knows the hit row even when the line table is still pending. *)
  let anchor = Some (snap_ref m (clamp_caret m.units m.source anchor) ~forward:(anchor > focus)) in
  { (with_selection ~keep_folded:pointer_selection m ~caret ~anchor) with
    pending_ref_closers = 0
  ; pointer_anchor_upstream =
      if pointer_selection then Some (Option.value m.pointer_anchor_upstream ~default:m.caret_upstream)
      else None
  ; caret_upstream = upstream && caret = focus
  ; vertical_goal_x = None
  }

let select_all m =
  { (with_selection m ~anchor:(Some 0) ~caret:(String.length m.source)) with
    pending_ref_closers = 0; pointer_anchor_upstream = None
  ; caret_upstream = false; vertical_goal_x = None }

(* IMEs may insert both sides of a pair and leave the caret inside it.
   Prefer the longest matching sequence that straddles or ends at the caret. *)
let fullwidth_ref_patterns =
  [ {js|【【】】|js}; {js|【】【】|js}; {js|【【】|js}; {js|【】【|js}; {js|【【|js} ]

let normalize_fullwidth_ref ~insert_end m =
  let find pattern =
    let len = String.length pattern in
    let rec search start =
      if start < 0 || start + len < m.caret then None
      (* A previous opener can be on the left. Only closers or openers
         supplied by this edit may be consumed to the right of the caret. *)
      else if start + len <= insert_end && Str_util.starts_at m.source start pattern
      then Some (start, start + len)
      else search (start - String.length {js|【|js})
    in
    search (m.caret - String.length {js|【|js})
  in
  if has_selection m then m
  else match List.find_map find fullwidth_ref_patterns with
    | None -> m
    | Some (start, stop) ->
        let caret = start + 2 in
        select (splice m start stop "[[]]") ~anchor:caret ~focus:caret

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
  | Clear_selection -> { (with_selection m ~caret:m.caret ~anchor:None) with pending_ref_closers = 0; pointer_anchor_upstream = None }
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
