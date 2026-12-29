type database
type statement
type row
type run_result

type database_constructor

external require_database_constructor : string -> database_constructor = "require"
external construct_database : database_constructor -> string array -> database = "construct"
[@@mel.scope "Reflect"]

let new_database path =
  construct_database (require_database_constructor "better-sqlite3") [| path |]

external exec : database -> string -> unit = "exec" [@@mel.send]
external prepare : database -> string -> statement = "prepare" [@@mel.send]
external close : database -> unit = "close" [@@mel.send]

external run0 : statement -> run_result = "run" [@@mel.send]
external run1 : statement -> 'a -> run_result = "run" [@@mel.send]
external run2 : statement -> 'a -> 'b -> run_result = "run" [@@mel.send]
external run3 : statement -> 'a -> 'b -> 'c -> run_result = "run" [@@mel.send]
external run5 : statement -> 'a -> 'b -> 'c -> 'd -> 'e -> run_result = "run" [@@mel.send]
external run6 : statement -> 'a -> 'b -> 'c -> 'd -> 'e -> 'f -> run_result = "run" [@@mel.send]
external run8 : statement -> 'a -> 'b -> 'c -> 'd -> 'e -> 'f -> 'g -> 'h -> run_result = "run" [@@mel.send]

external get0 : statement -> row Js.undefined = "get" [@@mel.send]
external get1 : statement -> 'a -> row Js.undefined = "get" [@@mel.send]
external all0 : statement -> row array = "all" [@@mel.send]
external all1 : statement -> 'a -> row array = "all" [@@mel.send]
external all2 : statement -> 'a -> 'b -> row array = "all" [@@mel.send]
external all3 : statement -> 'a -> 'b -> 'c -> row array = "all" [@@mel.send]
external get2 : statement -> 'a -> 'b -> row Js.undefined = "get" [@@mel.send]
external get4 : statement -> 'a -> 'b -> 'c -> 'd -> row Js.undefined = "get" [@@mel.send]

external row_int : row -> string -> int = "" [@@mel.get_index]
external row_float : row -> string -> float = "" [@@mel.get_index]
external row_string : row -> string -> string = "" [@@mel.get_index]
external row_string_opt : row -> string -> string Js.nullable = "" [@@mel.get_index]

let string_option row key = Js.Nullable.toOption (row_string_opt row key)

external run_variadic : statement -> 'a array -> run_result = "run" [@@mel.send] [@@mel.variadic]
