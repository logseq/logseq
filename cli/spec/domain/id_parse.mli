type parsed = { ids : Cli_primitive.db_id Rrbvec.t; multi : bool }

val valid_id : Cli_primitive.db_id -> bool
val parse_positive_id : string -> Cli_primitive.db_id option
val parse_id_string : string -> parsed Error.build_result
val to_single : parsed -> Cli_primitive.db_id option
