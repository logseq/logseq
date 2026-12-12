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

type t = private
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

val initial : config -> (t, init_error) result
val initial_at : int -> (t, init_error) result
val step : t -> input_event -> transition
val show_input_event : input_event -> string
val show : t -> string

