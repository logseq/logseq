let loopback = Chats_endpoint.create

let install registry =
  Installed_plugins.install ();
  Plugin_slots.register_link_handler Browser_pane.open_link;
  Browser_pane.register registry;
  Pane_plugins.register Browser ~icon:"world"
    ~create:(fun () -> Layout_model.Browser "") Browser_pane.view;
  Terminal_pane.register registry;
  let attached = Hashtbl.create 16 in
  Plugin_local.terminal_provider := (fun owner argv ->
    match !Layout_state.st_ref with
    | Some st when st.enabled && Core_plugins.enabled Terminal (Runtime.model ()) ->
        Hashtbl.filter_map_inplace (fun _ id ->
          if Terminal_pane.running id then Some id else None) attached;
        let binding = owner, st.repo, argv in
        let id = match Hashtbl.find_opt attached binding with
          | Some id -> id
          | None ->
              let id = "plugin:" ^ Ui_services.env_random_uuid () in
              Hashtbl.add attached binding id;
              id in
        Terminal_pane.attach id argv;
        Layout_state.open_tool st (Layout_model.Terminal id);
        if Terminal_pane.running id then Ok () else Error Plugin_protocol.Runtime_failure
    | _ -> Error Plugin_protocol.Unsupported);
  Pane_plugins.register Terminal ~icon:"terminal"
    ~create:(fun () -> Layout_model.Terminal (Ui_services.env_random_uuid ()))
    (fun ~frame id session ->
      (* Restoring layout must never replay a command or substitute a login shell. *)
      if String.contains session ':' && not (Terminal_pane.running session)
      then frame None (Pane_plugins.unavailable ())
      else frame None
      (Lui_elements.column ~grow:1. ~min_height:0 ~min_width:0 ~padding_horizontal:12
        ~padding_vertical:6 [Terminal_pane.view id session]))

let observe_layout context ms (layout : Layout_state.t) =
  (* A hidden tab or a minimized pane still owns its shell. Closing the
     last reference or disabling Terminal releases the PTY. *)
  let terminal_ids = Logseq_el.own context (Signal.map2 (fun enabled current ->
    if not enabled then []
    else Core_plugins.terminal_ids (if layout.enabled then current else layout.persisted_layout))
    (Logseq_el.own context (Signal.cutoff Bool.equal
       (Logseq_el.own context (Signal.map (Core_plugins.enabled Terminal) ms))))
    (Signal.value layout.layout)) in
  let sessions = Signal.subscribe ~emit_initial:true
    (Logseq_el.own context (Signal.cutoff ( = ) terminal_ids)) Terminal_pane.reconcile in
  Signal.on_dispose context.ui_scope (fun () -> Signal.dispose_subscription sessions);
  Installed_plugins.observe_layout context ms layout

let shutdown () =
  Installed_plugins.shutdown ();
  Terminal_pane.shutdown ()

let browser_identifier = Browser_pane.identifier
let retains_browser_leaf = Browser_pane.retains_leaf
