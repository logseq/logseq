type mount = {
  application : Lui_runtime.application;
  node : int;
  os : Lui_protocol.operating_system;
  uuid : string;
  instance_key : string;
  lang : string;
  value : string;
  line_separator : string;
  read_only : bool;
  publish : string -> unit;
  mirror_source : string -> unit;
  notify_focus : bool -> unit;
  key_event : (key:string -> source:string -> unit) option;
  (* Leaves the block; absent for editors without block navigation. *)
  navigate : (up:bool -> line_prefix:string -> unit) option;
}

type highlight_span = { first : int; last : int; style : string }
type accessibility_snapshot = { text : string; anchor : int; head : int; revision : int }

type t = {
  languages : unit -> string list;
  normalize_source : string -> string;
  projected_text : int -> string option;
  folding : node:int -> string -> Native_code_folding.t option;
  highlighting : node:int -> string -> highlight_span array;
  has_focus : node:int -> bool;
  navigates : node:int -> bool;
  bracket_marks : node:int -> string -> (int * int * bool) list;
  sync_window_focus : unit -> unit;
  dispose_mounted : unit -> unit;
  layout : rect_of:(int -> Lui_scene.rect) -> scale:float ->
    viewport_size:(float * float) -> focused:int -> bool;
  unfold_placeholder : node:int -> first:int -> unit;
  line_count : int -> int option;
  wraps : int -> bool option;
  has_instance : string -> bool;
  instance_source : string -> string option;
  accessibility_snapshot : Lui_store.t -> int -> (accessibility_snapshot * bool) option;
  accessibility_edit : Lui_window.Ui.t -> Lui_store.t -> int -> accessibility_snapshot ->
    ?edit:Lui_event_payloads.edit -> anchor:int -> head:int -> unit -> accessibility_snapshot option;
  accessibility_fold : Lui_window.Ui.t -> Lui_store.t -> int -> unfold:bool -> bool;
  set_line_wrap_override : instance_key:string -> bool -> unit;
  refresh_options : unit -> unit;
  connect_mounted : mount list -> ?invalidate:(int -> unit) ->
    ?invalidate_layout:(int -> unit) -> ?pending_autosave_revision:(string -> int option) ->
    application:Lui_runtime.application -> Lui_window.Ui.t -> Lui_store.t ->
    window_focused:(unit -> bool) -> with_entry:((unit -> unit) -> unit) -> unit;
}

let registered : t option ref = ref None
let loader : unit Lazy.t ref =
  ref (lazy (failwith "Native code editor loader is unavailable"))

let set_loader load = loader := lazy (load ())

let register backend =
  if Option.is_some !registered then failwith "Native code editor already registered";
  registered := Some backend

let load () =
  match !registered with
  | Some backend -> backend
  | None ->
      Lazy.force !loader;
      match !registered with
      | Some backend -> backend
      | None -> failwith "Native code editor was not registered"

let current () = !registered
let languages () = (load ()).languages ()
