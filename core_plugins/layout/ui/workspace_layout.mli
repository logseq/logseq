open Plugin_api
val render_canvas : Layout_plugin.context -> Layout_plugin.canvas_content -> Lui_elements.t
val render_tab_strip : Layout_plugin.context -> Lui_elements.t
val render_split_controls : Layout_plugin.context -> Lui_elements.t
val header_background : Layout_plugin.context -> string Signal.signal
