val owns : int -> bool
val release : int -> unit
val claim : int -> (unit -> unit) -> unit
val corner : width:float -> height:float -> scale:float -> Lui_scene.rect
val owner : unit -> int option
