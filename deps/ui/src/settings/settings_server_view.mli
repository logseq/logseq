module T = I18n
module C = Settings_controls
val notify_error : string -> unit
val server_rows : Lui_elements.t
val config_body : Model.t Signal.signal -> Lui_elements.t
type token_row = {
  token_row_id : int;
  token_row_name : string;
  token_row_value : string;
}
val tokens_body : Model.t Signal.signal -> Lui_elements.t
val server_indicator : unit -> Lui_elements.t
val agent_access : (unit -> Lui_elements.t) ref
