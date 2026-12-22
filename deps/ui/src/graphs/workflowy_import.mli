type outline = { text : string; note : string option; complete : bool; children : outline list }
val convert : title:string -> outline list -> Wire.t
