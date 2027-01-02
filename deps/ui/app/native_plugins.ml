let loopback = Chats_endpoint.create

let install registry =
  Installed_plugins.install ();
  Plugin_slots.register_link_handler Browser_pane.open_link;
  Browser_pane.register registry;
  Pane_plugins.register Browser ~icon:"world"
    ~create:(fun () -> Layout_model.Browser "") Browser_pane.view;
  Herdr_pane.install ~attach:Terminal_pane.attach;
  Terminal_pane.register registry;
  Pane_plugins.register Terminal ~icon:"terminal"
    ~create:(fun () -> Layout_model.Terminal (Ui_services.env_random_uuid ()))
    (Pane_plugins.terminal_view (fun ~frame id session ->
      frame None
      (Lui_elements.column ~grow:1. ~min_height:0 ~min_width:0 ~padding_horizontal:12
        ~padding_vertical:6 [Terminal_pane.view id session])))

(* A service request has no pane grant, tools, files or conversation history. *)
let observe_completions context ms =
  let module C = Chats_client in
  let open Plugin_protocol in
  let pending = ref None in
  let complete input =
    match input, !C.models, !pending with
    | Json.Object ["prompt", Json.String prompt], _, _
      when String.trim prompt = "" || String.length prompt > 8192 ->
        Ui_task.resolve (Error Invalid_request)
    | Json.Object ["prompt", Json.String _], [], _ -> Ui_task.resolve (Error Unsupported)
    | Json.Object ["prompt", Json.String _], _, Some _ -> Ui_task.resolve (Error Resource_limit)
    | Json.Object ["prompt", Json.String prompt], model :: _, None ->
        let repo = Runtime.repo () in
        let stop = ref ignore and timer = ref None and live = ref true in
        let release () =
          if !live then begin
            live := false;
            pending := None;
            Option.iter Host.clear_timeout !timer;
            !stop ()
          end in
        Ui_task.create ~cancel:release (fun ~resolve ~reject:_ ->
          let finish result =
            if !live then begin
              release ();
              resolve (if Runtime.repo () = repo then result else Error Cancelled)
            end in
          pending := Some (fun () -> finish (Error Cancelled));
          timer := Some (Host.set_timeout (fun () -> finish (Error Runtime_failure)) 8000);
          let message = Chats_graph.{role = User; text = prompt} in
          stop := C.ask ~grant:None ~model ~files:[] [message] (function
            | Complete (text, _) when String.length text <= 24576 ->
                finish (Ok (Json.Object ["text", Json.String text]))
            | Complete _ | Error "busy" -> finish (Error Resource_limit)
            | Error _ | Reset | Signed_out -> finish (Error Runtime_failure)
            | Delta _ | Connected _ -> ()))
    | _ -> Ui_task.resolve (Error Invalid_request) in
  let unregister = ref ignore in
  let clear () =
    !unregister ();
    unregister := ignore;
    Option.iter (fun cancel -> cancel ()) !pending in
  let enabled = Logseq_el.own context (Signal.cutoff ( = )
    (Logseq_el.own context (Signal.map (fun model ->
      Core_plugins.enabled Chats model, Runtime.repo ()) ms))) in
  let observer = Signal.subscribe ~emit_initial:true enabled (fun (active, _) ->
    clear ();
    if active then unregister := Plugin_local.register_service "chats/llm/1/complete" complete) in
  Signal.on_dispose context.ui_scope (fun () -> Signal.dispose_subscription observer; clear ())

let observe_layout context ms (layout : Layout_state.t) =
  observe_completions context ms;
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
