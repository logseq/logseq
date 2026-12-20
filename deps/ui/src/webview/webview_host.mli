type instance = {
  id : string;
  name : string;
  entry : string;
  capabilities : Plugin_protocol.capability list;
  asset_types : Plugin_manifest.asset_type list;
  broker : Plugin_broker.t;
  session : Plugin_broker.session;
}
val register_builtin :
  id:string ->
  name:string ->
  entry:string ->
  ?asset_types:Plugin_manifest.asset_type list ->
  Plugin_protocol.capability list -> unit
val all : unit -> instance list
val find : string -> instance option
val plugin_for_ext : string -> instance option
val slash_asset_creators :
  unit -> (string * string * string * string option) list
val entry_url : instance -> string
val name : instance -> string
val detach : string -> unit
val install : unit -> unit
