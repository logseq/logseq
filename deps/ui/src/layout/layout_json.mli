type value =
    [ `Assoc of (string * value) list
    | `Bool of bool
    | `Float of float
    | `List of value list
    | `Null
    | `String of string ]
exception Bail
val parse : string -> value option
val get : 'a -> [> `Assoc of ('a * 'b) list ] -> 'b option
val as_str : [> `String of 'a ] -> 'a option
val as_float : [> `Float of 'a ] -> 'a option
val as_int : [> `Float of float ] -> int option
val as_list : [> `List of 'a ] -> 'a option
