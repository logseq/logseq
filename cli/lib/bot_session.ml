type key = { graph : string; bot_page : string; root : string }
type thread_id = string
type turn_id = int
type run_id = int
type revision = int64

type occurrence = { task : string; scheduled_ms : int64; journal_day : int }
type origin = Journal | Scheduled of occurrence

type input = {
  origin : origin;
  revision : revision;
  outline_edn : string;
  human_blocks : string list;
  legacy_digest : string;
}

type attachment = { name : string; title : string }
type attachments = { session_id : thread_id; files : attachment list }

type repeat = { unit_name : string; frequency : int; kind : string }
type schedule = { task_title : string; scheduled_ms : int64; repeat : repeat option }

type reply = {
  conclusion : string;
  details : string list;
  tasks : string list;
  attachments : attachments option;
  schedule : schedule option;
}

type agent_run = {
  steer : input -> unit;
  stop : unit -> unit;
  completed : (revision * reply option * string list, revision * string) result Cli_effect.t;
}

type plan_status = Pending | In_progress | Completed
type plan_step = { step_title : string; status : plan_status }
type progress_content = Summary of string | Plan of plan_step list
type progress = { input_revision : revision; content : progress_content }
type attachment_loader = limit:int -> string -> (string, string) result Cli_effect.t

module type AGENT = sig
  val thread_prefix : string
  val start :
    workspace:string ->
    thread:thread_id option ->
    on_thread:(thread_id -> unit) ->
    on_progress:(progress -> unit) ->
    memory:string ->
    input ->
    agent_run
  val attachment_loader : thread_id -> (attachment_loader, string) result Cli_effect.t
end

type turn_result = {
  reply : reply option;
  memory : string list;
  memory_revision : string;
  response_id : string;
  memory_id : string;
}

type publication = Committed of revision | Input_changed of input | Root_unavailable

type input_event =
  | Observed of input
  | Thread_bound of run_id * thread_id
  | Finished of { run : run_id; applied : revision; result : turn_result }
  | Failed of run_id * revision
  | Start_deferred of run_id
  | Acknowledged of string list
  | Publication_finished of run_id * publication

type output_instruction =
  | Start of { turn : turn_id; run : run_id; thread : thread_id option; input : input }
  | Steer of { run : run_id; input : input }
  | Acknowledge of string list
  | Publish of { turn : turn_id; run : run_id; expected : input; result : turn_result }

module Block_ids = Set.Make (String)

type run_phase = Queued | Active

type phase =
  | Idle
  | Running of run_phase
  | Publishing of input * turn_result
  | Waiting_to_publish of input * turn_result
  | Legacy_ready of string * turn_result

type snapshot = {
  key : key;
  thread : thread_id option;
  latest : input option;
  legacy : string option;
  seen : Block_ids.t;
  pending : Block_ids.t;
  turn : turn_id;
  run : run_id;
  phase : phase;
}

type t = snapshot
type config = snapshot
type init_error = Invalid_snapshot
type transition = { next : t; effects : output_instruction list }

let empty key =
  { key; thread = None; latest = None; legacy = None; seen = Block_ids.empty;
    pending = Block_ids.empty; turn = 0; run = 0; phase = Idle }

let at_startup key (input : input) =
  { (empty key) with latest = Some input; seen = Block_ids.of_list input.human_blocks }

let snapshot state = state
let key state = state.key

let pending_schedule state =
  match state.phase, state.latest with
  | (Running _ | Publishing _ | Waiting_to_publish _), Some { origin = Scheduled occurrence; _ } ->
      Some occurrence
  | _ -> None

let interrupted_schedule state =
  match state.phase with Running Active -> pending_schedule state | _ -> None

let initial state =
  match (state.latest, state.phase) with
  | None, (Running _ | Publishing _ | Waiting_to_publish _) -> Error Invalid_snapshot
  | _ -> Ok state

let current state =
  match state.latest with Some input -> input | None -> invalid_arg "Missing Bot input"

let start state input =
  Start { turn = state.turn; run = state.run; thread = state.thread; input }

let launch state ~turn input =
  let next = { state with turn; run = state.run + 1; phase = Running Queued } in
  { next; effects = [ start next input ] }

