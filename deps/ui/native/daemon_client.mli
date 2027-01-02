exception Validation_error of string
val home : unit -> string
val root_dir : unit -> string
val graphs_dir : unit -> string
val mkdir_p : string -> unit
val graph_name : string -> string
val encode_graph : string -> string
val read_worker_log : string -> (string, unit) result
val listed_graph_name : string -> string option
val open_graph_folder : string -> unit
val sha256_hex : String.t -> string
val lifecycle_dir : unit -> string
val jobj : (string * Js.Json.t) list -> Js.Json.t
val json_stringify : Js.Json.t -> string
val boot_trace : bool
val boot_mark : string -> unit
type daemon_probe = Probe_missing | Probe_reusable | Probe_embedding_mismatch | Probe_unresponsive
val list_repo_names : unit -> Wire.t list
type invoke_job = {
  job_method : string;
  job_body : string;
  job_respond : (int * Wire.t, exn) Result.t -> unit;
}
type invoke_endpoint = {
  ready : Condition.t;
  jobs : invoke_job Queue.t;
  mutable retired : bool;
  mutable outstanding : int;
  mutable idle_timer : int option;
}
val xml_escape : string -> string
val start_prewarm : string option -> unit
val ipc : Wire.t list -> Wire.t Js.Promise.t
type sse_state = {
  stopped : bool Atomic.t;
  subscribed : unit Js.Promise.t;
  mutex : Mutex.t;
  mutable socket : Unix.file_descr option;
}
type transport = {
  mutable base_url : string;
  mutable repo : string;
  mutable sse : sse_state option;
  mutable sink : string -> Wire.t -> unit;
  mutable write_tail : unit Js.Promise.t;
  pending : (string * Wire.t list) Queue.t;
  opening : (string, int) Hashtbl.t;
  importing : (string, string option) Hashtbl.t;
  mutable download_requests : (string, string) Hashtbl.t option;
  account_requests : (string, string -> Wire.t list -> unit) Hashtbl.t;
  dead : string Js.Promise.t;
}
val desktop_session : unit -> string option
val auth_write : [ `Login | `Logout ] option ref
val post_invoke : string -> string -> Wire.t list -> Wire.t Js.Promise.t
val logout : string -> unit Js.Promise.t
val invoke : transport -> string -> Wire.t list -> Wire.t Js.Promise.t
val create_transport : unit -> transport
val is_electron : unit -> bool
val read_server_list : unit -> (int * int) list
val post_request : ?timeout:float -> string -> string -> Wire.t list -> Wire.t Js.Promise.t
type attachment = {
  pid : int;
  port : int;
  base : string;
  lifetime : Unix.file_descr option;
}
val attached : (string * string * string * string, attachment) Hashtbl.t
val dispose : unit -> unit
val attachment_key : string -> string * string * string * string
val invoke_worker_count : int
