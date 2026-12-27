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
type tone = Accent | Danger | Warning | Info | Success
let tone_name = function
  | Accent -> "accent" | Danger -> "danger" | Warning -> "warning"
  | Info -> "info" | Success -> "success"

external props : label:string -> ?variant:string -> onPress:(unit -> unit) -> unit ->
  button_props = "" [@@mel.obj]
external button_node : button_props -> node = "button"
  [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
let action ?tone label on_press =
  props ~label ?variant:(Option.map tone_name tone) ~onPress:on_press ()
let button ?tone label on_press = button_node (action ?tone label on_press)

type card_props
external card_props : title:string -> ?body:string -> ?actions:button_props array ->
  unit -> card_props = "" [@@mel.obj]
external card_node : card_props -> node = "actionCard"
  [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
let action_card ~title ?body ?actions () = card_node (card_props ~title ?body ?actions ())

external surface : key:string -> title:string -> surface = "" [@@mel.obj]
external register : surface -> (unit -> node) -> unit Js.Promise.t = "popup"
  [@@mel.module "@logseq/libs"] [@@mel.scope ("logseq", "UI")]
let popup ~key ~title view = register (surface ~key ~title) view

type navigation_item
type dock_props
type tab_props
type search_props
type sidebar_props
type change_event

external item : id:string -> label:string -> ?icon:string -> unit -> navigation_item = "" [@@mel.obj]
external dock_props : items:navigation_item array -> onSelect:(string -> unit) ->
  dock_props = "" [@@mel.obj]
external dock : dock_props -> node = "shortcutDock" [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
let shortcut_dock ~items ~on_select = dock (dock_props ~items ~onSelect:on_select)

external tab_props : items:navigation_item array -> ?heading:string -> ?emptyLabel:string ->
  ?selected:string -> onSelect:(string -> unit) -> ?onClose:(string -> unit) ->
  ?onReorder:(string -> string -> unit) -> unit -> tab_props = "" [@@mel.obj]
external tabs : tab_props -> node = "tabList" [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
let tab_list ~items ?heading ?empty_label ?selected ~on_select ?on_close ?on_reorder () =
  tabs (tab_props ~items ?heading ?emptyLabel:empty_label ?selected ~onSelect:on_select
    ?onClose:on_close ?onReorder:on_reorder ())

external change_value : change_event -> string = "value" [@@mel.get]
external search_props : value:string state -> placeholder:string -> onChange:(change_event -> unit) ->
  ?onSubmit:(unit -> unit) -> unit -> search_props = "" [@@mel.obj]
external search : search_props -> node = "searchField" [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
let search_field ~value ~placeholder ?on_submit () =
  search (search_props ~value ~placeholder ~onChange:(fun event -> set value (change_value event))
    ?onSubmit:on_submit ())

external sidebar_props : ?search:node -> ?shortcuts:node -> content:node -> unit ->
  sidebar_props = "" [@@mel.obj]
external sidebar_node : sidebar_props -> node = "sidebar" [@@mel.module "@logseq/libs"] [@@mel.scope "ui"]
let sidebar ?search ?shortcuts ~content () = sidebar_node (sidebar_props ?search ?shortcuts ~content ())
external register_sidebar : string -> (unit -> node) -> unit Js.Promise.t = "registerSidebar"
  [@@mel.module "@logseq/libs"] [@@mel.scope ("logseq", "Workspace")]
