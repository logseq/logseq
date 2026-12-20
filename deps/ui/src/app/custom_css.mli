val theme_id : string
val file_path : string
val starts_with_http : string -> bool
val reset_for_repo : string -> unit Js.Promise.t
val on_file_saved : string -> string -> unit
val remove : unit -> unit
val apply_content : string -> unit
