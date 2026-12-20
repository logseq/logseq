module P = Lui_protocol
val shell : Model.t Signal.signal -> Lui_elements.t
val overlays :
  ?quick_capture:bool -> Model.t Signal.signal -> Lui_elements.t
val help_area : Model.t Signal.signal -> Lui_elements.t
val dots_button : Lui_elements.t
val skip_to_main : Lui_elements.t
val not_found_page : Lui_elements.t
val recent_controls_visible : Model.t -> bool
val recent_slider : Model.t Signal.signal -> Lui_elements.t
val search_button : ?key:string -> unit -> Lui_elements.t
