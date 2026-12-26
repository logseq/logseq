type reason = Rows | Bytes | Depth | Time

type 'a page = {
  items : 'a list;
  truncated : reason option;
  bytes : int;
}

let collect ~max_rows ~max_bytes ~max_depth ~expired ~depth ~encode values =
  if max_rows < 0 then
    invalid_arg "Agent_page.collect: max_rows must be non-negative";
  if max_bytes < 2 then
    invalid_arg "Agent_page.collect: max_bytes must be at least 2";
  if max_depth < 0 then
    invalid_arg "Agent_page.collect: max_depth must be non-negative";
  let finish acc bytes truncated =
    { items = List.rev acc; truncated; bytes }
  in
  let rec loop rows bytes acc values =
    if rows >= max_rows then finish acc bytes (Some Rows)
    else if expired () then finish acc bytes (Some Time)
    else
      match values () with
      | Seq.Nil -> finish acc bytes None
      | Seq.Cons (value, rest) ->
          let value_depth = depth value in
          if value_depth < 0 then
            invalid_arg "Agent_page.collect: depth must be non-negative";
          if value_depth > max_depth then finish acc bytes (Some Depth)
          else
            let item = encode value in
            let comma_bytes = if rows = 0 then 0 else 1 in
            let needed = String.length (Yojson.Safe.to_string item) + comma_bytes in
            if needed > max_bytes - bytes then finish acc bytes (Some Bytes)
            else loop (rows + 1) (bytes + needed) (item :: acc) rest
  in
  loop 0 2 [] values
