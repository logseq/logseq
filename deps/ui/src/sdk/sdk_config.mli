val config_path : string
val on_graph_shortcuts : (string -> Wire.t option -> unit) ref
val set_global_config : Wire.t -> unit
val edit_config : string -> (Wire.t -> Wire.t) -> Wire.t * string
val published_config : Wire.t option ref
exception Config_duplicate_key of string
exception Config_schema_error of string list
val start_of_week : Wire.t -> int
val calendar_week_starts_on : unit -> int
val report_config_error : ?path:string -> exn -> unit
val validate_config_content : string -> Wire.t
val note_file_saved : string -> string -> string -> unit
val read_config : string -> Wire.t Js.Promise.t
val write_config : string -> Wire.t -> unit Js.Promise.t
val mutate_config : string -> (Wire.t -> Wire.t) -> unit Js.Promise.t
val get_configs :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val set_configs : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val sync_markdown_mirror : Action.t -> unit
