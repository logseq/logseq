(* Decode host images to owned premultiplied RGBA8 pixels. JPEGs use the
   platform decoder, including their display orientation. Formats recognized by
   the shared headless decoder use that decoder; on macOS, otherwise unrecognized
   formats fall back to ImageIO so platform codecs such as WebP/HEIC/AVIF can
   decode. No native decoder object is retained. *)
val decode : bytes -> (Lui_scene.image, string) result

val supports_publish_variants : bool

(* Encode an orientation-correct thumbnail in the requested PNG, JPEG or WebP
   format. [size] caps the longest edge without upscaling. Return [None] when
   the publisher should retain the original. Animated PNG and WebP use their
   first animation frame on a transparent canvas when their codecs are
   available. *)
val publish_variant : mime:string -> size:int -> bytes -> bytes option

(* Return the actual pixel width of the encoded variant along with its bytes. *)
val publish_variant_with_width : mime:string -> size:int -> bytes -> (int * bytes) option
