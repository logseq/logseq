val capture : id:Plugin_protocol.plugin_id ->
  Plugin_broker.services * Plugin_broker.read_services
val capture_editor : id:Plugin_protocol.plugin_id ->
  Plugin_broker.services * Plugin_broker.read_services * Plugin_broker.write_services
val capture_editor_with_editing_transform : editing_transform:(string -> string option) ->
  id:Plugin_protocol.plugin_id ->
  Plugin_broker.services * Plugin_broker.read_services * Plugin_broker.write_services
val capture_editor_with_selection : id:Plugin_protocol.plugin_id -> string list ->
  Plugin_broker.services * Plugin_broker.read_services * Plugin_broker.write_services
