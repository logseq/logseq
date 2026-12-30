val extension_panes : (unit -> (string * string) list) ref
val view : leaf:int -> choose:(Layout_model.payload -> unit) -> cancel:(unit -> unit) -> Lui_elements.t
val result_label : string -> string
val documents : ?exclude_page:string -> string -> string -> (string * Layout_model.payload) list Js.Promise.t
