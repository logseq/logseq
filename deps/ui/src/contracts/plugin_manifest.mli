type error =
    Not_an_object
  | Unknown_keys of string list
  | Missing_field of string
  | Invalid_field of string
  | Invalid_id of string
  | Invalid_main of string
  | Unknown_capability of string
  | Duplicate_capability of string
  | Version_not_supported of string
type kind =
    Headless
  | Webview of { entry : string; }
  | Theme of { entry : string; }
type asset_type = {
  asset_ext : string;
  asset_slash : string option;
  asset_slash_desc : string option;
}
type t = {
  id : string;
  name : string;
  version : string;
  main : string;
  kind : kind;
  capabilities : Plugin_protocol.capability list;
  description : string option;
  author : string option;
  settings_schema : Json.t option;
  min_host_version : string option;
  asset_types : asset_type list;
  renderers : string list;
  raw : Json.t;
}
val error_name : error -> string
val valid_id : string -> bool
val valid_main : string -> bool
val capability_to_string : Plugin_protocol.capability -> string
val validate : Json.t -> (t, error) result
val check_host : version:string -> t -> (t, error) result
val load_mode : t -> [> `commands | `read_only ]
val renderers : t -> string list
