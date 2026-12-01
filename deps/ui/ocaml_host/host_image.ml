external decode_platform : bytes -> int * int * bytes = "logseq_native_decode_platform"
external publish_variant : mime:string -> size:int -> bytes -> bytes option
  = "logseq_native_publish_image_variant"

external windows_webp_width : bytes -> int = "logseq_native_windows_webp_width"

let supports_publish_variants =
  Sys.win32 || Host_platform.is_macos || Host_platform.platform_code = 4

let platform_decode encoded =
  try
    let width,height,pixels=decode_platform encoded in
    Ok (Lui_scene.new_image ~w:width ~h:height pixels)
  with Failure message -> Error message

let sniff_webp encoded =
  Bytes.length encoded >= 12
  && Bytes.sub_string encoded 0 4 = "RIFF"
  && Bytes.sub_string encoded 8 4 = "WEBP"

let animated_webp encoded =
  Bytes.length encoded >= 21 && sniff_webp encoded
  && Bytes.sub_string encoded 12 4 = "VP8X"
  && Bytes.get_uint8 encoded 20 land 0x02 <> 0

type webp_decoder
external webp_canvas : bytes -> int * int * int = "logseq_native_webp_canvas"
external webp_open : bytes -> int -> int -> webp_decoder * int * int = "logseq_native_webp_open"
external webp_next : webp_decoder -> bool -> bytes * int = "logseq_native_webp_next"
external webp_close : webp_decoder -> unit = "logseq_native_webp_close"

type decoder_state = Available of webp_decoder | Decoding | Closed
type animation = {
  decoder : decoder_state Atomic.t;
  decoder_bytes : int;
  canvas_bytes : int Atomic.t;
  mutable timestamp : int;
}

type animation_info = { width : int; height : int; frames : int; plays : int }
type frame = { pixels : bytes; duration : float }

let max_canvas_bytes = 16 * 1024 * 1024
let max_animation_bytes = 128 * 1024 * 1024
let animation_bytes = Atomic.make 0

let rec reserve_animation bytes =
  let previous = Atomic.get animation_bytes in
  if bytes > max_animation_bytes - previous then false
  else if Atomic.compare_and_set animation_bytes previous (previous + bytes) then true
  else reserve_animation bytes

let release_reservation bytes =
  ignore (Atomic.fetch_and_add animation_bytes (-bytes))

let webp_dimensions encoded =
  let width, height, orientation = webp_canvas encoded in
  if width <= 0 || height <= 0 || width > max_canvas_bytes / 4 / height
  then failwith "Animated WebP canvas exceeds the native size limit";
  width, height, width * height * 4, orientation

let animated_webp_dimensions encoded =
  try
    let width, height, _, _ = webp_dimensions encoded in
    Ok (width, height)
  with Failure message -> Error message

let animated_webp_preview encoded =
  try
    let width, height, canvas_bytes, orientation = webp_dimensions encoded in
    let decoder, _, _ = webp_open encoded canvas_bytes orientation in
    let pixels, _ =
      Fun.protect ~finally:(fun () -> webp_close decoder)
        (fun () -> webp_next decoder false)
    in
    Ok (Lui_scene.new_image ~w:width ~h:height pixels)
  with Failure message -> Error message

let open_animation encoded =
  try
    let width, height, canvas_bytes, orientation = webp_dimensions encoded in
    (* Budget the encoded copy, decoder canvases, decode scratch, and
       the displayed and buffered frames. Never charge by frame count. *)
    let decoder_canvases = if orientation = 1 then 4 else 5 in
    let decoder_bytes = Bytes.length encoded + decoder_canvases * canvas_bytes in
    let reserved = decoder_bytes + canvas_bytes in
    if not (reserve_animation reserved) then Error "Native animation memory budget exhausted"
    else
      match webp_open encoded canvas_bytes orientation with
      | decoder, frames, plays ->
          Ok ({ decoder = Atomic.make (Available decoder); decoder_bytes;
                canvas_bytes = Atomic.make canvas_bytes; timestamp = 0 },
              { width; height; frames; plays })
      | exception exn ->
          release_reservation reserved;
          raise exn
  with Failure message -> Error message

let close_decoder animation decoder =
  webp_close decoder;
  release_reservation animation.decoder_bytes

let finish_animation animation =
  match Atomic.exchange animation.decoder Closed with
  | Available decoder -> close_decoder animation decoder
  | Decoding | Closed -> ()

let close_animation animation =
  finish_animation animation;
  release_reservation (Atomic.exchange animation.canvas_bytes 0)

let next_frame animation ~restart =
  match Atomic.get animation.decoder with
  | Available decoder as state
    when Atomic.compare_and_set animation.decoder state Decoding ->
      Fun.protect
        ~finally:(fun () ->
          if not (Atomic.compare_and_set animation.decoder Decoding state)
          then close_decoder animation decoder)
        (fun () ->
          try
            let pixels, timestamp = webp_next decoder restart in
            let delay = timestamp - (if restart then 0 else animation.timestamp) in
            animation.timestamp <- timestamp;
            (* Match browser handling of very short or zero frame delays. *)
            let duration = if delay <= 10 then 0.1 else float delay /. 1000. in
            Ok { pixels; duration }
          with Failure message -> Error message)
  | _ -> Error "Animated WebP decoder unavailable"

let heif_brand brand =
  match brand with
  | "avif" | "heic" | "heix" | "heim" | "heis" | "mif1" -> true
  | _ -> false

let heif_sequence_brand brand =
  match brand with
  | "avis" | "msf1" | "hevc" | "hevx" | "hevm" | "hevs" -> true
  | _ -> false

let sniff_heif encoded =
  let length=Bytes.length encoded in
  let be32 position =
    (Bytes.get_uint8 encoded position lsl 24) lor
    (Bytes.get_uint8 encoded (position + 1) lsl 16) lor
    (Bytes.get_uint8 encoded (position + 2) lsl 8) lor
    Bytes.get_uint8 encoded (position + 3) in
  if length < 16 || Bytes.sub_string encoded 4 4 <> "ftyp" then false
  else
    let box_size=be32 0 in
    let box_end=if box_size=0 then length else box_size in
    if box_end < 16 || box_end > length then false
    else
      let major=Bytes.sub_string encoded 8 4 in
      if heif_sequence_brand major then false
      else
        let rec compatible position still =
          if position + 4 > box_end then still
          else
            let brand=Bytes.sub_string encoded position 4 in
            if heif_sequence_brand brand then false
            else compatible (position + 4) (still || heif_brand brand) in
        compatible 16 (heif_brand major)


let decode encoded =
  match Lui_image.sniff encoded with
  | Some Lui_image.Jpeg -> platform_decode encoded
  | Some _ -> Result.map Lui_image.to_scene_image (Lui_image.decode encoded)
  | None when Host_platform.is_macos || sniff_webp encoded || sniff_heif encoded -> platform_decode encoded
  | None -> Result.map Lui_image.to_scene_image (Lui_image.decode encoded)

let publish_variant_with_width ~mime ~size source =
  Option.bind (publish_variant ~mime ~size source) (fun encoded ->
      if Sys.win32 && mime = "image/webp" then
        (* Publishing bundles libwebp even when WIC lacks a display codec. *)
        let width = windows_webp_width encoded in
        if width > 0 then Some (width, encoded) else None
      else
        match decode encoded with
        | Ok image -> Some (image.Lui_scene.iw, encoded)
        | Error _ -> None)
