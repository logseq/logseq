type element = Js.Json.t
type manager
type actions
type monitor
type draggable
type droppable
type event
type operation
external pointer_sensor : Js.Json.t = "PointerSensor"
  [@@mel.module "@dnd-kit/dom"]
external keyboard_sensor : Js.Json.t = "KeyboardSensor"
  [@@mel.module "@dnd-kit/dom"]
external sensor_configure : Js.Json.t -> Js.Json.t -> Js.Json.t
  = "configure" [@@mel.send]
external sensor_defaults : Js.Json.t -> Js.Json.t = "defaults" [@@mel.get]
external prevent_activation : Js.Json.t -> Js.Json.t -> draggable -> bool
  = "preventActivation" [@@mel.send]
external keyboard_opts :
  preventActivation:(Js.Json.t -> draggable -> bool) -> unit -> Js.Json.t = "" [@@mel.obj]
external sensor_opts :
  preventActivation:(Js.Json.t -> draggable -> bool) ->
  activationConstraints:(Js.Json.t -> draggable -> Js.Json.t array) ->
  unit ->
  Js.Json.t = "" [@@mel.obj]
external distance_opts : value:float -> unit -> Js.Json.t = "" [@@mel.obj]
external new_distance : Js.Json.t -> Js.Json.t = "Distance"
  [@@mel.new] [@@mel.module "@dnd-kit/dom"]
  [@@mel.scope "PointerActivationConstraints"]
external default_preset : Js.Json.t = "defaultPreset" [@@mel.module "@dnd-kit/dom"]
external preset_plugins : Js.Json.t -> Js.Json.t array = "plugins" [@@mel.get]
external feedback_plugin : Js.Json.t = "Feedback" [@@mel.module "@dnd-kit/dom"]
external manager_opts :
  sensors:Js.Json.t array -> plugins:Js.Json.t array -> unit -> Js.Json.t = "" [@@mel.obj]
external make_manager : Js.Json.t -> manager = "DragDropManager"
  [@@mel.new] [@@mel.module "@dnd-kit/dom"]
external monitor : manager -> monitor = "monitor" [@@mel.get]
external actions : manager -> actions = "actions" [@@mel.get]
external stop_opts : event:Js.Json.t -> canceled:bool -> unit -> Js.Json.t
  = "" [@@mel.obj]
external stop : actions -> Js.Json.t -> unit = "stop" [@@mel.send]
external on :
  monitor ->
  string ->
  (event -> manager -> unit) ->
  unit ->
  unit = "addEventListener" [@@mel.send]
external uuid_data : uuid:string -> unit -> Js.Json.t = "" [@@mel.obj]
external draggable_opts :
  id:string ->
  element:element ->
  data:Js.Json.t ->
  unit ->
  Js.Json.t = "" [@@mel.obj]
external droppable_opts :
  id:string ->
  element:element ->
  data:Js.Json.t ->
  collisionPriority:int ->
  unit ->
  Js.Json.t = "" [@@mel.obj]
external new_draggable : Js.Json.t -> manager -> draggable = "Draggable"
  [@@mel.new] [@@mel.module "@dnd-kit/dom"]
external new_droppable : Js.Json.t -> manager -> droppable = "Droppable"
  [@@mel.new] [@@mel.module "@dnd-kit/dom"]
external destroy_draggable : draggable -> unit = "destroy" [@@mel.send]
external destroy_droppable : droppable -> unit = "destroy" [@@mel.send]
external draggable_element : draggable -> element option = "element"
  [@@mel.get] [@@mel.return nullable]
external droppable_element : droppable -> element option = "element"
  [@@mel.get] [@@mel.return nullable]
external entity_uuid : Js.Json.t -> string = "uuid" [@@mel.get]
external entity_data : draggable -> Js.Json.t = "data" [@@mel.get]
external ev_operation : event -> operation = "operation" [@@mel.get]
external ev_native : event -> Js.Json.t option = "nativeEvent"
  [@@mel.get] [@@mel.return nullable]
external ev_canceled : event -> bool = "canceled" [@@mel.get]
external op_source : operation -> draggable option = "source"
  [@@mel.get] [@@mel.return nullable]
external op_target : operation -> droppable option = "target"
  [@@mel.get] [@@mel.return nullable]
external op_position : operation -> Js.Json.t = "position" [@@mel.get]
external pos_current : Js.Json.t -> Js.Json.t option = "current"
  [@@mel.get] [@@mel.return nullable]
external pt_x : Js.Json.t -> float = "x" [@@mel.get]
external pt_y : Js.Json.t -> float = "y" [@@mel.get]
external native_type : Js.Json.t -> string = "type" [@@mel.get]
external client_y : Js.Json.t -> float = "clientY" [@@mel.get]
external client_x : Js.Json.t -> float = "clientX" [@@mel.get]
external page_x : Js.Json.t -> float = "pageX" [@@mel.get]
