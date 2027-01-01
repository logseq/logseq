open Plugin_api
open Lui_elements
module C = Herdr_client
module L = Layout_model
module S = Layout_state
module T = Ui_theme.Semantic

let tr = I18n.t
let get = Runtime.signal_get
let set = Runtime.signal_set
let hint value =
  text ~foreground:Ui_theme.Semantic.text_secondary ~font_size:"0.8125rem"
    ~white_space:`normal ~value []

let button ?(variant=`ghost) ?disabled_signal ?autofocus key label on_press =
  Ui_components.button ~key ~accessibility_identifier:("herdr-" ^ key)
    ~text:label ~variant ?disabled_signal ?autofocus ~size:`sm ~padding_horizontal:8 ~on_press []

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
    if not (available model) then frame None (column ~padding:12 [hint (tr "herdr/reopen")])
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

type panel = Browse | Launch of C.machine option | Add

let status = function
  | "finished" -> tr "herdr/finished"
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

let icon_action key icon label on_press =
  Ui_components.icon_button ~key ~icon:(`app icon) ~label ~tooltip:label
    ~variant:`ghost ~size:`icon ~width:28 ~min_width:28 ~height:28 ~padding:4
    ~accessibility_identifier:("herdr-" ^ key) ~on_press []

let line ?(small=false) ?(foreground=T.text_primary) value =
  text ~min_width:0 ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
    ~font_size:(if small then "0.75rem" else "0.875rem")
    ~font_weight:(if small then 400 else 500) ~foreground ~value []

let tone = function
  | "blocked" | "needs_login" -> T.warning
  | "error" | "unreachable" -> T.danger
  | "connected" | "done" -> T.success
  | _ -> T.text_secondary

let list_body children =
  scroll ~grow:1. ~min_height:0 [column ~min_width:0 ~gap:2 children]

