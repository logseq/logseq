val remove : unit -> unit
val apply_content : 'a -> unit
val reset_for_repo : 'a -> unit Js.Promise.t
val on_file_saved : 'a -> 'b -> unit
