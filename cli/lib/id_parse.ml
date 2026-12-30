type parsed = { ids : Cli_primitive.db_id Rrbvec.t; multi : bool }

let valid_id id = Int64.compare id 0L > 0

let parse_positive_id value =
  Cli_primitive.parse_nonnegative_int64 ~min:1L ~max:Int64.max_int value

let strip_vector_brackets value =
  let value = String.trim value in
  let len = String.length value in
  if len >= 2 && value.[0] = '[' && value.[len - 1] = ']' then
    String.sub value 1 (len - 2)
  else value

let parse_id_string s =
  let split_ids value =
    Vec.split_on_char ',' value
    |> Vec.concat_map (fun part ->
        Vec.split_on_char ' ' part
        |> Vec.concat_map (fun part -> Vec.split_on_char '\t' part))
  in
  let ids =
    strip_vector_brackets s |> split_ids
    |> Vec.fold_left
         (fun result token ->
           match result with
           | None -> None
           | Some ids -> (
               let token = String.trim token in
               if token = "" then Some ids
               else
                 match parse_positive_id token with
                 | Some id -> Some (Vec.push_back ids id)
                 | None -> None))
         (Some Vec.empty)
  in
  match ids with
  | Some ids -> Ok { ids; multi = Vec.length ids > 1 }
  | None -> Error (Error.invalid_options "invalid id")

let to_single parsed =
  if Vec.length parsed.ids = 1 then Vec.nth_opt parsed.ids 0 else None
