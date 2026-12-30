module U = Ui_services
module I = I18n
type menu_item =
    MItem of string * (unit -> unit)
  | MCheck of string * bool * (bool -> unit)
  | MLiveCheck : string * 'a Signal.signal * ('a -> bool) *
      (unit -> unit) -> menu_item
  | MCheckGroup of string * string * bool * (bool -> unit)
  | MSub of string * menu_item list
  | MCustom of string * Lui_elements.t * (unit -> bool)
  | MSep
type select_item = {
  si_label : string;
  si_value : string;
  si_extra : Wire.t option;
}
type popup = {
  p_id : int;
  p_anchor : string option;
  p_view : Lui_elements.t;
  p_key : (U.ev -> unit) ref;
}
val open_popups : popup list ref
val stack_cells : (Signal.scheduler * popup list Signal.state) list ref
val next_id : int ref
val open_signal : Signal.scheduler -> bool Signal.signal
val open_for_anchors : Signal.scheduler -> string list -> bool Signal.signal
val close_entry : int -> unit
val close_top : unit -> unit
val close_all : unit -> unit
val close_if_anchor_open : string -> bool
val push : ?anchor:string -> Lui_elements.t -> int
type popup_anchor =
    Target of string
  | Rectangle of (float * float * float * float)
val anchored_popover :
  key:string ->
  id:string ->
  anchor:popup_anchor ->
  align_end:bool ->
  cls:string ->
  card:bool ->
  ?role:Lui_elements.popover_role ->
  ?padding:int ->
  ?max_height_viewport:float ->
  on_dismiss:(unit -> unit) -> Lui_elements.t list -> Lui_elements.t
type menu_state = {
  mf : int;
  msub : int;
  sub_focus : bool;
  mcheck : (int * bool) list;
}
val menu_level :
  pid:int ->
  cls:string ->
  register:((U.ev -> unit) -> unit) -> menu_item list -> Lui_elements.t
val show_menu :
  anchor:U.el ->
  ?align_end:bool ->
  ?cls_prefix:string -> ?toggle:bool -> menu_item list -> unit
val fixed_items : 'a -> Lui_ui.ui_context -> 'a Signal.signal
val show_select :
  anchor:U.el ->
  items:(Lui_ui.ui_context -> select_item list Signal.signal) ->
  placeholder:string ->
  ?multiple:bool ->
  ?surface:[< `menu | `popover > `menu ] ->
  ?item_icon:(select_item -> Lui_elements.icon option) ->
  ?icon_color:(Lui_elements.icon -> string option) ->
  ?show_check:bool ->
  ?selected_values:string list ->
  ?input_padding_horizontal:int ->
  ?width:int ->
  ?fit_results:bool ->
  ?limit:int ->
  ?on_apply:(string list -> unit) ->
  ?extra:(unit -> Lui_elements.t option) ->
  ?wrap_cls:string ->
  ?align_end:bool ->
  ?footer:Lui_elements.t list ->
  ?custom_content:(select_item -> (string * Lui_elements.t) option) ->
  ?toggle:bool ->
  ?search_only:(select_item -> bool) -> ?prefer_exact_match:bool ->
  on_chosen:(select_item -> bool -> select_item list -> unit) -> unit -> unit
val show_code_language_picker :
  anchor:U.el -> languages:string list -> on_choose:(string -> unit) -> unit
val show_native_code_language_picker :
  anchor:U.el -> languages:string list -> on_choose:(string -> unit) -> unit
val show_custom :
  anchor:U.el ->
  ?align_end:bool ->
  ?owner_scope:Signal.scope ->
  ?toggle:bool -> cls:string -> Lui_elements.t -> unit
val layer : Lui_elements.t
val open_cells : (Signal.scheduler * bool Signal.state) list ref
