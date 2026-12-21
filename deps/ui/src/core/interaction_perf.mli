type t = {
  mutable label : string;
  mutable dispatch_ms : float;
  mutable send_ms : float;
  mutable flush_ms : float;
  mutable apply_ms : float;
  mutable virt_ms : float;
  mutable focus_ms : float;
  mutable op_count : int;
  mutable sig_rounds : int;
  mutable sig_effects : int;
  mutable mounted_nodes : int;
}
val begin_op : string -> unit
val note_dispatch : float -> unit
val note_send : float -> unit
val note_apply : float -> int -> unit
val note_virt : float -> unit
val note_focus : float -> unit
val note_flush : float -> Lui_runtime.flush_diagnostics -> unit
val time : (unit -> 'a) -> 'a * float
type js_sample = {
  label : string;
  dispatch : float;
  send : float;
  flush : float;
  apply : float;
  virt : float;
  focus : float;
  ops : int;
  sig_rounds : int;
  sig_effects : int;
  nodes : int;
  t : float;
}
val finish : unit -> unit
