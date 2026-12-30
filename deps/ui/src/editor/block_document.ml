(* The block owns a single CodeMirror document. LUI and the outliner consume
   its flat text and offsets in host units. No second undo stack: undo and
   redo include structural operations and belong to the outliner. *)
module Cm = Codemirror_ml_state
module State = Cm.Editor_state
module Selection = Cm.Editor_selection
module Range = Cm.Selection_range

type units = Bytes | U16
type t = State.t

(* Only LF is structural. Normalizing CRLF here would change stored text
   and invalidate selections and the offsets of every subsequent run. *)
let line_separator = Cm.Facet.of_ State.line_separator (Cm.Utf16.of_utf8 "\n")
let block = Cm.Compartment.create ()
let commands markup = if markup then Block_commands.extension else Cm.Extension.empty
let extensions markup = Cm.Extension.group [line_separator; Cm.Compartment.of_ block (commands markup)]
let rich = extensions true
let plain = extensions false

let configure markup state =
  let effects = [Cm.Compartment.reconfigure block (commands markup)] in
  Cm.Transaction.state (State.update state [Cm.Transaction.spec ~effects ()])

let encode units s =
  match units with
  | Bytes -> Cm.Utf16.of_utf8 s
  | U16 ->
      match Codemirror_unicode.Utf16.init (String.length s) (fun i -> Char.code s.[i]) with
      | Ok text -> text
      | Error _ -> invalid_arg "Invalid block code unit"

let create ~markup units source =
  State.create ~extensions:(if markup then rich else plain) ~doc:(Cm.Change_set.String (encode units source)) ()

let decode units doc =
  match units with
  | Bytes ->
      (match Cm.Text.to_utf8 doc with
       | Ok text -> text
       | Error _ -> invalid_arg "Invalid UTF-16 block document")
  | U16 ->
      let text = Cm.Text.to_string doc in
      String.init (Cm.Utf16.length text) (fun i -> Char.unsafe_chr (Cm.Utf16.get text i))

let utf8_width s i =
  let b = Char.code s.[i] in
  if b < 0xC2 then 1
  else if b < 0xE0 then 2
  else if b < 0xF0 then 3
  else if b < 0xF8 then 4
  else 1

(* Arguments are already clamped to scalar boundaries by the edit model.
   Count the shorter side for native text. ASCII and web offsets are free. *)
let position units source state off =
  let n = String.length source and length = Cm.Text.length (State.doc state) in
  if units = U16 || length = n then off
  else
    let rec count i stop total =
      if i = stop then total else
      let width = utf8_width source i in
      count (i + width) stop (total + if width = 4 then 2 else 1)
    in
    if off <= n / 2 then count 0 off 0 else length - count off n 0

let select units source state ~anchor ~caret =
  let current = Selection.main (State.selection state) in
  let head = position units source state caret in
  let start = match anchor with
    | Some a when a <> caret -> position units source state a
    | _ -> head in
  if Range.head current = head && Range.anchor current = start then state
  else
    let selection = Selection.single ~head start in
    Cm.Transaction.state (State.update state [Cm.Transaction.spec ~selection ()])

let replace units source state lo hi text =
  let from = position units source state lo in
  let stop = if hi = lo then from else position units source state hi in
  let insert = encode units text in
  let changes = Cm.Change_set.Edit
      {from; to_ = Some stop; insert = Some (Cm.Change_set.String insert)} in
  let selection = Selection.single (from + Cm.Utf16.length insert) in
  State.update state [Cm.Transaction.spec ~changes ~selection ()]

let splice source lo hi text =
  let before = Js.String.slice source ~start:0 ~end_:lo in
  let after = Js.String.slice source ~start:hi ~end_:(String.length source) in
  before ^ text ^ after

(* LUI needs a flat string. Project just the inserted text from the single
   replacement instead of transcoding every unchanged line on every key. *)
let project units source lo hi transaction =
  let result = ref source in
  Cm.Change_set.iter_changes (Cm.Transaction.changes transaction)
    (fun _ _ _ _ inserted ->
      result := splice source lo hi (decode units inserted));
  !result
