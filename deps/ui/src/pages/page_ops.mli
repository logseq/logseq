val register_title_commit :
  scope:Signal.scope ->
  editor_id:string -> (unit -> bool Js.Promise.t) -> unit
val cancel_title_navigation : unit -> unit
val open_recycle : unit -> unit
val after_title_edit : (unit -> unit) -> unit
val try_open_pdf_annotation :
  ?annotation:Wire.t -> ?open_pdf:(Model.block -> unit) -> string -> bool Js.Promise.t
val open_ref_in_new_window :
  ?open_pdf:(Model.block -> unit) option -> string -> unit
val cloud_graph : sync_server:string option -> string -> bool
val copy_url : ?block:bool -> string option -> unit
val set_public : string -> bool -> unit Js.Promise.t
val set_long_form : string -> bool -> unit Js.Promise.t
val rename : string -> string -> unit Js.Promise.t
val restore_recycled : string -> string -> unit Js.Promise.t
val delete : string -> unit Js.Promise.t
val convert_to_tag : int -> unit Js.Promise.t
val convert_tag_to_page : int -> unit Js.Promise.t
