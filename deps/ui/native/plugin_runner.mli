type t

val start_read : id:Plugin_protocol.plugin_id ->
  grants:Plugin_protocol.capability list -> source:string ->
  (t, Plugin_protocol.error) result Ui_task.t
val start_commands : renderers:string list -> id:Plugin_protocol.plugin_id ->
  grants:Plugin_protocol.capability list -> source:string ->
  (t, Plugin_protocol.error) result Ui_task.t
val current : t -> bool
val invoking : t -> bool
val commands : t -> Plugin_protocol.command_descriptor list
val invoke : ?writes:Plugin_broker.write_services -> t -> key:string -> Plugin_broker.services -> Plugin_broker.read_services ->
  (Plugin_protocol.program, Plugin_protocol.error) result Ui_task.t
val invoke_chrome : ?writes:Plugin_broker.write_services -> ?event_args:Json.t -> t -> key:string -> Plugin_broker.services -> Plugin_broker.read_services ->
  (Plugin_protocol.program, Plugin_protocol.error) result Ui_task.t
val settings_snapshot : t -> (Plugin_protocol.settings_entry * Json.t) list
val write_setting : t -> string -> Json.t -> (Plugin_protocol.reply, Plugin_protocol.error) result
val iter_instances : (string -> t -> unit) -> unit
val drop_network_stream : t -> int -> unit
val forget_instance : t -> unit
val close_hook_ref : (t -> unit) ref
val has_subscription : t -> Plugin_protocol.event_kind -> bool
val fire_event : ?consumed:(unit -> unit) -> ?writes:Plugin_broker.write_services -> t -> Plugin_protocol.event_kind -> args:Json.t -> Plugin_broker.services -> Plugin_broker.read_services -> unit
val invoke_event : ?writes:Plugin_broker.write_services -> t -> slot:int -> args:Json.t -> Plugin_broker.services -> Plugin_broker.read_services ->
  (Plugin_protocol.program, Plugin_protocol.error) result Ui_task.t
val sync_panes : t -> repo:string option -> (string * int * bool) list Lazy.t -> (int * string * [ `Open | `Close | `Visibility of bool ]) list
val surfaces : t -> (Plugin_protocol.surface_descriptor * Plugin_ui.node option) list
val chrome : t -> Plugin_protocol.chrome_descriptor list
val close : t -> unit
val last_error : t -> Plugin_protocol.error option

(** Live host callbacks the plugin still holds, for diagnostics and probes. *)
val callback_count : t -> int
