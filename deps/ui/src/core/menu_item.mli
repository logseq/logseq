val views_item_cls : 'a -> 'a
val graphs_cls : string
val submenu_content :
  label:string -> [< `general | `tree_item ] Lui_elements.el
val el :
  ?cls:string ->
  ?attrs:(string * string) list ->
  key:string ->
  ?before:Lui_elements.t list ->
  ?after:Lui_elements.t list ->
  ?data_attrs:(string * string) list ->
  ?icon:Lui_elements.icon ->
  ?label:string ->
  ?label_signal:string Signal.signal ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?checked:bool ->
  ?checked_signal:bool Signal.signal ->
  ?destructive:bool ->
  ?on_press_detail:(Lui_elements.pointer_detail -> unit) ->
  on_click:(unit -> unit) ->
  unit -> [< `dropdown_menu_item | `general | `toolbar_item ] Lui_elements.el
val dropdown_el :
  ?cls:string ->
  key:string ->
  ?data_attrs:(string * string) list ->
  ?icon:Lui_elements.icon ->
  ?label:string ->
  ?label_signal:string Signal.signal ->
  ?height:int ->
  ?after:Lui_elements.t list ->
  ?disabled:bool ->
  ?disabled_signal:bool Signal.signal ->
  ?checked:bool ->
  ?checked_signal:bool Signal.signal ->
  on_click:(unit -> unit) -> unit -> Lui_elements.dropdown_menu_item_el
val separator :
  ?mv:int ->
  ?mh:int ->
  key:string ->
  unit -> [< `dropdown_menu_item | `general | `toolbar_item ] Lui_elements.el
val dots_menu :
  key:string ->
  ?menu_cls:string ->
  ?compact:bool ->
  ?disabled_signals:(string * bool Signal.signal) list ->
  (string * string * bool * (unit -> unit)) list -> Lui_elements.t
val menu_link_foreground : string
val ac_chosen_bg : string
val menu_link :
  key:string ->
  id:string ->
  on_click:(unit -> unit) ->
  ?transition:bool ->
  ?plain_bg:bool ->
  ?chosen:bool ->
  ?chosen_bg:string ->
  ?chosen_signal:bool Signal.signal ->
  ?title:string -> Lui_elements.t list -> Lui_elements.t
