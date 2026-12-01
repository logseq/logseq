type reply = { conclusion : string; details : string list; tasks : string list }

type turn_result = {
  session : string;
  reply : reply option;
  memory : string list;
  memory_revision : string;
  response_id : string;
  memory_id : string;
}

type phase =
  | Idle
  | Running of string
  | Ready of string * turn_result
  | Uncertain of string

type snapshot = {
  session : string option;
  processed : string option;
  phase : phase;
}

type t = snapshot
type config = snapshot
type init_error = Invalid_snapshot
type input_event =
  | Observed of string
  | Started of string
  | Completed of turn_result
  | Failed
  | Published
  | Interrupted

type output_instruction = Execute of string option | Publish of turn_result
type transition = { next : t; effects : output_instruction list }

let empty = { session = None; processed = None; phase = Idle }
let snapshot state = state

let initial state =
  match state.phase with
  | Ready (_, result) when Some result.session <> state.session ->
      Error Invalid_snapshot
  | _ -> Ok state

let step state event =
  let next phase effects = { next = { state with phase }; effects } in
  let unchanged = { next = state; effects = [] } in
  match (state.phase, event) with
  | (Idle | Uncertain _), Observed revision
    when state.processed <> Some revision && state.phase <> Uncertain revision ->
      next (Running revision) [ Execute state.session ]
  | Ready (_, result), Observed _ -> { unchanged with effects = [ Publish result ] }
  | Running _, Started session when state.session = None ->
      { unchanged with next = { state with session = Some session } }
  | Running revision, Completed result ->
      { next = { state with session = Some result.session; phase = Ready (revision, result) };
        effects = [ Publish result ] }
  | Running revision, (Failed | Interrupted) -> next (Uncertain revision) []
  | Ready (revision, _), Published ->
      { next = { state with processed = Some revision; phase = Idle };
        effects = [] }
  | _ -> unchanged

let show_input_event = function
  | Observed _ -> "observed"
  | Started _ -> "started"
  | Completed _ -> "completed"
  | Failed -> "failed"
  | Published -> "published"
  | Interrupted -> "interrupted"

let show state =
  match state.phase with
  | Idle -> "idle"
  | Running _ -> "running"
  | Ready _ -> "ready"
  | Uncertain _ -> "uncertain"
