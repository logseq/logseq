val split_ns : string -> string option * string
val camel_case : string -> string
val json_name_of_keyword : ?camel:bool -> string -> string
val hidden_key : Wire.t -> bool
val map_key_json : ?camel:bool -> Wire.t -> string
val json_of_wire : ?camel:bool -> Wire.t -> Json.t
val tx_data_json : Wire.t list -> Json.t
val key_reduces : Wire.t -> bool
val ref_ids : Wire.t -> Wire.t
val property_refs_to_ids : Wire.t -> Wire.t
val result_json_of_wire : Wire.t -> Json.t
val wire_to_string : Wire.t -> string
val wire_of_json : Json.t -> Wire.t
