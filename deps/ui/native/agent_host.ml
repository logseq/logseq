(* A native window owns its Runtime and this grant set on the UI thread.
   Only the atomic liveness flag is shared with the HTTP service. *)
open Agent_contract
open Agent_access
open Promise_ext
module L = Layout_model
module J = Yojson.Safe

let window = lazy (Native_server_config.random_hex 16)
let generation = ref 0

module M = Agent_mutation
module Ledger = Agent_ledger

type decision = Approve | Deny | Cancel
type approval = { plan:M.plan; decide:decision -> unit }

type session = {
  id : string;
  access : grant;
  mutable unregister : unit -> unit;
  once : bool;
  mutable claimed : bool;
  mutable pending : approval option;
  ledger : (M.plan, J.t) Ledger.t;
}

let create_session ~id ~access ~once =
  { id; access; once; unregister=ignore; pending=None; claimed=false; ledger=Ledger.create ~limit:128 }

let sessions = ref []
let observers = ref []
let observe scope f =
  observers := f :: !observers;
  Signal.on_dispose scope (fun () -> observers := List.filter ((!=) f) !observers)

let notify () = List.iter (fun f -> f ()) !observers
let for_caller caller =
  List.filter (fun s -> s.access.principal = caller && Atomic.get s.access.live) !sessions

let cancel_pending session = Option.iter (fun a -> a.decide Cancel) session.pending

let revoke session =
  cancel_pending session;
  Agent_access.revoke session.access;
  session.unregister ();
  session.unregister <- ignore;
  sessions := List.filter (fun other -> other != session) !sessions;
  notify ()

let invalidate () =
  incr generation;
  List.iter revoke !sessions

let pane_kind = function
  | L.Page _ | Anchored_page _ -> "page"
  | Block _ -> "block"
  | Home -> "journals"
  | Browser _ -> "browser"
  | Terminal _ -> "terminal"
  | File _ -> "file"
  | Pdf _ -> "pdf"
  | Screen _ -> "screen"
  | Plugin _ as p when p = Core_plugins.chats -> "chats"
  | Plugin _ as p when p = Core_plugins.cards -> "flashcards"
  | Plugin _ -> "plugin"

let layout_state () =
  match !Layout_state.st_ref with
  | Some st when st.repo = Some (Runtime.repo ()) && not st.restore_pending -> st
  | _ -> reject Stale

let snapshot () =
  let model = Runtime.model () in
  let repo = match model.phase, model.repo with
    | Model.Ready, Some name when name <> "" -> name
    | _ -> reject Denied in
  let st = layout_state () in
  let layout = Runtime.signal_get st.layout in
  let ws = L.active layout in
  let route = Layout_state.route_target layout in
  let convert (leaf : L.leaf) =
    let document = match leaf.payload with
      | L.Page _ | Anchored_page _ | Block _ ->
          (match Layout_state.payload_uuid leaf.payload with
           | Some _ as id -> id
           | None when Option.is_some (Pane_items.find_item leaf.leaf_id) ->
               Option.bind (Pane_items.find_item leaf.leaf_id) (fun item -> item.Pane_document.uuid)
           | None when route = Some leaf.leaf_id ->
               Option.bind model.route_page (fun p -> p.Model.page_uuid)
           | None -> None)
      | _ -> None in
    { id = leaf.leaf_id; kind = pane_kind leaf.payload; document } in
  let panes = List.map convert (L.leaves ws.root) in
  let plugin_panes = Plugin_host.portable_surfaces () |> List.filter_map (fun surface ->
    let d = surface.Plugin_host.surface_descriptor in
    if not (Plugin_protocol.surface_agent_open d) then None else
    let key = surface.surface_id ^ "/" ^ Plugin_protocol.surface_key d in
    let existing = List.find_map (fun (leaf : L.leaf) ->
      if leaf.payload = L.Plugin ("logseq.sdk-pane", Some key) then Some leaf.leaf_id else None)
      (L.leaves ws.root) in
    Some (key, existing)) |> List.sort compare in
  let owner = match Editor_state.selection_scope () with
    | "main" -> route
    | scope -> Layout_state.pane_of_scope scope in
  let selection = match owner with
    | Some id when Editor_state.ready () && not (Editor_state.String_set.is_empty (Editor_state.selected ())) ->
        id, Editor_actions.selected_uuids ()
    | _ -> -1, [] in
  let enabled = Core_plugins.available () |> List.filter_map (fun (p : Core_plugins.plugin) ->
    if Core_plugins.enabled p.id model then Some p.key else None) in
  let theme = match Ui_theme.effective_mode (if model.theme_dark then Dark else Light) with
    | Dark -> "dark" | Light -> "light" in
  { window = Lazy.force window; generation = !generation; repo;
    workspace = ws.ws_id; focus = ws.focus; panes; selection;
    revision = model.context_revision; enabled; plugin_panes;
    platform = (if Platform.is_mac () then "macOS" else if Sys.win32 then "Windows" else "Linux");
    theme; locale = Ui_services.doc_preferred_lang (); version = Version.app;
    layout = st.enabled }

