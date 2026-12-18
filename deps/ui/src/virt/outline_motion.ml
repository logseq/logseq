(* Shared by the web virtualizer and the native windowed outliner. *)

let journal_footer_height (section : Outliner_projection.section) =
  if section.page.page_outline_pending then
    Outliner_projection.journal_min_height -. Outliner_projection.estimated_heading_height
  else 200.

type motion = Steady | Fling | Settling

let fast_step ~distance ~height ~clipped ~previous =
  distance > height *. 0.08 || (previous && clipped)

let advance motion ~fast ~pending =
  if fast then Fling
  else if motion = Fling || (motion = Settling && pending) then Settling
  else Steady

let mount_limit = function Fling -> 0 | Settling -> 2 | Steady -> 32

(* Only fresh, unpinned rows consume the mounting budget. *)
let defer_row motion budget ~fresh =
  if not fresh then false
  else if motion = Fling || !budget = 0 then true
  else (decr budget; false)
