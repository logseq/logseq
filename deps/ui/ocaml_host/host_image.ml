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

type gif_decoder
external gif_open : bytes -> (gif_decoder * int * int) option = "logseq_native_gif_open"
external gif_open_linux : bytes -> gif_decoder option = "logseq_native_gif_open_linux"
external gif_frame : gif_decoder -> int -> int -> int -> bytes * float = "logseq_native_gif_frame"
external gif_close : gif_decoder -> unit = "logseq_native_gif_close"

type avif_decoder
external avif_info : bytes -> (int * int * int * float array) option = "logseq_native_avif_info"
external avif_open : bytes -> int -> int -> float array -> avif_decoder option = "logseq_native_avif_open"
external avif_frame : avif_decoder -> int -> int -> int -> bytes = "logseq_native_avif_frame"
external avif_close : avif_decoder -> unit = "logseq_native_avif_close"

let ftyp_end encoded =
  let length = Bytes.length encoded in
  if length < 16 || Bytes.sub_string encoded 4 4 <> "ftyp" then 0
  else
    match Int32.unsigned_to_int (Bytes.get_int32_be encoded 0) with
    | Some 0 -> length
    | Some size when size >= 16 && size <= length -> size
    | _ -> 0

let animated_avif encoded =
  if not Host_platform.is_macos then false
  else
    let box_end = ftyp_end encoded in
    let rec compatible position =
      position <= box_end - 4 &&
      (Bytes.get_int32_be encoded position = 0x61766973l (* avis *) ||
       compatible (position + 4)) in
    box_end <> 0 &&
    (Bytes.sub_string encoded 8 4 = "avis" || compatible 16)

let linux = Host_platform.platform_code = 4

let gif_frames ~scan_all encoded =
  let length = Bytes.length encoded in
  if length < 13 || Lui_image.sniff encoded <> Some Lui_image.Gif then None
  else
    let byte position = Bytes.get_uint8 encoded position in
    let uint16 position = Bytes.get_uint16_le encoded position in
    let width = uint16 6 and height = uint16 8 in
    let skip_color_table position flags =
      if flags land 0x80 = 0 then position
      else position + (3 lsl ((flags land 7) + 1)) in
    let rec skip_sub_blocks position =
      if position >= length then length
      else
        let size = byte position in
        if size = 0 then position + 1
        else skip_sub_blocks (position + 1 + size) in
    (* Bound the Linux decoder's frame list and the sum of its millisecond
       delays before handing the data to GdkPixbuf. *)
    let rec scan position frames plays delay delays =
      if position >= length || frames > 2048 then None
      else
        match byte position with
        | 0x3b -> Some (frames, plays, List.rev delays)
        | 0x21 when position + 1 < length ->
            let first = position + 2 in
            let plays =
              if scan_all && byte (position + 1) = 0xff && first <= length - 17
                 && byte first = 11 && byte (first + 12) = 3
                 && byte (first + 13) = 1 && byte (first + 16) = 0
                 && (match Bytes.sub_string encoded (first + 1) 11 with
                     | "NETSCAPE2.0" | "ANIMEXTS1.0" -> true | _ -> false)
              then let repeat = uint16 (first + 14) in
                if repeat = 0 then 0 else repeat + 1
              else plays in
            let delay =
              match byte (position + 1) with
              | 0xf9 when scan_all && first <= length - 6
                          && byte first = 4 && byte (first + 5) = 0 ->
                  uint16 (first + 2)
              | 0x01 -> 0
              | _ -> delay in
            scan (skip_sub_blocks first) frames plays delay delays
        | 0x2c when position <= length - 10 ->
            let data = skip_color_table (position + 10) (byte (position + 9)) in
            let fits_canvas () =
              let x = uint16 (position + 1) and y = uint16 (position + 3)
              and w = uint16 (position + 5) and h = uint16 (position + 7) in
              w > 0 && h > 0 && x + w <= width && y + h <= height
              && byte data >= 2 && byte data <= 8 in
            if data >= length || (scan_all && not (fits_canvas ())) then None
            else if not scan_all && frames = 1 then Some (2, plays, [])
            else scan (skip_sub_blocks (data + 1)) (frames + 1) plays 0
              (if scan_all then delay :: delays else delays)
        | _ -> None in
    scan (skip_color_table 13 (byte 10)) 0 1 0 []

