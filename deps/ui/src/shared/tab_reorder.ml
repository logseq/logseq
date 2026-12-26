(* Tab reordering shared by workspace, view and sidebar tabs. The grabbed tab follows the pointer within the strip;
   the tabs it crosses slide over by one slot. Only the final drop changes
   the underlying order. *)

type rect = float * float * float * float

let listen_for_escape ~scope ~active ~cancel =
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "keydown" (fun event ->
    if event.key = Some "Escape" && active () then begin
      event.prevent_default ();
      event.stop_propagation ();
      cancel ()
    end)

type preview = {
  from_index : int;
  to_index : int;
  offset : float;
  shift : float;
}

(* Use the leading edge, so grabbing near either end gives the same
   crossing point. *)
let preview ~gap ~source ~delta (slots : rect array) =
  let left, _, width, _ = slots.(source) in
  let first, _, _, _ = slots.(0) in
  let last, _, last_width, _ = slots.(Array.length slots - 1) in
  let offset = Float.max (first -. left)
      (Float.min (last +. last_width -. left -. width) delta) in
  let target = ref source in
  Array.iteri (fun i (start, _, w, _) ->
    let mid = start +. w /. 2. in
    if i < source && left +. offset < mid then target := min !target i
    else if i > source && left +. width +. offset > mid then target := i)
    slots;
  { from_index = source; to_index = !target; offset; shift = width +. gap }

let offset index = function
  | Some p when index = p.from_index -> p.offset
  | Some p when p.from_index < index && index <= p.to_index -> -.p.shift
  | Some p when p.to_index <= index && index < p.from_index -> p.shift
  | _ -> 0.

let motion ?(axis = `horizontal) ~animate_idle_layout (index : int Signal.signal) (preview : preview option Signal.signal) tab =
  let lifted index = function
    | Some p when p.from_index = index -> 1
    | _ -> 0 in
  (* Web animates relative offsets via CSS. Native includes those offsets
     in layout transitions, so the grabbed tab must opt out there. *)
  let css = Ui_services.env_css_animations () in
  let edge, prop = match axis with
    | `horizontal -> "left", Lui_protocol.InsetLeft
    | `vertical -> "top", Lui_protocol.InsetTop in
  let still = edge ^ " 0ms" in
  let transition index = function
    | _ when Ui_services.env_reduced_motion () -> still
    | None -> if animate_idle_layout then "layout 300ms ease-in-out" else still
    | Some p when p.from_index = index -> if css then "layout 130ms ease-out" else still
    | Some _ -> if css then edge ^ " 130ms ease-out" else "layout 130ms ease-out" in
  let tab = Ui_parts.int_prop Lui_protocol.ZIndex ~value:(reactive lifted index preview) tab in
  let tab = Ui_parts.float_prop prop
      ~value:(reactive offset index preview) tab in
  Ui_parts.string_prop Lui_protocol.Transition ~value:(reactive transition index preview) tab
