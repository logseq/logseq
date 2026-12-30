type stop =
    Field of { scope : string; uuid : string; }
  | Control of { id : string; edit : bool; }
type section = Pills | Panel
type owner = { scope : string; container : string }
val owner : scope:string -> container:string -> owner
val control : id:string -> activate:(unit -> unit) -> Lui_elements.t -> Lui_elements.t
val activate_property : string -> bool
val page : string -> owner option
val register :
  ?is_page:bool ->
  Signal.scope -> owner -> section -> (unit -> stop list) -> unit
val stops : owner -> stop list
val control_visible : string -> bool
val edge : owner -> up:bool -> stop option
val adjacent :
  owner -> horizontal:bool -> up:bool -> (stop -> bool) ->
  [ `Visit of stop | `Owner_end | `Leave | `Stay ]
val many_property : string -> string option
val is_text_outline : string -> bool
val register_field : ?many_property:string -> ?text_outline:bool -> Signal.scope -> string -> owner -> unit
val field_owner : string -> owner option
