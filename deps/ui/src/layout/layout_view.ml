open Lui_elements
module L = Layout_model
type context = Layout_plugin.context
type canvas_content = Layout_plugin.canvas_content
type provider = Layout_plugin.provider

let default_layout_provider = Workspace_layout.provider
let reading_column = Pane_content.reading_column
let block_label = Pane_content.block_label
let truncate_title = Pane_content.truncate_title
let display_title = Pane_content.display_title

let context ms : Layout_plugin.context = {
  model = ms;
  state = Layout_state.ensure ms;
}

let canvas_content st main_content : Layout_plugin.canvas_content = {
  route_content = main_content;
  pane_content = Pane_content.hosted_pane_content st ~main_content;
}

let slot ms ~off active =
  let enabled = Core_plugins.enabled Layout in
  reactive ~equal:(fun a b -> enabled a = enabled b)
    (fun model -> if enabled model then active (context ms) else off) ms

let render ms ~main_content : t =
  slot ms ~off:main_content (fun ctx ->
    Pane_items.init ctx.Layout_plugin.state;
    default_layout_provider.render_canvas ctx (canvas_content ctx.Layout_plugin.state main_content))

let main_tab_strip ms = slot ms ~off:(box ~display:`none []) default_layout_provider.render_tab_strip
let split_controls ms = slot ms ~off:(box ~display:`none []) default_layout_provider.render_split_controls
let header_background ms = default_layout_provider.header_background (context ms)
