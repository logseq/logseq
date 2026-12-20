module S = Editor_state
module A = Editor_actions
val source : unit -> S.drag_owner option
val preview :
  unit -> (S.drag_owner * S.drag_owner Block_drag.target option) option
val ready : unit -> bool
val reset : unit -> unit
val cancel : unit -> unit
val arm : source:S.drag_owner -> x:float -> y:float -> unit
val activate : S.drag_owner -> unit
val move :
  x:float -> y:float -> target:S.drag_owner Block_drag.target option -> unit
val drop : alt:bool -> S.drag_owner Block_drag.target option -> unit
val consume_click : unit -> bool
val target_at :
  source:S.drag_owner ->
  hit:Ui_services.el ->
  row:Ui_services.el ->
  x:float -> y:float -> (S.drag_owner * Block_drag.zone) option * bool
