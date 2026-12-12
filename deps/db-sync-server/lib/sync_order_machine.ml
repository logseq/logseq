type request_id = int

type batch_request =
  { request_id : request_id
  ; t_before : int
  ; tx_count : int
  }

type active_batch =
  { request : batch_request
  ; started_at_t : int
  }

type t =
  { current_t : int
  ; active : active_batch option
  ; pending : batch_request list
  ; snapshot_uploading : bool
  }

type input_event =
  | Batch_requested of batch_request
  | Batch_finished of
      { request_id : request_id
      ; committed_entries : int
      }
  | Snapshot_upload_started
  | Snapshot_upload_finished

type reject_reason =
  | Snapshot_upload_in_progress
  | Invalid_t_before
  | Stale_t of int
  | Empty_tx_data

type output_instruction =
  | Reject_batch of request_id * reject_reason
  | Start_batch of batch_request
  | Finish_batch of request_id * int
  | Broadcast_changed of int

type transition =
  { next : t
  ; effects : output_instruction list
  }

type config = unit
type init_error = unit

let initial () = Ok { current_t = 0; active = None; pending = []; snapshot_uploading = false }

(* rehydrates the reducer at the revision the store already persisted *)
let initial_at current_t =
  if current_t < 0 then Error () else Ok { current_t; active = None; pending = []; snapshot_uploading = false }

let validate state request =
  if state.snapshot_uploading then Error Snapshot_upload_in_progress
  else if request.t_before < 0 then Error Invalid_t_before
  else if request.t_before <> state.current_t then Error (Stale_t state.current_t)
  else if request.tx_count <= 0 then Error Empty_tx_data
  else Ok ()

let rec activate_pending state effects =
  match state.active, state.pending with
  | None, request :: rest ->
    (match validate state request with
     | Ok () ->
       { state with active = Some { request; started_at_t = state.current_t }; pending = rest },
       effects @ [ Start_batch request ]
     | Error reason ->
       activate_pending { state with pending = rest } (effects @ [ Reject_batch (request.request_id, reason) ]))
  | _ -> state, effects

let request_batch state request =
  match validate state request with
  | Error reason ->
    { next = state; effects = [ Reject_batch (request.request_id, reason) ] }
  | Ok () ->
    (match state.active with
     | None ->
       { next = { state with active = Some { request; started_at_t = state.current_t } }
       ; effects = [ Start_batch request ]
       }
     | Some _ ->
       { next = { state with pending = state.pending @ [ request ] }; effects = [] })

let finish_batch state request_id committed_entries =
  match state.active with
  | Some active when active.request.request_id = request_id ->
    let committed_entries = max 0 committed_entries in
    let current_t = state.current_t + committed_entries in
    let effects = [ Finish_batch (request_id, current_t) ] in
    let effects = if committed_entries > 0 then effects @ [ Broadcast_changed current_t ] else effects in
    let state = { state with current_t; active = None } in
    let next, activation_effects = activate_pending state [] in
    { next; effects = effects @ activation_effects }
  | _ -> { next = state; effects = [] }

let step state = function
  | Batch_requested request -> request_batch state request
  | Batch_finished { request_id; committed_entries } -> finish_batch state request_id committed_entries
  | Snapshot_upload_started -> { next = { state with snapshot_uploading = true }; effects = [] }
  | Snapshot_upload_finished -> { next = { state with snapshot_uploading = false }; effects = [] }

let show_request request =
  Printf.sprintf "{id=%d;t_before=%d;tx_count=%d}" request.request_id request.t_before request.tx_count

let show_input_event = function
  | Batch_requested request -> "Batch_requested " ^ show_request request
  | Batch_finished { request_id; committed_entries } ->
    Printf.sprintf "Batch_finished {id=%d;committed=%d}" request_id committed_entries
  | Snapshot_upload_started -> "Snapshot_upload_started"
  | Snapshot_upload_finished -> "Snapshot_upload_finished"

let show state =
  let active =
    match state.active with
    | None -> "none"
    | Some active -> show_request active.request
  in
  Printf.sprintf
    "{t=%d;active=%s;pending=%d;uploading=%b}"
    state.current_t
    active
    (List.length state.pending)
    state.snapshot_uploading