let stage state expected result =
  let result = match expected.origin with
    | Scheduled _ -> { result with response_id = state.key.root }
    | Journal -> result
  in
  { next = { state with phase = Publishing (expected, result) };
    effects = [ Publish { turn = state.turn; run = state.run; expected; result } ] }

let keep state = { next = state; effects = [] }

let same_content left right = String.equal left.legacy_digest right.legacy_digest

let has_work state input =
  if input.human_blocks = [] then false else
  match Bot_task_input.root_digest input.legacy_digest with
  | None -> true
  | Some root_digest ->
      Bot_task_input.requests ~root:state.key.root input.human_blocks <> []
      || Option.fold ~none:true ~some:(fun latest ->
        Bot_task_input.saved_root_digest ~digest:latest.legacy_digest
          ~outline:latest.outline_edn <> Some root_digest) state.latest

let updated_input state input =
  match state.latest with
  | Some latest when input.revision <= latest.revision
                     || same_content input latest ->
      None
  | _ ->
      let ids = Block_ids.of_list input.human_blocks in
      let new_ids =
        if state.legacy = Some input.legacy_digest then Block_ids.empty
        else Block_ids.diff ids state.seen
      in
      let effects =
        if Block_ids.is_empty new_ids then [] else [ Acknowledge (Block_ids.elements new_ids) ]
      in
      Some ({ state with latest = Some input; legacy = None;
                         seen = Block_ids.union state.seen ids;
                         pending = Block_ids.union state.pending new_ids }, effects)

let observe state input =
  let input =
    match input.origin, pending_schedule state with
    | Scheduled _, Some occurrence -> { input with origin = Scheduled occurrence }
    | _ -> input
  in
  match updated_input state input with
  | None ->
      (match state.phase with
      | Waiting_to_publish (expected, result) -> stage state expected result
      | _ -> keep state)
  | Some (updated, acks) ->
      let transition =
        match state.phase with
        | Idle when state.legacy = Some input.legacy_digest -> keep updated
        | Idle when not (has_work state input) -> keep updated
        | Legacy_ready (digest, result) when digest = input.legacy_digest ->
            stage updated input result
        | Idle | Legacy_ready _ -> launch updated ~turn:(updated.turn + 1) input
        | Running _ when not (has_work state input) -> keep state
        | Running _ ->
            { next = updated; effects = [ Steer { run = updated.run; input } ] }
        | Publishing _ -> keep updated
        | Waiting_to_publish (expected, result) -> stage updated expected result
      in
      { transition with effects = transition.effects @ acks }

let step state event =
  match (state.phase, event) with
  | _, Observed input -> observe state input
  | _, Acknowledged ids ->
      let pending = Block_ids.diff state.pending (Block_ids.of_list ids) in
      if Block_ids.equal pending state.pending then keep state
      else keep { state with pending }
  | Running Queued, Thread_bound (run, thread)
    when run = state.run && Option.fold ~none:true ~some:(String.equal thread) state.thread ->
      keep { state with thread = Some thread; phase = Running Active }
  | Running _, Failed (run, applied) when run = state.run ->
      let latest = current state in
      if latest.revision > applied then launch state ~turn:state.turn latest
      else keep { state with phase = Idle }
  | Running Queued, Start_deferred run when run = state.run ->
      keep { state with phase = Idle; latest = None }
  | Running Active, Finished { run; applied; result } when run = state.run ->
      let latest = current state in
      if applied = latest.revision then stage state latest result
      else if applied < latest.revision then launch state ~turn:state.turn latest
      else keep state
  | Publishing (expected, result), Publication_finished (run, outcome) when run = state.run ->
      (match outcome with
      | Root_unavailable -> keep { state with phase = Waiting_to_publish (expected, result) }
      | Committed cutoff ->
          let latest = current state in
          if latest.revision > cutoff && not (same_content latest expected)
             && has_work { state with latest = Some expected } latest then
            launch state ~turn:(state.turn + 1) latest
          else keep { state with phase = Idle;
                                 latest = Some { expected with revision = max cutoff latest.revision } }
      | Input_changed input ->
          let updated, acks =
            updated_input state input |> Option.value ~default:(state, [])
          in
          let latest = current updated in
          let transition =
            if has_work { state with latest = Some expected } latest
            then launch updated ~turn:state.turn latest
            else keep { updated with phase = Idle }
          in
          { transition with effects = transition.effects @ acks })
  | _ -> keep state

