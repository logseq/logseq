val page_count : string -> int
val prepare_document : string -> string option -> [ `Ready | `Password | `Unavailable ]
val forget_unlocked : string -> on_release:(unit -> unit) -> unit

type retained

(** Hold the document open for a mounted viewer and return its page count. *)
val retain : string -> int * retained
val release : retained -> unit

val page_size : string -> int -> float * float
val render_image : string -> int -> float -> Lui_scene.image
val selection_json : string -> int -> float -> float -> float -> float -> string

(** Text fragments in document order between points on different pages.
    Endpoints are one-based pages and normalized top-left coordinates. *)
val selection_across_pages : string -> int * (float * float) -> int * (float * float) -> string list

(** One selection JSON payload per page, including empty pages, in ascending
    order. Each payload uses the same normalized rectangles as [selection_json]. *)
val selection_across_pages_json : string -> int * (float * float) -> int * (float * float) -> string list

type box = float * float * float * float
(** One-based page, normalized top-left coordinates, and optional zoom multiplier. *)
type destination = int * float * float * float option
type bookmark = { title : string; destination : destination option; children : bookmark list }

(** In document order, with one-based pages and normalized top-left rectangles. *)
val search :
  string -> query:string -> match_case:bool -> cancelled:(unit -> bool) ->
  (int * box list) array
val outline : string -> bookmark list

(** PDF version, catalog language and populated standard document info fields. *)
val metadata : string -> (string * string) list

val reset_for_tests : unit -> unit
