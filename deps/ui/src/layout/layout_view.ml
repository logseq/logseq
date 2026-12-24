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

let () = Layout_plugin.install_default default_layout_provider

let register_layout_provider = Layout_plugin.register_provider
let reset_layout_provider = Layout_plugin.reset_provider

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
    Layout_plugin.render_canvas ctx (canvas_content ctx.Layout_plugin.state main_content))

let main_tab_strip ms = slot ms ~off:(box ~display:`none []) Layout_plugin.render_tab_strip
let split_controls ms = slot ms ~off:(box ~display:`none []) Layout_plugin.render_split_controls
let header_background ms = Layout_plugin.header_background (context ms)
