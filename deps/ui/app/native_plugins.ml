open Lui_elements

let loopback = Chats_endpoint.create

let herdr_terminal ~frame leaf id =
  let available (m:Model.t) = Core_plugins.enabled Herdr m && Herdr_pane.bound m.repo id in
  reactive ~equal:(fun a b -> available a = available b) (fun model ->
    if not (available model) then frame None (Lui_elements.text ~value:(I18n.t "herdr/reopen") [])
    else begin
      Terminal_pane.attach id (Herdr_pane.command id);
      frame None (Lui_elements.column ~grow:1. ~min_height:0 ~min_width:0 ~padding:6
        [Terminal_pane.view leaf id])
    end) (Runtime.model_signal ())

let install registry =
  Installed_plugins.install ();
  Plugin_slots.register_link_handler Browser_pane.open_link;
  Browser_pane.register registry;
  Pane_plugins.register Browser ~icon:"world"
    ~create:(fun () -> Layout_model.Browser "") Browser_pane.view;
  Pane_plugins.register Herdr ~icon:"terminal"
    ~create:(fun () -> Core_plugins.herdr) (Herdr_pane.view ~attach:Terminal_pane.attach);
  Terminal_pane.register registry;
  Pane_plugins.register Terminal ~icon:"terminal"
    ~create:(fun () -> Layout_model.Terminal (Ui_services.env_random_uuid ()))
    (fun ~frame id session ->
      if Herdr_pane.owns session then herdr_terminal ~frame id session
      else frame None
      (Lui_elements.column ~grow:1. ~min_height:0 ~min_width:0 ~padding_horizontal:12
        ~padding_vertical:6 [Terminal_pane.view id session]))

let observe_layout context ms (layout : Layout_state.t) =
  (* A hidden tab or a minimized pane still owns its shell. Closing the
     last reference or disabling Terminal releases the PTY. *)
  let terminal_ids = Logseq_el.own context (Signal.map2 (fun (enabled, herdr, repo) current ->
    if not enabled then []
    else Core_plugins.terminal_ids (if layout.enabled then current else layout.persisted_layout)
      |> List.filter (fun id -> not (Herdr_pane.owns id) ||
          (herdr && Herdr_pane.bound repo id)))
    (Logseq_el.own context (Signal.cutoff ( = )
       (Logseq_el.own context (Signal.map (fun model ->
         Core_plugins.enabled Terminal model, Core_plugins.enabled Herdr model, model.Model.repo) ms))))
    (Signal.value layout.layout)) in
  let sessions = Signal.subscribe ~emit_initial:true
    (Logseq_el.own context (Signal.cutoff ( = ) terminal_ids)) (fun ids ->
      Herdr_pane.reconcile ids;
      Terminal_pane.reconcile ids) in
  Signal.on_dispose context.ui_scope (fun () -> Signal.dispose_subscription sessions);
  Installed_plugins.observe_layout context ms layout

let shutdown () =
  Installed_plugins.shutdown ();
  Herdr_pane.shutdown ();
  Terminal_pane.shutdown ()

let browser_identifier = Browser_pane.identifier
let retains_browser_leaf = Browser_pane.retains_leaf
