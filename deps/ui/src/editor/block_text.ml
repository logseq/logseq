(* Block offsets are byte indices on native and UTF-16 indices on the web. *)
type units = Bytes | U16

let utf8_width s i =
  let b = Char.code s.[i] in
  if b < 0xC2 then 1
  else if b < 0xE0 then 2
  else if b < 0xF0 then 3
  else if b < 0xF8 then 4
  else 1

(* does the unit at i continue a codepoint that started before it —
   UTF-8 continuation byte, or UTF-16 low surrogate *)
let is_cont u s i =
  let b = Char.code s.[i] in
  match u with
  | Bytes -> b land 0xC0 = 0x80
  | U16 ->
      i > 0 && not (Uchar.is_valid b)
      && (match Moji.Utf16.scalar ~first:(Char.code s.[i - 1]) ~second:(Some b) with
          | Ok scalar -> Uchar.to_int scalar > 0xFFFF
          | Error _ -> false)

let decode_cp u s i =
  let n = String.length s in
  let b = Char.code s.[i] in
  match u with
  | Bytes ->
    let cont k =
      if i + k < n then Char.code s.[i + k] land 0x3F else 0
    in
    if b < 0x80 || b < 0xC2 then b
    else if b < 0xE0 then (b land 0x1F) lsl 6 lor cont 1
    else if b < 0xF0 then
      (b land 0x0F) lsl 12 lor (cont 1 lsl 6) lor cont 2
    else if b < 0xF8 then
      (b land 0x07) lsl 18 lor (cont 1 lsl 12) lor (cont 2 lsl 6)
      lor cont 3
    else b
  | U16 ->
    if Uchar.is_valid b || i + 1 = n then b
    else
      match Moji.Utf16.scalar ~first:b ~second:(Some (Char.code s.[i + 1])) with
      | Ok scalar -> Uchar.to_int scalar
      | Error _ -> b

let cp_len u s i =
  match u with
  | Bytes -> utf8_width s i
  | U16 -> if decode_cp U16 s i > 0xFFFF then 2 else 1

(* start offset of the codepoint whose last unit is at/left of c - 1 *)
let prev_cp u s c =
  let i = ref (c - 1) in
  while !i > 0 && is_cont u s !i do
    decr i
  done;
  !i

(* clamp to [0, len] and snap back to a codepoint boundary *)
let clamp_caret u s off =
  let n = String.length s in
  let off = max 0 (min n off) in
  if off < n && is_cont u s off then prev_cp u s off else off

(* Arguments are already clamped to scalar boundaries by the edit model.
   Count the shorter side for native text. ASCII and web offsets are free. *)
let position units source ~length off =
  let n = String.length source in
  if units = U16 || length = n then off
  else
    let rec count i stop total =
      if i = stop then total else
      let width = utf8_width source i in
      count (i + width) stop (total + if width = 4 then 2 else 1)
    in
    if off <= n / 2 then count 0 off 0 else length - count off n 0
