type rating = Again | Hard | Good | Easy
type card_state = New | Learning | Review | Relearning
type card = {
  due : int64;
  stability : float;
  difficulty : float;
  elapsed_days : int;
  scheduled_days : int;
  reps : int;
  lapses : int;
  cstate : card_state;
  last_repeat : int64;
}
val new_card : now:int64 -> card
val rating_of_string : string -> rating option
val string_of_rating : rating -> string
val next_card : now:int64 -> card -> rating -> card
val due_labels : now:int64 -> card -> string list
val state_wire : rating:rating -> card -> Wire.t
val ms_of_wire : Wire.t -> int64 option
val card_of_property_wire :
  Wire.t ->
  int64 option -> created_at:int64 option -> now:int64 -> card option
