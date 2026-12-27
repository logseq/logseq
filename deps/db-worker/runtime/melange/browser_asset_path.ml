let graph_name repo =
  let prefix = "logseq_db_" in
  let n = String.length prefix in
  if String.starts_with ~prefix repo then String.sub repo n (String.length repo - n)
  else repo

let dir graph = "/" ^ graph ^ "/assets"

(* LightningFS uses literal names. Older workers escaped UTF-16 units;
   the original browser URL implementation escaped UTF-8 bytes. *)
let escaped s =
  let buf = Buffer.create (String.length s) in
  String.iter (fun c ->
    let code = Char.code c in
    if code <= 0x20 || code >= 0x7f ||
       (match c with '"' | '#' | '<' | '>' | '?' | '`' | '{' | '}' -> true | _ -> false)
    then Printf.bprintf buf "%%%02X" code
    else Buffer.add_char buf c) s;
  Buffer.contents buf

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

let candidates graph =
  let utf8 =
    match Moji.Utf16.of_js_string graph with
    | Ok text -> Moji.Utf8.encode text |> Bytes.unsafe_to_string
    | Error _ -> invalid_arg "Invalid graph name"
  in
  List.sort_uniq String.compare [graph; escaped (String.trim graph); escaped utf8]

let ( let* ) p f = Js.Promise.then_ f p

let paths ~graphs ~exists repo name =
  let graph = graph_name repo in
  if Result.is_error (Moji.Utf16.of_js_string name)
     || graph = "" || graph = "." || graph = ".." || String.contains graph '/'
     || String.contains graph '\\' || String.contains graph '\000'
     || String.contains name '\\' || String.contains name '\000'
     || (name <> "" && List.exists (function "" | "." | ".." -> true | _ -> false)
           (String.split_on_char '/' name))
  then Js.Promise.reject (Invalid_argument "Invalid asset path")
  else
    let path g = if name = "" then dir g else dir g ^ "/" ^ name in
    let rec find found = function
      | [] -> Js.Promise.resolve found
      | g :: rest ->
          let* present = exists (path g) in
          find (if present then g :: found else found) rest
    in
    let* existing =
      match candidates graph with
      | [_] -> Js.Promise.resolve []
      | names -> find [] names
    in
    let selected = if existing = [] then [graph] else existing in
    let paths = List.map path selected in
    if selected = [graph] && not (encoded_graph_alias graph) then Js.Promise.resolve paths
    else
      let* owners = graphs () in
      let overlaps other =
        other <> graph && List.exists (fun g -> List.mem g selected) (candidates other)
      in
      if not (List.mem graph owners) || List.exists overlaps owners
      then Js.Promise.reject (Failure "Ambiguous graph asset path")
      else Js.Promise.resolve paths

let unique paths =
  let* paths = paths in
  match paths with
  | [file] -> Js.Promise.resolve file
  | _ -> Js.Promise.reject (Failure "Conflicting asset paths")
