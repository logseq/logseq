module D = Logseq_el
module V = Views_state
module W = Wire
module Wr = Views_wire
module I = I18n
module Db = Views_db
module M = Model
type qsrc = QBlank | QDsl of string | QDatalog of W.t
val attach_function_owner :
  Signal.scope ->
  V.inst -> on_last_dispose:(unit -> unit) -> (unit -> unit) -> unit
val parse_src : string -> qsrc
val parse_src_result : string -> (qsrc, string) result
val spec_of :
  ?page_title:string ->
  ?built_in:bool -> W.t -> string -> qsrc -> (W.t, string) result
val query_error : string -> V.vstate -> V.vstate
val error_message : W.t -> string option
val decode_state : W.t -> V.vstate -> V.vstate
val decode_result : V.inst -> W.t -> unit
val collect_uuids : (W.t, 'a) result option -> string list -> string list
val run :
  ?page_title:string ->
  ?built_in:bool ->
  ?resume:((unit -> unit) -> unit) ->
  ?source:string -> V.inst -> ((V.vstate -> V.vstate) -> unit) -> unit
val query_value_block : W.t -> W.t option
val query_block_selector : string
val has_results_owner : V.inst -> bool
val refresh_block : V.inst -> (unit -> unit) -> unit
val watch_function :
  Lui_ui.ui_context -> V.inst -> string -> V.W.t Signal.signal
val save_src :
  ?after:(unit -> unit) -> advanced:bool -> V.inst -> string -> unit
val cm_host : ?advanced:bool -> V.inst -> Lui_elements.t
