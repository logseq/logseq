module S = Properties_state
val with_value_hover :
  property_type:string -> Lui_elements.t -> Lui_elements.t
val next_key : unit -> string
val virtual_anchor_rect :
  float * float * 'a * float -> float * float * float * float
val virtual_anchor_for_id : string -> (float * float * float * float) option
val open_at :
  ?role:Lui_elements.popover_role ->
  ?cls:string -> x:float -> y:float -> Lui_elements.t -> string
val close_value : string -> unit
val toggle_value : string -> (key:string -> generation:int -> unit) -> unit
val open_anchored :
  ?key:string ->
  ?generation:int ->
  ?keep_anchor:bool ->
  ?role:Lui_elements.popover_role ->
  ?cls:string ->
  ?width:int ->
  ?padding:int ->
  ?anchor_offset:float ->
  ?anchor_alignment_offset:float ->
  ?anchor_alignment:Lui_elements.anchor_alignment ->
  ?fill_available:bool ->
  ?modal:bool -> Ui_services.el -> Lui_elements.t -> string
val open_anchored_right :
  ?role:Lui_elements.popover_role ->
  ?cls:string -> ?padding:int -> Ui_services.el -> Lui_elements.t -> string
