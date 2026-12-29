type json = Yojson.Safe.t
type fields = (string * json) list
type send = fields -> unit
exception Problem of string
val check : bool -> string -> unit
val get : string -> json -> json
val str : string -> json -> string
val strings : string list -> json
val items : json -> json list
val optional : string -> json -> json list
val int : json -> int
val limit : int
val positive_usage : json -> int option
val utf16_length : string -> int
val js_trimmed_nonempty : string -> bool
val window : json -> int
val random : int -> string
type job
val job : seconds:float -> job
val cancel : job -> unit
val poll : job -> unit
val on_cancel : job -> (unit -> unit) -> (unit -> unit)
val with_cancel : job -> (unit -> unit) -> (unit -> 'a) -> 'a
type transport = job -> url:string -> headers:(string * string) list -> body:string option -> include_errors:bool -> (string -> unit) -> int
val set_transport : job -> transport -> unit
exception Invalid_grant
val request : job -> ?headers:(string * string) list -> ?body:string -> ?form:(string * string) list -> ?exchange:bool -> string -> json
val post : job -> ?headers:(string * string) list -> string -> json -> json
val stream : job -> ?headers:(string * string) list -> ?ndjson:bool -> string -> json -> (json -> 'a option) -> 'a
val check_input : int option -> (unit -> json) -> unit
type file = {pdf:bool; name:string; mime:string; data:string}
type prepared = {history:json list; text:string; parts:file list; max_output:int option; count_limit:int option}
val prepare : json -> vision:bool -> pdf:bool -> prepared
type invoke = step:int -> name:string -> args:json -> json
type reply = string * int option
