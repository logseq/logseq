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
