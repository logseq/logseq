(* A single owner across native decoders and embedded players. A late pause
   notification from the old player must never release its successor. *)
let current : (int * (unit -> unit)) option ref = ref None
let owner () = Option.map fst !current
let owns id = owner () = Some id

let release id =
  if owns id then current := None

let claim id pause =
  if not (owns id) then begin
    let previous = !current in
    current := Some (id, pause);
    Option.iter (fun (_, stop) -> stop ()) previous
  end

let corner ~width ~height ~scale =
  let open Lui_scene in
  let gap = min (16. *. scale) (min width height *. 0.05) in
  let w = min (320. *. scale) (min (width *. 0.45) (height *. 0.8)) in
  let h = w *. 9. /. 16. in
  rect (width -. gap -. w) (height -. gap -. h) w h
