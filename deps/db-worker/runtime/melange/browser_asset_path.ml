(* LightningFS keys are literal, not URLs. Every escaped worker directory
   contains %HH, including the old variable-width UTF-16 escapes. Its owner
   may already have been deleted, so never probe or adopt those directories. *)
let encoded_alias graph =
  let hex = function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false in
  let rec scan i =
    i + 2 < String.length graph
    && ((graph.[i] = '%' && hex graph.[i + 1] && hex graph.[i + 2]) || scan (i + 1))
  in
  scan 0

let segment s =
  s <> "" && s <> "." && s <> ".."
  && not (String.exists (function '/' | '\\' | '\000' -> true | _ -> false) s)
  && Result.is_ok (Moji.Utf16.of_js_string s)

let graph_name repo =
  let prefix = "logseq_db_" in
  let n = String.length prefix in
  if String.starts_with ~prefix repo then String.sub repo n (String.length repo - n)
  else repo

let directory repo =
  let graph = graph_name repo in
  if segment graph && not (encoded_alias graph) then Some ("/" ^ graph ^ "/assets")
  else None

let file repo name =
  match directory repo with
  | Some dir when List.for_all segment (String.split_on_char '/' name) -> Some (dir ^ "/" ^ name)
  | _ -> None
