val is_name_end : char -> bool
val find_close : string -> int -> int option
val source_ranges : string -> (int * int) list
val title_ranges : string -> (int * int) list
val in_source : (int * int) list -> int -> bool
val query_ranges : string -> (int * int) list
val ends_in_bare_tag : string -> bool
val scan_title :
  ?ranges:(string -> (int * int) list) ->
  string -> string list * string list * string list
val normalize_ident_name_part : String.t -> String.t
val uuid_lookup : string -> Wire.t
val new_page_map : string -> string -> Wire.t
val new_tag_map : String.t -> string -> Wire.t
type resolved = {
  name : string;
  uuid : string;
  is_tag : bool;
  is_hash : bool;
  fresh : bool;
  entity : Wire.t;
}
val replace_all : string -> pat:string -> rep:string -> string
val tag_name_at : string -> int -> resolved list -> resolved option
val rewrite_page_refs :
  ?ranges:(string -> (int * int) list) ->
  string -> (string * string) list -> string
val breadcrumb_display : ?ranges:(string -> (int * int) list) -> refs:Wire.t option -> string -> string
val breadcrumb_titles : refs:Wire.t option -> Wire.t -> string list
val rewrite_title :
  ?ranges:(string -> (int * int) list) -> string -> resolved list -> string
type parsed = { title : string; refs : Wire.t list; tags : Wire.t list; }
val parse :
  ?query:bool ->
  ?staged:(bool * String.t, string * Wire.t) Hashtbl.t ->
  ?origin_repo:string -> ?resolve_page:(string -> Wire.t Js.Promise.t) ->
  string -> parsed Js.Promise.t
val parser :
  origin_repo:string -> unit -> ?query:bool -> string -> parsed Js.Promise.t
val kvs_of_parsed : parsed -> (Wire.t * Wire.t) list
