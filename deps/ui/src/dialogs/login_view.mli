module T = I18n
type fields = {
  email : string Signal.state;
  username : string Signal.state;
  password : string Signal.state;
  confirm_password : string Signal.state;
  code : string Signal.state;
  pending : bool Signal.state;
  invalid_field : string Signal.state;
}
type auth_tab =
    Login
  | Signup
  | Reset_pw
  | Reset_confirm of string
  | Confirm_code of string * string option
type auth_ui = {
  tab : auth_tab;
  err : string;
  session_user : string option;
}
val body : Model.t Signal.signal -> Lui_elements.t
