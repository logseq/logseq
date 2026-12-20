module S = Editor_state
module W = Wire
module U = I18n
val is_comments_area : Model.block -> bool
val comment_target_block_p : parent:Model.block option -> Model.block -> bool
val eligible_targets :
  parent_of:(Model.block -> Model.block option) ->
  Model.block list -> Model.block list
val can_comment :
  parent_of:(Model.block -> Model.block option) -> Model.block list -> bool
val reveal : string -> unit
val ensure_for : string list -> unit
val add_comment : unit -> unit
val area_view : String.t -> Model.block -> Lui_elements.t
