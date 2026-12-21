type invoke = string -> Js.Json.t array -> (Js.Json.t, string) result

type error =
  | Missing_method
  | Unknown_method of string
  | Invalid_arguments
  | Invocation_error of string

let is_upper c =
  Char.uppercase_ascii c = c && Char.lowercase_ascii c <> c

let is_lower c =
  Char.lowercase_ascii c = c && Char.uppercase_ascii c <> c

let is_separator = function
  | ' ' | '-' | '_' -> true
  | _ -> false

let to_snake_case s =
  let buffer = Buffer.create (String.length s) in
  let previous_written = ref ' ' in
  String.iteri
    (fun i c ->
      if is_separator c then begin
        if Buffer.length buffer > 0 && !previous_written <> '_' then
          Buffer.add_char buffer '_';
        previous_written := '_'
      end
      else if is_upper c then begin
        let previous = if i > 0 then Some s.[i - 1] else None in
        let next = if i + 1 < String.length s then Some s.[i + 1] else None in
        let boundary =
          match previous with
          | Some p ->
              (is_lower p || (p >= '0' && p <= '9'))
              || (is_upper p
                  && (match next with Some n -> is_lower n | None -> false))
          | None -> false
        in
        if boundary && Buffer.length buffer > 0 && !previous_written <> '_' then
          Buffer.add_char buffer '_';
        Buffer.add_char buffer (Char.lowercase_ascii c);
        previous_written := c
      end
      else begin
        Buffer.add_char buffer c;
        previous_written := c
      end)
    s;
  Buffer.contents buffer

let resolve_real_api_method method_name =
  let trimmed = String.trim method_name in
  if trimmed = "" then None
  else if String.length trimmed >= 7 && String.sub trimmed 0 7 = "logseq." then
    let parts = String.split_on_char '.' trimmed in
    let namespace =
      match parts with
      | _ :: namespace :: _ -> String.lowercase_ascii namespace
      | _ -> ""
    in
    let leaf = match List.rev parts with leaf :: _ -> leaf | [] -> "" in
    if namespace = "" || leaf = "" then None
    else Some (to_snake_case (namespace ^ "@" ^ leaf))
  else Some trimmed

let internal_method = function
  | "cli@list_pages" -> Some "list_pages"
  | "cli@get_page_data" -> Some "get_page_data"
  | "cli@list_properties" -> Some "list_properties"
  | "cli@list_tags" -> Some "list_tags"
  | "cli@upsert_nodes" -> Some "upsert_nodes"
  | "cli@insert_block_tree" -> Some "insert_block_tree"
  | "cli@move_blocks" -> Some "move_blocks"
  | "app@search" -> Some "search"
  | "app@get_current_graph" -> Some "get_current_graph"
  | "editor@get_current_page" -> Some "get_current_page"
  | "editor@get_page" -> Some "get_page"
  | "editor@get_block" -> Some "get_block"
  | "editor@get_all_pages" -> Some "get_all_pages"
  | "editor@get_page_blocks_tree" -> Some "get_page_blocks_tree"
  | "db@datascript_query" -> Some "datascript_query"
  | "db@q" -> Some "q"
  | _ -> None

let invoke invoke_fn ~method_ ~args =
  match resolve_real_api_method method_ with
  | None -> Error Missing_method
  | Some wire_method -> (
      match internal_method wire_method with
      | None -> Error (Unknown_method method_)
      | Some internal -> (
          match args with
          | Js.Json.JArray values -> (
              match invoke_fn internal values with
              | Ok value -> Ok value
              | Error message -> Error (Invocation_error message))
          | _ -> Error Invalid_arguments))
