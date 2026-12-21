type invoke = string -> Js.Json.t array -> (Js.Json.t, string) result

type lifecycle = [ `Quit | `Relaunch ]

type error =
  | Missing_method
  | Unknown_method of string
  | Invalid_arguments
  | Unexpected_arguments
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

let internal_method wire_method =
  match String.split_on_char '@' wire_method with
  | [ ("app" | "editor" | "db" | "cli"); leaf ] ->
      (match leaf with
       | "query_element_rect" | "query_element_by_id" -> None
       | _ when List.mem_assoc leaf Sdk_api.api_methods -> Some leaf
       | _ -> None)
  | [ "ui"; ("show_msg" | "close_msg") as leaf ] -> Some leaf
  | _ -> None

let invoke invoke_fn ~method_ ~args =
  match resolve_real_api_method method_ with
  | None -> Error Missing_method
  | Some (("app@quit" | "app@relaunch") as method_name) ->
      (match String.split_on_char '.' (String.trim method_), args with
       | _ :: _ :: _ :: _ :: _, _ -> Error (Unknown_method method_)
       | _, Js.Json.JArray [||] ->
           Ok (`Lifecycle (if method_name = "app@quit" then `Quit else `Relaunch))
       | _, Js.Json.JArray _ -> Error Unexpected_arguments
       | _ -> Error Invalid_arguments)
  | Some wire_method -> (
      match internal_method wire_method with
      | None -> Error (Unknown_method method_)
      | Some internal -> (
          match args with
          | Js.Json.JArray values -> (
              match invoke_fn internal values with
              | Ok value -> Ok (`Json value)
              | Error message -> Error (Invocation_error message))
          | _ -> Error Invalid_arguments))
