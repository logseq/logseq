open Logseq

let tabs input =
  let total = int (member "count" input) and active = int (member "active" input) in
  let previous = int (member "previous" input) in
  let tab_gap = 2 and control_size = 20 and strip_padding = 4 in
  let minimum = 92 + tab_gap in
  let control = control_size + tab_gap in
  let count, limit, show_more, show_new = match member "width" input with
    | Json.Null -> 1, 180, false, true
    | value ->
        let room = int value - 2 * strip_padding + tab_gap in
        let overflow = total * minimum + control > room in
        let available = room - (if overflow then 2 else 1) * control in
        let count = min total (max 0 (available / minimum)) in
        let limit = if count = 0 then 180 else min 180 (available / count - tab_gap) in
        count, limit, overflow && room >= 2 * control, available >= 0 in
  let first = min (total - count) (max (active - count + 1) (min active previous)) in
  Json.Object ["first", num first; "count", num count; "limit", num limit;
               "showMore", Bool show_more; "showNew", Bool show_new]

let arrange input =
  let width = number (member "width" input) in
  let shares = Option.get (Json.as_array (member "shares" input)) |> Array.to_list |> List.map number in
  let sizes = Pane_motion.widths ~width shares in
  let round v = int_of_float (Float.round v) in
  Json.Array (Array.of_list (List.map (fun (x, w) ->
    Json.Array [| num (round x); num (round (x +. w) - round x) |])
    (Pane_motion.positions sizes)))

let canvas input =
  Json.String (if flag (member "tiled" input) then "panes"
    else if flag (member "tool" input) then "tool" else "single")

let () = define_layout "logseq.layout" ~tabs ~arrange ~canvas
