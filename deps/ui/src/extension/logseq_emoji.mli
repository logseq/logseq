val identifier : string
val schema : Lui_extension.extension_component_schema
val register : Lui_extension.extension_registry -> unit
val el :
  ?key:string ->
  ?data_attrs:(string * string) list ->
  name:string -> unit -> Lui_elements.t
