(** Pure state machine for one Bot session. The listener keeps one instance per
    graph, Bot page and top-level Journal block. All human descendants of that
    block feed the same instance and reuse its agent session.

    The listener dispatches events serially within each instance and runs
    effects asynchronously. It continues observing graph changes while the agent
    runs. An active instance never blocks another instance from starting,
    steering or publishing. *)

type key = {
  graph : string;
  bot_page : string;
  root : string;
}
(** [bot_page] and [root] are block UUIDs. *)

type thread_id = string
type turn_id
(** Identifies one logical Journal turn through publication. *)

type run_id
(** Identifies one adapter run. A logical turn may use more than one run in the
    same thread if the agent finishes before a steer can reach it. *)

type revision = int64
(** Increases within a session whenever its effective human input changes. *)

type occurrence = { task : string; scheduled_ms : int64; journal_day : int }
type origin = Journal | Scheduled of occurrence

type input = {
  origin : origin;
  revision : revision;
  outline_edn : string;
  human_blocks : string list;
  legacy_digest : string;
}
(** Complete effective input for the root and its human descendants. Excludes
    Bot-authored content and empty placeholder leaves. Human replies nested
    under a Bot reply still count. IDs in [human_blocks] are block UUIDs.
    Reaction writes, Bot replies and changes to linked page titles do not
    advance [revision]. *)

val same_content : input -> input -> bool
(** Compare the human outline using its original digest, independent of the
    reference labels included in [outline_edn] as model context. *)

type attachment = { name : string; title : string }
(** [name] is the exact name of the uploaded file. [title] is the text shown in
    the graph. Neither field is a local path. *)

type attachments = { session_id : thread_id; files : attachment list }
(** The adapter supplies the cloud session ID from its connection. *)

type repeat = private { unit_name : string; frequency : int; kind : string }
type schedule = private { task_title : string; scheduled_ms : int64; repeat : repeat option }

val decode_schedule : Melange_edn_melange.any -> schedule
(** Validate a request to create one native task in the listener's schedule. *)

type reply = {
  conclusion : string;
  details : string list;
  tasks : string list;
  attachments : attachments option;
  schedule : schedule option;
}

type agent_run = {
  steer : input -> unit;
  (** Supply the full latest input during execution. The adapter may interrupt
      and resubmit the work on the same session. *)
  stop : unit -> unit;
  (** Stop the adapter and release its resources. The session remains resumable. *)
  completed : (revision * reply option * string list, revision * string) result Cli_effect.t;
  (** Report the revision used by the reply and memory, or the revision at
      which execution failed. *)
}

type plan_status = Pending | In_progress | Completed
type plan_step = { step_title : string; status : plan_status }
type progress_content = Summary of string | Plan of plan_step list
(** A user-facing activity title or the agent's current ordered checklist.
    An empty plan clears the previous checklist. Keep private reasoning,
    raw commands and tool output out. *)

type progress = { input_revision : revision; content : progress_content }

type attachment_loader = limit:int -> string -> (string, string) result Cli_effect.t
(** Load the named file as bytes, honoring the byte limit. *)

module type AGENT = sig
  val thread_prefix : string
  (** Checkpoint namespace, including a trailing colon. The default backend
      uses the empty prefix for its existing unqualified thread IDs. *)

  val start :
    workspace:string ->
    thread:thread_id option ->
    on_thread:(thread_id -> unit) ->
    on_progress:(progress -> unit) ->
    memory:string ->
    input ->
    agent_run
  (** Create or resume the backend's session. Call [on_thread] before
      submitting work, so the listener can persist the ID. If checkpointing
      fails, stop without sending the request. Report progress only for active
      work. The listener coalesces progress and decides when to publish it. *)

  val attachment_loader : thread_id -> (attachment_loader, string) result Cli_effect.t
  (** Open a loader scoped to the backend session, or report that attachments
      are unavailable. *)
end

type turn_result = {
  reply : reply option;
  memory : string list;
  memory_revision : string;
  response_id : string;
  memory_id : string;
}

type publication =
  | Committed of revision
  | Input_changed of input
  | Root_unavailable

type input_event =
  | Observed of input
      (** Ignore observations older than or equal to the latest revision. A
          newer revision starts an idle session or steers its active run. *)
  | Thread_bound of run_id * thread_id
      (** The adapter is ready to start work with this thread. Checkpoint this
          event before sending the turn request. Later runs reuse the thread. *)
  | Finished of { run : run_id; applied : revision; result : turn_result }
      (** [applied] identifies the input actually included in the result.
          If it predates the latest input, discard the result and continue the
          same logical turn on the same thread using the latest input. *)
  | Failed of run_id * revision
      (** A failed run may be replaced if it never reached the latest input. *)
  | Start_deferred of run_id
      (** The root left the eligible set before external work started. *)
  | Acknowledged of string list
  | Publication_finished of run_id * publication
      (** [Input_changed] continues the same logical turn. [Committed] closes
          it with the last graph revision known to match its input. A change
          after that revision can start a new logical turn.
          [Root_unavailable] pauses publication until the root is eligible. *)

type output_instruction =
  | Start of {
      turn : turn_id;
      run : run_id;
      thread : thread_id option;
      input : input;
    }
      (** Start an agent run. Create the session's thread only on its first run.
          A session has at most one active run. *)
  | Steer of { run : run_id; input : input }
      (** Send the latest outline to the active adapter immediately.
          The adapter retains the newest pending steer while the turn starts.
          If the turn ends before the steer is applied, its [Finished] event
          reports the input it actually used. *)
  | Acknowledge of string list
      (** Add an idempotent eyes reaction to newly observed human block UUIDs.
          Completion of this effect does not gate starting or steering. *)
  | Publish of {
      turn : turn_id;
      run : run_id;
      expected : input;
      result : turn_result;
    }
      (** Before writing, check that the effective graph input still matches
          [expected] and the root remains routed to this Bot. If that check
          finds changed input, report [Input_changed]. Otherwise append the
          reply and tasks under the root and include memory if its page still
          matches the memory read for this turn. A change between the check
          and the write is processed as follow-up input. An empty reply
          still checks freshness before committing the turn. *)

(** Only events for the active run and its outstanding publication can change
    that turn. Observations during publication update the latest input. The
    publication result determines whether that input continues the current
    turn or starts the next one. The last confirmed input revision defines
    the cutoff for follow-ups. *)

type t
type snapshot
type config = snapshot
type init_error = Invalid_snapshot

include Stm_spec_melange.S
  with type t := t
   and type config := config
   and type init_error := init_error
   and type input_event := input_event
   and type output_instruction := output_instruction

val empty : key -> snapshot
val at_startup : key -> input -> snapshot
(** Record the startup outline and its human block IDs in an idle session.
    Only a later change to the outline can start a turn. No reactions for
    the startup inputs are pending. *)
val snapshot : t -> snapshot
val pending_schedule : snapshot -> occurrence option
(** The source of a scheduled turn still in progress or awaiting publication. *)
val interrupted_schedule : snapshot -> occurrence option
(** A model run with no durable result. Release its claim before recovery. *)
val key : t -> key

val recovery : snapshot -> input_event list * output_instruction list
(** On listener restart, resume starts that never reached the model, and
    recover durable publication and reaction effects. An interrupted model
    turn is never replayed automatically. *)

val encode : snapshot -> Melange_edn_melange.any
val decode :
  key -> legacy_inputs:string list -> Melange_edn_melange.any ->
  (snapshot, init_error) result
