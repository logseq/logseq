open Plugin_api
val identifier : string
val register : Lui_extension.extension_registry -> unit
val view : frame:Layout_plugin.frame -> int -> string -> Lui_elements.t
val commit_url : string -> int -> string -> unit
val retains_leaf : int -> bool
val request_page_focus : (int -> unit) ref
val open_link : shift:bool -> string -> unit
