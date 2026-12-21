val dialog_spec :
  string -> int * (float -> Float.t) * Ui_components.Prop.t list
val dialog_view : string -> Model.t Signal.signal -> Lui_elements.t
val render : ?quick_capture:bool -> Model.t Signal.signal -> Lui_elements.t
