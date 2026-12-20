type owner = { scope : string; container : string; }
val owner : scope:string -> container:string -> owner
type target = {
  id : string;
  owner : owner;
  serial : int;
  property_id : string option;
  activate : unit -> unit;
}
val st : (string * string) list Signal.state option ref
val mount : Lui_ui.ui_context -> (string * string) list -> unit
val get_or_init :
  Signal.scheduler ->
  (string * string) list -> (string * string) list Signal.state
val ready : unit -> bool
val state : unit -> (string * string) list Signal.state
val value : unit -> (string * string) list
val signal : unit -> (string * string) list Signal.signal
val set : ((string * string) list -> (string * string) list) -> unit
val exit : unit -> unit
val activate_property : string -> bool
val target :
  ?property_id:string ->
  ?enabled:bool ->
  key:string ->
  owner:owner -> activate:(unit -> unit) -> Lui_elements.t -> Lui_elements.t
val start :
  owner:owner option ->
  rank:(string -> int) -> clear_selection:(unit -> unit) -> unit -> unit
