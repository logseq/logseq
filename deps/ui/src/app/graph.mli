val default_config : string
val db_version_prefix : string
val full_graph_name : string -> string
val boot_trace : bool ref
val boot_mark : string -> unit
val init_worker : unit -> unit Js.Promise.t
val list_graphs : unit -> string list Js.Promise.t
val open_graph : ?drain:bool -> string -> Wire.t Js.Promise.t
val build_search_index : string -> unit
val create_graph :
  ?remote:bool -> ?background:bool -> ?create_only:bool -> ?import_type:string -> string -> string Js.Promise.t
val create_today_journal : string -> string Js.Promise.t
