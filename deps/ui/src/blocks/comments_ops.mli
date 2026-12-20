module W = Wire
val comment_ident : string
val is_comments_area : Model.block -> bool
val is_comment : ?parent:Model.block -> Model.block -> bool
val comment_target_block_p : parent:Model.block option -> Model.block -> bool
val eligible_targets :
  parent_of:(Model.block -> Model.block option) ->
  Model.block list -> Model.block list
val can_comment :
  parent_of:(Model.block -> Model.block option) -> Model.block list -> bool
val comment_owned_by : current_user:string option -> Model.block -> bool
val take_reply_focus_request : string -> bool
val reveal : string -> unit
val request_reveal : string -> unit
val reveal_if_requested : string -> unit
val ensure_for : on_ready:(string -> unit) -> string list -> unit
val submit : string -> unit
val delete : string -> unit
