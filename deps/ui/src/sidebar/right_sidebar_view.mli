module D = Logseq_el
module P = Lui_protocol
val topbar_btn : string -> string -> (unit -> unit) -> Lui_elements.t
val item_title :
  ?search:Cmdk_view.sidebar_instance ->
  Sidebar_state.item -> Lui_elements.t
val help_trigger : on_press:(unit -> unit) -> unit -> Lui_elements.t
val help_menu :
  close:(unit -> unit) ->
  open_handbook:(unit -> unit) ->
  open_bug_report:(unit -> unit) -> unit -> Lui_elements.t
val shortcut_help : unit -> Lui_elements.general Lui_elements.el
val item_body :
  ?search:Cmdk_view.sidebar_instance ->
  ?heading:Lui_elements.t ->
  blocks:Model.block list Signal.signal ->
  Sidebar_state.t -> int -> Sidebar_state.item -> Lui_elements.t
val plugin_popup_overlay :
  Lui_ui.ui_context -> Lui_elements.general Lui_elements.el
val inner :
  ?viewport:float Signal.signal ->
  Sidebar_state.t ->
  Model.t Signal.signal ->
  cap_dock_width:bool -> Lui_elements.general Lui_elements.el
val render :
  ?cap_dock_width:bool ->
  ?viewport:float Signal.signal -> Model.t Signal.signal -> Lui_elements.t
val object_tabs_host : Sidebar_state.item -> Lui_elements.t list
