(** Pure transition contract for one journal block. *)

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

type t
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

include Stm_spec_melange.S
  with type t := t
   and type config := config
   and type init_error := init_error
   and type input_event := input_event
   and type output_instruction := output_instruction

val empty : snapshot
val snapshot : t -> snapshot
