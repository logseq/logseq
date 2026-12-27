val extension_panes : (unit -> (string * string) list) ref
val view : leaf:int -> choose:(Layout_model.payload -> unit) -> cancel:(unit -> unit) -> Lui_elements.t
