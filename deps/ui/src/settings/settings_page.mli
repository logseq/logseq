module T = I18n
module S = Settings_state
module V = Settings_view
module C = Settings_controls
module A = Settings_appearance
module N = Settings_navigation
val revision : string
type updater = {
  automatic : bool;
  check : unit -> unit;
  set_auto : bool -> unit;
}
val install_updater :
  automatic:bool -> check:(unit -> unit) -> set_auto:(bool -> unit) -> unit
val install_titlebar : get:(unit -> bool) -> set:(bool -> unit) -> unit
type cli_platform = Macos | Linux | Windows
type cli_install_result =
  [ `Installed of string
  | `Bundle_missing
  | `App_translocated
  | `Conflict of string
  | `Write_failed of string ]
type cli_installer = {
  platform : cli_platform;
  install : unit -> cli_install_result;
}
val install_cli : cli_installer -> unit
val general_pane :
  Lui_ui.ui_context -> [< `general | `tree_item ] Lui_elements.el
val dfmt_menu :
  scope:Signal.scope ->
  key:string -> bool Signal.state -> string list -> string -> Lui_elements.t
module Account_settings :
  sig
    val enabled : bool
    val caption : string -> [< `general | `toolbar_item ] Lui_elements.el
    val title : string -> Lui_elements.t
    val button :
      ?variant:Lui_elements.variant ->
      string -> (unit -> unit) -> Lui_elements.t
    val run :
      Lui_ui.ui_context ->
      'a Js.Promise.t -> ok:('a -> unit) -> error:(unit -> unit) -> unit
    val json_response :
      Fetch.requestMethod -> Fetch.Response.t -> Js.Json.t Js.Promise.t
    val request :
      ?body:Fetch.bodyInit ->
      Fetch.requestMethod -> string -> Js.Json.t Js.Promise.t
    val graph_token_request :
      ?body:Fetch.bodyInit ->
      Fetch.requestMethod -> string -> Js.Json.t Js.Promise.t
    val body : (string * Js.Json.t) list -> Fetch.BodyInit.t
    val field :
      string -> string -> [< `general | `tree_item ] Lui_elements.el
    val account : Lui_elements.t
    val menu :
      key:string ->
      string ->
      string Signal.signal ->
      (string * string) list -> (string -> unit) -> Lui_elements.t
    val pat : string -> string
    val permission : string -> string
    val latest_pat_expiration : Dates.t -> Dates.t
    val expiry : string -> float option
    val local_date : Dates.t -> string
    val expiration_picker : string Signal.state -> Lui_elements.t
    val tokens : Lui_elements.t
    val encryption_key : string -> string
    val key_base64 : string -> string
    val encryption : Lui_elements.t
  end
val nav_items : unit -> (string * string * string * string) list
val view : Model.t Signal.signal -> Lui_elements.t
val window : Model.t Signal.signal -> Lui_elements.t
val modal_body : Model.t Signal.signal -> Lui_elements.t
val appearance_body : Model.t Signal.signal -> Lui_elements.t
val appearance_rows : Lui_ui.ui_context -> Lui_elements.t list
