type node = Element of string * (string * string) list * node list | Text of string

module D = Web_dom
type parser
external parser : unit -> parser = "DOMParser" [@@mel.new]
external xml : parser -> string -> string -> D.el = "parseFromString" [@@mel.send]

let parse source =
  let document = xml (parser ()) source "application/xml" in
  if Option.is_some (D.el_query document "parsererror") then invalid_arg "Invalid OPML";
  let rec read el =
    let nodes = D.el_child_nodes el in
    let rec loop n acc =
      if n < 0 then acc else
      let child = Option.get (D.nl_item nodes n) in
      let acc = match D.el_node_type child with
        | 1 ->
            let attrs = List.filter_map (fun key ->
                Option.map (fun value -> key, value) (D.el_get_attr child key))
                ["text"; "_note"; "_complete"] in
            Element (D.el_node_name child, attrs, read child) :: acc
        | 3 | 4 -> Text (D.el_text_content child) :: acc
        | _ -> acc
      in
      loop (n - 1) acc
    in
    loop (D.nl_length nodes - 1) []
  in
  read document
