let max_tail_bytes = 32 * 1024
let max_tail_bytes_i64 = Int64.of_int max_tail_bytes

let read_up_to fd length =
  let payload = Bytes.create length in
  let rec loop offset =
    if offset >= length then offset
    else
      match Unix.read fd payload offset (length - offset) with
      | 0 -> offset
      | count -> loop (offset + count)
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> loop offset
  in
  let count = loop 0 in
  if count = length then Bytes.unsafe_to_string payload
  else Bytes.sub_string payload 0 count

let starts_after_newline fd offset =
  if offset = 0L then true
  else begin
    ignore (Unix.LargeFile.lseek fd (Int64.pred offset) Unix.SEEK_SET);
    read_up_to fd 1 = "\n"
  end

let drop_partial_first_line payload =
  match String.index_opt payload '\n' with
  | None -> payload
  | Some newline when newline + 1 = String.length payload -> payload
  | Some newline ->
      String.sub payload (newline + 1) (String.length payload - newline - 1)

let utf8_with_replacements payload =
  Moji.Utf8.to_string (Moji.Utf8.of_string_lossy payload)

let read path =
  match Unix.openfile path [Unix.O_RDONLY; Unix.O_NONBLOCK; Unix.O_CLOEXEC] 0 with
  | exception Unix.Unix_error _ -> Error ()
  | fd ->
      (try
         Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
           let stat = Unix.LargeFile.fstat fd in
           if stat.st_kind <> Unix.S_REG then Error ()
           else begin
             let size = stat.st_size in
             let length64 = min size max_tail_bytes_i64 in
             let length = Int64.to_int length64 in
             let offset = Int64.sub size length64 in
             let starts_at_boundary = starts_after_newline fd offset in
             let payload = read_up_to fd length in
             let payload =
               if not starts_at_boundary then
                 drop_partial_first_line payload
               else payload
             in
             Ok (utf8_with_replacements payload)
           end)
       with Unix.Unix_error _ | Sys_error _ -> Error ())