let animated_gif encoded =
  (Host_platform.is_macos || linux)
  && (match gif_frames ~scan_all:false encoded with
      | Some (frames, _, _) -> frames >= 2
      | None -> false)

type decoder =
  | Webp of { handle : webp_decoder; mutable timestamp : int }
  | Gif of { handle : gif_decoder; width : int; height : int;
             encoded_delays : int array option; mutable index : int }
  | Avif of { frames : (bytes * float) array; mutable index : int }

type decoder_state = Available of decoder | Decoding | Closed
type animation = {
  decoder : decoder_state Atomic.t;
  decoder_bytes : int;
  canvas_bytes : int Atomic.t;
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
      | handle, frames, plays ->
          let decoder = Webp { handle; timestamp = 0 } in
          Ok ({ decoder = Atomic.make (Available decoder); decoder_bytes;
                canvas_bytes = Atomic.make canvas_bytes },
              { width; height; frames; plays })
      | exception exn ->
          release_reservation reserved;
          raise exn
  with Failure message -> Error message

let open_gif_animation encoded =
  let width = Bytes.get_uint16_le encoded 6 in
  let height = Bytes.get_uint16_le encoded 8 in
  if width = 0 || height = 0 || width > max_canvas_bytes / 4 / height then Ok None
  else
    let canvas_bytes = width * height * 4 in
    let open_with_decoder ~input_bytes ~encoded_delays open_decoder =
      let decoder_bytes = input_bytes + 4 * canvas_bytes in
      let reserved = decoder_bytes + canvas_bytes in
      (* Outside the animation budget, the caller can use the first-frame decoder. *)
      if not (reserve_animation reserved) then Ok None
      else
        match open_decoder () with
        | None ->
            release_reservation reserved;
            Ok None
        | Some (handle, frames, plays) ->
            let decoder = Gif { handle; width; height; encoded_delays; index = 0 } in
            Ok (Some ({ decoder = Atomic.make (Available decoder); decoder_bytes;
                        canvas_bytes = Atomic.make canvas_bytes },
                      { width; height; frames; plays }))
        | exception exn ->
            release_reservation reserved;
            match exn with Failure message -> Error message | _ -> raise exn in
    if linux then
      match gif_frames ~scan_all:true encoded with
      | Some (frames, plays, delays) when frames > 1 ->
          (* The loader retains compressed blocks and per-frame palettes. *)
          let input_bytes = 4 * Bytes.length encoded + 2048 * frames in
          open_with_decoder ~input_bytes ~encoded_delays:(Some (Array.of_list delays)) (fun () ->
            Option.map (fun handle -> handle, frames, plays) (gif_open_linux encoded))
      | _ -> Ok None
    else open_with_decoder ~input_bytes:(Bytes.length encoded)
      ~encoded_delays:None (fun () -> gif_open encoded)

let open_avif_animation encoded ~cancelled =
  let length = Bytes.length encoded in
  (* Charge the adapted container, a loader range, and compressed samples
     before starting the demuxer. *)
  if length > max_animation_bytes / 3 || not (reserve_animation (3 * length)) then None
  else
    let reserved = ref (3 * length) in
    try Fun.protect
      ~finally:(fun () -> release_reservation !reserved)
      (fun () ->
        Option.bind (avif_info encoded) (fun (width, height, plays, delays) ->
          let canvas_bytes = width * height * 4 in
          let count = Array.length delays in
          (* Account for AV1 reference frames, conversion scratch, and the
             canvas alongside the predecoded frames. *)
          let transient = 12 * canvas_bytes + 1024 * count in
          if count > max_animation_bytes / canvas_bytes
             || not (reserve_animation (transient + count * canvas_bytes)) then None
          else begin
            reserved := !reserved + transient + count * canvas_bytes;
            Option.map (fun handle ->
              (* Decoding ahead avoids reacquiring VideoToolbox sessions at
                 loop boundaries. Discard the entire sequence on any error. *)
              let frames = Fun.protect ~finally:(fun () -> avif_close handle)
                (fun () -> Array.mapi (fun index delay ->
                  if cancelled () then failwith "Animated AVIF decode cancelled";
                  avif_frame handle width height index, delay) delays) in
              let decoder = Avif { frames; index = 0 } in
              let animation = {
                decoder = Atomic.make (Available decoder);
                decoder_bytes = count * canvas_bytes;
                canvas_bytes = Atomic.make canvas_bytes } in
              release_reservation (!reserved - (count + 1) * canvas_bytes);
              reserved := 0;
              animation, { width; height; frames = count; plays })
              (avif_open encoded width height delays)
          end))
    with Failure _ -> None

let close_decoder animation decoder =
  (match decoder with
   | Webp { handle; _ } -> webp_close handle
   | Gif { handle; _ } -> gif_close handle
   | Avif _ -> ());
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
            let pixels, delay =
              match decoder with
              | Webp webp ->
                  let pixels, timestamp = webp_next webp.handle restart in
                  let delay = timestamp - (if restart then 0 else webp.timestamp) in
                  webp.timestamp <- timestamp;
                  pixels, float delay /. 1000.
              | Gif gif ->
                  let index = if restart then 0 else gif.index in
                  let pixels, delay = gif_frame gif.handle index gif.width gif.height in
                  gif.index <- index + 1;
                  (* GdkPixbuf clamps short delays when advancing its iterator.
                     The host scheduler applies browser timing to the raw delay. *)
                  pixels, (match gif.encoded_delays with
                    | Some delays -> float delays.(index) /. 100.
                    | None -> delay)
              | Avif avif ->
                  let index = if restart then 0 else avif.index in
                  avif.index <- index + 1;
                  let pixels, delay = avif.frames.(index) in
                  (* The first frame initializes the mutable display canvas. *)
                  (if index = 0 && not restart then Bytes.copy pixels else pixels), delay in
            (* Match browser handling of very short or zero frame delays. *)
            let duration = if delay <= 0.01 then 0.1 else delay in
            Ok { pixels; duration }
          with Failure message -> Error message)
  | _ -> Error "Native animation decoder unavailable"

