(* Mounted panels supply their current display order. Keep these stops
   separate from the outliner tree so selection, indent and delete still
   operate on real siblings. *)
type stop =
  | Field of { scope : string; uuid : string }
  | Control of { id : string; edit : bool }

type section = Pills | Panel
type owner = Jump_state.owner

let sections : (owner * section, unit -> stop list) Hashtbl.t = Hashtbl.create 16

let bind scope table key value =
  Hashtbl.replace table key value;
  Signal.on_dispose scope (fun () ->
    match Hashtbl.find_opt table key with
    | Some current when current == value -> Hashtbl.remove table key
    | _ -> ())

(* A zoom root can have the route's UUID too. Only a page panel
   connects its first value to the page title. *)
let pages : (string, owner) Hashtbl.t = Hashtbl.create 4
let page scope = Hashtbl.find_opt pages scope

let register ?(is_page=false) scope (owner : owner) section read =
  if is_page then bind scope pages owner.scope owner;
  bind scope sections (owner, section) read

let stops owner =
  let read section = match Hashtbl.find_opt sections (owner, section) with
    | Some read -> read ()
    | None -> [] in
  read Pills @ read Panel

let edge owner ~up =
  let rows = stops owner in
  match (if up then List.rev rows else rows) with
  | first :: _ -> Some first
  | [] -> None

let adjacent owner ~up matches =
  let rec find = function
    | [] -> None
    | current :: rest when matches current ->
        Some (match rest with next :: _ -> Some next | [] -> None)
    | _ :: rest -> find rest in
  let rows = stops owner in
  find (if up then List.rev rows else rows)

let field_owners : (string, owner) Hashtbl.t = Hashtbl.create 8
let register_field lifetime scope owner =
  bind lifetime field_owners scope owner

let field_owner scope = Hashtbl.find_opt field_owners scope
