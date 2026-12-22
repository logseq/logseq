type node = Element of string * (string * string) list * node list | Text of string

let parse source =
  Markup.string source
  |> Markup.parse_xml ~context:`Document ~encoding:Markup.Encoding.utf_8
       ~report:(fun _ _ -> invalid_arg "Invalid OPML")
  |> Markup.signals
  |> Markup.trees
       ~text:(fun chunks -> Text (String.concat "" chunks))
       ~element:(fun (_, tag) attrs children ->
         Element (tag, List.filter_map (function
           | (("", name), value) -> Some (name, value)
           | _ -> None) attrs, children))
  |> Markup.to_list
