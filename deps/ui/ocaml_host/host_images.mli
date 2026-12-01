type t
val source_of_url : string -> Lui_resource_loaders.source
val create : ?executor:Lui_resource.executor ->
  ?source:(string -> Lui_resource_loaders.source) -> ?visible:(int -> bool) ->
  ?animate_webp:bool -> on_change:(int -> unit) -> unit -> t
val sync_batch : t -> Lui_store.t -> Lui_protocol.patch_batch -> unit
val sync_visible : t -> Lui_store.t -> unit
val refresh_math : t -> Lui_store.t -> unit
val image_of : t -> int -> Lui_scene.image option
(* Advance visible owners' shared images and return the next wake time in
   monotonic seconds, or infinity when waiting for visibility or a decode. *)
val tick : t -> now:float -> visible:(int -> bool) -> on_frame:(int -> unit) -> float
val owner_url : t -> int -> string option
val owner_count : t -> int
val resource_count : t -> int
val dispose : t -> unit
val sync_subtree : t -> Lui_store.t -> int -> unit
val pump : t -> unit
val loading_count : t -> int
