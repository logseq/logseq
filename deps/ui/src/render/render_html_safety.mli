val allowed_tag : string -> bool
val drops_contents : string -> bool
val decode_entities : string -> string
val sanitize_attrs : tag:string -> (string * string) list -> (string * string) list
