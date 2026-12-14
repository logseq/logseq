(* frontend.worker.undo-redo — per-repo undo/redo op stacks.
   The actual db application goes through `apply_history_action`,
   installed by the transact layer (cljs *apply-history-action!). *)

open Datascript


(* op items: [tag payload] pairs from the cljs ops *)
type undo_item =
  | Db_transact of (string * Wire.t) list
  | Record_editor_info of Wire.t
  | Ui_state of Wire.t

type undo_op = undo_item list

(* cljs max-stack-length — a cljs def the tests rebind, so a ref here *)
let max_stack_length = ref 250

let undo_ops : (string, undo_op list) Hashtbl.t = Hashtbl.create 8

let redo_ops : (string, undo_op list) Hashtbl.t = Hashtbl.create 8

let pending_editor_info : (string, Wire.t) Hashtbl.t = Hashtbl.create 8

let apply_history_action :
    (string -> string option -> bool -> (Wire.t * Wire.t) list ->
     (string * Wire.t) list) option
    ref =
  ref None

let clear_history repo =
  Hashtbl.replace undo_ops repo [];
  Hashtbl.replace redo_ops repo [];
  Hashtbl.remove pending_editor_info repo

let set_pending_editor_info repo editor_info =
  match editor_info with
  | Some info -> Hashtbl.replace pending_editor_info repo info
  | None -> Hashtbl.remove pending_editor_info repo

let take_pending_editor_info repo =
  let info = Hashtbl.find_opt pending_editor_info repo in
  Hashtbl.remove pending_editor_info repo;
  info

(* List.drop is OCaml >= 5.3; this tree still builds on 5.1 *)
let rec list_drop n l =
  if n <= 0 then l else match l with [] -> [] | _ :: tl -> list_drop (n - 1) tl

(* cljs conj-op — pushes op; a full stack drops its oldest half. The
   newest entries must stay: each undo meets the state the entry above
   it left. *)
let conj_op col op =
  let result = col @ [ op ] in
  let n = List.length result in
  if n >= !max_stack_length then list_drop (n - !max_stack_length / 2) result
  else result

let push_undo_op repo op =
  Hashtbl.replace undo_ops repo
    (conj_op (Option.value (Hashtbl.find_opt undo_ops repo) ~default:[]) op)

let push_redo_op repo op =
  Hashtbl.replace redo_ops repo
    (conj_op (Option.value (Hashtbl.find_opt redo_ops repo) ~default:[]) op)

let pop_stack stack =
  match List.rev stack with
  | [] -> (None, stack)
  | last :: rest -> (Some last, List.rev rest)

let pop_undo_op repo =
  let stack = Option.value (Hashtbl.find_opt undo_ops repo) ~default:[] in
  let op, stack' = pop_stack stack in
  Hashtbl.replace undo_ops repo stack';
  op

let pop_redo_op repo =
  let stack = Option.value (Hashtbl.find_opt redo_ops repo) ~default:[] in
  let op, stack' = pop_stack stack in
  Hashtbl.replace redo_ops repo stack';
  op

let empty_stack tbl repo =
  Option.value (Hashtbl.find_opt tbl repo) ~default:[] = []

let data_get k (data : (string * Wire.t) list) = List.assoc_opt k data

let data_assoc k v (data : (string * Wire.t) list) =
  (k, v) :: List.remove_assoc k data

let data_dissoc ks (data : (string * Wire.t) list) =
  List.filter (fun (k, _) -> not (List.mem k ks)) data

let rebind_op_db_sync_tx_id (op : undo_op) (history_tx_id : string) : undo_op =
  List.map
    (function
      | Db_transact data ->
          Db_transact
            (data_assoc "db-sync/tx-id" (Wire.Uuid history_tx_id) data)
      | item -> item)
    op

let sanitize_db_transact (data : (string * Wire.t) list) =
  data_dissoc
    [ "tx"; "tx-data"; "reversed-tx"; "reversed-tx-data"
    ; "db-sync/normalized-tx-data"; "db-sync/reversed-tx-data" ]
    data

let push_opposite_op repo ~undo (op : undo_op) =
  let op' =
    List.map
      (function
        | Db_transact data -> Db_transact (sanitize_db_transact data)
        | item -> item)
      op
  in
  if undo then push_redo_op repo op' else push_undo_op repo op'

let get_wire_bool k (m : (string * Wire.t) list) =
  match List.assoc_opt k m with
  | Some (Wire.Bool b) -> Some b
  | _ -> None

let get_wire_string k (m : (string * Wire.t) list) =
  match List.assoc_opt k m with
  | Some (Wire.String s) -> Some s
  | _ -> None

