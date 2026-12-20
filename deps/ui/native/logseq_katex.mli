val identifier : string
val register : Lui_extension.extension_registry -> unit
val source_of_element : Ui_services.el -> (string * bool) option
val source_attr : string
val el :
  ?key:string ->
  ?display_row:bool ->
  ?source_formula:bool ->
  ?color:string ->
  ?font_size:float ->
  block:bool -> display:bool -> tex:string -> unit -> Lui_elements.t
