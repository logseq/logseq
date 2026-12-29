val identifier : string
val register : Lui_extension.extension_registry -> unit
val projected_text : int -> string option
val folding : node:int -> string -> Native_code_folding.t option
val highlighting :
  node:int -> string -> Native_code_backend.highlight_span array
val navigates : int -> bool
val has_focus : node:int -> bool
val bracket_marks : node:int -> string -> (int * int * bool) list
val sync_window_focus : unit -> unit
val dispose_mounted : unit -> unit
val layout :
  rect_of:(int -> Lui_scene.rect) ->
  scale:float -> viewport_size:float * float -> focused:int -> bool
val unfold_placeholder : node:int -> first:int -> unit
val line_count : int -> int option
val wraps : int -> bool option
val accessibility_snapshot :
  Lui_store.t ->
  int -> (Native_code_backend.accessibility_snapshot * bool) option
val accessibility_edit :
  Lui_window.Ui.t ->
  Lui_store.t ->
  int ->
  Native_code_backend.accessibility_snapshot ->
  ?edit:Lui_event_payloads.edit ->
  anchor:int ->
  head:int -> unit -> Native_code_backend.accessibility_snapshot option
val accessibility_fold :
  Lui_window.Ui.t -> Lui_store.t -> int -> unfold:bool -> bool
val connect_mounted :
  ?invalidate:(int -> unit) ->
  ?invalidate_layout:(int -> unit) ->
  ?pending_autosave_revision:(string -> int option) ->
  application:Lui_runtime.application ->
  Lui_window.Ui.t ->
  Lui_store.t ->
  window_focused:(unit -> bool) ->
  with_entry:((unit -> unit) -> unit) -> unit
val file_editor :
  ?key:string ->
  ?uuid:string ->
  ?lang:string ->
  ?value:string ->
  ?id:string ->
  ?style_class:string ->
  ?on_input:(string -> unit) ->
  ?on_commit:(unit -> unit) -> unit -> Lui_elements.t
val cm :
  ?key:string ->
  ?uuid:string ->
  ?instance_key:string ->
  ?lang:string ->
  ?value:string ->
  ?read_only:bool ->
  ?source_role:string ->
  ?id:string ->
  ?style_class:string ->
  ?on_event:(name:string -> value:string option -> key:string option -> unit) ->
  unit -> Lui_elements.t
