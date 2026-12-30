(* The application owns the model and scheduler. Expose only the operations
   used by built-ins, keeping boot, worker ownership and reload hooks private. *)
include Platform_types
module Runtime : sig
  val current_repo : unit -> string option
  val flush : unit -> unit
  val invoke1 : string -> Wire.t -> Wire.t Js.Promise.t
  val invoke2 : string -> Wire.t -> Wire.t -> Wire.t Js.Promise.t
  val invoke3 : string -> Wire.t -> Wire.t -> Wire.t -> Wire.t Js.Promise.t
  val model : unit -> Model.t
  val model_signal : unit -> Model.t Signal.signal
  val nav_hash : string -> string
  val on_sync :
    ?watch:Subs_state.watch -> (Wire.t list -> unit) -> Subs_state.sync_sub
  val publish_together : (unit -> 'a) -> 'a
  val repo : unit -> string
  val toggle_sidebar : unit -> unit
  val signal_get : 'a Signal.state -> 'a
  val signal_set : 'a Signal.state -> 'a -> unit
  val take_nav_mark : unit -> bool
end = struct
  include Runtime
  let toggle_sidebar () = Runtime.send Action.Toggle_left_sidebar
  let current_repo () = !Runtime.current_repo
end

module Model = struct
  include Document_types
  let navigation_title = Model.navigation_title
  let page_node_icon = Model.page_node_icon
  let sidebar_enabled = Model.sidebar_enabled
  let sidebar_visible = Model.sidebar_visible
  let flashcards_enabled = Model.flashcards_enabled
  let initial = Model.initial
end

module Layout_model = struct
  include Layout_types
  let column_count = Layout_model.column_count
  let column_index = Layout_model.column_index
  let fractions = Layout_model.fractions
  let is_stacked = Layout_model.is_stacked
  let replace_payload = Layout_model.replace_payload
  let active = Layout_model.active
  let all_leaves = Layout_model.all_leaves
  let find_leaf = Layout_model.find_leaf
  let find_leaf_in = Layout_model.find_leaf_in
  let leaf_count = Layout_model.leaf_count
  let row_split = Layout_model.row_split
  let rows = Layout_model.rows
  let stable_pane_ids = Layout_model.stable_pane_ids
  let switch_workspace = Layout_model.switch_workspace
  let tiled = Layout_model.tiled
  let workspace_leaves = Layout_model.workspace_leaves
end

module Layout_state = struct
  type preview = Layout_state.preview = { carried : Layout_model.id option; index : int; }
  type t = Layout_state.t

  let layout (st : t) = Signal.value st.layout
  let snapshot (st : t) = Runtime.signal_get st.layout
  let preview (st : t) = Signal.value st.preview
  let generation (st : t) = Signal.value st.gen
  let canvas_width (st : t) = Signal.value st.canvas_width
  let canvas_height (st : t) = Signal.value st.canvas_height
  let width (st : t) = Runtime.signal_get st.canvas_width
  let measure (st : t) ~width ~height =
    let update state size =
      if size > 0 && size <> Signal.get_state state then Signal.set state size in
    update st.canvas_width width;
    update st.canvas_height height
  let repo (st : t) = st.repo
  let enabled (st : t) = st.enabled
  let replace_payload (st : t) id payload =
    Runtime.signal_set st.layout (Layout_model.replace_payload (snapshot st) id payload);
    Layout_state.flush_persist st

  let current () = !Layout_state.st_ref
  let can_minimize = Layout_state.can_minimize
  let can_split = Layout_state.can_split
  let can_split_down = Layout_state.can_split_down
  let close_leaf = Layout_state.close_leaf
  let close_workspace = Layout_state.close_workspace
  let columns = Layout_state.columns
  let commit = Layout_state.commit
  let equalize = Layout_state.equalize
  let extract_leaf = Layout_state.extract_leaf
  let focus = Layout_state.focus
  let get = Layout_state.get
  let go_back = Layout_state.go_back
  let go_fwd = Layout_state.go_fwd
  let incoming = Layout_state.incoming
  let is_split = Layout_state.is_split
  let join_workspace = Layout_state.join_workspace
  let joinable = Layout_state.joinable
  let main_leaf_id = Layout_state.main_leaf_id
  let minimize_leaf = Layout_state.minimize_leaf
  let new_workspace = Layout_state.new_workspace
  let open_beside = Layout_state.open_beside
  let open_split = Layout_state.open_split
  let persist_when_hidden = Layout_state.persist_when_hidden
  let pick_split = Layout_state.pick_split
  let prepare layout ready = !Layout_state.prepare layout ready
  let reorder_workspace = Layout_state.reorder_workspace
  let restore_leaf = Layout_state.restore_leaf
  let reveal_pane = Layout_state.reveal_pane
  let separate_workspace = Layout_state.separate_workspace
  let set_ratio = Layout_state.set_ratio
  let set_widths = Layout_state.set_widths
  let shift_leaf = Layout_state.shift_leaf
  let single_pane = Layout_state.single_pane
  let split_down = Layout_state.split_down
  let switch_workspace = Layout_state.switch_workspace
  let workspace_height = Layout_state.workspace_height
end

module Layout_plugin = struct
  type context = Layout_plugin.context = {
    model : Model.t Signal.signal;
    state : Layout_state.t;
  }

  (* A tool can supply controls in place of the default title and navigation.
     The layout owns the surrounding drag, minimize and close controls. *)
  type frame = Layout_plugin.frame
  type canvas_content = Layout_plugin.canvas_content = {
    route_content : Lui_elements.t;
    pane_content : frame:frame -> Layout_model.id -> Lui_elements.t;
  }
end

module Slots = struct
  type favorites = Plugin_slots.favorites = {
    pages : Model.page list Signal.signal;
    toggle : string -> unit;
    toggle_current : unit -> unit;
  }
  type sidebar = Plugin_slots.sidebar = {
    favorites : unit -> favorites option;
    viewport_width : Model.t Signal.signal -> float Signal.signal;
  }
  type navigation = Plugin_slots.navigation = {
    key : string;
    label : string;
    icon : string;
    shortcut : string;
    enabled : Model.t -> bool;
    activate : unit -> unit;
    badge : unit -> int Signal.signal;
    mount : Lui_ui.ui_context -> unit;
  }
  let register_sidebar = Plugin_slots.register_sidebar
  let register_navigation = Plugin_slots.register_navigation
  let navigation = Plugin_slots.navigation
  let navigation_keys = Plugin_slots.navigation_keys
  let navigation_item = Plugin_slots.navigation_item
end

module Panes = struct
  let register = Pane_plugins.register
  let unavailable = Pane_plugins.unavailable
  let available = Pane_plugins.available
  let view = Pane_plugins.view
end

module Catalog = struct
  let enabled = Core_plugins.enabled
  let cards = Core_plugins.cards
  let chats = Core_plugins.chats
  let picker = Core_plugins.picker
  let is_handbook = Core_plugins.is_handbook
  let owns_pane = Core_plugins.owns_pane
end

module Toolbar = struct
  type ui_item = Plugin_host.ui_item = { it_pid : string; it_type : string; it_opts : Js.Json.t; }
  type portable_chrome_item = Plugin_host.portable_chrome_item = {
    chrome_plugin_id : string;
    chrome_descriptor : Plugin_protocol.chrome_descriptor;
  }
  let dirty_value = Plugin_host.dirty_value
  let has_installed_plugins = Plugin_host.has_installed_plugins
  let inject_toolbar_ui = Plugin_host.inject_toolbar_ui
  let invoke_chrome_toolbar_click = Plugin_host.invoke_chrome_toolbar_click
  let jstr = Plugin_host.jstr
  let pinned = Plugin_host.pinned
  let set_toolbar_limit = Plugin_host.set_toolbar_limit
  let slot_id = Plugin_host.slot_id
  let toggle_pinned = Plugin_host.toggle_pinned
  let toolbar_groups = Plugin_host.toolbar_groups
  let toolbar_items = Plugin_host.toolbar_items
end

module Graphs_ops = struct
  type transfer = Graphs_ops.transfer = Downloading of string | Uploading of string
  type remote_graph = Graphs_ops.remote_graph = {
    name : string;
    uuid : string;
    e2ee : bool;
    role : string;
    ready : bool;
    schema_version : string option;
    created_at : float option;
  }
  let ask_delete = Graphs_ops.ask_delete
  let download_remote = Graphs_ops.download_remote
  let list_remote_graphs = Graphs_ops.list_remote_graphs
  let navigate_journal = Graphs_ops.navigate_journal
  let refresh = Graphs_ops.refresh
  let remote_graphs_signal = Graphs_ops.remote_graphs_signal
  let remote_loading = Graphs_ops.remote_loading
  let remote_loading_signal = Graphs_ops.remote_loading_signal
  let removable = Graphs_ops.removable
  let short_name = Graphs_ops.short_name
  let transfer_signal = Graphs_ops.transfer_signal
end

module Keymap_data = struct
  type chord = Keymap_data.chord = {
    mutable sequence : string list;
    mutable time : float;
    mutable version : int;
  }
  type key_match = Keymap_data.key_match = No_match | Prefix | Command of string
  let chord = Keymap_data.chord
  let match_event = Keymap_data.match_event
  let on_shortcuts_changed = Keymap_data.on_shortcuts_changed
  let reset_chord = Keymap_data.reset_chord
  let revision = Keymap_data.revision
  let tooltip_attrs = Keymap_data.tooltip_attrs
end

module Shortcut_key = struct
  let context_menu = Shortcut_key.context_menu
end

module Views_popup = struct
  type menu_item = Views_popup.menu_item =
      MItem of string * (unit -> unit)
    | MCheck of string * bool * (bool -> unit)
    | MLiveCheck : string * 'a Signal.signal * ('a -> bool) *
        (unit -> unit) -> menu_item
    | MCheckGroup of string * string * bool * (bool -> unit)
    | MSub of string * menu_item list
    | MCustom of string * Lui_elements.t * (unit -> bool)
    | MSep
  let show_menu = Views_popup.show_menu