let recovery state =
  let acks =
    if Block_ids.is_empty state.pending then []
    else [ Acknowledge (Block_ids.elements state.pending) ]
  in
  match state.phase with
  | Running Queued -> ([], start state (current state) :: acks)
  | Running Active ->
      let input = current state in
      if Option.is_some (Bot_task_input.root_digest input.legacy_digest)
         && Bot_task_input.requests ~root:state.key.root input.human_blocks <> []
      then ([], start state input :: acks)
      else ([ Failed (state.run, input.revision) ], acks)
  | Publishing (expected, result) -> ([], (stage state expected result).effects @ acks)
  | Idle | Waiting_to_publish _ | Legacy_ready _ -> ([], acks)

let show_input_event = function
  | Observed _ -> "observed"
  | Thread_bound _ -> "thread-bound"
  | Finished _ -> "finished"
  | Failed _ -> "failed"
  | Start_deferred _ -> "start-deferred"
  | Acknowledged _ -> "acknowledged"
  | Publication_finished _ -> "publication-finished"

let show state =
  match state.phase with
  | Idle -> "idle"
  | Running _ -> "running"
  | Publishing _ | Waiting_to_publish _ | Legacy_ready _ -> "publishing"

let str = Edn_util.string
let list strings = Edn_util.vector (List.map str strings)
let map fields =
  Edn_util.map (List.map (fun (key, value) -> (Edn_util.keyword key, value)) fields)
let optional encode = function Some value -> encode value | None -> Edn_util.nil
let field value key = Option.get (Edn_util.get value key)
let text value = Option.get (Edn_util.as_string value)
let integer value = Option.get (Edn_util.as_int64 value)
let values value = Option.get (Edn_util.as_seq value) |> Vec.to_list
let strings value = List.map text (values value)
let option decode value = if Edn_util.is_null value then None else Some (decode value)
let number value = Edn_util.int64 (Int64.of_int value)

let encode_input input =
  let schedule = match input.origin with
    | Journal -> Edn_util.nil
    | Scheduled occurrence ->
        map [ "task", str occurrence.task; "scheduled-ms", Edn_util.int64 occurrence.scheduled_ms;
              "journal-day", number occurrence.journal_day ]
  in
  map [ "schedule", schedule; "revision", Edn_util.int64 input.revision; "outline", str input.outline_edn;
        "blocks", list input.human_blocks; "legacy-digest", str input.legacy_digest ]

let decode_input value =
  let origin = match Edn_util.get value "schedule" with
    | Some schedule when not (Edn_util.is_null schedule) ->
        Scheduled { task = text (field schedule "task");
          scheduled_ms = integer (field schedule "scheduled-ms");
          journal_day = Int64.to_int (integer (field schedule "journal-day")) }
    | _ -> Journal
  in
  { origin; revision = integer (field value "revision"); outline_edn = text (field value "outline");
    human_blocks = strings (field value "blocks");
    legacy_digest = text (field value "legacy-digest") }

let encode_attachments attachments =
  let file { name; title } = map [ "name", str name; "title", str title ] in
  map [ "session-id", str attachments.session_id;
        "files", Edn_util.vector (List.map file attachments.files) ]

let decode_attachments value =
  let file entry =
    { name = text (field entry "name"); title = text (field entry "title") }
  in
  { session_id = text (field value "session-id");
    files = List.map file (values (field value "files")) }

let decode_schedule value =
  let task_title = text (field value "title") |> String.trim in
  let scheduled_ms = integer (field value "scheduled_ms") in
  if task_title = "" || String.length task_title > 2000
     || String.exists (fun c -> c < ' ') task_title
     || scheduled_ms <= 0L || scheduled_ms > 253402300799999L
  then invalid_arg "Invalid scheduled task title or timestamp";
  let decode_repeat repeat =
    let unit_name = text (field repeat "unit") in
    let frequency = Edn_util.get_int repeat "frequency" |> Option.get in
    let kind = text (field repeat "type") in
    if frequency <= 0 || not (List.mem unit_name [ "minute"; "hour"; "day"; "week"; "month"; "year" ])
       || not (List.mem kind [ "+"; "++"; ".+" ])
    then invalid_arg "Invalid scheduled task recurrence";
    { unit_name; frequency; kind }
  in
  let repeat = option decode_repeat (field value "repeat") in
  { task_title; scheduled_ms; repeat }

