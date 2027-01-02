type id = Layout | Left_sidebar | Flashcards | Chats | Browser | Terminal | Native of string
type plugin = {
  id : id;
  key : string;
  label : string;
  description : string;
  config : string;
}
val register_native : namespace:string -> label:(unit -> string) ->
  requires:id list -> title:(string option -> string) -> id
val pane_labels : unit -> (id * string) list
val is_native : string -> bool
val native_title : string -> string option -> string option
val default_enabled : id -> bool
val available : unit -> plugin list
val enabled : id -> Model.t -> bool
val name : id -> string
val picker : Layout_model.payload
val chats : Layout_model.payload
val cards : Layout_model.payload
val help : Layout_model.payload
val handbook : string -> Layout_model.payload
val is_handbook : Layout_model.payload -> bool
val terminal_ids : Layout_model.t -> string list
val owns_pane : Layout_model.payload -> bool
val sdk_pane : string -> Layout_model.payload
