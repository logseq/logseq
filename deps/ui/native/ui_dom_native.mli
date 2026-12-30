val jfield : string -> Js.Json.t -> Js.Json.t option
val jnum : string -> Js.Json.t -> float
val jbool : string -> Js.Json.t -> bool
val jstr : string -> Js.Json.t -> string option
module Element_handles :
  sig
    type key = Ui_services.el
    type !'a t
    val create : int -> 'a t
    val clear : 'a t -> unit
    val reset : 'a t -> unit
    val copy : 'a t -> 'a t
    val add : 'a t -> key -> 'a -> unit
    val remove : 'a t -> key -> unit
    val find : 'a t -> key -> 'a
    val find_opt : 'a t -> key -> 'a option
    val find_all : 'a t -> key -> 'a list
    val replace : 'a t -> key -> 'a -> unit
    val mem : 'a t -> key -> bool
    val length : 'a t -> int
    val stats : 'a t -> Hashtbl.statistics
    val add_seq : 'a t -> (key * 'a) Seq.t -> unit
    val replace_seq : 'a t -> (key * 'a) Seq.t -> unit
    val of_seq : (key * 'a) Seq.t -> 'a t
    val clean : 'a t -> unit
    val stats_alive : 'a t -> Hashtbl.statistics
  end
val prune_tokens : unit -> unit
val clipboard_memory_file : name:string -> mime:string -> string -> Js.Json.t
val text_clipboard_data : string -> Js.Json.t
val ops : Ui_services.dom
val has_pending_paint : unit -> bool
val frame_painted : layout_current:bool -> unit
val timers : Ui_services.timers
val install_raw_inflater : (expected_size:int -> string -> string) -> unit
val files : Ui_services.files
val node_has_layout_box : (int -> bool) ref
val el_of : Js.Json.t -> Ui_services.el
val ev_of : Js.Json.t -> Ui_services.ev
val mime_clipboard_data : ?files:Js.Json.t list -> (string * string) list -> Js.Json.t
val tokens : Js.Json.t Element_handles.t
val file_of_json : Js.Json.t -> Ui_services.file
