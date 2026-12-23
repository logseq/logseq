val save : string -> string -> string -> unit
type save_status = Save_idle | Save_saving | Save_failed | Save_conflict of Wire.t
val view : path:string -> Model.t Signal.signal -> Lui_elements.t
