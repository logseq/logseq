val body : Model.t Signal.signal -> Lui_elements.t
val open_ :
  select:(Wire.t -> unit) ->
  selected:string option -> themes:Wire.t list -> unit -> unit