let encode_schedule schedule =
  let encode_repeat repeat =
    map [ "unit", str repeat.unit_name; "frequency", number repeat.frequency; "type", str repeat.kind ]
  in
  map [ "title", str schedule.task_title; "scheduled_ms", Edn_util.int64 schedule.scheduled_ms;
        "repeat", optional encode_repeat schedule.repeat ]

let encode_reply reply =
  map ([ "conclusion", str reply.conclusion; "details", list reply.details;
         "tasks", list reply.tasks; "schedule", optional encode_schedule reply.schedule ]
       @ Option.fold ~none:[]
           ~some:(fun attachments -> [ "attachments", encode_attachments attachments ])
           reply.attachments)

let decode_reply value =
  { conclusion = text (field value "conclusion"); details = strings (field value "details");
    tasks = strings (field value "tasks");
    attachments = Option.map decode_attachments (Edn_util.get value "attachments");
    schedule = Option.bind (Edn_util.get value "schedule") (option decode_schedule) }

let encode_result result =
  map [ "reply", optional encode_reply result.reply; "memory", list result.memory;
        "memory-revision", str result.memory_revision; "response-id", str result.response_id;
        "memory-id", str result.memory_id ]

let decode_result value =
  { reply = option decode_reply (field value "reply"); memory = strings (field value "memory");
    memory_revision = text (field value "memory-revision");
    response_id = text (field value "response-id"); memory_id = text (field value "memory-id") }

let encode snapshot =
  let phase =
    match snapshot.phase with
    | Idle -> [ str "idle" ]
    | Running Queued -> [ str "queued" ]
    | Running Active -> [ str "running" ]
    | Publishing (input, result) -> [ str "publishing"; encode_input input; encode_result result ]
    | Waiting_to_publish (input, result) -> [ str "waiting"; encode_input input; encode_result result ]
    | Legacy_ready (digest, result) -> [ str "ready"; str digest; encode_result result ]
  in
  map [ "version", number 1; "session", optional str snapshot.thread;
        "latest", optional encode_input snapshot.latest; "legacy", optional str snapshot.legacy;
        "seen", list (Block_ids.elements snapshot.seen);
        "pending", list (Block_ids.elements snapshot.pending);
        "turn", number snapshot.turn; "run", number snapshot.run;
        "phase", Edn_util.vector phase ]

let decode key ~legacy_inputs value =
  try
    let phase = values (field value "phase") in
    let thread = option text (field value "session") in
    match Edn_util.get value "version" with
    | None ->
        let legacy, phase =
          match phase with
          | [ label ] when text label = "idle" -> (option text (field value "processed"), Idle)
          | [ label; digest ] when List.mem (text label) [ "running"; "uncertain" ] ->
              (Some (text digest), Idle)
          | [ label; digest; result ] when text label = "ready" ->
              (None, Legacy_ready (text digest, decode_result result))
          | _ -> invalid_arg "Invalid legacy Bot phase"
        in
        initial { (empty key) with thread; legacy; phase; seen = Block_ids.of_list legacy_inputs }
    | Some version when integer version = 1L ->
        let phase =
          match phase with
          | [ label ] when text label = "idle" -> Idle
          | [ label ] when text label = "queued" -> Running Queued
          | [ label ] when text label = "running" -> Running Active
          | [ label; input; result ] when text label = "publishing" ->
              Publishing (decode_input input, decode_result result)
          | [ label; input; result ] when text label = "waiting" ->
              Waiting_to_publish (decode_input input, decode_result result)
          | [ label; digest; result ] when text label = "ready" ->
              Legacy_ready (text digest, decode_result result)
          | _ -> invalid_arg "Invalid Bot phase"
        in
        let ids name = strings (field value name) |> Block_ids.of_list in
        initial
          { key; thread; phase; latest = option decode_input (field value "latest");
            legacy = option text (field value "legacy"); seen = ids "seen"; pending = ids "pending";
            turn = integer (field value "turn") |> Int64.to_int;
            run = integer (field value "run") |> Int64.to_int }
    | _ -> Error Invalid_snapshot
  with _ -> Error Invalid_snapshot