end

module Settings_state = struct
  type t = Settings_state.t
  let signal = Settings_state.signal
end

module Drag_drop = struct
  type placement = Drag_drop.placement = Before | After
  module Pointer = Drag_drop.Pointer
  let hit_row = Drag_drop.hit_row
  let marker = Drag_drop.marker
  let reorder = Drag_drop.reorder
end

module Tab_reorder = struct
  type preview = Tab_reorder.preview = {
    from_index : int;
    to_index : int;
    offset : float;  (** axis offset of the grabbed tab *)
    shift : float;  (** distance the crossed tabs move to make room *)
  }
  let motion = Tab_reorder.motion
  let preview = Tab_reorder.preview
end

module Ui_effect = struct
  type request = Ui_effect.request
  let alive = Ui_effect.alive
  let is_current = Ui_effect.is_current
  let issue = Ui_effect.issue
  let request = Ui_effect.request
  let task = Ui_effect.task
  let timeout = Ui_effect.timeout
  let transition_progress = Ui_effect.transition_progress
end

module Ui_theme = Ui_theme

module Ui_navigation = Ui_navigation

module Ui_parts = Ui_parts

module Ui_components = Ui_components

module Ui_text = Ui_text

module Ui_unicode = Ui_unicode

module Icons = Icons

module Promise_ext = Promise_ext

