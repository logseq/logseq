val header_height : int
val current_caption_background : unit -> string
type window_controls = Drawn of bool | Native of {width : int; height : int}
type toolbar_controls
val set_window_controls : window_controls option -> unit
val overlays : ?quick_capture:bool -> Model.t Signal.signal -> Lui_elements.t
val help_area : Model.t Signal.signal -> Lui_elements.t
val not_found_page : Lui_elements.t
val localized :
  (unit -> Lui_elements.general Lui_elements.el) -> Lui_elements.t
val shell : Model.t Signal.signal -> Lui_elements.t
val topbar : ?separate_controls:toolbar_controls -> inset:int Signal.signal -> Model.t Signal.signal -> Lui_elements.t
val search_btn : ?key:string -> unit -> Lui_elements.t
val dots_btn : Lui_elements.t
