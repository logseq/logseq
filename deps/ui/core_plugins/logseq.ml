(* Melange bindings to the workspace SDK. The codec is private to this layer. *)
type json = Js.Json.t
type layout
type sidebar
external sidebar : header:string array -> body:string array -> sidebar = "" [@@mel.obj]
external register_sidebar : string -> sidebar -> unit = "registerSidebar"
  [@@mel.module "@logseq/libs"] [@@mel.scope "Workspace"]
type pane
type handler = json -> json
external layout : tabs:handler -> arrange:handler -> canvas:handler -> layout = "" [@@mel.obj]
external pane : slots:string array -> properties:string array -> actions:json ->
  view:handler -> preview:handler -> apply:handler -> pane = "" [@@mel.obj]
external register_layout : string -> layout -> unit = "registerLayout"
  [@@mel.module "@logseq/libs"] [@@mel.scope "Workspace"]
external register_pane : string -> pane -> unit = "registerPane"
  [@@mel.module "@logseq/libs"] [@@mel.scope "Workspace"]

let member key data = Option.get (Json.get key data)
let string v = Option.get (Json.as_string v)
let number v = Option.get (Json.as_number v)
let flag = function Json.Bool x -> x | _ -> invalid_arg "Expected a boolean"
let int j = int_of_float (number j)
let num i = Json.Number (float i)
let handler f value = Sdk_json.to_js (f (Sdk_json.of_js value))
let define_layout key ~tabs ~arrange ~canvas =
  register_layout key (layout ~tabs:(handler tabs) ~arrange:(handler arrange) ~canvas:(handler canvas))
let define_pane key ~slots ~properties ~actions ~view ~preview ~apply =
  register_pane key (pane ~slots ~properties ~actions:(Sdk_json.to_js actions)
    ~view:(handler view) ~preview:(handler preview) ~apply:(handler apply))
