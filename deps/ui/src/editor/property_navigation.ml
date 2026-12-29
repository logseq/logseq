(* Mounted panels supply their current display order. Keep these stops
   separate from the outliner tree so selection, indent and delete still
   operate on real siblings. *)
type stop =
  | Field of { scope : string; uuid : string }
  | Control of { id : string; edit : bool }

type section = Pills | Panel
type owner = { scope : string; container : string }
let owner ~scope ~container = { scope; container }

let sections : (owner * section, unit -> stop list) Hashtbl.t = Hashtbl.create 16

let bind scope table key value =
  Hashtbl.replace table key value;
  Signal.on_dispose scope (fun () ->
    match Hashtbl.find_opt table key with
    | Some current when current == value -> Hashtbl.remove table key
    | _ -> ())

(* Controls such as date pickers are activated by Enter on the surrounding
   property row as well as by a direct click. *)
let controls : (string, unit -> unit) Hashtbl.t = Hashtbl.create 16

let control ~id ~activate child =
  Lui_elements.scoped (fun context ->
    bind context.ui_scope controls id activate;
    child)

let activate_property id =
  match Hashtbl.find_opt controls id with
  | Some activate -> activate (); true
  | None -> false

(* A zoom root can have the route's UUID too. Only a page panel
   connects its first value to the page title. *)
let pages : (string, owner) Hashtbl.t = Hashtbl.create 4
let page scope = Hashtbl.find_opt pages scope

let register ?(is_page=false) scope (owner : owner) section read =
  if is_page then bind scope pages owner.scope owner;
  bind scope sections (owner, section) read

let section_stops owner section =
  match Hashtbl.find_opt sections (owner, section) with
  | Some read -> read ()
  | None -> []

(* Vertical navigation lands on the first visible pill in the row. *)
let vertical_stops owner pills =
  let panel = section_stops owner Panel in
  match pills with
  | first :: _ -> first :: panel
  | [] -> panel

let stops owner = vertical_stops owner (section_stops owner Pills)

(* Fitting alternatives stay mounted while the SDK hides the unselected
   ones. Resolve keyboard stops against the painted candidate at key time. *)
let control_visible id =
  match Ui_services.dom_by_id id with
  | None -> false
  | Some el ->
      el.Ui_services.connected ()
        && el.Ui_services.has_layout_box ()
        && el.Ui_services.closest "[inert]" = None
        && el.Ui_services.closest "[aria-hidden='true']" = None
        && (match el.Ui_services.style_prop "visibility" with
            | "hidden" | "collapse" -> false
            | _ -> true)

let edge owner ~up =
  let rows = stops owner in
  match (if up then List.rev rows else rows) with
  | first :: _ -> Some first
  | [] -> None

let adjacent owner ~horizontal ~up matches =
  let pills = section_stops owner Pills in
  let in_pills = List.exists matches pills in
  let rec find = function
    | [] -> `Stay
    | current :: rest when matches current ->
        (match rest with
         | next :: _ -> `Visit next
         | [] when in_pills -> `Stay
         | [] -> `Leave)
    | _ :: rest -> find rest in
  if in_pills && not horizontal then
    if up then `Owner_end
    else match section_stops owner Panel with
      | first :: _ -> `Visit first
      | [] -> `Leave
  else
    let rows = if in_pills then pills else vertical_stops owner pills in
    find (if up then List.rev rows else rows)

type field = { owner : owner; many_property : string option; text_outline : bool }
let fields : (string, field) Hashtbl.t = Hashtbl.create 8
let register_field ?many_property ?(text_outline=false) lifetime scope owner =
  bind lifetime fields scope { owner; many_property; text_outline }

let field_owner scope = Option.map (fun f -> f.owner) (Hashtbl.find_opt fields scope)
let many_property scope = Option.bind (Hashtbl.find_opt fields scope) (fun f -> f.many_property)
let is_text_outline scope = Option.exists (fun f -> f.text_outline) (Hashtbl.find_opt fields scope)
