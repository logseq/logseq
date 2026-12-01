(* Decode host images to owned premultiplied RGBA8 pixels. JPEGs use the
   platform decoder, including their display orientation. Formats recognized by
   the shared headless decoder use that decoder; on macOS, otherwise unrecognized
   formats fall back to ImageIO so platform codecs such as WebP/HEIC/AVIF can
   decode. No native decoder object is retained. *)
val decode : bytes -> (Lui_scene.image, string) result

(* Encode an orientation-correct thumbnail in the requested PNG, JPEG or WebP
   format on macOS. [size] caps the longest edge without upscaling. For APNG
   and animated WebP, use the first animation frame on a transparent canvas. *)
val publish_variant : mime:string -> size:int -> bytes -> bytes option
