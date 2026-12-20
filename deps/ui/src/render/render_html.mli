module D = Logseq_el
type node =
    Text of string
  | Elem of string * (string * string) list * node list
val parse_nodes : string -> int -> int -> node list -> node list * int
val decode_entities : string -> string
val els_of_string : string -> Lui_elements.t list
