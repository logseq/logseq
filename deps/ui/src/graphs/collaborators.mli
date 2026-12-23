module T = I18n
val if_ :
  test:bool Signal.signal ->
  ([< Lui_elements.optional_slot ] as 'kind) Lui_elements.el ->
  'kind Lui_elements.el
type member = {
  m_uuid : string;
  m_name : string;
  m_email : string option;
  m_role : string;
}
val auth_init :
  ?body:Fetch.bodyInit ->
  method_:Fetch.requestMethod -> unit -> Fetch.RequestInit.t option
val jfield : Js.Json.t -> string -> Js.Json.t option
val jstr : Js.Json.t -> string -> string option
val leave_graph : uuid:string -> bool Js.Promise.t
val uuid_color : string -> string
val initials : string -> string
val user_avatar :
  ?key:string -> ?uuid:string -> ?tooltip:string -> size:int -> string -> Lui_elements.t
val body : Model.t Signal.signal -> Lui_elements.general Lui_elements.el
val settings_body :
  Model.t Signal.signal -> Lui_elements.general Lui_elements.el
val widget : Model.t Signal.signal -> Lui_elements.t
