type element = Js.Json.t
type manager
type actions
type monitor
type draggable
type droppable
type event
type operation
external pointer_sensor : Js.Json.t = "PointerSensor"
external keyboard_sensor : Js.Json.t = "KeyboardSensor"
external sensor_configure : Js.Json.t -> Js.Json.t -> Js.Json.t = "configure"
external sensor_defaults : Js.Json.t -> Js.Json.t = "defaults"
external prevent_activation : Js.Json.t -> Js.Json.t -> draggable -> bool
  = "preventActivation"
external keyboard_opts :
  preventActivation:(Js.Json.t -> draggable -> bool) -> unit -> Js.Json.t
  = ""
external sensor_opts :
  preventActivation:(Js.Json.t -> draggable -> bool) ->
  activationConstraints:(Js.Json.t -> draggable -> Js.Json.t array) ->
  unit -> Js.Json.t = ""
external distance_opts : value:float -> unit -> Js.Json.t = ""
external new_distance : Js.Json.t -> Js.Json.t = "Distance"
external default_preset : Js.Json.t = "defaultPreset"
external preset_plugins : Js.Json.t -> Js.Json.t array = "plugins"
external feedback_plugin : Js.Json.t = "Feedback"
external manager_opts :
  sensors:Js.Json.t array -> plugins:Js.Json.t array -> unit -> Js.Json.t
  = ""
external make_manager : Js.Json.t -> manager = "DragDropManager"
external monitor : manager -> monitor = "monitor"
external actions : manager -> actions = "actions"
external stop_opts : event:Js.Json.t -> canceled:bool -> unit -> Js.Json.t
  = ""
external stop : actions -> Js.Json.t -> unit = "stop"
external on : monitor -> string -> (event -> manager -> unit) -> unit -> unit
  = "addEventListener"
external uuid_data : uuid:string -> unit -> Js.Json.t = ""
external draggable_opts :
  id:string -> element:element -> data:Js.Json.t -> unit -> Js.Json.t = ""
external droppable_opts :
  id:string ->
  element:element ->
  data:Js.Json.t -> collisionPriority:int -> unit -> Js.Json.t = ""
external new_draggable : Js.Json.t -> manager -> draggable = "Draggable"
external new_droppable : Js.Json.t -> manager -> droppable = "Droppable"
external destroy_draggable : draggable -> unit = "destroy"
external destroy_droppable : droppable -> unit = "destroy"
external draggable_element : draggable -> element option = "element"
external droppable_element : droppable -> element option = "element"
external entity_uuid : Js.Json.t -> string = "uuid"
external entity_data : draggable -> Js.Json.t = "data"
external ev_operation : event -> operation = "operation"
external ev_native : event -> Js.Json.t option = "nativeEvent"
external ev_canceled : event -> bool = "canceled"
external op_source : operation -> draggable option = "source"
external op_target : operation -> droppable option = "target"
external op_position : operation -> Js.Json.t = "position"
external pos_current : Js.Json.t -> Js.Json.t option = "current"
external pt_x : Js.Json.t -> float = "x"
external pt_y : Js.Json.t -> float = "y"
external native_type : Js.Json.t -> string = "type"
external client_y : Js.Json.t -> float = "clientY"
external client_x : Js.Json.t -> float = "clientX"
external page_x : Js.Json.t -> float = "pageX"
