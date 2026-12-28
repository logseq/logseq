val navigate_to_page :
  ?open_known:(string -> Wire.t option -> unit) -> string -> unit
val click_target : string -> Ui_services.ev -> Ui_services.el option
val recent_ids_of_storage : string -> int list
val page_set_hits : Wire.t list -> bool
val page_ref_target : Ui_services.ev -> Ui_services.el option
val page_ref_destination : Ui_services.el -> string option
val open_ref_in_tab : string -> unit
val tab_modifier : ctrl:bool -> meta:bool -> bool
