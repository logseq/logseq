type node = Element of string * (string * string) list * node list | Text of string
val parse : string -> node list
