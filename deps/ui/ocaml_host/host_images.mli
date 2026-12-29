val shared_asset_path : asset_dir:string -> Uri.t -> string option
type t
val source_of_url : string -> Lui_resource_loaders.source
val create : ?pixel_scale:(unit -> float) -> ?executor:Lui_resource.executor ->
  ?source:(Lui_store.t -> int -> string -> Lui_resource_loaders.source) -> ?visible:(int -> bool) ->
  ?defer_webp:bool -> on_change:(int -> unit) -> unit -> t
val sync_batch : t -> Lui_store.t -> Lui_protocol.patch_batch -> unit
val sync_visible : t -> Lui_store.t -> unit
val refresh_math : t -> Lui_store.t -> unit
val natural_size : t -> int -> (int * int) option
val image_of : t -> int -> Lui_scene.image option
val clipboard_png : t -> int -> (unit -> string) option
(* With [defer_webp], [image_of] returns dimensions-only placeholders for
   animated WebP. Pass this resolver to the rasterizer to decode previews on
   demand. [None] means every loaded image already has pixels. *)
val export_image_resolver : t -> (Lui_scene.image -> Lui_scene.image option) option
val resolve_export_image : t -> Lui_scene.image -> Lui_scene.image option
(* Advance visible owners' shared images and return the next wake time in
   monotonic seconds, or infinity when waiting for visibility or a decode. *)
val tick : t -> now:float -> visible:(int -> bool) -> on_frame:(int -> unit) -> float
val owner_url : t -> int -> string option
val owner_count : t -> int
val resource_count : t -> int
val dispose : t -> unit
val sync_image_node : t -> Lui_store.t -> int -> unit
val sync_subtree : t -> Lui_store.t -> int -> unit
val pump : t -> unit
val loading_count : t -> int
