(* Worker-owned session history. Durable transaction data lives in client_ops. *)
open Datascript

type action =
  | Db_transact of { tx_id : string; policy : tx_meta }
  | Ui_state of Wire.t

type undo_op =
  { action : action
  ; before : Wire.t option
  ; after : Wire.t list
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

let record_ui_state repo state =
  push undo_ops repo { action = Ui_state state; before = None; after = [] }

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
      ["db-sync/history-op"; "db-sync/history-datoms?"; "db-sync/unsupported-history?"] in
  Hashtbl.remove redo_ops repo;
  push undo_ops repo { action = Db_transact { tx_id; policy }; before; after }

let referenced_history_tx_ids repo =
  entries undo_ops repo @ entries redo_ops repo
  |> List.filter_map (fun op ->
         match op.action with Db_transact tx -> Some tx.tx_id | Ui_state _ -> None)
  |> List.sort_uniq String.compare
