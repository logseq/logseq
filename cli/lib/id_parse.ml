type parsed = { ids : Cli_primitive.db_id Rrbvec.t; multi : bool }

let valid_id id = Int64.compare id 0L > 0

let digit_value c =
  if c >= '0' && c <= '9' then Char.code c - Char.code '0'
  else if c >= 'a' && c <= 'f' then Char.code c - Char.code 'a' + 10
  else if c >= 'A' && c <= 'F' then Char.code c - Char.code 'A' + 10
  else -1

let parse_positive_id value =
  let len = String.length value in
  let start = if len > 0 && value.[0] = '+' then 1 else 0 in
  if start >= len then None
  else
    let base, digit_start =
      if start + 1 < len && value.[start] = '0' then
        match value.[start + 1] with
        | 'x' | 'X' -> (16, start + 2)
        | 'o' | 'O' -> (8, start + 2)
        | 'b' | 'B' -> (2, start + 2)
        | 'u' | 'U' -> (10, start + 2)
        | _ -> (10, start)
      else (10, start)
    in
    let base64 = Int64.of_int base in
    let cutoff = Int64.div Int64.max_int base64 in
    let cutlim = Int64.to_int (Int64.rem Int64.max_int base64) in
    let first =
      if digit_start < len then digit_value value.[digit_start] else -1
    in
    if first < 0 || first >= base then None
    else
      let rec loop index acc =
        if index >= len then if valid_id acc then Some acc else None
        else
          let c = value.[index] in
          if c = '_' then loop (index + 1) acc
          else
            let digit = digit_value c in
            if digit < 0 || digit >= base then None
            else if
              Int64.compare acc cutoff > 0
              || (Int64.compare acc cutoff = 0 && digit > cutlim)
            then None
            else
              loop (index + 1)
                (Int64.add (Int64.mul acc base64) (Int64.of_int digit))
      in
      loop (digit_start + 1) (Int64.of_int first)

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