let start ~principal ~source ~permissions ~root ~once =
  let s = snapshot () in
  let access = grant ~principal ~source ~permissions ~root s in
  check access s;
  List.iter (fun s -> if not (Atomic.get s.access.live) then revoke s) !sessions;
  let session = create_session ~id:(Native_server_config.random_hex 6) ~access ~once in
  if Editor_state.ready () then (
    let changes = Signal.subscribe ~emit_initial:false (Editor_state.selection_sig ())
      (fun _ -> access.context <- None) in
    session.unregister <- (fun () -> Signal.dispose_subscription changes));
  sessions := session :: !sessions;
  session

let implemented =
  [Discover; Context; Panes; Focus; Plugin_actions; Open_plugin; Page; Block; Search; Pages; Tags; Properties; Open_page; Open_block; Insert; Tasks; Move; Upsert]

let focus_pane s id =
  if Option.is_none (find_pane s id) then reject Missing;
  if Runtime.route () = Model.File Sdk_config.config_path then reject Conflict;
  Layout_state.focus (layout_state ()) id;
  let current = snapshot () in
  if binding s <> binding current || current.focus <> id then reject Conflict;
  `Assoc ["workspaceId", `Int current.workspace; "paneId", `Int current.focus]

let navigate_to s ~pane ~split payload guard =
  if guard () <> s then reject Stale;
  let st = layout_state () in
  let origin = Runtime.signal_get st.layout in
  let target = match L.find_leaf pane (L.active origin).root with
    | Some leaf -> leaf | None -> reject Missing in
  if not st.enabled || Runtime.route () = Model.File Sdk_config.config_path then reject Unsupported;
  if split && not (Layout_state.splittable target) then reject Unsupported;
  if not split && Core_plugins.owns_pane target.payload then reject Denied;
  let change layout = if split then L.split_leaf layout pane L.H payload
    else L.focus_leaf (L.navigate layout pane payload) pane in
  let* () = Js.Promise.make (fun ~resolve ~reject:fail ->
    !Layout_state.prepare (change origin) (fun () ->
      try
        if guard () <> s then reject Stale;
        Layout_state.commit st change;
        Runtime.flush_now ();
        resolve ()
      with exn -> fail exn)) in
  let actual = L.active (Runtime.signal_get st.layout) in
  match L.find_leaf actual.focus actual.root with
  | Some leaf when leaf.payload = payload ->
      Js.Promise.resolve (`Assoc ["workspaceId",`Int actual.ws_id; "paneId",`Int actual.focus])
  | _ -> reject Conflict

let navigate s ~root op args guard =
  let pane = J.Util.(args |> member "paneId" |> to_int) in
  let split = J.Util.(args |> member "split" |> to_bool) in
  let uuid = J.Util.(args |> member "uuid" |> to_string) in
  let payload, kind = if op = Open_page then L.Page uuid, "checkPage"
    else L.Block uuid, "checkBlock" in
  let* _ = Agent_graph.check_target ~repo:s.repo ~root ~kind uuid in
  navigate_to s ~pane ~split payload guard

let approval_ms = 120_000

