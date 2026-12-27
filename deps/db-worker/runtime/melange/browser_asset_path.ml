(* A literal graph name such as A%20B can also be the worker directory
   for A B. Ownership is ambiguous even when their database locks differ. *)
let encoded_graph_alias name =
  (* The old worker used uppercase %02X with a minimum width of two.
     A third digit can represent a single non-ASCII code unit. *)
  let escaped code =
    code <= 0x20 || code >= 0x7f || List.mem code [34; 35; 60; 62; 63; 96; 123; 125] in
  let hex = function
    | '0' .. '9' as c -> Char.code c - Char.code '0'
    | 'A' .. 'F' as c -> Char.code c - Char.code 'A' + 10
    | _ -> -1 in
  let n = String.length name in
  let rec scan i =
    if i + 2 >= n then false
    else if name.[i] <> '%' then scan (i + 1)
    else
      let a = hex name.[i + 1] and b = hex name.[i + 2] in
      (a >= 0 && b >= 0 &&
       (escaped (16 * a + b) || (a > 0 && i + 3 < n && hex name.[i + 3] >= 0)))
      || scan (i + 1)
  in
  not (String.exists (fun c -> escaped (Char.code c)) name) && scan 0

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
