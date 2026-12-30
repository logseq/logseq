(* Worker-owned session history. Durable transaction data lives in client_ops. *)
open Datascript

type action =
  | Db_transact of { tx_id : string; policy : tx_meta }
  | Ui_state of Wire.t

type undo_op =
  { action : action
  ; before : Wire.t option
  ; after : Wire.t list
  ; ui_state : Wire.t option
  }

let max_stack_length = ref 250
let undo_ops : (string, undo_op list) Hashtbl.t = Hashtbl.create 8
let redo_ops : (string, undo_op list) Hashtbl.t = Hashtbl.create 8
let pending_editor_info : (string, Wire.t) Hashtbl.t = Hashtbl.create 8

let clear_history repo =
  Hashtbl.remove undo_ops repo;
  Hashtbl.remove redo_ops repo;
  Hashtbl.remove pending_editor_info repo

let set_pending_editor_info repo editor_info =
  match editor_info with
  | Some info -> Hashtbl.replace pending_editor_info repo info
  | None -> Hashtbl.remove pending_editor_info repo

let take_pending_editor_info repo =
  let info = Hashtbl.find_opt pending_editor_info repo in
  Hashtbl.remove pending_editor_info repo;
  info

(* The newest entry is at the head. At capacity retain the newest half. *)
let entries stack repo = Option.value (Hashtbl.find_opt stack repo) ~default:[]

let push stack repo op =
  let next = op :: entries stack repo in
  Hashtbl.replace stack repo
    (if List.compare_length_with next !max_stack_length >= 0 then List.take (!max_stack_length / 2) next
     else next)

let record_editor_info repo info =
  match entries undo_ops repo with
  | [] -> ()
  | op :: rest ->
      Hashtbl.replace undo_ops repo ({ op with after = op.after @ [info] } :: rest)

let without_route state =
  match state with
  | Wire.Map fields ->
      Wire.Map
        (List.filter
           (fun (key, _) -> not (Wire.key_matches "route-data" key))
           fields)
  | _ -> state

let decode_ui_state state =
  match state with
  | Wire.String payload -> (
      match (try Some (Transit_codec.of_string payload) with _ -> None) with
      | Some (Wire.Map _ as decoded) -> Some decoded
      | _ -> None)
  | _ -> None

(* Pure route changes are navigation context for the nearest user data
   action, not independent data-history operations. Attach them to that
   action so one undo keypress restores both the data and the route where
   the user can observe the restoration. Sidebar-changing UI states stay
   separate because they are user-visible UI operations in their own right. *)
let route_only_state state =
  match decode_ui_state state with
  | Some states -> (
      match Wire.get "old-state" states, Wire.get "new-state" states with
      | Some old_state, Some new_state ->
          without_route old_state = without_route new_state
          && Wire.get "route-data" old_state <> Wire.get "route-data" new_state
      | _ -> false)
  | None -> false

let compatible_workspace previous_states next_states =
  match Wire.get "workspace-id" previous_states, Wire.get "workspace-id" next_states with
  | Some previous, Some next -> previous = next
  | None, None -> true
  | _ -> false

let merge_route_states previous next =
  match decode_ui_state previous, decode_ui_state next with
  | Some previous_states, Some next_states
    when compatible_workspace previous_states next_states -> (
      match
        (Wire.get "old-state" previous_states, Wire.get "new-state" next_states)
      with
      | Some old_state, Some new_state ->
          let workspace =
            match Wire.get "workspace-id" next_states with
            | Some _ as value -> value
            | None -> Wire.get "workspace-id" previous_states
          in
          let fields =
            [ Some (Wire.Keyword "old-state", old_state)
            ; Some (Wire.Keyword "new-state", new_state)
            ; Option.map (fun value -> Wire.Keyword "workspace-id", value) workspace
            ]
          in
          Some
            (Wire.String
               (Transit_codec.to_string
                  (Wire.Map (List.filter_map Fun.id fields))))
      | _ -> None)
  | _ -> None

let record_ui_state repo state =
  let attached = ref false in
  if route_only_state state then (
    match entries undo_ops repo with
    | ({ action = Db_transact _; _ } as op) :: rest ->
        let merged =
          match op.ui_state with
          | None -> Some state
          | Some previous -> merge_route_states previous state
        in
        (match merged with
         | Some ui_state ->
             Hashtbl.replace undo_ops repo ({ op with ui_state = Some ui_state } :: rest);
             attached := true
         | None -> ())
    | _ -> ());
  if not !attached then
    push undo_ops repo { action = Ui_state state; before = None; after = []; ui_state = None }

(* Locality alone includes SDK calls, migrations and automatic jobs. *)
let user_action (meta : tx_meta) =
  let get k = List.assoc_opt k meta in
  get "local-tx?" = Some (Bool true)
  && get "gen-undo-ops?" = Some (Bool true)
  && get "create-today-journal?" <> Some (Bool true)
  && get "source-outliner-op" <> Some (Keyword "create-view")
  && (match get "outliner-op" with
      | Some (Keyword ("fix" | "db-migrate" | "batch-import-edn")) -> false
      | Some (Keyword _) -> true
      | _ -> get "db-sync/history-op" = Some (Keyword "apply-outliner-ops"))

let record_transaction repo tx_id (meta : tx_meta) =
  let cursor key =
    match List.assoc_opt key meta with
    | None | Some Nil -> None
    | Some info -> Some (Ds_wire.transit_of_value info)
  in
  let before = match cursor "undo-redo/editor-info" with
    | Some _ as info -> info
    | None -> take_pending_editor_info repo in
  let after = Option.to_list (cursor "undo-redo/editor-info-after") in
  let policy = List.filter_map (fun key ->
      Option.map (fun v -> key, v) (List.assoc_opt key meta))
      ["db-sync/history-op"; "db-sync/unsupported-history?"] in
  Hashtbl.remove redo_ops repo;
  push undo_ops repo { action = Db_transact { tx_id; policy }; before; after; ui_state = None }

let referenced_history_tx_ids repo =
  entries undo_ops repo @ entries redo_ops repo
  |> List.filter_map (fun op ->
         match op.action with Db_transact tx -> Some tx.tx_id | Ui_state _ -> None)
  |> List.sort_uniq String.compare
