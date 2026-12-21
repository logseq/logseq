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

(* The pill row is one vertical stop. Only horizontal movement enters it. *)
let stops owner =
  let panel = section_stops owner Panel in
  match section_stops owner Pills with
  | first :: _ -> first :: panel
  | [] -> panel

(* Fitting alternatives stay mounted while the SDK hides the unselected
   ones. Resolve keyboard stops against the painted candidate at key time. *)
let control_visible id =
  match Ui_services.dom_by_id id with
  | None -> false
  | Some el ->
      if not (el.Ui_services.connected ()) then false
      else
        let _, _, width, height = el.Ui_services.rect () in
        width > 0.5 && height > 0.5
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
  let pills, matches = match pills with
    | first :: _ when not horizontal ->
        [first], (if List.exists matches pills then (( = ) first) else matches)
    | _ -> pills, matches in
  let rec find = function
    | [] -> None
    | current :: rest when matches current ->
        Some (match rest with next :: _ -> Some next | [] -> None)
    | _ :: rest -> find rest in
  let rows = pills @ section_stops owner Panel in
  find (if up then List.rev rows else rows)

let fields : (string, owner * string option) Hashtbl.t = Hashtbl.create 8
let register_field ?many_property lifetime scope owner =
  bind lifetime fields scope (owner, many_property)

let field_owner scope = Option.map fst (Hashtbl.find_opt fields scope)
let many_property scope = Option.bind (Hashtbl.find_opt fields scope) snd
