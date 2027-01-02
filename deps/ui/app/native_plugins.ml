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

(* A layout can mount before the previous layout finishes disposing. *)
let stop_completions = ref (fun () -> ())

(* A service request has no pane grant, tools, files or conversation history. *)
let observe_completions context ms =
  !stop_completions ();
  let module C = Chats_client in
  let open Plugin_protocol in
  let complete input =
    match input, !C.models with
    | Json.Object ["prompt", Json.String prompt], _
      when String.trim prompt = "" || String.length prompt > 8192 ->
        Ui_task.resolve (Error Invalid_request)
    | Json.Object ["prompt", Json.String _], [] -> Ui_task.resolve (Error Unsupported)
    | Json.Object ["prompt", Json.String prompt], model :: _ ->
        let repo = Runtime.repo () in
        let stop = ref ignore and timer = ref None and live = ref true in
        let release () =
          if !live then begin
            live := false;
            Option.iter Host.clear_timeout !timer;
            !stop ()
          end in
        Ui_task.create ~cancel:release (fun ~resolve ~reject:_ ->
          let finish result =
            if !live then begin
              release ();
              resolve (if Runtime.repo () = repo then result else Error Cancelled)
            end in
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
    unregister := ignore in
  let enabled = Logseq_el.own context (Signal.cutoff ( = )
    (Logseq_el.own context (Signal.map (fun model ->
      Core_plugins.enabled Chats model, Runtime.repo ()) ms))) in
  let observer = Signal.subscribe ~emit_initial:true enabled (fun (active, _) ->
    clear ();
    if active then unregister := Plugin_local.register_service "chats/llm/1/complete" complete) in
  let stop () =
    Signal.dispose_subscription observer;
    clear () in
  stop_completions := stop;
  Signal.on_dispose context.ui_scope (fun () ->
    if !stop_completions == stop then begin
      stop_completions := ignore;
      stop ()
    end)

let observe_layout context ms (layout : Layout_state.t) =
  observe_completions context ms;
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
