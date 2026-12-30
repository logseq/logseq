(** A single Cocoa window's last frame, in document-aligned bands. *)
type t

val create : unit -> t

(** [dy] is the vertical scroll delta in device pixels. [phase] is the
    presenter's offset into its first band after applying that delta.
    The callback consumes borrowed pixels before returning. *)
val render :
  workers:int -> Lui_raster.Tile_renderer.t -> t -> dy:int -> phase:int ->
  Lui_scene.t -> emit:(int -> int -> Lui_raster.Image.t -> unit) -> unit
