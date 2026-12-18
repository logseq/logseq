type zone = Top | Nested | Sibling
type 'block target = 'block * zone
type 'block drop = 'block * 'block * zone

type ('context, 'block) t = ('context, 'block, 'block target) Drag_drop.t

let empty = Drag_drop.empty
let arm = Drag_drop.arm
let activate = Drag_drop.activate
let source = Drag_drop.source
let preview = Drag_drop.preview
let cancel = Drag_drop.cancel
let move ~context ~x ~y ~target state =
  Drag_drop.move ~distance:4. ~context ~x ~y ~target state
let consume_click = Drag_drop.consume_click

let release ~context ~target state =
  let state, drop = Drag_drop.release ~context ~target state in
  state, Option.map (fun (source, (target, zone)) -> source, target, zone) drop

(* Indentation is measured from the block content, past the bullet gutter. *)
let zone ~first ~left ~top ~x ~y =
  if first && Float.abs (y -. top) <= 16. then Top
  else if x -. left > 30. then Nested
  else Sibling

let zone_name = function Top -> "top" | Nested -> "nested" | Sibling -> "sibling"
