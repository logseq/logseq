let loopback = Chats_endpoint.create

let install registry =
  Installed_plugins.install ();
  Plugin_slots.register_link_handler Browser_pane.open_link;
  Browser_pane.register registry;
  Pane_plugins.register Browser ~icon:"world"
    ~create:(fun () -> Layout_model.Browser "") Browser_pane.view;
  (* Only load native code explicitly supplied by the launching process.
     Graph data and portable plugin packages cannot select a library. *)
  Option.iter (fun path ->
    if Filename.is_relative path then invalid_arg "LOGSEQ_NATIVE_PLUGIN must be absolute";
    Dynlink.loadfile_private path;
    Plugin_native.Entry.install ~attach:Terminal_pane.attach)
    (Sys.getenv_opt "LOGSEQ_NATIVE_PLUGIN");
  Terminal_pane.register registry;
  Pane_plugins.register Terminal ~icon:"terminal"
    ~create:(fun () -> Layout_model.Terminal (Ui_services.env_random_uuid ()))
    (Pane_plugins.terminal_view (fun ~frame id session ->
      if String.contains session ':' && not (Terminal_pane.running session)
      then frame None (Pane_plugins.unavailable ())
      else frame None
      (Lui_elements.column ~grow:1. ~min_height:0 ~min_width:0 ~padding_horizontal:12
        ~padding_vertical:6 [Terminal_pane.view id session])))

let observe_layout context ms (layout : Layout_state.t) =
  (* A hidden tab or a minimized pane still owns its shell. Closing the
     last reference or disabling Terminal releases the PTY. *)
  let terminal_ids = Logseq_el.own context (Signal.map2 (fun (enabled, scope) current ->
    if not enabled then []
    else Core_plugins.terminal_ids (if layout.enabled then current else layout.persisted_layout)
      |> Pane_plugins.live_sessions scope)
    (Logseq_el.own context (Signal.cutoff ( = )
       (Logseq_el.own context (Signal.map (fun model ->
         Core_plugins.enabled Terminal model, Pane_plugins.terminal_scopes model) ms))))
    (Signal.value layout.layout)) in
  let sessions = Signal.subscribe ~emit_initial:true
    (Logseq_el.own context (Signal.cutoff ( = ) terminal_ids)) (fun ids ->
      Pane_plugins.reconcile ids;
      Terminal_pane.reconcile ids) in
  Signal.on_dispose context.ui_scope (fun () -> Signal.dispose_subscription sessions);
  Installed_plugins.observe_layout context ms layout

let shutdown () =
  Installed_plugins.shutdown ();
  Pane_plugins.reconcile [];
  Terminal_pane.shutdown ()

let browser_identifier = Browser_pane.identifier
let retains_browser_leaf = Browser_pane.retains_leaf
