val page_ref_close : string -> int -> int option
val starts_at : string -> int -> string -> bool
val index_from : string -> int -> string -> int option
val contains : string -> string -> bool
val contains_ci : string -> string -> bool
val index_of : string -> string -> int option
val flow_lines : int
val long_multiline : string -> bool
val index_ci : string -> string -> int option
val starts_with : string -> string -> bool
val ends_with : string -> string -> bool
val starts_at_ci : string -> int -> string -> bool
val starts_with_ci : string -> string -> bool
val ltrim : string -> string
val trim : string -> string
type source_fence = {
  marker_end : int;
  body_start : int;
  body_end : int;
  stop : int;
  markdown : bool;
}
val source_fence_at : string -> int -> source_fence option
val src_block_with_save :
  string -> (string * string * (string -> string) * string) option
type footnote_definition = {
  name : string;
  body : string;
  source_start : int;
  source_stop : int;
}
val footnote_parts : string -> string * footnote_definition list
val replace_all : string -> pat:string -> rep:string -> string
val escape_markdown_destination : string -> string
val is_url : string -> bool
val markdown_link : label:string -> string -> string
val markdown_destination : string -> int -> (string * int) option
val strip_trailing_slashes : string -> string
val binary_to_u8 : string -> Js.Typed_array.Uint8Array.t

val valid_relative_path : string -> bool
