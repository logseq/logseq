val dom :
  ?key:string ->
  ?tag:string ->
  ?attrs:(string * string) list ->
  ?events:string ->
  ?style_class:string ->
  ?style_class_signal:Lui_protocol.wire_value Signal.signal ->
  ?attrs_signal_v:Lui_protocol.wire_value Signal.signal ->
  ?text_signal:Lui_protocol.wire_value Signal.signal ->
  ?id_signal:Lui_protocol.wire_value Signal.signal ->
  ?ext_props:(string * Lui_protocol.wire_value) list ->
  ?ext_prop_signals:(string * Lui_protocol.wire_value Signal.signal) list ->
  ?id:string ->
  ?text:string ->
  ?on_dom_event:(string -> string option -> unit) ->
  Lui_elements.t list -> Lui_elements.t
type target = {
  url : string;
  repo : string;
  repository : string;
  html : string;
}
val open_readme : Js.Json.t -> unit
val body : Model.t Signal.signal -> Lui_elements.t
