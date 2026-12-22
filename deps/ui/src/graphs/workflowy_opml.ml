open Workflowy_xml

let elements = List.filter_map (function
    | Text value when String.trim value = "" -> None
    | Text _ -> invalid_arg "Unexpected OPML text"
    | Element (tag, attrs, children) -> Some (tag, attrs, children))

let rec outline = function
  | "outline", attrs, children ->
      let text = match List.assoc_opt "text" attrs with
        | Some text -> text
        | None -> invalid_arg "Missing outline text"
      in
      let complete = match List.assoc_opt "_complete" attrs with
        | Some "true" -> true
        | None | Some "false" -> false
        | _ -> invalid_arg "Invalid completion state"
      in
      { Workflowy_import.text; note = List.assoc_opt "_note" attrs; complete;
        children = List.map outline (elements children) }
  | _ -> invalid_arg "Expected an outline"

let parse ~filename source =
  if Str_util.contains source "<!DOCTYPE" then invalid_arg "Unexpected OPML doctype";
  let head, body = match elements (parse source) with
    | ["opml", _, children] ->
        (match elements children with
         | ["head", _, head; "body", _, body] -> head, body
         | ["body", _, body] -> [], body
         | _ -> invalid_arg "Missing OPML body")
    | _ -> invalid_arg "Expected OPML"
  in
  let title = List.find_map (function
      | "title", _, nodes ->
          let value = List.filter_map (function Text s -> Some s | _ -> None) nodes
            |> String.concat "" |> String.trim in
          if value = "" then None else Some value
      | _ -> None) (elements head)
    |> Option.value ~default:(Filename.remove_extension filename) in
  Workflowy_import.convert ~title (List.map outline (elements body))
