val page_items : Model.page -> Lui_elements.t list
val mask_email : string -> string
val global_items : unit -> Lui_elements.t list
val view :
  Float.t * float * float * bool -> Model.page option -> Lui_elements.t
val dialog_view : Model.t -> Lui_elements.t