module Navigation = Page_navigation

module Workspace = struct
  let member = Workspace_sdk.member
  let string = Workspace_sdk.string
  let list = Workspace_sdk.list
  let boolean = Workspace_sdk.boolean

  module Layout = Workspace_sdk.Layout
  module Tab = Workspace_sdk.Tab
  module Sidebar = Workspace_sdk.Sidebar
  module Answer_footer = Workspace_sdk.Answer_footer
  module Pane = Workspace_sdk.Pane
end

module Block_parse = struct
  let uuid_shaped = Block_parse.uuid_shaped
end

module Block_selection = struct
  let shift_page_title_uuid = Block_selection.shift_page_title_uuid
end

module Daemon_client = struct
  let open_graph_folder = Daemon_client.open_graph_folder
end

module Dates = struct
  let today = Dates.today
end

module Decode = struct
  let block_of_wire = Decode.block_of_wire
  let blocks_of_wire = Decode.blocks_of_wire
  let nest_get_blocks = Decode.nest_get_blocks
  let page_of_summary = Decode.page_of_summary
end

module Dialogs_state = struct
  let ask = Dialogs_state.ask
  let open_ = Dialogs_state.open_
end

module Edit_model = struct
  let has_selection = Edit_model.has_selection
  let selection_range = Edit_model.selection_range
end

module Editor_actions = struct
  let selected_uuids = Editor_actions.selected_uuids
end

module Editor_state = struct
  let editing = Editor_state.editing
  let find = Editor_state.find
end

module Edn = struct
  let parse = Edn.parse
  let to_string = Edn.to_string
end

module Fuzzy = struct
  let fuzzy_search = Fuzzy.fuzzy_search
end

module Graph = struct
  let create_today_journal = Graph.create_today_journal
  let full_graph_name = Graph.full_graph_name
end

module Graphs_meta = struct
  let last_seen = Graphs_meta.last_seen
end

module Graphs_view = struct
  let open_in_another_tab = Graphs_view.open_in_another_tab
  let short_name = Graphs_view.short_name
end

module Handbook = struct
  let topic_title = Handbook.topic_title
end

module I18n = struct
  let t = I18n.t
  let t1 = I18n.t1
  let tf = I18n.tf
end

module Icon_picker = struct
  let page_icon_el = Icon_picker.page_icon_el
end

module Keymap_record = struct
  let keycaps = Keymap_record.keycaps
end

module Logseq_el = struct
  let nothing = Logseq_el.nothing
  let own = Logseq_el.own
end

module Menu_item = struct
  let dropdown_el = Menu_item.dropdown_el
  let el = Menu_item.el
  let graphs_cls = Menu_item.graphs_cls
end

module Outliner_ops = struct
  let apply = Outliner_ops.apply
  let insert_blocks = Outliner_ops.insert_blocks
  let op_opts = Outliner_ops.op_opts
  let prefetch_title_refs = Outliner_ops.prefetch_title_refs