let pane ~attach ctx ~frame data =

  let state x = Signal.state ctx.Lui_ui.ui_scheduler x in
  let snapshot = state None and reports = state (Hashtbl.create 0) and connection = state "" in
  let problem = state "" and busy = state false in
  let panel = state Browse and folded = state [] and waiting = state false in
  let dialog = state None and menu = state None and width = state 280 in
  let selected = state None and invalid = state None in
  let prefix = Ui_navigation.fresh_id "herdr" ^ "-" in
  let cursor = state None in
  let focus key =
    set cursor (Some key);
    Ui_navigation.focus_control (prefix ^ key) in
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
  let confirm ?(danger=false) ?(details=[]) ?return_to message label run =
    set menu None;
    set dialog (Some (message, details, label, danger, return_to, run)) in
  let check job started callback =
    match Atomic.get job.C.result with
    | Some result -> callback result
    | None when now () -. started > 30. -> C.cancel job; callback (Error C.Disconnected)
    | None -> () in
  (* Status events should not remount the scroll view or move a focused row. *)
  let last = ref None in
  let update (next:C.snapshot) =
    last := Some next;
    let same (a:C.terminal) (b:C.terminal) = {a with status=b.status} = b in
    let structure_changed = match get snapshot with
      | None -> true
      | Some old -> old.C.machines <> next.machines ||
          not (List.equal same old.terminals next.terminals) in
    let index = Hashtbl.create (List.length next.terminals) in
    let rec record (n:C.tree) =
      Hashtbl.add index n.item.address (n.item.status, n.blocked);
      List.iter record n.children in
    let visible = match data with
      | "agents" -> next.terminals
      | "machines" -> []
      | _ ->
          let target = List.find_map (fun (m:C.machine) ->
            if data = "machine:" ^ m.id then Some m.name else None) next.machines in
          List.filter (fun (t:C.terminal) -> C.machine t.address = target) next.terminals in
    List.iter record (C.forest visible);
    set reports index;
    if structure_changed then set snapshot (Some next) in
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
                 if !last <> Some value then update value
             | Error e -> last := None; set snapshot None; set connection (failure e))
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
    column ~gap:4 [hint label;
      Ui_components.form_input ~key ~height:36 ~accessibility_identifier:("herdr-" ^ key)
        ~label ~text_signal:(Signal.value draft)
        ~on_input:(fun s -> set draft s; set invalid None) [];
      reactive (function
        | Some (field, message) when field = key ->
            text ~foreground:T.danger ~white_space:`normal ~value:message []
        | _ -> Logseq_el.nothing) (Signal.value invalid)] in
  let back () = set panel Browse; set problem ""; set invalid None in
  let saving = Signal.value busy in
  let form fields key label submit =
    list_body [column ~max_width:480 ~gap:12 (fields @ [
      row ~gap:8 ~main:`end_ [
        button ~disabled_signal:saving "cancel" (tr "herdr/cancel") back;
        button ~disabled_signal:saving ~variant:`primary key label submit]])] in
  let host = state "" and alias = state "" and cwd = state "" and task = state "" in
  let program = state "codex" and templates = state [] in
  let new_agent target =
    set invalid None; set cwd ""; set task ""; set program "codex"; set templates []; set menu None;
    set problem ""; set panel (Launch target);
    if target = None then
      submit "templates.list" [] (fun json -> set templates (C.templates json)) in
  let value field = String.trim (get field) in
  let option key field = match value field with "" -> [] | s -> [key, `String s] in
  let machine_name = function None -> tr "herdr/local" | Some (m:C.machine) -> m.name in
  let launch target =
    let start () =
      let available = match target, get snapshot with
        | None, _ -> true
        | Some m, Some snap -> List.exists (fun (u:C.machine) ->
            u.id = m.C.id && u.name = m.name && u.state = "connected") snap.C.machines
        | _ -> false in
      let argv = match value task with
        | "" -> [`String (value program)]
        | s -> [`String (value program); `String s] in
      let on = match target with None -> [] | Some m -> ["on", `String m.C.name] in
      if not available then set problem (tr "herdr/offline") else
      if value program = "" then set invalid (Some ("program", tr "herdr/required")) else
        submit "terminal.run" (["argv", `List argv; "no_parent", `Bool true] @ on @ option "cwd" cwd)
          (fun result ->
            back (); set task "";
            open_terminal ~attach (Option.to_list target) (C.terminal result)) in
    let preset name title =
      Ui_components.button ~key:name ~size:`sm ~variant:`outline ~text:title ~main:`start
        ~selected:(reactive (String.equal name) (Signal.value program))
        ~on_press:(fun () -> set program name; set invalid None) [] in
    form [
      line (I18n.t1 "herdr/start-on" (machine_name target));
      row ~gap:8 [preset "codex" "Codex CLI"; preset "claude" "Claude Code"];
      reactive (fun names -> column ~gap:4 (List.filter_map (function
        | "codex" | "claude" -> None | name -> Some (preset name name)) names)) (Signal.value templates);
      entry "program" (tr "herdr/program") program;
      entry "cwd" (tr "herdr/cwd") cwd;
      entry "task" (tr "herdr/task") task] "run" (tr "herdr/run") start in
  let add () =
    let connect () =
      let target = value host in
      if target = "" || target.[0] = '-' then set invalid (Some ("host", tr "herdr/invalid-host")) else
        confirm (I18n.t1 "herdr/confirm-add" target) (tr "herdr/add") (fun () ->
          submit "machine.add" (("target", `String target) :: option "name" alias)
            (fun result -> finish result; set host ""; set alias "")) in
    form [entry "host" (tr "herdr/host") host; entry "alias" (tr "herdr/alias") alias]
      "add" (tr "herdr/add") connect in
  let more id name =
    icon_action ("more-" ^ id) "dots" (I18n.t1 "herdr/more" name)
      (fun () -> set menu (if get menu = Some id then None else Some id)) in
  let menu_item id key label run =
    reactive (fun current ->
      if current <> Some id then Logseq_el.nothing else
      row ~main:`end_ [button ~variant:`outline ~autofocus:true key label run]) (Signal.value menu) in
  let toolbar key icon label run =
    reactive ~equal:(fun a b -> (a < 320) = (b < 320)) (fun w -> if w < 320 then icon_action key icon label run else
      Ui_components.button ~key ~icon:(`app icon) ~variant:`ghost ~size:`sm ~padding_horizontal:6
        ~accessibility_identifier:("herdr-" ^ key) ~text:label ~on_press:run []) (Signal.value width) in
  let agents (snap:C.snapshot) target paths closed =
    let only_blocked = Option.is_some paths in
    let roots = C.forest snap.terminals in
    let reports = Signal.value reports in
    let report (node:C.tree) index =
      Option.value (Hashtbl.find_opt index node.item.address) ~default:(node.item.status, node.blocked) in
    let pending index =
      let total = List.fold_left (fun n t -> n + snd (report t index)) 0 roots in
      I18n.t1 "herdr/pending" (string_of_int total) in
    let roots = match paths with
      | None -> roots
      | Some index ->
          let rec latest (node:C.tree) =
            {node with blocked=snd (report node index); children=List.map latest node.children} in
          List.map latest roots in
    let rows = C.visible_rows ~waiting:only_blocked ~folded:closed roots |> Array.of_list in
    let length = Array.length rows in
    let key id = "open-" ^ id in
    let move i = if i >= 0 && i < length then focus (key rows.(i).node.item.address) in
    let tree i (r:C.visible) =
      let node = r.node in
      let item = node.item in
      let id = item.address in
      let toggle () =
        if not only_blocked then
          set folded (if r.expanded then id :: closed else List.filter ((<>) id) closed) in
      let open_session () =
        set cursor None; set selected (Some (id, item.created)); set menu None;
        open_terminal ~attach snap.machines item in
      let navigate = function
        | Previous -> move (i-1)
        | Next -> move (i+1)
        | Key {key=k; _} -> match k with
          | "ArrowUp" -> move (i-1)
          | "ArrowDown" -> move (i+1)
          | "Home" -> move 0
          | "End" -> move (length-1)
          | "ArrowRight" when r.expanded -> move (i+1)
          | "ArrowRight" when node.children <> [] -> toggle ()
          | "ArrowLeft" when r.expanded && not only_blocked -> toggle ()
          | "ArrowLeft" when not node.orphan -> Option.iter (fun p -> focus (key p)) item.parent
          | "Enter" | " " -> open_session ()
          | "Escape" -> set menu None
          | _ -> () in
      let stop () =
        let affected = C.affected node in
        let targets = List.filter (fun (t:C.terminal) -> List.mem t.address affected) snap.terminals in
        let details = List.map (fun (t:C.terminal) ->
          String.concat " · " [t.title; Option.value (C.machine t.address) ~default:(tr "herdr/local"); t.address]) targets in
        let label = if List.length targets = 1 then tr "herdr/stop"
          else I18n.t1 "herdr/stop-count" (string_of_int (List.length targets)) in
        confirm ~danger:true ~details ~return_to:(key id) (tr "herdr/confirm-stop") label (fun () ->
          let valid (s:C.snapshot) =
            let rec find (n:C.tree) = if n.item.address = id then Some n else List.find_map find n.children in
            match List.find_map find (C.forest s.terminals) with
            | Some n -> C.affected n = affected && List.for_all (fun (t:C.terminal) ->
                List.exists (fun (u:C.terminal) -> u.address = t.address && u.created = t.created) s.terminals) targets
            | None -> false in
          if not (Option.exists valid (get snapshot)) then set problem (tr "herdr/changed") else
          submit "terminal.kill" ["terminal", `String id] (fun _ ->
            match Array.find_opt (fun row -> not (List.mem row.C.node.item.address affected))
              (Array.sub rows i (length-i)) with
            | Some next -> focus (key next.node.item.address)
            | None -> move (i-1))) in
      let details index =
        let state, blocked = report node index in
        let count = blocked - (if state = "blocked" then 1 else 0) in
        let summary = if node.children = [] || r.expanded then [] else
          [I18n.tf "herdr/count" [string_of_int (List.length node.children); string_of_int count]] in
        String.concat " · " ((if node.orphan then [tr "herdr/orphan"] else []) @ summary @
          [status state; Option.value (C.machine id) ~default:(tr "herdr/local"); id]) in
      let foreground index =
        let state, blocked = report node index in
        tone (if not r.expanded && blocked > 0 then "blocked" else state) in
      let label index = item.title ^ " · " ^ details index in
      let active = (=) (Some (id, item.created)) in
      let hovered = state false and focused = state false in
      let shown = Signal.value selected in
      column ~key:id ~min_width:0 [
        Ui_parts.string_prop Lui_protocol.BorderColorValue ~value:(reactive (fun current ->
            if current = Some (key id) then T.accent else "transparent") (Signal.value cursor))
          (row ~height:48 ~margin_left:(min 6 r.depth * 16) ~cross:`center ~corner_radius:6 ~border_width:1
          ~on_focus_within:(set focused) ~on_pointer_enter:(fun () -> set hovered true)
          ~on_pointer_leave:(fun () -> set hovered false)
          ~background:(reactive (fun sel hover focus ->
            if active sel || focus then T.surface_raised else if hover then Ui_components.row_hover
            else "transparent") shown (Signal.value hovered) (Signal.value focused)) [
          box ~width:2 ~height:32 ~background:(reactive (fun sel ->
            if active sel then T.accent else "transparent") shown) [];
          (if node.children = [] then box ~width:22 [] else
           Ui_components.icon_button ~key:("fold-" ^ id) ~width:22 ~min_width:22 ~height:28 ~size:`icon
             ~variant:`ghost ~padding:2 ~disabled:only_blocked
             ~icon:(`app (if r.expanded then "chevron-down" else "chevron-right"))
             ~accessibility_identifier:("herdr-fold-" ^ id)
             ~label:(I18n.t1 (if r.expanded then "herdr/collapse" else "herdr/expand") item.title)
             ~on_press:toggle []);
          Ui_navigation.sidebar_focus (Ui_components.button ~key:(key id) ~text:"" ~label:(reactive label reports)
            ~tooltip:(reactive label reports) ~main:`start
            ~variant:`ghost ~padding:0 ~height:48 ~min_width:0 ~width:0 ~grow:1.
            ~accessibility_identifier:(prefix ^ key id) ~on_navigate:navigate ~on_press:open_session
            [column ~min_width:0 ~grow:1. ~gap:2 [line item.title;
              text ~font_size:"0.75rem" ~white_space:`nowrap ~min_width:0 ~overflow:`hidden
                ~text_overflow:`ellipsis ~foreground:(reactive foreground reports)
                ~value:(reactive details reports) []]]);
          row ~width:28 ~opacity:(reactive (fun hover focus current ->
            if hover || focus || current = Some id then 1. else 0.)
            (Signal.value hovered) (Signal.value focused) (Signal.value menu))
            [more id item.title]]);
        menu_item id ("stop-" ^ id) (tr "herdr/stop") stop] in
    let filter on =
      let key = if on then "filter" else "all" in
      Ui_components.button ~key ~size:`sm ~padding_horizontal:8
        ~accessibility_identifier:("herdr-" ^ key)
        ~variant:(if only_blocked = on then `secondary else `ghost)
        ~text:(reactive (fun index -> if on then pending index else tr "herdr/all") reports)
        ~on_press:(fun () -> set cursor None; set waiting on; set menu None) [] in
    let can_start = Option.fold ~none:true ~some:(fun m -> m.C.state = "connected") target in
    column ~grow:1. ~min_height:0 ~gap:8 [
      row ~height:36 ~cross:`center ~gap:8 [
        row ~gap:2 [filter false; filter true];
        box ~grow:1. [];
        (if data = "agents" then toolbar "machines" "server" (tr "herdr/machines") (fun () -> open_pane machines_pane)
          else Logseq_el.nothing);
        (if can_start then toolbar "new" "plus" (tr "herdr/new") (fun () -> new_agent target) else Logseq_el.nothing)];
      (if length > 0 then list_body (List.mapi tree (Array.to_list rows)) else
        column ~padding_vertical:12 ~gap:8 ~cross:`start [
          hint (tr (if only_blocked then "herdr/empty" else "herdr/none"));
          (if only_blocked then button "reset" (tr "herdr/show-all") (fun () -> set waiting false)
           else if can_start then button ~variant:`secondary "create" (tr "herdr/new") (fun () -> new_agent target)
           else Logseq_el.nothing)])] in
  let sessions (snap:C.snapshot) target =
    List.filter (fun (t:C.terminal) ->
      C.machine t.address = Option.map (fun (m:C.machine) -> m.name) target) snap.terminals in
  let machine_list (snap:C.snapshot) =
    let link target =
      let key, icon, connection = match target with
        | None -> "local", "device-desktop", "connected"
        | Some m -> "machine:" ^ m.C.id, "server", m.state in
      let title = machine_name target in
      let count = List.length (sessions snap target) in
      let details = status connection ^ " · " ^ I18n.t1 "herdr/sessions" (string_of_int count) in
      Ui_components.button ~key ~text:"" ~variant:`ghost ~label:(title ^ " · " ^ details)
        ~accessibility_identifier:("herdr-" ^ key) ~tooltip:title ~height:48 ~main:`start
        ~gap:8 ~padding_horizontal:6 ~min_width:0
        ~on_press:(fun () -> open_pane (L.Plugin (namespace, Some key))) [
          Icons.icon icon;
          column ~min_width:0 ~grow:1. ~gap:2 [
            line title; line ~small:true ~foreground:(tone connection) details];
          Icons.icon ~size:14. "chevron-right"] in
    column ~max_width:680 ~min_width:0 ~min_height:0 ~grow:1. ~gap:8 [
      row ~height:36 ~main:`start ~cross:`center [
        Ui_components.button ~text:(tr "herdr/add") ~variant:`secondary ~size:`sm ~icon:(`app "plus")
          ~min_width:132 ~accessibility_identifier:"herdr-add-machine" ~on_press:(fun () -> set problem ""; set panel Add) []];
      list_body ([hint (tr "herdr/local"); link None;
        column ~margin_top:12 [hint (tr "herdr/remote")]] @
        (if snap.machines = [] then [hint (tr "herdr/no-remote")]
         else List.map (fun m -> link (Some m)) snap.machines))] in
  let tree_view snap target = scoped (fun ctx ->
    let paths = Logseq_el.own ctx (Signal.map2 (fun filtered index -> if filtered then Some index else None)
      (Signal.value waiting) (Signal.value reports)) in
    reactive (agents snap target) paths (Signal.value folded)) in
  let machine_detail snap target =
    let title = machine_name target in
    let manage = match target with
      | None -> [line title]
      | Some (m:C.machine) ->
          let run method_ () =
            if Option.exists (fun s -> List.exists (fun (current:C.machine) ->
                current.name = m.name && current.id = m.id) s.C.machines) (get snapshot)
            then submit method_ ["machine", `String m.name] finish
            else set problem (tr "herdr/offline") in
          [row ~gap:8 ~cross:`center [
             column ~min_width:0 ~grow:1. [line title; line ~small:true ~foreground:(tone m.state) (status m.state)];
             (if m.state = "connected" || m.state = "connecting" then Logseq_el.nothing else
               button ~disabled_signal:saving "connect" (tr "herdr/connect") (run "machine.connect"));
             more m.id title];
           menu_item m.id "remove" (tr "herdr/remove") (fun () ->
             confirm ~danger:true (I18n.t1 "herdr/confirm-remove" title)
               (tr "herdr/remove") (run "machine.rm"))] in
    let terminals = sessions snap target in
    column ~min_height:0 ~grow:1. ~gap:8 (manage @
      [tree_view {snap with terminals} target]) in
  let browse snap =
    match data with
    | "agents" -> tree_view snap None
    | "machines" -> machine_list snap
    | "local" -> machine_detail snap None
    | _ ->
        match List.find_opt (fun (m:C.machine) -> data = "machine:" ^ m.id) snap.machines with
        | Some m -> machine_detail snap (Some m)
        | None -> hint (tr "herdr/offline") in
  let render = function
    | Browse -> reactive (fun data error ->
        match data with
        | None when error = "" -> hint (tr "herdr/loading")
        | None -> row [button "retry" (tr "herdr/retry") (fun () -> set problem ""; invalidate ())]
        | Some snap -> browse snap) (Signal.value snapshot) (Signal.value connection)
    | Add -> add ()
    | Launch target -> launch target in
  let confirmation prompt w = match prompt with
    | None -> Logseq_el.nothing
    | Some (message, details, label, danger, return_to, run) ->
        let dismiss () = set dialog None; Option.iter focus return_to in
        box ~style_class:"cp__overlay-layer cp__dialog-shell" [
          Ui_components.dialog ~key:"herdr-confirm" ~width:(fun _ -> float_of_int (min 440 (w - 24))) ~padding:16 ~gap:12
            ~on_dismiss:dismiss [
              text ~white_space:`normal ~font_weight:600 ~value:message [];
              (if details = [] then Logseq_el.nothing else
                 scroll ~max_height:220 [column ~gap:6 (List.map hint details)]);
              row ~gap:8 ~main:`end_ [
                button ~autofocus:true "cancel" (tr "herdr/cancel") dismiss;
                button ~disabled_signal:saving ~variant:(if danger then `destructive else `primary)
                  "confirm" label (fun () -> set dialog None; run ())]]] in
  frame None (column ~grow:1. ~min_width:0 ~min_height:0 ~padding:12 ~gap:8
    ~on_frame:(fun (f:frame) -> let w = int_of_float f.width in
      if w > 0 && w <> get width then set width w) [
    reactive (function "" -> Logseq_el.nothing | message -> hint message) (Signal.value connection);
    reactive (function "" -> Logseq_el.nothing | message ->
      text ~white_space:`normal ~foreground:T.danger ~value:message []) (Signal.value problem);
    reactive (fun pending -> if pending then hint (tr "herdr/busy") else Logseq_el.nothing) saving;
    reactive render (Signal.value panel);
    reactive confirmation (Signal.value dialog) (Signal.value width)])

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
