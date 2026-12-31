module Layout : Plugin_api.Layout = Workspace_layout

module Sidebar : Plugin_api.Sidebar = struct
  include Sidebar_state
  include Left_sidebar_view

  let viewport_width st = Signal.value st.viewport_w
  let width st = Signal.value st.left_width
  let home_page st = Signal.value st.home_page
end

let overlay = Flashcards_plugin.overlay
let observe_layout = Chats_pane_host.observe_layout
let shutdown = Chats_pane_host.shutdown

let install () =
  Sidebar.register ();
  Flashcards_plugin.register ();
  Pane_plugins.register Chats ~icon:"messages"
    ~create:(fun () -> Core_plugins.chats) Chats_pane_host.view
