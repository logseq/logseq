module S = Editor_state
val marquee : Lui_elements.t
val shift_page_title_uuid : Ui_services.ev -> string option
val is_down : unit -> bool
val consume_suppress : unit -> bool
val modifier_select : ?head_scope:string -> ?head_owner:(string * string) -> Ui_services.ev -> S.String_set.elt -> bool
val pointerdown : Ui_services.ev -> unit
val pointermove : Ui_services.ev -> unit
val pointerup : Ui_services.ev -> unit
val extend_to : S.String_set.elt -> unit