let empty_stack_result ~undo =
  Wire.Keyword
    (if undo then "frontend.worker.undo-redo/empty-undo-stack"
     else "frontend.worker.undo-redo/empty-redo-stack")

let wire_of_op_item = function
  | Db_transact data ->
      Wire.List
        [ Wire.keyword "frontend.worker.undo-redo/db-transact"
        ; Wire.Map (List.map (fun (k, v) -> (Wire.keyword k, v)) data) ]
  | Record_editor_info info ->
      Wire.List
        [ Wire.keyword "frontend.worker.undo-redo/record-editor-info"; info ]
  | Ui_state s ->
      Wire.List [ Wire.keyword "frontend.worker.undo-redo/ui-state"; s ]

let wire_of_op (op : undo_op) = Wire.List (List.map wire_of_op_item op)

let editor_cursors_of_op (op : undo_op) : Wire.t list =
  List.filter_map (function Record_editor_info i -> Some i | _ -> None) op

let cursor_block_uuid (info : Wire.t) : string option =
  match info with
  | Wire.Map _ ->
      (match Wire.get "block-uuid" info with
       | Some (Wire.Uuid u) -> Some u
       | Some (Wire.String s) -> Some s
       | _ -> None)
  | _ -> None

(* worker-result helpers: {:applied? bool :reason Wire.keyword :history-tx-id uuid} *)
let result_applied (r : (string * Wire.t) list) =
  get_wire_bool "applied?" r = Some true

let result_reason (r : (string * Wire.t) list) =
  match List.assoc_opt "reason" r with
  | Some (Wire.Keyword k) -> Some k
  | _ -> None

let result_history_tx_id (r : (string * Wire.t) list) =
  match List.assoc_opt "history-tx-id" r with
  | Some (Wire.Uuid u) -> Some u
  | _ -> None

let refused ~undo reason =
  Wire.Map [ Wire.keyword "undo?", Wire.Bool undo
           ; Wire.keyword "applied?", Wire.Bool false
           ; Wire.keyword "reason", Wire.keyword reason ]

let rec undo_redo_aux repo ~undo : Wire.t =
  let op =
    if undo then pop_undo_op repo else pop_redo_op repo
  in
  match op with
  | Some op when op <> [] ->
      (match op with
       | Ui_state s :: _ ->
           push_opposite_op repo ~undo op;
           Wire.Map
             [ (Wire.keyword "undo?", Wire.Bool undo)
             ; (Wire.keyword "ui-state-str", s) ]
       | _ -> process_db_op repo ~undo op)
  | _ ->
      if empty_stack (if undo then undo_ops else redo_ops) repo then
        empty_stack_result ~undo
      else Wire.nil

and process_db_op repo ~undo (op : undo_op) : Wire.t =
  match
    List.find_map (function Db_transact d -> Some d | _ -> None) op
  with
  | None -> Wire.nil
  | Some data ->
      let tx_id =
        match data_get "db-sync/tx-id" data with
        | Some (Wire.Uuid u) -> Some u
        | _ -> None
      in
      let policy = match data_get "tx-meta" data with
        | Some (Wire.Map pairs) -> pairs
        | _ -> [] in
      let meta = (Wire.keyword "redo?", Wire.Bool (not undo)) :: policy in
      apply_history_action_ repo ~undo op meta tx_id

and apply_history_action_ repo ~undo (op : undo_op) (tx_meta : (Wire.t * Wire.t) list) tx_id : Wire.t =
  match !apply_history_action with
  | Some apply ->
      (try
         let worker_result =
           apply repo tx_id undo tx_meta
         in
         if result_applied worker_result then
           let op' =
             if undo && get_wire_bool "invert-committed?" worker_result <> Some true then op
             else
               match result_history_tx_id worker_result with
               | Some htx -> rebind_op_db_sync_tx_id op htx
               | None -> op
           in
           push_opposite_op repo ~undo op';
           let cursors = editor_cursors_of_op op in
           let cursor =
             if undo then List.nth_opt cursors 0
             else
               match List.rev cursors with
               | last :: _ -> Some last
               | [] -> List.nth_opt cursors 0
           in
           let block_content =
             match Option.bind cursor cursor_block_uuid with
             | Some u ->
                 (match Worker_state.datascript_conn repo with
                  | Some conn ->
                      (match
                         entity (Datascript.db conn)
                           (Lookup_ref ("block/uuid", Uuid u))
                       with
                       | Some b -> Ldb.string_value b "block/title"
                       | None -> None)
                  | None -> None)
             | None -> None
           in
           Wire.Map
             ((Wire.keyword "undo?", Wire.Bool undo)
              :: (Wire.keyword "editor-cursors", Wire.List cursors)
              :: (List.filter_map (fun key ->
                    Option.map (fun value -> Wire.keyword key, value)
                      (List.assoc_opt key worker_result)) ["delta"]
                  @ match block_content with
                  | Some c -> [ (Wire.keyword "block-content", Wire.String c) ]
                  | None -> []))
         else
           (* One keypress addresses exactly one entry. A failed step
              must never trigger an older, unrelated action. *)
           refused ~undo (Option.value (result_reason worker_result) ~default:"error")
       with
       | Failure msg when msg = "invalid-history-action-ops" -> refused ~undo msg
       | e ->
           Worker_log.error "undo-redo-worker-failed" [ "error", Printexc.to_string e ];
           raise e)
  | None -> refused ~undo "missing-history-action"

