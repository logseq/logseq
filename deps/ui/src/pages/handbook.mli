module Prop = Ui_components.Prop
module Data = Handbook_data
type loader = {
  catalog : unit -> Data.t Js.Promise.t;
  online : unit -> int option Js.Promise.t;
}
type pane = Dashboard | Topics of string | Topic of string
type entry = { pane : pane; title : string; }
type loading = Loading | Loaded of Data.t | Failed
val open_link : string -> unit
val host :
  ?loader:loader ->
  controls:((unit -> unit) -> (unit -> unit) -> Lui_elements.t) ->
  unit -> Lui_elements.general Lui_elements.el
val typography : string -> string -> int -> Lui_elements.t -> Lui_elements.t
val rich_nodes : Data.t -> string -> (string -> unit) -> Render_html.node list -> Lui_elements.t list
