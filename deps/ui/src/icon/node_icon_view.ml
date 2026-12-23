open Lui_elements

let el ?key ?(size = 18.) ?(cls = "") (value : Node_icon.t) : t =
  let element = match value.icon_kind with
    | "emoji" ->
        Ui_components.with_props
          [Ui_components.Prop.font_size (Printf.sprintf "%gpx" size);Ui_components.Prop.line_height "1"]
          (row ?key ~width:(int_of_float size) ~height:(int_of_float size)
             ~cross:`center ~main:`center ~style_class:cls [Logseq_emoji.el ~name:value.icon_id ()])
    | "tabler-icon" -> Icons.icon ?key ~size ~cls value.icon_id
    | kind -> invalid_arg ("Unsupported icon type: " ^ kind) in
  match value.icon_color with
  | None -> element
  | Some color -> Ui_components.with_props [Ui_components.Prop.foreground color] element
