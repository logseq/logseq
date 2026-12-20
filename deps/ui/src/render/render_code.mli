val block :
  self:string ->
  lang:string ->
  native:bool ->
  source_role:string ->
  on_event:(name:string -> value:string option -> key:string option -> unit) ->
  ?id:string ->
  ?editable:bool ->
  ?actions:(instance_key:string -> calc:bool -> Lui_elements.t) ->
  ?extra:Lui_elements.t list -> string -> Lui_elements.t