let undo repo = undo_redo_aux repo ~undo:true

let redo repo = undo_redo_aux repo ~undo:false

let record_editor_info repo (editor_info : Wire.t) =
  let stack = Option.value (Hashtbl.find_opt undo_ops repo) ~default:[] in
  if stack <> [] then begin
    let stack' =
      List.mapi
        (fun i op ->
          if i = List.length stack - 1 then
            op @ [ Record_editor_info editor_info ]
          else op)
        stack
    in
    Hashtbl.replace undo_ops repo stack'
  end

let record_ui_state repo (ui_state_str : Wire.t) =
  push_undo_op repo [ Ui_state ui_state_str ]

let get_debug_state repo : Wire.t =
  Wire.Map
    [ ( Wire.keyword "undo-ops",
        Wire.List
          (List.map wire_of_op
             (Option.value (Hashtbl.find_opt undo_ops repo) ~default:[])) )
    ; ( Wire.keyword "redo-ops",
        Wire.List
          (List.map wire_of_op
             (Option.value (Hashtbl.find_opt redo_ops repo) ~default:[])) )
    ; ( Wire.keyword "pending-editor-info",
        Option.value
          (Hashtbl.find_opt pending_editor_info repo)
          ~default:Wire.Nil )
    ]

(* Locality alone includes SDK calls, migration and automatic jobs. *)
let user_action get =
  get "local-tx?" = Some (Wire.Bool true)
  && get "gen-undo-ops?" = Some (Wire.Bool true)
  && get "create-today-journal?" <> Some (Wire.Bool true)
  && get "source-outliner-op" <> Some (Wire.Keyword "create-view")
  && (match get "outliner-op" with
      | Some (Wire.Keyword ("fix" | "db-migrate" | "batch-import-edn")) -> false
      | Some (Wire.Keyword _) -> true
      | _ -> get "db-sync/history-op" = Some (Wire.Keyword "apply-outliner-ops"))

(* The outbox owns both directions of an edit. The session stack only
   needs its transaction ID, replay policy and cursor positions. *)
let gen_undo_ops repo ~(tx_meta : (string * Wire.t) list) ~(tx_id : string)
    ~(apply_history : string -> string option -> bool ->
      (Wire.t * Wire.t) list -> (string * Wire.t) list) : unit =
  (match !apply_history_action with
   | None -> apply_history_action := Some apply_history
   | Some _ -> ());
  if user_action (fun key -> List.assoc_opt key tx_meta) then begin
    let editor_info =
      match List.assoc_opt "undo-redo/editor-info" tx_meta with
      | Some Wire.Nil | None -> take_pending_editor_info repo
      | v -> v
    in
    let policy = List.filter_map (fun key ->
        Option.map (fun v -> Wire.keyword key, v) (List.assoc_opt key tx_meta))
        ["db-sync/history-op"; "db-sync/history-datoms?"; "db-sync/unsupported-history?"] in
    let data = ["db-sync/tx-id", Wire.Uuid tx_id; "tx-meta", Wire.Map policy] in
    let op : undo_op =
      (match editor_info with
       | Some info -> [ Record_editor_info info ]
       | None -> [])
      @ [ Db_transact data ]
      @ (match List.assoc_opt "undo-redo/editor-info-after" tx_meta with
         | Some info when info <> Wire.Nil -> [ Record_editor_info info ]
         | _ -> [])
    in
    Hashtbl.replace redo_ops repo [];
    push_undo_op repo op
  end

let referenced_history_tx_ids repo : string list =
  let ops =
    Option.value (Hashtbl.find_opt undo_ops repo) ~default:[]
    @ Option.value (Hashtbl.find_opt redo_ops repo) ~default:[]
  in
  List.concat_map Fun.id ops
  |> List.filter_map (function
       | Db_transact data ->
           (match data_get "db-sync/tx-id" data with
            | Some (Wire.Uuid u) -> Some u
            | _ -> None)
       | _ -> None)
  |> List.sort_uniq compare
