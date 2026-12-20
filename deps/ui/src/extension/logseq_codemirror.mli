val identifier : string
val register : Lui_extension.extension_registry -> unit
val file_editor :
  ?key:string ->
  ?uuid:string ->
  ?lang:string ->
  ?value:string ->
  ?id:string ->
  ?style_class:string ->
  ?on_input:(string -> unit) ->
  ?on_commit:'a ->
  unit -> Lui_elements.t
val cm :
  ?key:string ->
  ?uuid:string ->
  ?instance_key:string ->
  ?lang:string ->
  ?value:string ->
  ?read_only:bool ->
  ?source_role:string ->
  ?id:string ->
  ?style_class:string ->
  ?on_event:(name:string -> value:string option -> key:string option -> unit) ->
  unit -> Lui_elements.t
