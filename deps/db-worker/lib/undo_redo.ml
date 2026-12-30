open Datascript
include History_stack

let empty_stack_result ~undo =
  Wire.Keyword
    (if undo then "frontend.worker.undo-redo/empty-undo-stack"
     else "frontend.worker.undo-redo/empty-redo-stack")

let refused ~undo reason =
  Wire.Map [ Wire.keyword "undo?", Wire.Bool undo
           ; Wire.keyword "applied?", Wire.Bool false
           ; Wire.keyword "reason", Wire.keyword reason ]

let cursor_title repo cursor =
  match Wire.get "block-uuid" cursor, Worker_state.datascript_conn repo with
  | Some (Wire.Uuid uuid | Wire.String uuid), Some conn ->
      Option.bind (entity (Datascript.db conn) (Lookup_ref ("block/uuid", Uuid uuid)))
        (fun block -> Ldb.string_value block "block/title")
  | _ -> None

let editor_result repo ~undo op delta =
  let cursors = Option.to_list op.before @ op.after in
  let cursor = List.nth_opt (if undo then cursors else List.rev cursors) 0 in
  let content = Option.bind cursor (cursor_title repo) in
  Wire.Map
    ([ Wire.keyword "undo?", Wire.Bool undo
     ; Wire.keyword "editor-cursors", Wire.List cursors ]
     @ Option.to_list (Option.map (fun d -> Wire.keyword "delta", d) delta)
     @ Option.to_list (Option.map (fun c -> Wire.keyword "block-content", Wire.String c) content))

let with_attached_ui_state result op =
  match op.ui_state, result with
  | Some state, Wire.Map fields ->
      Wire.Map (fields @ [ Wire.keyword "ui-state-str", state ])
  | _ -> result

let undo_redo_aux repo ~undo =
  let stack, opposite = if undo then undo_ops, redo_ops else redo_ops, undo_ops in
  match entries stack repo with
  | [] -> empty_stack_result ~undo
  | op :: rest ->
      (* One keypress addresses exactly one entry, even on refusal. *)
      Hashtbl.replace stack repo rest;
      match op.action with
      | Ui_state s ->
          push opposite repo op;
          Wire.Map [ Wire.keyword "undo?", Wire.Bool undo; Wire.keyword "ui-state-str", s ]
      | Db_transact tx ->
          match Sync_replay.apply_history_action repo tx.tx_id undo tx.policy with
          | exception Db_listener.Pending_tx_rolled_back _ ->
              (* The compensation never committed. Keep its source retryable. *)
              push stack repo op;
              refused ~undo "error"
          | Error reason -> refused ~undo reason
          | Ok { history_tx_id; delta; _ } ->
              push opposite repo { op with action = Db_transact { tx with tx_id = history_tx_id } };
              with_attached_ui_state (editor_result repo ~undo op delta) op

let undo repo = undo_redo_aux repo ~undo:true
let redo repo = undo_redo_aux repo ~undo:false

(* Preserve the chronological, tagged debug API at the wire boundary. *)
let wire_of_op op =
  let item key value = Wire.List [ Wire.keyword ("frontend.worker.undo-redo/" ^ key); value ] in
  let cursor = item "record-editor-info" in
  let action = match op.action with
    | Ui_state s -> item "ui-state" s
    | Db_transact { tx_id; policy } ->
        item "db-transact"
          (Wire.Map [ Wire.keyword "db-sync/tx-id", Wire.Uuid tx_id
                    ; Wire.keyword "tx-meta", Ds_wire.transit_of_tx_meta policy ]) in
  let attached = Option.to_list (Option.map (fun state -> item "ui-state" state) op.ui_state) in
  Wire.List (List.map cursor (Option.to_list op.before) @ (action :: attached @ List.map cursor op.after))

let get_debug_state repo =
  let stack tbl = Wire.List (List.rev_map wire_of_op (entries tbl repo)) in
  Wire.Map
    [ Wire.keyword "undo-ops", stack undo_ops
    ; Wire.keyword "redo-ops", stack redo_ops
    ; Wire.keyword "pending-editor-info",
      Option.value (Hashtbl.find_opt pending_editor_info repo) ~default:Wire.Nil ]
