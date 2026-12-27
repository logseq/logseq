(* A literal graph name such as A%20B can also be the worker directory
   for A B. Ownership is ambiguous even when their database locks differ. *)
let encoded_graph_alias name =
  (* %02X is a minimum width. A single Unicode unit may emit more digits. *)
  let hex = function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false in
  let rec scan i =
    i + 2 < String.length name
    && ((name.[i] = '%' && hex name.[i + 1] && hex name.[i + 2]) || scan (i + 1))
  in
  scan 0

let directory repo =
  let prefix = "logseq_db_" in
  let graph =
    if String.starts_with ~prefix repo then
      String.sub repo (String.length prefix) (String.length repo - String.length prefix)
    else repo
  in
  if graph = "" || graph = "." || graph = ".." || String.contains graph '/'
     || String.contains graph '\\' || String.contains graph '\000' then None
  else
    (* The old directory may contain another graph's files even after its
       database has been removed. Keep it out of reads, backups and cleanup. *)
    let leaf = if encoded_graph_alias graph then "assets-v2" else "assets" in
    Some ("/" ^ graph ^ "/" ^ leaf)

let root repo =
  match directory repo with
  | Some path -> path
  | None -> invalid_arg "Invalid browser graph path"

let file repo name =
  if String.contains name '\\' || String.contains name '\000'
     || List.exists (function "" | "." | ".." -> true | _ -> false)
          (String.split_on_char '/' name)
  then invalid_arg "Invalid browser asset path";
  root repo ^ "/" ^ name