let heif_brand brand =
  match brand with
  | "avif" | "heic" | "heix" | "heim" | "heis" | "mif1" -> true
  | _ -> false

let heif_sequence_brand brand =
  match brand with
  | "avis" | "msf1" | "hevc" | "hevx" | "hevm" | "hevs" -> true
  | _ -> false

let sniff_heif encoded =
  let box_end=ftyp_end encoded in
  if box_end = 0 then false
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


let sniff_svg encoded =
  let length = min (Bytes.length encoded) 4096 in
  let starts index prefix =
    let n = String.length prefix in
    index + n <= length && Bytes.sub_string encoded index n = prefix
  in
  let find index token =
    let n = String.length token in
    let rec scan position =
      if position + n > length then None
      else if Bytes.sub_string encoded position n = token then Some (position + n)
      else scan (position + 1)
    in
    scan index
  in
  let blank = function ' ' | '\t' | '\r' | '\n' -> true | _ -> false in
  let rec skip_blank index =
    if index < length && blank (Bytes.unsafe_get encoded index) then skip_blank (index + 1)
    else index
  in
  let rec prolog index =
    let index = skip_blank index in
    if starts index "<?xml" then
      match find (index + 5) "?>" with Some next -> prolog next | None -> index
    else if starts index "<!--" then
      match find (index + 4) "-->" with Some next -> prolog next | None -> index
    else if starts index "<!DOCTYPE" then
      match find (index + 9) ">" with Some next -> prolog next | None -> index
    else index
  in
  let index =
    if length >= 3 && Bytes.get_uint8 encoded 0 = 0xef
       && Bytes.get_uint8 encoded 1 = 0xbb && Bytes.get_uint8 encoded 2 = 0xbf
    then 3 else 0
  in
  let index = prolog index in
  if starts index "<svg"
     && (index + 4 = length
         || (match Bytes.unsafe_get encoded (index + 4) with
             | ' ' | '\t' | '\r' | '\n' | '>' | '/' -> true
             | _ -> false))
  then Some index
  else None

