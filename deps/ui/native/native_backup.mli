val snapshot : string -> string -> unit Js.Promise.t
val stop : unit -> unit
val start : string -> unit
val db : string -> string
val metadata : string -> string
val hour_ms : int
val keep : int
val entries : string -> string -> (int * string) list
val run : graphs_dir:string -> repo:string -> now:int -> snapshot:(string -> unit Js.Promise.t) -> defer:(int -> unit) -> unit Js.Promise.t
