open Plugin_api
open Lui_elements
module C = Herdr_client
module L = Layout_model
module S = Layout_state

let tr = I18n.t
let get = Runtime.signal_get
let set = Runtime.signal_set
let hint value =
  text ~foreground:Ui_theme.Semantic.text_secondary ~font_size:"0.8125rem"
    ~white_space:`normal ~value []

let button ?(variant=`ghost) key label on_press =
  Ui_components.button ~key ~accessibility_identifier:("herdr-" ^ key)
    ~text:label ~variant ~size:`sm ~on_press []

let open_pane payload = S.open_tool (S.get ()) payload

(* Layout data is untrusted. Only an explicit selection from a live core
   snapshot can authorize a PTY command; persisted IDs carry no argv. *)
let prefix = "herdr:"
let owns = String.starts_with ~prefix
let bindings = Hashtbl.create 8
let bound repo id = match Hashtbl.find_opt bindings id with
  | Some (graph, _, _, _) -> repo = Some graph
  | None -> false

let command id =
  let _, _, address, _ = Hashtbl.find bindings id in
  [|C.executable (); "attach"; "--"; address|]

let namespace = "logseq.herdr"
let scope (model:Model.t) =
  if Catalog.enabled (Native namespace) model then model.repo else None

let live_sessions repo = List.filter (fun id -> not (owns id) || bound repo id)

let terminal_view ~attach ~view ~frame leaf id =
  if not (owns id) then view ~frame leaf id else
  let available model = bound (scope model) id in
  reactive ~equal:(fun a b -> available a = available b) (fun model ->
    if not (available model) then frame None (text ~value:(tr "herdr/reopen") [])
    else begin
      attach id (command id);
      view ~frame leaf id
    end) (Runtime.model_signal ())

let reconcile ids =
  Hashtbl.filter_map_inplace (fun key binding ->
    if List.mem key ids then Some binding else None) bindings

let open_terminal ~attach machines (t:C.terminal) =
  let host = Option.bind (C.machine t.address) (fun host ->
    List.find_map (fun (m:C.machine) -> if m.name = host then Some m.id else None) machines) in
  let binding = Runtime.repo (), host, t.address, t.created in
  let session = Hashtbl.to_seq bindings |> Seq.find_map (fun (id, value) ->
    if value = binding then Some id else None) in
  let id = match session with
    | Some id ->
        attach id (command id);
        id
    | None ->
        let id = prefix ^ Ui_services.env_random_uuid () in
        Hashtbl.add bindings id binding;
        id in
  let disconnected = function
    | L.Terminal old -> owns old && not (Hashtbl.mem bindings old)
    | _ -> false in
  S.open_tool ~reuse:disconnected (S.get ()) (L.Terminal id)

let machines_pane = L.Plugin (namespace, Some "machines")

type panel = Browse | Launch of C.machine option | Add | Confirm of string * (unit -> unit)

let status = function
  | "idle" -> tr "herdr/idle"
  | "working" -> tr "herdr/working"
  | "blocked" -> tr "herdr/blocked"
  | "done" -> tr "herdr/done"
  | "error" -> tr "herdr/error"
  | "connected" -> tr "herdr/connected"
  | "connecting" -> tr "herdr/connecting"
  | "needs_login" -> tr "herdr/login"
  | "unreachable" -> tr "herdr/offline"
  | _ -> tr "herdr/unknown"

let failure = function
  | C.Missing -> tr "herdr/missing"
  | C.Disconnected -> tr "herdr/disconnected"
  | C.Rejection message -> message

let pane ~attach ctx ~frame data =
  let state x = Signal.state ctx.Lui_ui.ui_scheduler x in
  let snapshot = state None and connection = state "" in
  let problem = state "" and busy = state false in
  let panel = state Browse and folded = state [] and waiting = state false in
  let dirty = Atomic.make true and timer = ref None and alive = ref true in
  let watcher = ref None and refresh = ref None and action = ref None in
  let now = Unix.gettimeofday in
  let retry = ref 0. in
  let invalidate () = Atomic.set dirty true in
  let submit method_ params success =
    if not (get busy) then begin
      set busy true;
      set problem "";
      action := Some (C.request method_ params, now (), success)
    end in
  let finish _ = set panel Browse in
  let confirm message f = set panel (Confirm (message, f)) in
  let check job started callback =
    match Atomic.get job.C.result with
    | Some result -> callback result
    | None when now () -. started > 30. -> C.cancel job; callback (Error C.Disconnected)
    | None -> () in
  let rec tick () =
    if !alive then begin
      (match !watcher with
       | Some job when Option.is_some (Atomic.get job.C.result) ->
           watcher := None; retry := now () +. 5.; invalidate ()
       | None when now () >= !retry -> watcher := Some (C.watch dirty)
       | _ -> ());
      Option.iter (fun (job, started, success) ->
        check job started (fun result ->
          action := None;
          set busy false;
          invalidate ();
          match result with
          | Error e -> set problem (failure e)
          | Ok value ->
              (try success value with Yojson.Safe.Util.Type_error _ ->
                 set problem (failure C.Disconnected)))) !action;
      (match !refresh with
       | Some (job, started) ->
           check job started (fun result ->
             refresh := None;
             match result with
             | Ok value ->
                 if get connection <> "" then set connection "";
                 if get snapshot <> Some value then set snapshot (Some value)
             | Error e -> set snapshot None; set connection (failure e))
       | None when Atomic.exchange dirty false -> refresh := Some (C.list (), now ())
       | None -> ());
      if !alive then timer := Some (Ui_services.timers_timeout tick 160)
    end in
  Signal.on_dispose ctx.ui_scope (fun () ->
    alive := false;
    Option.iter Ui_services.timers_clear_timeout !timer;
    Option.iter C.cancel !watcher;
    Option.iter (fun (job, _) -> C.cancel job) !refresh;
    Option.iter (fun (job, _, _) -> C.cancel job) !action);
  tick ();
  let entry key label draft =
    column ~gap:3 [hint label;
      Ui_components.form_input ~key ~height:34 ~accessibility_identifier:("herdr-" ^ key)
        ~label ~text_signal:(Signal.value draft) ~on_input:(set draft) []] in
  let back () = set panel Browse; set problem "" in
  let cancel () = button "cancel" (tr "herdr/cancel") back in
  let host = state "" and alias = state "" and cwd = state "" and task = state "" in
  let program = state "codex" and templates = state [] in
  let new_agent target =
    set cwd ""; set task ""; set program "codex"; set templates [];
    set panel (Launch target);
    if target = None then
      submit "templates.list" [] (fun json -> set templates (C.templates json)) in
  let value field = String.trim (get field) in
  let option key field = match value field with "" -> [] | s -> [key, `String s] in
  let machine_name = function None -> tr "herdr/local" | Some (m:C.machine) -> m.name in
  let launch target =
    let start () =
      let argv = match value task with
        | "" -> [`String (value program)]
        | s -> [`String (value program); `String s] in
      let on = match target with None -> [] | Some m -> ["on", `String m.C.name] in
      if value program = "" then set problem (tr "herdr/program") else
        submit "terminal.run" (["argv", `List argv; "no_parent", `Bool true] @ on @ option "cwd" cwd)
          (fun result ->
            let machines = Option.to_list target in
            back (); set task "";
            open_terminal ~attach machines (C.terminal result)) in
    column ~gap:10 [
      hint (I18n.t1 "herdr/start-on" (machine_name target));
      row ~gap:4 [button "codex" "Codex CLI" (fun () -> set program "codex");
                  button "claude" "Claude Code" (fun () -> set program "claude")];
      reactive (fun names -> column ~gap:2 (List.map (fun name ->
        button ("template-" ^ name) name (fun () -> set program name)) names)) (Signal.value templates);
      entry "program" (tr "herdr/program") program;
      entry "cwd" (tr "herdr/cwd") cwd;
      entry "task" (tr "herdr/task") task;
      button ~variant:`secondary "run" (tr "herdr/run") start; cancel ()] in
  let add () =
    let connect () =
      let target = value host in
      if target = "" || target.[0] = '-' then set problem (tr "herdr/host") else
        confirm (I18n.t1 "herdr/confirm-add" target) (fun () ->
          submit "machine.add" (("target", `String target) :: option "name" alias)
            (fun result -> finish result; set host ""; set alias "")) in
    column ~gap:10 [entry "host" (tr "herdr/host") host; entry "alias" (tr "herdr/alias") alias;
      button ~variant:`secondary "add" (tr "herdr/add") connect; cancel ()] in
  let agents (snap:C.snapshot) target only_blocked closed =
    let rec tree (node:C.tree) =
      let item = node.item in
      let id = item.address in
      let hidden = List.mem id closed && not only_blocked in
      let toggle () =
        set waiting false;
        set folded (if hidden then List.filter ((<>) id) closed else id :: closed) in
      let stop () =
        confirm (I18n.t1 "herdr/confirm-stop" (String.concat ", " (C.affected node)))
          (fun () -> submit "terminal.kill" ["terminal", `String id] finish) in
      let count = node.blocked - (if item.status = "blocked" then 1 else 0) in
      let details = [id; status item.status]
        @ (if node.orphan then [tr "herdr/orphan"] else [])
        @ (if node.children = [] then [] else
          [I18n.tf "herdr/count" [string_of_int (List.length node.children); string_of_int count]]) in
      let children = if hidden then [] else rows node.children in
      column ~key:id ~gap:3 [
        row ~gap:3 ~cross:`center [
          (if node.children = [] then Logseq_el.nothing
           else button ("fold-" ^ id) (if hidden then "›" else "⌄") toggle);
          Ui_components.button ~key:("open-" ^ id) ~grow:1. ~min_width:0 ~main:`start
            ~accessibility_identifier:("herdr-open-" ^ id) ~text:item.title ~variant:`ghost
            ~on_press:(fun () -> open_terminal ~attach snap.machines item) [];
          button ("stop-" ^ id) (tr "herdr/stop") stop];
        hint (String.concat " · " details);
        column ~margin_left:14 ~gap:6 children]
    and rows nodes = List.filter_map (fun (node:C.tree) ->
      if only_blocked && node.blocked = 0 then None else Some (tree node)) nodes in
    let trees = rows (C.forest snap.terminals) in
    column ~gap:8 [
      row ~gap:4 [
        button "filter" (tr (if only_blocked then "herdr/all" else "herdr/blocked"))
          (fun () -> set waiting (not only_blocked));
        (if data = "agents" then button "machines" (tr "herdr/machines") (fun () -> open_pane machines_pane) else Logseq_el.nothing)];
      button ~variant:`secondary "new" (tr "herdr/new") (fun () -> new_agent target);
      (if trees = [] then hint (tr "herdr/empty") else column ~gap:8 trees)] in
  let machine_list (snap:C.snapshot) =
    let link target =
      let key = match target with None -> "local" | Some m -> "machine:" ^ m.C.id in
      let title = machine_name target ^ match target with
        | None -> "" | Some m -> " · " ^ status m.state in
      button key title (fun () -> open_pane (L.Plugin (namespace, Some key))) in
    column ~gap:6 ([button ~variant:`secondary "add-machine" (tr "herdr/add")
      (fun () -> set panel Add); link None] @ List.map (fun m -> link (Some m)) snap.machines) in
  let machine_detail (snap:C.snapshot) target =
    let manage = match target with
      | None -> []
      | Some (m:C.machine) ->
          let run method_ () = submit method_ ["machine", `String m.name] finish in
          [hint (status m.state);
           button "connect" (tr "herdr/connect") (run "machine.connect");
           button "remove" (tr "herdr/remove") (fun () ->
             confirm (I18n.t1 "herdr/confirm-remove" m.name) (run "machine.rm"))] in
    let terminals = List.filter (fun (t:C.terminal) ->
      C.machine t.address = Option.map (fun (m:C.machine) -> m.name) target) snap.terminals in
    column ~gap:8 ([text ~value:(machine_name target) []] @ manage @
      [reactive (agents {snap with terminals} target) (Signal.value waiting) (Signal.value folded)]) in
  let browse snap =
    match data with
    | "agents" -> reactive (agents snap None) (Signal.value waiting) (Signal.value folded)
    | "machines" -> machine_list snap
    | "local" -> machine_detail snap None
    | _ ->
        match List.find_opt (fun (m:C.machine) -> data = "machine:" ^ m.id) snap.machines with
        | Some m -> machine_detail snap (Some m)
        | None -> hint (tr "herdr/offline") in
  let render = function
    | Browse -> reactive (function
        | None -> button "retry" (tr "herdr/retry") (fun () -> set problem ""; invalidate ())
        | Some snap -> browse snap) (Signal.value snapshot)
    | Add -> add ()
    | Launch target -> launch target
    | Confirm (message, run) -> column ~gap:10 [hint message;
        button ~variant:`secondary "confirm" (tr "herdr/confirm") run; cancel ()] in
  frame None (scroll ~grow:1. ~min_height:0 [column ~padding:10 ~gap:8 [
    reactive (function "" -> Logseq_el.nothing | message -> hint message) (Signal.value connection);
    reactive (function "" -> Logseq_el.nothing | message -> hint message) (Signal.value problem);
    reactive (fun pending mode -> if pending then hint (tr "herdr/busy") else render mode)
      (Signal.value busy) (Signal.value panel)]])

let view ~attach ~frame _ data =
  let data = if data = "" then "agents" else data in
  reactive ~equal:(fun a b -> a.Model.repo = b.Model.repo) (fun model ->
    match model.Model.repo with
    | None -> frame None (Panes.unavailable ())
    | Some _ -> scoped (fun ctx -> pane ~attach ctx ~frame data)) (Runtime.model_signal ())

let install ~attach =
  let title = function
    | None -> tr "herdr/agents"
    | Some "machines" -> tr "herdr/machines"
    | Some _ -> tr "herdr/machine" in
  let id = Catalog.register_native ~namespace ~key:"herdr" ~label:"settings.core-plugins/herdr"
    ~description:"settings.core-plugins/herdr-desc" ~config:"feature/enable-herdr?"
    ~requires:[Layout; Terminal] ~title in
  Panes.register_terminal id ~wrap:(terminal_view ~attach) ~scope ~live:live_sessions ~reconcile;
  Panes.register id ~icon:"terminal" ~create:(fun () -> L.Plugin (namespace, None)) (view ~attach)
