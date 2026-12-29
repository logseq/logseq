val view : 'a -> Model.t Signal.signal -> 'b -> Lui_elements.t
val settings : window_view:(Model.t Signal.signal -> Lui_elements.t) -> 'a -> Model.t Signal.signal -> 'b -> Lui_elements.t
val quick_capture : 'a -> Model.t Signal.signal -> 'b -> Lui_elements.t
