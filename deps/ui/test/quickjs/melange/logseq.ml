(* A typed subset of the portable SDK. Only the binding layer knows JS object shapes. *)
type node
type 'a state
type button_props
type surface

external ready : (unit -> unit Js.Promise.t) -> unit Js.Promise.t = "ready"
  [@@mel.module "@logseq/libs"] [@@mel.scope "logseq"]
external state : 'a -> 'a state = "state" [@@mel.module "@logseq/libs"]
external get : 'a state -> 'a = "value" [@@mel.get]
external set : 'a state -> 'a -> unit = "value" [@@mel.set]

external text : string -> node = "text" [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
external row : node array -> node = "row" [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
external column : node array -> node = "column" [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
external props : label:string -> onPress:(unit -> unit) -> button_props = "" [@@mel.obj]
external button_node : button_props -> node = "button"
  [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
let button label on_press = button_node (props ~label ~onPress:on_press)

external surface : key:string -> title:string -> surface = "" [@@mel.obj]
external register : surface -> (unit -> node) -> unit Js.Promise.t = "popup"
  [@@mel.module "@logseq/libs"] [@@mel.scope ("logseq", "UI")]
let popup ~key ~title view = register (surface ~key ~title) view
