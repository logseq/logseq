(* Decode host images to owned premultiplied RGBA8 pixels. JPEGs use the
   platform decoder, including their display orientation. macOS uses ImageIO
   for PNG and formats not recognized by the shared decoder; Linux uses
   libpng for PNG. *)
val decode : bytes -> (Lui_scene.image, string) result

(* A positive limit requests an ImageIO thumbnail for PNG/JPEG. The
   returned dimensions always describe the oriented original. *)
val decode_sized : max_edge:int -> bytes -> (Lui_scene.image * (int * int), string) result

type animation
type animation_info = { width : int; height : int; frames : int; plays : int }
type frame = { pixels : bytes; duration : float }

val animated_webp : bytes -> bool
val animated_webp_dimensions : bytes -> (int * int, string) result
(* Decode only frame zero for a still export. The decoder closes before
   publication and does not consume the live playback budget. *)
val animated_webp_preview : bytes -> (Lui_scene.image, string) result
val open_animation : bytes -> (animation * animation_info, string) result
val animated_gif : bytes -> bool
val open_gif_animation : bytes -> ((animation * animation_info) option, string) result
val animated_avif : bytes -> bool
val open_avif_animation : bytes -> cancelled:(unit -> bool) -> (animation * animation_info) option
val next_frame : animation -> restart:bool -> (frame, string) result
(* Release decoder storage while retaining the displayed canvas's reservation.
   An active decode releases the decoder when it leaves the codec. *)
val finish_animation : animation -> unit
(* Also release the displayed canvas's reservation once the resource retires. *)
val close_animation : animation -> unit

val supports_publish_variants : bool

(* Encode an orientation-correct thumbnail in the requested PNG, JPEG or WebP
   format. [size] caps the longest edge without upscaling. Return [None] when
   the publisher should retain the original. Animated PNG and WebP use their
   first animation frame on a transparent canvas when their codecs are
   available. *)
val publish_variant : mime:string -> size:int -> bytes -> bytes option

(* Return the actual pixel width of the encoded variant along with its bytes. *)
val publish_variant_with_width : mime:string -> size:int -> bytes -> (int * bytes) option
