module D = Logseq_el
module I = I18n
module V = Views_state
module Wr = Views_wire
module W = Wire
module P = Views_popup
module L = Lui_protocol
type t = Lui_elements.t
val icon_el : ?cls:string -> string -> Lui_elements.t
val count_of : V.vstate -> int
val sorting_popup : V.inst -> P.U.el -> unit
val filter_value_phase :
  V.inst -> anchor:P.U.el -> ?align_end:bool -> ?index:int -> V.column -> unit
type filter_editor = Choices | Text | Number | Range
val filters_row : ?margin_bottom:int -> V.inst -> Lui_elements.t
val render_head : V.inst -> Lui_elements.t
val load_ref_filters : V.inst -> unit
val reference_filter_options : query:string -> selected:(int * string) list -> ((int * string) * int) list -> ((int * string) * int) list
val filter_popup : ?align_end:bool -> V.inst -> Ui_services.el -> unit
val ref_filter_dialog : owner_scope:Signal.scope -> V.inst -> Ui_services.el -> unit
val filter_value_label : V.inst -> V.filter_clause -> string
