(* The application owns the model and scheduler. Expose only the operations
   used by built-ins, keeping boot, worker ownership and reload hooks private. *)
module Model = Model
module Runtime : sig
  val current_repo : unit -> string option
  val flush : unit -> unit
  val invoke1 : string -> Wire.t -> Wire.t Js.Promise.t
  val invoke2 : string -> Wire.t -> Wire.t -> Wire.t Js.Promise.t
  val invoke3 : string -> Wire.t -> Wire.t -> Wire.t -> Wire.t Js.Promise.t
  val model : unit -> Model.t
  val model_signal : unit -> Model.t Signal.signal
  val model_source : Model.t Signal.signal option ref
  val nav_hash : string -> string
  val on_sync :
    ?watch:Subs_state.watch -> (Wire.t list -> unit) -> Subs_state.sync_sub
  val publish_together : (unit -> 'a) -> 'a
  val repo : unit -> string
  val send : Action.t -> unit
  val signal_get : 'a Signal.state -> 'a
  val signal_set : 'a Signal.state -> 'a -> unit
  val take_nav_mark : unit -> bool
end = struct
  include Runtime
  let current_repo () = !Runtime.current_repo
end

module Navigation = Page_navigation
module Slots = Plugin_slots
module Panes = Pane_plugins
module Catalog = Core_plugins
module Workspace = Workspace_sdk

module type Layout = sig
  val render_canvas : Layout_plugin.context -> Layout_plugin.canvas_content -> Lui_elements.t
  val render_tab_strip : Layout_plugin.context -> Lui_elements.t
  val render_split_controls : Layout_plugin.context -> Lui_elements.t
  val header_background : Layout_plugin.context -> string Signal.signal
end

module type Sidebar = sig
  type t
  val register : unit -> unit
  val ensure : Model.t Signal.signal -> t
  val viewport_width : t -> float Signal.signal
  val width : t -> float Signal.signal
  val home_page : t -> Model.page option Signal.signal
  val home_route_active : Model.t -> Model.page option -> bool
  val left_docked : bool -> float -> bool
  val left_width_min : int
  val left_width_max : int
  val left_inner_width : float -> float -> int
  val small_overlay_width : float -> float
  val on_left_split_resize : t -> float -> unit
  val plugins_toolbar : Model.t Signal.signal -> Lui_elements.t
  val graphs_selector : ?inline_indicator:bool -> t -> Model.t Signal.signal -> Lui_elements.t
  val when_enabled : Model.t Signal.signal -> (unit -> Lui_elements.t) -> Lui_elements.t
  val panel : Model.t Signal.signal -> t -> graph:(unit -> Lui_elements.t) -> Lui_elements.t
  val menus : Model.t Signal.signal -> Lui_elements.t
end
