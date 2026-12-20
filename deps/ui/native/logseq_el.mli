val web_profile : Lui_protocol.platform_profile
val native_profiles : Lui_protocol.platform_profile list
val identifier : string -> string
val child_identifiers : string list
val video_fullscreen_event : string
val register : Lui_extension.extension_registry -> unit
val register_all : Lui_extension.extension_registry -> unit
val attrs_json : (string * string) list -> string
val class_signal :
  'a Signal.signal -> ('a -> string) -> Lui_protocol.wire_value Signal.signal
val attrs_signal :
  'a Signal.signal ->
  ('a -> (string * string) list) -> Lui_protocol.wire_value Signal.signal
val reactive_class :
  ('a -> string) -> 'a Signal.signal -> Lui_protocol.wire_value Signal.signal
val reactive_text :
  ('a -> string) -> 'a Signal.signal -> Lui_protocol.wire_value Signal.signal
val own : Lui_ui.ui_context -> 'a Signal.signal -> 'a Signal.signal
val el :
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
val carrier : Lui_elements.t
val nothing : Lui_elements.t
val fragment : Lui_elements.t list -> Lui_elements.t
val txt : string -> Lui_elements.t
val text_of_class_signal :
  'a Signal.signal -> ('a -> string) -> Lui_protocol.wire_value Signal.signal
val tags : string list
