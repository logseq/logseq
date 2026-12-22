val crc32_update : int32 -> string -> offset:int -> length:int -> int32
type entry = {
  name : string;
  data : string;
  crc : int32;
  offset : int;
  flags : int;
}
val build : (string * string) list -> string
type zip_entry = {
  e_name : string;
  e_method : int;
  e_csize : int;
  e_size : int;
  e_crc : int32;
  e_offset : int;
}
val checked_entries : string -> zip_entry list
val entries : string -> zip_entry list
val raw_data : string -> zip_entry -> string option
