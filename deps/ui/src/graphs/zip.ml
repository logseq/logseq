(* Shared STORE headers for streamed native backups and in-memory archives. *)
let crc_table = lazy (
  Array.init 256 (fun n ->
      let c = ref (Int32.of_int n) in
      for _ = 0 to 7 do
        c :=
          if Int32.logand !c 1l <> 0l then
            Int32.logxor (Int32.shift_right_logical !c 1) 0xEDB88320l
          else Int32.shift_right_logical !c 1
      done;
      !c))

let crc32_bytes crc ~offset ~length byte_at =
  let table = Lazy.force crc_table in
  let c = ref (Int32.logxor crc 0xFFFFFFFFl) in
  for i = offset to offset + length - 1 do
    let idx =
      Int32.logxor !c (Int32.of_int (byte_at i))
      |> Int32.logand 0xFFl |> Int32.to_int
    in
    c := Int32.logxor table.(idx) (Int32.shift_right_logical !c 8)
  done;
  Int32.logxor !c 0xFFFFFFFFl

let crc32_update crc s ~offset ~length =
  crc32_bytes crc ~offset ~length (fun i -> Char.code s.[i])

let crc32 s = crc32_update 0l s ~offset:0 ~length:(String.length s)

let u16 b n =
  Buffer.add_char b (Char.chr (n land 0xFF));
  Buffer.add_char b (Char.chr ((n lsr 8) land 0xFF))

let u32 b (n : int32) =
  Buffer.add_char b (Char.chr (Int32.to_int (Int32.logand n 0xFFl)));
  Buffer.add_char b
    (Char.chr (Int32.to_int (Int32.logand (Int32.shift_right_logical n 8) 0xFFl)));
  Buffer.add_char b
    (Char.chr (Int32.to_int (Int32.logand (Int32.shift_right_logical n 16) 0xFFl)));
  Buffer.add_char b
    (Char.chr (Int32.to_int (Int32.logand (Int32.shift_right_logical n 24) 0xFFl)))

type entry = { name : string; size : int; crc : int32; offset : int; flags : int }

let zip32_limit = 4294967295L

let ensure_u16 field n =
  if n < 0 || n > 0xFFFF then
    invalid_arg ("ZIP export exceeds the classic ZIP limit for " ^ field)

let ensure_u32 field n =
  if n < 0 || Int64.of_int n > zip32_limit then
    invalid_arg ("ZIP export exceeds the classic ZIP limit for " ^ field)

let filename_flags name =
  (* ZIP general-purpose bit 11 identifies a UTF-8 filename. *)
  if String.exists (fun ch -> Char.code ch >= 0x80) name
     && String.is_valid_utf_8 name
  then 0x0800
  else 0

let entry ~name ~size ~offset ~crc =
  let name = Platform.encode_utf8_bytes name in
  ensure_u16 "entry name length" (String.length name);
  ensure_u32 "entry size" size;
  ensure_u32 "archive size" offset;
  { name; size; crc; offset; flags = filename_flags name }

let local_header e =
  let header = Buffer.create (30 + String.length e.name) in
  u32 header 0x04034b50l;
  u16 header 20;
  u16 header e.flags;
  u16 header 0;
  u16 header 0;
  u16 header 0;
  u32 header e.crc;
  u32 header (Int32.of_int e.size);
  u32 header (Int32.of_int e.size);
  u16 header (String.length e.name);
  u16 header 0;
  Buffer.add_string header e.name;
  Buffer.contents header

let check_count files = ensure_u16 "entry count" (List.length files)

let directory ~cd_offset entries =
  let cd = Buffer.create 1024 in
  List.iter
    (fun (e : entry) ->
      u32 cd 0x02014b50l;
      u16 cd 20;
      u16 cd 20;
      u16 cd e.flags;
      u16 cd 0;
      u16 cd 0;
      u16 cd 0;
      u32 cd e.crc;
      u32 cd (Int32.of_int e.size);
      u32 cd (Int32.of_int e.size);
      u16 cd (String.length e.name);
      u16 cd 0;
      u16 cd 0;
      u16 cd 0;
      u16 cd 0;
      u32 cd 0l;
      u32 cd (Int32.of_int e.offset);
      Buffer.add_string cd e.name)
    entries;
  ensure_u32 "archive size" cd_offset;
  ensure_u32 "central directory size" (Buffer.length cd);
  let cd_size = Buffer.length cd in
  u32 cd 0x06054b50l;
  u16 cd 0;
  u16 cd 0;
  u16 cd (List.length entries);
  u16 cd (List.length entries);
  u32 cd (Int32.of_int cd_size);
  u32 cd (Int32.of_int cd_offset);
  u16 cd 0;
  Buffer.contents cd

