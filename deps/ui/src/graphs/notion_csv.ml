let to_markdown source =
  let n = String.length source in
  let bad () = invalid_arg "Invalid Notion CSV" in
  let field start =
    if start < n && source.[start] = '"' then
      let rec quoted i =
        match String.index_from_opt source i '"' with
        | None -> bad ()
        | Some j when j + 1 < n && source.[j + 1] = '"' -> quoted (j + 2)
        | Some j ->
            Str_util.replace_all (String.sub source (start + 1) (j - start - 1))
              ~pat:"\"\"" ~rep:"\"", j + 1
      in quoted (start + 1)
    else
      let rec plain i =
        if i = n then i else match source.[i] with
        | ',' | '\r' | '\n' -> i
        | '"' -> bad ()
        | _ -> plain (i + 1)
      in
      let stop = plain start in
      String.sub source start (stop - start), stop
  in
  let rec row acc i =
    let value, j = field i in
    let acc = value :: acc in
    if j = n then List.rev acc, n else match source.[j] with
    | ',' -> row acc (j + 1)
    | '\r' when j + 1 < n && source.[j + 1] = '\n' -> List.rev acc, j + 2
    | '\n' | '\r' -> List.rev acc, j + 1
    | _ -> bad ()
  in
  let bom = {js|﻿|js} in
  let headers, offset = row [] (if String.starts_with ~prefix:bom source then String.length bom else 0) in
  if List.exists (fun s -> String.trim s = "") headers then bad ();
  let out = Buffer.create n in
  let clean indent s =
    s |> Str_util.replace_all ~pat:"\r\n" ~rep:"\n"
      |> Str_util.replace_all ~pat:"\r" ~rep:"\n"
      |> Str_util.replace_all ~pat:"\n" ~rep:("\n" ^ indent)
  in
  let rec records i =
    if i < n then begin
      let values, next = row [] i in
      (match values with
       | [""] -> ()
       | title :: rest ->
           let title = clean "  " title in
           Printf.bprintf out "- %s\n" title;
           List.iter2 (fun label value ->
               if value <> "" then Printf.bprintf out "\t- %s: %s\n" (clean "\t  " label) (clean "\t  " value))
             (List.tl headers) rest
       | [] -> bad ());
      records next
    end
  in
  records offset;
  if Buffer.length out = 0 then
    List.iter (fun name -> Printf.bprintf out "- %s\n" (clean "  " name)) headers;
  Buffer.contents out
