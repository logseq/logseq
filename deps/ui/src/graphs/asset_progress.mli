type t = {
  ap_id : string;
  ap_direction : string;
  ap_loaded : int;
  ap_total : int;
}
val signal : scheduler:Signal.scheduler -> int Signal.signal
val find : string -> string -> t option
val fraction : t -> float option
val note :
  repo:string ->
  asset_id:string -> direction:string -> loaded:int -> total:int -> unit
val in_flight : string -> t list
