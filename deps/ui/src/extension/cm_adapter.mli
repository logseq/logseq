module W = Webapi.Dom
module D = Web_dom
type emit_fn =
    string -> Lui_protocol.wire_value Lui_protocol.String_map.t -> unit
type cm_state = {
  doc : W.Document.t;
  emit : emit_fn;
  mutable uuid : string;
  mutable instance_key : string;
  mutable lang : string;
  mutable value : string;
  mutable read_only : bool;
  mutable role : string;
  mutable built : bool;
  mutable composing : bool;
  mutable composition_cancelled : bool;
  mutable input_value : string;
  mutable line : D.el option;
  mutable listeners : (D.el * string * (D.ev -> unit)) list;
  mutable unregister_composition : (unit -> unit) option;
}
val adapter : Lui_web_types.web_extension_adapter
