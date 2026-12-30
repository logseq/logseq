(* Block extensions run on the CodeMirror state shared by both hosts. Source
   editors never install them. The outliner owns saving and structural undo. *)
module Cm = Codemirror_ml_state
module State = Cm.Editor_state
module Selection = Cm.Editor_selection
module Range = Cm.Selection_range
module U = Cm.Utf16

let commands : (string * State.command, (string * State.command) list) Cm.Facet.t =
  Cm.Facet.define_list ~static:true ()

type action = Format of string | Cycle_todo
type binding = (string * bool) * action
let keymap : (binding, binding list) Cm.Facet.t = Cm.Facet.define_list ~static:true ()
let bind key shift action = Cm.Facet.of_ keymap ((key, shift), action)
let shortcut state ~shift key = List.assoc_opt (key, shift) (State.facet state keymap)
let enabled state = State.facet state commands <> []

let register id command = Cm.Facet.of_ commands (id, command)
let find state id = List.assoc_opt id (State.facet state commands)

let replace state dispatch ~from ~to_ ~anchor ~head text =
  let changes = Cm.Change_set.Edit
    { from; to_ = Some to_; insert = Some (Cm.Change_set.String text) } in
  let selection = Selection.single ~head anchor in
  dispatch (State.update state [Cm.Transaction.spec ~changes ~selection ~user_event:"input.format" ()]);
  true

let selected state =
  let range = Selection.main (State.selection state) in
  Range.from range, Range.to_ range

let matches state pos marker =
  let stop = pos + U.length marker in
  pos >= 0 && stop <= Cm.Text.length (State.doc state)
  && U.equal (State.slice_doc state ~from:pos ~to_:stop ()) marker

let wrap state dispatch ~from ~to_ ~select left inner right =
  let text = U.concat [left; inner; right] in
  let anchor = from + U.length left in
  let head = if select then anchor + U.length inner else from + U.length text in
  replace state dispatch ~from ~to_ ~anchor:(if select then anchor else head) ~head text

let toggle marker ~state ~dispatch =
  let from, to_ = selected state in
  let text = State.slice_doc state ~from ~to_ () in
  let length = U.length text and width = U.length marker in
  let space i = match U.get text i with
    | 9 | 10 | 12 | 13 | 32 -> true
    | _ -> false in
  let rec left i = if i < length && space i then left (i + 1) else i in
  let rec right i = if i > 0 && space (i - 1) then right (i - 1) else i in
  let start = left 0 in
  if length > 0 && start = length then
    wrap state dispatch ~from ~to_ ~select:true marker text marker
  else
    let stop = right length in
    let from = from + start and to_ = from + stop in
    let inner = U.sub text start (stop - start) in
    if matches state (from - width) marker && matches state to_ marker then
      replace state dispatch ~from:(from - width) ~to_:(to_ + width)
        ~anchor:(from - width) ~head:(to_ - width) inner
    else
      wrap state dispatch ~from ~to_ ~select:(from = to_) marker inner marker

let link ~state ~dispatch =
  let from, to_ = selected state in
  let text = State.slice_doc state ~from ~to_ () in
  let link, offset =
    match U.to_utf8_result text with
    | Ok url when Str_util.is_url url -> U.of_utf8 (Str_util.markdown_link ~label:"" url), 1
    | _ -> U.concat [U.of_utf8 "["; text; U.of_utf8 "]()"],
         (if from = to_ then 1 else U.length text + 3) in
  let head = from + offset in
  replace state dispatch ~from ~to_ ~anchor:head ~head link

let clear ~state ~dispatch =
  replace state dispatch ~from:0 ~to_:(Cm.Text.length (State.doc state)) ~anchor:0 ~head:0 U.empty

let pairs =
  [ "[", "]"; "{", "}"; "(", ")"; "`", "`"; "~", "~"; "*", "*"
  ; "_", "_"; "$", "$"; "^", "^"; "=", "="; "/", "/"; "+", "+" ]

let pair opener closer ~state ~dispatch =
  let from, to_ = selected state in
  let inner = State.slice_doc state ~from ~to_ () in
  wrap state dispatch ~from ~to_ ~select:true opener inner closer

let delete_pair ~state ~dispatch =
  let from, to_ = selected state in
  if from <> to_ || from = 0 || to_ = Cm.Text.length (State.doc state) then false
  else
    let text = State.slice_doc state ~from:(from - 1) ~to_:(to_ + 1) () in
    let paired (left, right) =
      U.get text 0 = Char.code left.[0] && U.get text 1 = Char.code right.[0] in
    if U.get text 0 <> Char.code '/' && (paired (":", ":") || List.exists paired pairs) then
      replace state dispatch ~from:(from - 1) ~to_:(to_ + 1)
        ~anchor:(from - 1) ~head:(from - 1) U.empty
    else false

let extension =
  let format key shift id marker =
    Cm.Extension.group [register id (toggle (U.of_utf8 marker)); bind key shift (Format id)] in
  let pairing (left, right) = register left (pair (U.of_utf8 left) (U.of_utf8 right)) in
  Cm.Extension.group
    ([ format "b" false "editor/bold" "**"; format "i" false "editor/italics" "*"
     ; format "h" true "editor/highlight" "=="; format "s" true "editor/strike-through" "~~"
     ; bind "enter" false Cycle_todo
     ; register "editor/insert-link" link; register "editor/clear-block" clear
     ; register "delete-pair" delete_pair ] @ List.map pairing pairs)
