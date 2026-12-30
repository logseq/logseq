val repo : unit -> string
val arg_is_nil : Js.Json.t -> bool
val arg_wire : Js.Json.t -> Wire.t
val arg_string : Js.Json.t -> string option
val arg_map : Js.Json.t -> Wire.t
val resolved : 'a -> 'a Js.Promise.t
val resolved_wire : Wire.t -> Js.Json.t Js.Promise.t
val resolved_result : Wire.t -> Js.Json.t Js.Promise.t
val resolved_nil : Js.Json.t Js.Promise.t
val call : string -> Wire.t list -> Js.Json.t Js.Promise.t
val trim_leading : string -> string
val ident_char_ok : char -> bool
val normalize_ident_name : String.t -> String.t
val property_title : string -> string
val sanitize_property_name : string -> String.t
val property_ident : string -> string
val page_name_sanity_lc : string -> string
val find_from : string -> int -> string -> int
val page_ref_names : string -> string list
val replace_all : string -> pat:string -> rep:string -> string
val collect_title_strings : Wire.t -> string list -> string list
val edn_escape : string -> string
val hashtag_names : string -> string list
val fetch_tag_names : string list -> string list Js.Promise.t
val fetch_ref_uuids : string list -> (string * string) list Js.Promise.t
val rewrite_title_refs :
  tags:string list -> (string * string) list -> Wire.t -> Wire.t
val resolve_title_refs : Wire.t list -> Wire.t list Js.Promise.t
val get_many_for_repo :
  string -> Wire.t list -> Wire.t option list Js.Promise.t
val get_many : Wire.t list -> Wire.t option list Js.Promise.t
val readable_properties : (Wire.t * Wire.t) list -> Wire.t
val all_block_properties_for_repo :
  string -> int option -> Wire.t -> Wire.t Js.Promise.t
val apply_ops_for_repo :
  origin:Outliner_request.origin ->
  ?resolve_refs:bool ->
  ?before_commit:(unit -> unit) ->
  ?validate_ops:(Wire.t list -> unit) ->
  ?refresh:bool -> string -> Wire.t list -> Wire.t -> Wire.t Js.Promise.t
val create_page_for_repo :
  origin:Outliner_request.origin -> ?flags:(Wire.t * Wire.t) list -> string -> string -> (string * bool) option Js.Promise.t
val apply_op_for_repo :
  origin:Outliner_request.origin ->
  string -> string -> Wire.t list -> Wire.t Js.Promise.t
val apply_op :
  origin:Outliner_request.origin ->
  string -> Wire.t list -> Wire.t Js.Promise.t
val get_by_id_for_repo : string -> Wire.t -> Wire.t Js.Promise.t
val get_by_id : Wire.t -> Wire.t Js.Promise.t
val get_entity_for_repo : string -> string -> Wire.t Js.Promise.t
val get_entity : string -> Wire.t Js.Promise.t
val eid_wire_of_json : Js.Json.t -> Wire.t option
val get_entity_json_for_repo : string -> Js.Json.t -> Wire.t Js.Promise.t
val get_entity_json : Js.Json.t -> Wire.t Js.Promise.t
val get_entity_ident : string -> Wire.t Js.Promise.t
val is_class_entity : Wire.t -> bool
val block_uuid_of : Wire.t -> string option
val entity_of_arg : Js.Json.t -> Wire.t Js.Promise.t
val keywordize_keys : Wire.t -> Wire.t
