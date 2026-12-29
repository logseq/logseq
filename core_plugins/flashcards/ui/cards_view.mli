open Plugin_api
val cards_body :
  ?scope:string -> ?min_height:int -> ?show_due:bool Signal.signal ->
  ?retry:(Cards_state.t -> unit) ->
  Cards_state.t -> Lui_elements.t
val render : Model.t Signal.signal -> Lui_elements.t