let request_approval session plan guard =
  if session.pending <> None then reject Conflict;
  Js.Promise.make (fun ~resolve ~reject:fail ->
    let timer = ref None and done_ = ref false in
    let decide answer =
      if not !done_ then (
        done_ := true;
        Option.iter Host.clear_timeout !timer;
        session.pending <- None;
        notify ();
        match answer with
        | Approve -> resolve ()
        | Deny -> fail (Reject Denied)
        | Cancel -> fail (Reject Cancelled)) in
    let clock = Mtime_clock.counter () in
    let rec tick () =
      let expired = Mtime.Span.to_float_ns (Mtime_clock.count clock) >= float approval_ms *. 1e6 in
      if expired || not (guard ()) then (decide Cancel; Runtime.flush ())
      else timer := Some (Host.set_timeout tick 200) in
    timer := Some (Host.set_timeout tick 200);
    session.pending <- Some {plan; decide};
    notify ();
    Runtime.flush ())

let mutation_fingerprint name args =
  let payload = J.Util.to_assoc args |> List.remove_assoc "context" in
  Digestif.SHA256.(to_raw_string (digest_string (name ^ J.to_string (J.sort (`Assoc payload)))))

let mutate session s ~root guard tool args =
  let g = session.access and repo = s.repo in
  let key = J.Util.(args |> member "key" |> to_string) in
  let fingerprint = mutation_fingerprint tool.name args in
  let finish entry result =
    Ledger.finish entry result;
    Js.Promise.resolve result in
  match Ledger.acquire session.ledger ~key ~fingerprint with
  | Replay value -> Js.Promise.resolve value
  | Mismatch | Busy -> reject Conflict
  | Full -> reject Limit
  | Reconcile (entry,plan) ->
      let run () =
        let* value = M.reconcile ~repo ~root key plan in
        finish entry value in
      let fail exn = Ledger.uncertain entry; Js.Promise.reject exn in
      (try run () |> Js.Promise.catch fail with exn -> fail exn)
  | Start entry ->
      let submitted = ref false in
      let run () =
        let verify () =
          let current = guard () in
          require_current g current J.Util.(args |> member "context" |> to_string);
          if current <> s then reject Stale in
        verify ();
        let* plan = M.prepare ~repo ~root tool args in
        verify ();
        let* () = request_approval session plan (fun () ->
          try verify (); true with Reject _ -> false) in
        let before_commit () =
          verify ();
          (match Editor_state.editing () with
           | Some edit when edit.buffer <> edit.base && List.mem edit.uuid (M.changed plan) ->
               reject Conflict
           | _ -> ());
          Ledger.committing entry plan;
          submitted := true in
        let* result = M.commit ~repo ~before_commit plan in
        if Wire.get result "conflict" = Some (Wire.Bool true) then reject Conflict;
        match Wire.map_get_int result "revision" with
        | Some tx when tx > plan.revision -> finish entry (M.receipt key plan tx)
        | _ -> reject Failed in
      let fail exn =
        (match !submitted, exn with
         | false, _ -> Ledger.discard entry
         | true, Reject Conflict -> Ledger.conflict entry
         | true, _ -> Ledger.uncertain entry);
        Js.Promise.reject exn in
      try run () |> Js.Promise.catch fail with exn -> fail exn

let execute ~select ~read_state ~focus ~valid session name args =
  let g = session.access in
  let guard () =
    if not (valid ()) then reject Cancelled;
    let s = read_state () in
    check g s; s in
  let run () =
    let s = guard () in
    let access_view, tool, operations = authorize ~implemented g s name args in
    if session.once && g.principal = Mcp && tool.op <> Discover then (
      if session.claimed then reject Denied;
      session.claimed <- true);
    let* value = match tool.op with
      | Discover -> Js.Promise.resolve (describe_access access_view s operations)
      | Context ->
          let owner,selected = s.selection in
          let* selection =
            if owner = g.source.id && allows g Graph_read && selected <> [] then
              select ~repo:s.repo ~root:access_view.scope (List.take max_rows selected)
            else Js.Promise.resolve [] in
          Js.Promise.resolve (describe_context ~selection access_view s)
      | Panes -> Js.Promise.resolve (panes access_view s)
      | Plugin_actions -> Js.Promise.resolve (plugin_actions s)
      | Open_plugin ->
          let key = J.Util.(args |> member "target" |> to_string) in
          (match List.assoc_opt key s.plugin_panes with
           | None -> reject Denied
           | Some (Some id) -> Js.Promise.resolve (focus s id)
           | Some None ->
               navigate_to s ~pane:g.source.id ~split:true (L.Plugin ("logseq.sdk-pane", Some key)) guard)
      | Focus -> Js.Promise.resolve (focus s J.Util.(args |> member "paneId" |> to_int))
      | Page | Block | Search | Pages | Tags | Properties ->
          Agent_graph.query ~repo:s.repo ~root:access_view.scope ~expired:(fun () -> not (valid ())) tool args
      | Open_page | Open_block -> navigate s ~root:access_view.scope tool.op args guard
      | Insert | Tasks | Upsert | Move -> mutate session s ~root:access_view.scope guard tool args in
    (match tool.op with
     | Open_page | Open_block | Focus | Open_plugin ->
         let after = read_state () in
         if binding after <> g.binding || not (Atomic.get g.live) then reject Stale;
         g.context <- None
     | Insert | Tasks | Upsert | Move -> ignore (guard ())
     | _ -> if guard () <> s then reject Stale);
    let output = checked_output tool value in
    if session.once && g.principal = Mcp && tool.op <> Discover then revoke session;
    Js.Promise.resolve output in
  let fail exn =
    if session.claimed then revoke session;
    match exn with
    | Reject reason -> Js.Promise.resolve (failure reason)
    | _ -> Js.Promise.resolve (failure Failed) in
  try run () |> Js.Promise.catch fail with exn -> fail exn

let invoke ?(valid=fun () -> true) session =
  execute ~select:Agent_graph.selection ~read_state:snapshot ~focus:focus_pane ~valid session

let mcp_server ~call operations =
  let make tool =
    Mcp_kit.Tool.make ~title:tool.name ~description:(tool_description tool)
      ~input_schema:(schema tool.input) ~output_schema:(schema tool.output) tool.name (fun args ->
        let value = call tool.name args in
        let text = J.to_string value in
        match value with
        | `Assoc ["error", _] -> Ok (Mcp_kit.Tool.error_text text)
        | _ -> Ok { (Mcp_kit.Tool.text text) with structured_content=Some value }) in
  let server = Mcp_kit.Server.create ~name:"Logseq scoped tools" ~version:(string_of_int version) () in
  match Mcp_kit.Server.add_tools server (List.map make operations) with
  | Ok result -> result
  | Error _ -> invalid_arg "Duplicate agent tool declaration"

let expose session =
  let g = session.access in
  if g.principal <> Mcp then reject Denied;
  let state = snapshot () in
  let view = grant_view g state in
  let requests = Native_mcp_transport.requests () in
  let call name args =
    let cancelled = Native_mcp_transport.cancellation requests in
    let timeout = match List.find_opt (fun t -> t.name = name) tools with
      | Some {op=(Insert|Tasks|Move|Upsert); _} -> deadline_ms + approval_ms
      | _ -> deadline_ms in
    let clock = Mtime_clock.counter () in
    let valid () = not (cancelled ()) && Mtime.Span.to_float_ns (Mtime_clock.count clock) < float timeout *. 1e6 in
    let run () =
      let* value = invoke ~valid session name args in
      Js.Promise.resolve (Native_json.js_of_yojson value) in
    match Native_api_runtime.call_on_main ~timeout_seconds:(float timeout /. 1000.) run with
    | Ok value -> Native_json.yojson_of_js value
    | Error _ -> failure Failed in
  let server = mcp_server ~call (available ~implemented view state) in
  match Native_server_control.register_agent ~live:g.live ~requests server with
  | Error _ -> revoke session; reject Unsupported
  | Ok (token, unregister) ->
      let dispose = session.unregister in
      session.unregister <- (fun () -> dispose (); unregister ());
      token

let chat_tools session =
  let state = snapshot () in
  let view = grant_view session.access state in
  let definition tool =
    `Assoc ["type",`String "function"; "name",`String tool.name;
      "description",`String (tool_description tool); "strict",`Bool true;
      "parameters",schema tool.input] in
  available ~implemented view state |> List.map definition
