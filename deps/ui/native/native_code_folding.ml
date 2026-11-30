module State = Codemirror_ml_state

type replacement = {
  source_start : int;
  source_end : int;
  display_start : int;
  display_end : int;
}

type t = { text : string; replacements : replacement array }

let placeholder = "…"

let text projection = projection.text

let create text ranges =
  let ranges =
    List.fold_left (fun ranges (first, last) ->
      match ranges with
      | (start, stop) :: rest when first < stop ->
          (start, max stop last) :: rest
      | _ -> (first, last) :: ranges)
      [] ranges
    |> List.rev
  in
  let output = Buffer.create (String.length text) in
  let previous = ref 0 in
  let replacements = List.map (fun (source_start, source_end) ->
    Buffer.add_substring output text !previous (source_start - !previous);
    let display_start = Buffer.length output in
    Buffer.add_string output placeholder;
    previous := source_end;
    { source_start; source_end; display_start; display_end = Buffer.length output })
    ranges in
  Buffer.add_substring output text !previous (String.length text - !previous);
  { text = Buffer.contents output; replacements = Array.of_list replacements }

let project text folded =
  if State.Range_set.is_empty folded then None
  else
    let ranges = ref [] in
    State.Range_set.between folded ~from:0 ~to_:(State.Range_set.length folded)
      (fun first last _ -> ranges := (first, last) :: !ranges; true);
    (* Fold ranges are in UTF-16. Resolve all endpoints in source order
       before merging overlapping ranges, including nested folds. *)
    let endpoints = List.concat_map (fun (first, last) -> [first; last]) !ranges
      |> List.sort_uniq Int.compare in
    let bytes = Hashtbl.create (List.length endpoints) in
    let byte = ref 0 and unit = ref 0 in
    let rec byte_at offset =
      if !unit < offset && !byte < String.length text then begin
        let scalar = String.get_utf_8_uchar text !byte in
        let width = if Uchar.to_int (Uchar.utf_decode_uchar scalar) > 0xffff then 2 else 1 in
        if !unit + width <= offset then begin
          unit := !unit + width;
          byte := !byte + Uchar.utf_decode_length scalar;
          byte_at offset
        end
      end
    in
    List.iter (fun offset ->
      byte_at offset;
      Hashtbl.add bytes offset !byte) endpoints;
    let ranges = List.sort compare !ranges
      |> List.filter_map (fun (first, last) ->
        let first = Hashtbl.find bytes first and last = Hashtbl.find bytes last in
        if first < last then Some (first, last) else None) in
    match ranges with [] -> None | _ -> Some (create text ranges)

let compose projection text ~first ~last ~inserted =
  let delta = inserted - (last - first) in
  let ranges = Array.to_list projection.replacements
    |> List.filter_map (fun range ->
      if range.source_end <= first then Some (range.source_start, range.source_end)
      else if last <= range.source_start then
        Some (range.source_start + delta, range.source_end + delta)
      else None) in
  match ranges with [] -> None | _ -> Some (create text ranges)

let preceding projection start offset =
  let ranges = projection.replacements in
  let rec search first last =
    if first >= last then first - 1
    else
      let middle = first + (last - first) / 2 in
      if start ranges.(middle) <= offset then search (middle + 1) last
      else search first middle
  in
  let index = search 0 (Array.length ranges) in
  if index < 0 then None else Some ranges.(index)

let to_display projection offset =
  match preceding projection (fun r -> r.source_start) offset with
  | None -> offset
  | Some r when offset < r.source_end -> r.display_start
  | Some r -> offset - r.source_end + r.display_end

let to_source projection offset =
  match preceding projection (fun r -> r.display_start) offset with
  | None -> offset
  | Some r when offset < r.display_end -> r.source_start
  | Some r -> offset - r.display_end + r.source_end

let placeholder_at projection offset =
  match preceding projection (fun r -> r.display_start) offset with
  | Some r as found when offset < r.display_end -> found
  | _ -> None

let is_placeholder projection offset =
  Option.is_some (placeholder_at projection offset)

let placeholder_range projection offset =
  Option.map (fun r -> r.source_start, r.source_end)
    (placeholder_at projection offset)
