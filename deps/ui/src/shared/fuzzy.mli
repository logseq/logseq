val lowercase_host : string -> string
val utf8_bytes : string -> string
val hanzi_initials : String.t -> string
val lowercase : String.t -> string
val clean_str : String.t -> string
val search_normalize : String.t -> string
val str_len_distance : string -> string -> float
val prepare : String.t -> string
val score_prepared : String.t -> String.t -> float
val score : String.t -> String.t -> float
val fuzzy_search_multi :
  extract_fns:('a -> String.t) list ->
  limit:int -> 'a list -> String.t -> 'a list
val fuzzy_search :
  extract:('a -> String.t) -> limit:int -> 'a list -> String.t -> 'a list
