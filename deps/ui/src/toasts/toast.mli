val dismiss : int -> unit
val show :
  ?key:string ->
  ?code:Model.toast_code -> ?duration:int -> kind:string -> string -> unit
val success : string -> unit
val error : string -> unit
val warning : string -> unit
val warning_when_ready : string -> unit
val reserved_graph_name_key : string
val code : ?prefix:string -> ?copy_first:bool -> string -> unit
val link : label:string -> string -> unit
