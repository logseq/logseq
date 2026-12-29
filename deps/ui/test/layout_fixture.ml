let create ?repo scheduler layout =
  { Layout_state.layout = Signal.state scheduler layout;
    preview = Signal.state scheduler None;
    canvas_width = Signal.state scheduler 0;
    canvas_height = Signal.state scheduler 0;
    gen = Signal.state scheduler 0;
    repo;
    last_synced_route = None;
    enabled = true;
    restore_pending = false;
    persisted_layout = layout }

let persisted (st : Layout_state.t) = st.persisted_layout
let install = Layout_state.st_ref
let flush = Layout_state.flush_persist
