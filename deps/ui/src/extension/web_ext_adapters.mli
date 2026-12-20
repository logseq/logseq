module W = Webapi.Dom
type emit_fn =
    string -> Lui_protocol.wire_value Lui_protocol.String_map.t -> unit
type handler_tbl = (string, Js.Json.t -> unit) Hashtbl.t
external emit_get : W.Element.t -> emit_fn Js.Undefined.t = "__lsEmit"
  [@@mel.get]
external emit_set : W.Element.t -> emit_fn -> unit = "__lsEmit" [@@mel.set]
val adapters : Lui_web_types.web_extension_adapter Lui_protocol.String_map.t
