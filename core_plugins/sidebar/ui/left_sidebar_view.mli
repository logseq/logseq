open Plugin_api
module D = Logseq_el
module P = Lui_protocol
val nav_edit_menu :
  Sidebar_state.t -> [< `general | `tree_item ] Lui_elements.el
val nav_route :
  class_:string ->
  active:bool ->
  title:string ->
  icon_name:string ->
  ?shortcut:string -> string -> [< `general | `tree_item ] Lui_elements.el
val nav_group :
  Model.t Signal.signal ->
  Sidebar_state.t -> [< `general | `tree_item ] Lui_elements.el
val plugins_toolbar : Model.t Signal.signal -> Lui_elements.t
val graphs_selector :
  ?inline_indicator:bool -> Sidebar_state.t -> Model.t Signal.signal -> Lui_elements.t
val when_enabled : Model.t Signal.signal -> (unit -> Lui_elements.t) -> Lui_elements.t
val panel : Model.t Signal.signal -> Sidebar_state.t -> graph:(unit -> Lui_elements.t) -> Lui_elements.t
val menus : Model.t Signal.signal -> Lui_elements.t
val repos_menu : Sidebar_state.t -> Model.t Signal.signal -> Lui_elements.t
val all_pages_nav_id : string
val content_group : Sidebar_state.t -> key:string -> class_:string -> label:string -> empty_label:string -> items_sig:Model.page list Signal.signal -> li_class:string -> ul_class:string -> recent:bool -> Lui_elements.t
val nav_link : key:string -> class_:string -> active:bool -> title:string -> icon_name:string -> ?shortcut:string -> ?href:string -> ?link_id:string -> ?opens_dialog:bool -> on_click:(unit -> unit) -> ?more:Lui_elements.t -> unit -> Lui_elements.t
val page_item_el : Sidebar_state.t -> Model.page -> li_class:string -> recent:bool -> key:string -> Lui_elements.t
