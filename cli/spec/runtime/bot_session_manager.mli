(** Pure session manager for one listener, scoped to one graph and one Bot
    page. It admits eligible top-level Journal blocks and owns one
    {!Bot_session.t} per block. It delegates all turn and steer decisions to
    [Bot_session.step]. *)

type init_error = Invalid_scope

type root = string
(** UUID of a top-level Journal block. *)

type session = private {
  key : Bot_session.key;
  generation : int;
}
(** Identifies one live instance. Reopening a blocked instance keeps its key
    and gets a new generation. *)

type observation = { root : root; input : Bot_session.input }

type config = { graph : string; bot_page : string; startup : observation list }
(** [startup] is the first complete observation for this listener and Bot
    page. Keep it fixed across reconnects. Use it to seed roots with no
    checkpoint, so their startup content does not trigger any work. *)

type restored = {
  snapshot : Bot_session.snapshot;
  outcomes : Bot_session.input_event list;
}
(** Outcomes reconciled since the last checkpoint, delivered in order.
    Recovery preserves the thread binding and checks outstanding runs and
    publications before issuing new work. An uncertain run is never launched
    again automatically. *)

type open_result = New | Restored of restored | Open_failed of string

type input_event =
  | Journal_observed of { sequence : int; roots : observation list }
      (** A successful, complete read of eligible roots. Ignore observations
          with a sequence at or below the last accepted one. A failed graph
          read leaves the last view in place. For a newly eligible root,
          open its session once and retain the newest input while it opens. *)
  | Session_opened of { session : session; result : open_result }
      (** Initialize one child reducer from its checkpoint, its startup input,
          or [Bot_session.empty] for a root absent at startup. Apply recovered
          outcomes first, then deliver the latest input if the root is still
          eligible. *)
  | Session_event of { session : session; event : Bot_session.input_event }
      (** Route a runtime outcome to its issuing session. Ignore callbacks
          from superseded generations. Graph observations enter through
          [Journal_observed]. *)
  | Session_blocked of { session : session; reason : string }
      (** Pause this session on a storage or recovery failure. Other sessions
          continue. Preserve the latest graph observation for retry. *)
  | Retry_session of root
      (** Reopen a blocked session if its root is eligible. Reload durable
          state before resuming. *)

type output_instruction =
  | Open_session of session
      (** Load and reconcile this root independently of all other roots.
          Return [New] only if the root has no durable session. Read errors
          must report [Open_failed]. *)
  | Dispatch of {
      session : session;
      checkpoint : Bot_session.snapshot;
      effects : Bot_session.output_instruction list;
    }
      (** Save the checkpoint and record its outstanding effects together
          before handing off the effects. A failed write reports
          [Session_blocked] and launches no effects from that checkpoint.

          Each session has an ordered handoff. Handing off [Start] never
          waits for the run to finish, so a later [Steer] can reach it while
          it runs. Separate sessions have independent handoffs and can
          start, steer and publish concurrently. Turn effects report back via
          [Session_event]. *)
  | Report_failure of { key : Bot_session.key; reason : string }

(** A root missing from a newer complete observation stops receiving human
    input. Keep its durable session so the same root can return to the same
    thread. Existing runs can settle. A start that has not been launched
    must check eligibility and report [Bot_session.Start_deferred] if the
    root is no longer eligible. Any reply still uses [Bot_session.Publish]'s
    conditional graph write. *)

type t

include Stm_spec_melange.S
  with type t := t
   and type config := config
   and type init_error := init_error
   and type input_event := input_event
   and type output_instruction := output_instruction

val is_eligible : t -> session -> bool
(** The instance still owns an eligible root and is available to launch work. *)

val is_open : t -> session -> bool
(** This generation still owns the root, including while it is ineligible. *)