end

module Page = struct
  let breadcrumb_row = Page.breadcrumb_row
  let page_hash = Page.page_hash
end

module Page_ops = struct
  let after_title_edit = Page_ops.after_title_edit
  let cancel_title_navigation = Page_ops.cancel_title_navigation
  let open_ref_in_new_window = Page_ops.open_ref_in_new_window
end

module Pane_content = struct
  let block_label = Pane_content.block_label
  let payload_title = Pane_content.payload_title
  let truncate_title = Pane_content.truncate_title
end

module Pane_drag = struct
  let active () = Option.is_some !Pane_drag.active
  let cancel = Pane_drag.cancel
  let finish = Pane_drag.finish
  let listen_for_escape = Pane_drag.listen_for_escape
  let move = Pane_drag.move
  let start = Pane_drag.start
end

module Pane_driver = struct
  let canvas_id = Pane_driver.canvas_id
  let current = Pane_driver.current
  let pane_attr = Pane_driver.pane_attr
  let thumb_id = Pane_driver.thumb_id
end

module Pane_items = struct
  let find_item = Pane_items.find_item
end

module Pdf_assets = struct
  let open_block_ref_in_new_window = Pdf_assets.open_block_ref_in_new_window
end

module Platform = struct
  let desktop = Platform.desktop
  let encode_utf8_bytes = Platform.encode_utf8_bytes
  let is_mac = Platform.is_mac
  let local_storage_get = Platform.local_storage_get
  let local_storage_set = Platform.local_storage_set
  let local_storage_remove = Platform.local_storage_remove
  let open_url = Platform.open_url
end

module Plugin_popup_view = struct
  let sidebar = Plugin_popup_view.sidebar
  let widgets = Plugin_popup_view.widgets
end

module Popups_state = struct
  let anchor_above = Popups_state.anchor_above
end

module Render_inline = struct
  let reveal_clozes show = Render_inline.cloze_reveal_all := show
  let register_page_gesture handler = Render_inline.page_ref_gesture_press := handler
  let repo_cache = Render_inline.repo_cache
end

module Router = struct
  let go_to_journals_target = Router.go_to_journals_target
  let open_sidebar_page = Router.open_sidebar_page
  let reload = Router.reload
end

module Rtc_flows = struct
  let logged_in = Rtc_flows.logged_in
end

module Sdk_util = struct
  let apply_ops_for_repo = Sdk_util.apply_ops_for_repo
  let block_uuid_of = Sdk_util.block_uuid_of
  let create_page_for_repo = Sdk_util.create_page_for_repo
end

module Selection_bar = struct
  let view = Selection_bar.view
end

module Split_picker = struct
  let documents = Split_picker.documents
  let result_label = Split_picker.result_label
end

module Str_util = struct
  let contains = Str_util.contains
  let starts_at = Str_util.starts_at
  let starts_with_ci = Str_util.starts_with_ci
end

module Subs_state = struct
  let watch_key_uuid = Subs_state.watch_key_uuid
end

module Title_refs = struct
  let breadcrumb_display = Title_refs.breadcrumb_display
  let replace_all = Title_refs.replace_all
  let source_ranges = Title_refs.source_ranges
end

module Toast = struct
  let error = Toast.error
  let warning_when_ready = Toast.warning_when_ready
end

module Tree = struct
  let block_row = Tree.block_row
end

module type Layout = sig
  val render_canvas : Layout_plugin.context -> Layout_plugin.canvas_content -> Lui_elements.t
  val render_tab_strip : Layout_plugin.context -> Lui_elements.t
  val render_split_controls : Layout_plugin.context -> Lui_elements.t
  val header_background : Layout_plugin.context -> string Signal.signal
end

module type Sidebar = sig
  type t
  val register : unit -> unit
  val ensure : Model.t Signal.signal -> t
  val viewport_width : t -> float Signal.signal
  val width : t -> float Signal.signal
  val home_page : t -> Model.page option Signal.signal
  val home_route_active : Model.t -> Model.page option -> bool
  val left_docked : bool -> float -> bool
  val left_width_min : int
  val left_width_max : int
  val left_inner_width : float -> float -> int
  val small_overlay_width : float -> float
  val on_left_split_resize : t -> float -> unit
  val plugins_toolbar : Model.t Signal.signal -> Lui_elements.t
  val graphs_selector : ?inline_indicator:bool -> t -> Model.t Signal.signal -> Lui_elements.t
  val when_enabled : Model.t Signal.signal -> (unit -> Lui_elements.t) -> Lui_elements.t
  val panel : Model.t Signal.signal -> t -> graph:(unit -> Lui_elements.t) -> Lui_elements.t
  val menus : Model.t Signal.signal -> Lui_elements.t
end
