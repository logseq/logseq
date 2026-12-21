(* Best-effort diagnostic rendering for the polymorphic host log channel.

   Native OCaml has no runtime type information for arbitrary values, so this
   deliberately prints a bounded structural representation instead of trying
   to reconstruct exact source types. Strings, numbers, tuples, lists, and
   exception payloads remain visible; opaque/function values are represented
   by stable placeholders. *)

let max_depth = 4
let max_fields = 8
let max_string_bytes = 240

let is_utf8_continuation byte =
  let code = Char.code byte in
  code land 0b1100_0000 = 0b1000_0000

(* Keep the byte budget without splitting a UTF-8 scalar. The first excluded
   continuation byte belongs to a scalar whose leading byte must be excluded
   too. *)
let utf8_prefix s byte_limit =
  let length = min (String.length s) byte_limit in
  let cut = ref length in
  while
    !cut > 0 && !cut < String.length s && is_utf8_continuation s.[!cut]
  do
    decr cut
  done;
  String.sub s 0 !cut

let escape_string ?(truncated = false) s =
  let buffer = Buffer.create (String.length s + 2) in
  Buffer.add_char buffer '"';
  String.iter
    (fun char ->
       match char with
       | '"' -> Buffer.add_string buffer "\\\""
       | '\\' -> Buffer.add_string buffer "\\\\"
       | '\n' -> Buffer.add_string buffer "\\n"
       | '\r' -> Buffer.add_string buffer "\\r"
       | '\t' -> Buffer.add_string buffer "\\t"
       | char ->
           let code = Char.code char in
           if code < 0x20 || code = 0x7f then
             Printf.bprintf buffer "\\%03d" code
           else Buffer.add_char buffer char)
    s;
  if truncated then Buffer.add_string buffer "…";
  Buffer.add_char buffer '"';
  Buffer.contents buffer

let quote_string s =
  if String.length s <= max_string_bytes then escape_string s
  else escape_string ~truncated:true (utf8_prefix s max_string_bytes)

(* Exception constructor identities are object-tagged blocks whose first
   field is the constructor name string. Requiring that shape avoids treating
   arbitrary records as exceptions; constructor names are recovered without
   casting the value to [exn]. *)
let exception_name value =
  if Obj.tag value < Obj.no_scan_tag && Obj.size value > 0 then
    let constructor = Obj.field value 0 in
    if
      not (Obj.is_int constructor)
      && Obj.tag constructor = Obj.object_tag
      && Obj.size constructor > 0
    then
      let name = Obj.field constructor 0 in
      if
        not (Obj.is_int name)
        && Obj.tag name = Obj.string_tag
      then Some (Obj.obj name : string)
      else None
    else None
  else None

let format value =
  let buffer = Buffer.create 128 in
  let rec value_at depth value =
    let repr = Obj.repr value in
    if Obj.is_int repr then
      Buffer.add_string buffer (string_of_int (Obj.obj repr : int))
    else
      let tag = Obj.tag repr in
      if tag = Obj.string_tag then
        Buffer.add_string buffer (quote_string (Obj.obj repr : string))
      else if tag = Obj.double_tag then
        Buffer.add_string buffer (Printf.sprintf "%g" (Obj.obj repr : float))
      else if tag = Obj.double_array_tag then
        Buffer.add_string buffer "<float-array>"
      else if tag = Obj.closure_tag then Buffer.add_string buffer "<function>"
      else if tag = Obj.object_tag then Buffer.add_string buffer "<object>"
      else if tag = Obj.lazy_tag then Buffer.add_string buffer "<lazy>"
      else if tag = Obj.infix_tag || tag = Obj.forward_tag then
        Buffer.add_string buffer "<opaque>"
      else if tag >= Obj.no_scan_tag then Buffer.add_string buffer "<opaque>"
      else
        match exception_name repr with
        | Some name -> exception_at depth repr name
        | None -> block_at depth repr
  and exception_at depth repr name =
    Buffer.add_string buffer name;
    let size = Obj.size repr in
    if size > 1 then begin
      Buffer.add_char buffer '(';
      fields_at depth repr 1 size;
      Buffer.add_char buffer ')'
    end
  and block_at depth repr =
    if depth <= 0 then Buffer.add_string buffer "<…>"
    else
      let size = Obj.size repr in
      if size = 0 then Buffer.add_string buffer "<variant>"
      else begin
        Buffer.add_char buffer '(';
        fields_at depth repr 0 size;
        Buffer.add_char buffer ')'
      end
  and fields_at depth repr first size =
    let last = min size (first + max_fields) - 1 in
    for index = first to last do
      if index > first then Buffer.add_string buffer ", ";
      value_at (depth - 1) (Obj.obj (Obj.field repr index))
    done;
    if size > last + 1 then Buffer.add_string buffer ", …"
  in
  let repr = Obj.repr value in
  if (not (Obj.is_int repr)) && Obj.tag repr = Obj.string_tag then begin
    (* Top-level strings are already the message. Quoting is only needed to
       delimit strings inside structural payloads. *)
    let message = (Obj.obj repr : string) in
    if String.length message <= max_string_bytes then
      Buffer.add_string buffer message
    else begin
      Buffer.add_string buffer (utf8_prefix message max_string_bytes);
      Buffer.add_string buffer "…"
    end
  end
  else value_at max_depth value;
  Buffer.contents buffer