let percent_root_dimension encoded index name =
  let length = Bytes.length encoded in
  let rec tag_end position =
    if position >= length then None
    else if Bytes.unsafe_get encoded position = '>' then Some position
    else tag_end (position + 1)
  in
  let whitespace = function ' ' | '\t' | '\r' | '\n' -> true | _ -> false in
  let attribute_value tag =
    let length = String.length tag in
    let rec skip_blank index =
      if index < length && whitespace tag.[index] then skip_blank (index + 1) else index
    in
    let rec scan index =
      let index = skip_blank index in
      if index >= length || tag.[index] = '>' || tag.[index] = '/' then None
      else
        let start = index in
        let rec name_end position =
          if position < length
             && not (whitespace tag.[position])
             && tag.[position] <> '=' && tag.[position] <> '>'
             && tag.[position] <> '/'
          then name_end (position + 1)
          else position
        in
        let end_ = name_end index in
        let attr = String.sub tag start (end_ - start) in
        let index = skip_blank end_ in
        let value, next =
          if index < length && tag.[index] = '=' then
            let index = skip_blank (index + 1) in
            if index < length && (tag.[index] = '"' || tag.[index] = '\'') then
              let quote = tag.[index] in
              let start = index + 1 in
              let rec value_end position =
                if position < length && tag.[position] <> quote then value_end (position + 1)
                else position
              in
              let end_ = value_end start in
              Some (String.sub tag start (end_ - start)), end_ + 1
            else
              let rec value_end position =
                if position < length
                   && not (whitespace tag.[position])
                   && tag.[position] <> '>' && tag.[position] <> '/'
                then value_end (position + 1)
                else position
              in
              let end_ = value_end index in
              Some (String.sub tag index (end_ - index)), end_
          else None, index
        in
        if attr = name then value else scan next
    in
    scan 0
  in
  match tag_end index with
  | None -> false
  | Some end_ ->
      let tag = Bytes.sub_string encoded index (end_ - index + 1) in
      (match attribute_value tag with
       | Some value -> String.ends_with ~suffix:"%" (String.trim value)
       | None -> false)

let svg_dimensions encoded index doc =
  let intrinsic =
    if percent_root_dimension encoded index "width"
       || percent_root_dimension encoded index "height"
    then None
    else Lui_svg.intrinsic_size doc
  in
  let positive_finite value = Float.is_finite value && value > 0. in
  let width, height =
    match intrinsic with
    | Some (width, height) when positive_finite width && positive_finite height -> width, height
    | _ -> (
      match Lui_svg.view_box doc with
      | Some (_, _, width, height) when positive_finite width && positive_finite height -> width, height
      | _ -> 300., 150.)
  in
  let max_pixels = max_canvas_bytes / 4 in
  let max_pixels_float = float_of_int max_pixels in
  let log_width = Float.log width and log_height = Float.log height in
  let scale =
    if log_width +. log_height > Float.log max_pixels_float
    then Float.exp ((Float.log max_pixels_float -. log_width -. log_height) *. 0.5)
    else 1.
  in
  let dimension value =
    let scaled = value *. scale in
    if not (Float.is_finite scaled) || scaled >= max_pixels_float then max_pixels
    else if scaled <= 1. then 1
    else int_of_float (Float.round scaled)
  in
  let width = min (dimension width) max_pixels
  and height = min (dimension height) max_pixels in
  if width * height <= max_pixels then width, height
  else if width >= height then max 1 (max_pixels / height), height
  else width, max 1 (max_pixels / width)

let decode_svg encoded =
  match sniff_svg encoded with
  | None -> None
  | Some index -> (
    match Lui_svg.parse (Bytes.to_string encoded) with
    | Error message -> Some (Error message)
    | Ok doc ->
        let width, height = svg_dimensions encoded index doc in
        Some (Ok (Lui_svg.to_scene_image ~w:width ~h:height
          (Lui_svg.rasterize doc ~w:width ~h:height))))

let decode encoded =
  match decode_svg encoded with
  | Some result -> result
  | None -> (
    match Lui_image.sniff encoded with
    | Some Lui_image.Jpeg -> platform_decode encoded
    | Some _ -> Result.map Lui_image.to_scene_image (Lui_image.decode encoded)
    | None when Host_platform.is_macos || sniff_webp encoded || sniff_heif encoded -> platform_decode encoded
    | None -> Result.map Lui_image.to_scene_image (Lui_image.decode encoded))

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
