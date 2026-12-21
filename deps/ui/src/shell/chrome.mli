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
val native_inset_clearance : (Lui_elements.t -> Lui_elements.t) ref
val native_tab_strip_spacer : (Model.t Signal.signal -> Lui_elements.t) ref
val localized :
  (unit -> Lui_elements.general Lui_elements.el) -> Lui_elements.t
val native_pane_prefix : (unit -> Lui_elements.t) ref
val native_pane_suffix : (unit -> Lui_elements.t) ref
val topbar : Model.t Signal.signal -> Lui_elements.t
val dots_btn : Lui_elements.t
val search_btn : ?key:string -> unit -> Lui_elements.t
val native_shell_bottom : (unit -> Lui_elements.t) ref
val install_document_refresh :
  (scope:Signal.scope -> (unit -> unit) -> unit) ref
