open Logseq_db_sync_server.Sync_order_machine

type nonrec t = t
type nonrec input_event = input_event
type nonrec output_instruction = output_instruction
type nonrec transition = transition =
  { next : t
  ; effects : output_instruction list
  }
type config = unit
type init_error = unit

let initial = Logseq_db_sync_server.Sync_order_machine.initial
let step = Logseq_db_sync_server.Sync_order_machine.step
let show_input_event = Logseq_db_sync_server.Sync_order_machine.show_input_event
let show = Logseq_db_sync_server.Sync_order_machine.show

let validate state request =
  if state.snapshot_uploading then Error Snapshot_upload_in_progress
  else if request.t_before < 0 then Error Invalid_t_before
  else if request.t_before <> state.current_t then Error (Stale_t state.current_t)
  else if request.tx_count <= 0 then Error Empty_tx_data
  else Ok ()

let request_id_exists state request_id =
  (match state.active with
   | Some active -> active.request.request_id = request_id
   | None -> false)
  || List.exists (fun request -> request.request_id = request_id) state.pending

let precond state = function
    | Batch_finished { request_id; _ } ->
      (match state.active with
       | Some active -> active.request.request_id = request_id
       | None -> false)
    | Batch_requested request -> not (request_id_exists state request.request_id)
    | Snapshot_upload_started | Snapshot_upload_finished -> true

let rec no_duplicates = function
    | [] -> true
    | request :: rest ->
      not (List.exists (fun other -> other.request_id = request.request_id) rest) && no_duplicates rest

let activation_valid state =
    match state.active with
    | None -> true
    | Some active ->
      active.started_at_t <= state.current_t
      && active.request.t_before = active.started_at_t
      && active.request.tx_count > 0
      && active.request.t_before >= 0

let effect_targets_known before = function
    | Finish_batch (request_id, _) -> request_id_exists before request_id
    | Reject_batch _ | Start_batch _ | Broadcast_changed _ -> true

let postcond before event { next; effects } =
    let active_count = if next.active = None then 0 else 1 in
    let next_ids =
      (match next.active with
       | None -> []
       | Some active -> [ active.request.request_id ])
      @ List.map (fun request -> request.request_id) next.pending
    in
    let unique_next_ids =
      List.length next_ids = List.length (List.sort_uniq Int.compare next_ids)
    in
    let event_specific =
      match event, before.active, next.active with
      | Batch_finished { request_id; committed_entries }, Some active, _
        when active.request.request_id = request_id ->
        next.current_t = before.current_t + max 0 committed_entries
        && List.exists (function Finish_batch (id, t) -> id = request_id && t = next.current_t | _ -> false) effects
        && (max 0 committed_entries = 0
            || List.exists (function Broadcast_changed t -> t = next.current_t | _ -> false) effects)
      | Batch_requested request, None, Some active when request.request_id = active.request.request_id ->
        (match validate before request with
         | Ok () ->
           active.started_at_t = before.current_t
           && List.exists (function Start_batch started -> started = request | _ -> false) effects
         | Error reason ->
           next = before
           && effects = [ Reject_batch (request.request_id, reason) ])
      | Batch_requested request, _, _ ->
        (match validate before request with
         | Error reason ->
           next = before && effects = [ Reject_batch (request.request_id, reason) ]
         | Ok () ->
           List.mem request before.pending = false
           && (List.mem request next.pending || (match next.active with
                | Some active -> active.request = request
                | None -> false)))
      | Snapshot_upload_started, _, _ -> next.snapshot_uploading
      | Snapshot_upload_finished, _, _ -> not next.snapshot_uploading
      | _ -> true
    in
    active_count <= 1
    && unique_next_ids
    && no_duplicates next.pending
    && activation_valid next
    && next.current_t >= before.current_t
    && List.for_all (effect_targets_known before) effects
    && (match next.active with
        | Some active when next.snapshot_uploading ->
          (match before.active with
           | Some before_active -> before_active.request.request_id = active.request.request_id
           | None -> false)
        | _ -> true)
    && event_specific

let small_positive_int = QCheck.Gen.int_range 1 4

let fresh_request_id state =
    let rec candidate id =
      if request_id_exists state id then candidate (id + 1) else id
    in
    candidate 1

let arb_input_event state =
    let open QCheck in
    let request_gen =
      Gen.map
        (fun (t_before, tx_count) ->
          Batch_requested
            { request_id = fresh_request_id state
            ; t_before
            ; tx_count
            })
        (Gen.pair (Gen.int_range (-1) (state.current_t + 2)) (Gen.int_range 0 4))
    in
    let finish_gen =
      match state.active with
      | None -> Gen.pure (Batch_finished { request_id = 0; committed_entries = 0 })
      | Some active ->
        Gen.map
          (fun committed_entries ->
            Batch_finished { request_id = active.request.request_id; committed_entries })
          small_positive_int
    in
    let snapshot_gen = Gen.oneof [ Gen.pure Snapshot_upload_started; Gen.pure Snapshot_upload_finished ] in
    make ~print:show_input_event (Gen.oneof_weighted [ 6, request_gen; 3, finish_gen; 1, snapshot_gen ])