let build files =
  check_count files;
  let body = Buffer.create 4096 in
  let entries = List.map (fun (name, data) ->
    let e = entry ~name ~size:(String.length data) ~offset:(Buffer.length body) ~crc:(crc32 data) in
    Buffer.add_string body (local_header e);
    Buffer.add_string body data;
    e) files in
  Buffer.add_string body (directory ~cd_offset:(Buffer.length body) entries);
  Buffer.contents body

(* Minimal ZIP reader (STORE + raw-DEFLATE extraction) — enough for the
   sqlite-zip graph import: central-directory parse + local-header seeks.
   DEFLATE payloads (method 8) are inflated by the caller. *)

type zip_entry =
  { e_name : string
  ; e_method : int
  ; e_csize : int
  ; e_size : int
  ; e_crc : int32
  ; e_offset : int (* offset of the local file header *)
  }

let rd_u16 s off =
  Char.code s.[off] lor (Char.code s.[off + 1] lsl 8)

let rd_u32 s off =
  Int32.logor
    (Int32.of_int (rd_u16 s off))
    (Int32.shift_left (Int32.of_int (rd_u16 s (off + 2))) 16)

let rd_uint32 s off =
  match Int32.unsigned_to_int (rd_u32 s off) with
  | Some n -> n
  | None -> invalid_arg "ZIP size or offset exceeds the platform range"

let eocd_off s =
  let n = String.length s in
  let rec scan i =
    if i < 0 then -1
    else if
      i + 3 < n && s.[i] = 'P' && s.[i + 1] = 'K'
      && Char.code s.[i + 2] = 5 && Char.code s.[i + 3] = 6
    then i
    else scan (i - 1)
  in
  scan (n - 22)

let is_sig s p a b =
  p >= 0 && p <= String.length s - 4
  && s.[p] = 'P'
  && s.[p + 1] = 'K'
  && Char.code s.[p + 2] = a
  && Char.code s.[p + 3] = b

let entries s : zip_entry list =
  match eocd_off s with
  | eo when eo < 0 -> []
  | eo ->
      let cd = rd_uint32 s (eo + 16) in
      let rec loop p acc =
        if p > eo - 46 || not (is_sig s p 1 2) then List.rev acc
        else
          let nlen = rd_u16 s (p + 28) in
          let fields = nlen + rd_u16 s (p + 30) + rd_u16 s (p + 32) in
          if fields > eo - p - 46 then invalid_arg "Truncated ZIP directory entry";
          let name = String.sub s (p + 46) nlen in
          let name =
            if rd_u16 s (p + 8) land 0x0800 <> 0 then begin
              if not (String.is_valid_utf_8 name) then
                failwith "Invalid UTF-8 ZIP entry name";
              Platform.decode_utf8_bytes ~preserve_bom:true name
            end
            else name
          in
          let e =
            { e_method = rd_u16 s (p + 10)
            ; e_crc = rd_u32 s (p + 16)
            ; e_csize = rd_uint32 s (p + 20)
            ; e_size = rd_uint32 s (p + 24)
            ; e_offset = rd_uint32 s (p + 42)
            ; e_name = name
            }
          in
          loop (p + 46 + fields) (e :: acc)
      in
      loop cd []

let checked_entries archive =
  let offset = eocd_off archive in
  if offset < 0 || rd_u16 archive (offset + 4) <> 0 || rd_u16 archive (offset + 6) <> 0 ||
     rd_u16 archive (offset + 8) <> rd_u16 archive (offset + 10) ||
     rd_uint32 archive (offset + 12) <> offset - rd_uint32 archive (offset + 16) ||
     rd_u16 archive (offset + 20) <> String.length archive - offset - 22
  then invalid_arg "Invalid or unsupported ZIP directory";
  let items = entries archive in
  if List.length items <> rd_u16 archive (offset + 10)
  then invalid_arg "Incomplete ZIP directory";
  items

(* compressed payload of an entry — seek its local header and skip the
   name/extra fields, then take e_csize bytes *)
let raw_data s (e : zip_entry) : string option =
  let p = e.e_offset in
  let size = String.length s in
  if p >= 0 && p <= size - 30 && is_sig s p 3 4 then
    let header = 30 + rd_u16 s (p + 26) + rd_u16 s (p + 28) in
    if e.e_csize >= 0 && e.e_csize <= size - p - header then
      Some (String.sub s (p + header) e.e_csize)
    else None
  else None
