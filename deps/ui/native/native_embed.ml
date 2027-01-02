(* Native app entry — same assembly as js_app/main.ml. In-process
   entries return typed patch batches to the OCaml desktop host. *)

external wakeup : unit -> unit = "logseq_lui_wakeup"
external platform_request : string -> unit = "logseq_lui_platform_request"

(* Every Lui_app.flush produces one incremental batch; async work (promise
   resolutions, daemon invokes) can flush several times inside a single
   pump, so batches queue here and drain together — dropping intermediate
   batches loses nodes the later diffs reference. *)
let pending_batches : Lui_protocol.patch_batch Queue.t = Queue.create ()

(* Input-path entries (key/mouse/extension events) now run on the main
   systhread while wakeup-driven [pump] runs on the OCaml worker systhread.
   Systhreads in a domain preempt each other at poll points, so two entries
   can interleave mid-flush — pending_ops / runtime_generation /
   pending_batches are all shared. Serialize every entry that dispatches,
   flushes, or drains; a main-thread event then waits out an in-flight pump
   burst the same way event-queueing used to, instead of corrupting the
   batch stream. *)
let entry_lock = Mutex.create ()
let entry_owner : int option ref = ref None

let assert_entry_owner () =
  if !entry_owner <> Some (Thread.id (Thread.self ())) then
    invalid_arg "UI services require ownership of the application entry"

let with_entry_lock f =
  Mutex.lock entry_lock;
  entry_owner := Some (Thread.id (Thread.self ()));
  match f () with
  | x -> entry_owner := None; Mutex.unlock entry_lock; x
  | exception e -> entry_owner := None; Mutex.unlock entry_lock; raise e

(* Keyboard input is synchronous while pointer and other platform events
   use the host mailbox. Drain that mailbox inside the same serialized
   entry so an earlier click cannot be overtaken by a later key. *)
let with_ordered_input_entry f =
  with_entry_lock (fun () ->
      Host.drain_turn ();
      f ())

let take_patches () =
  let batches = Queue.fold (fun acc batch -> batch :: acc) [] pending_batches in
  Queue.clear pending_batches;
  List.rev batches

let enqueue_batch batch =
  Asset_store.publish_resource_context ~repo:(Runtime.repo ());
  Queue.add batch pending_batches;
  true

let current_app : (Model.t, Action.t) Lui_app.reducer_app option ref = ref None

let () =
  Plugin_surface_view.asset_url_hook := (fun path ->
    Platform_native.resource_url (Asset_store.asset_path (Runtime.repo ()) path))

(* ---------- document queries over the LUI extension tree ----------

   Element snapshots carry the same shape a native DOM snapshot
   emits so Dom_ext's selector engine treats them identically. "#ref" is
   the DOM id when present, else a node-<id> handle the host registry
   resolves for dom-ops. *)
let ext_prop_string props name =
  match Lui_protocol.String_map.find_opt name props with
  | Some (Lui_protocol.StringValue s) -> Some s
  | _ -> None

(* Parsed-attrs cache keyed by the raw JSON string — snapshot rebuilds
   after every mutation used to parseExn each node's attrs JSON, which
   was the single biggest allocation source on the main thread. *)
let attrs_parse_cache : (int, string * Js.Json.t) Hashtbl.t =
  Hashtbl.create 1024

(* Standard props (accessibility identifier, style class, data attrs,
   text) live in runtime_properties — extension nodes mirror them into
   runtime_extension_properties, but plain elements only have the
   standard table. Without this fallback a selector like #cmdk-input can
   never match a standard input node. *)
let std_prop_string (rt : Lui_runtime.application) node prop =
  match Hashtbl.find_opt rt.Lui_runtime.runtime_properties node with
  | Some map -> (
      match Lui_protocol.Property_map.find_opt prop map with
      | Some (Lui_protocol.StringValue s) -> Some s
      | _ -> None)
  | None -> None

let extension_props rt node =
  Option.value (Hashtbl.find_opt rt.Lui_runtime.runtime_extension_properties node)
    ~default:Lui_protocol.String_map.empty

let prop_string rt node props name prop =
  match ext_prop_string props name with
  | Some _ as value -> value
  | None -> std_prop_string rt node prop

let style_class rt node props =
  Option.value (prop_string rt node props "style-class" Lui_protocol.StyleClass)
    ~default:""

let accessibility_id rt node props =
  Option.value
    (prop_string rt node props "accessibility-identifier" Lui_protocol.AccessibilityIdentifier)
    ~default:""

let ext_shallow_snapshot (rt : Lui_runtime.application) node : Js.Json.t =
  let props = extension_props rt node in
  let kind = Hashtbl.find_opt rt.Lui_runtime.mounted_nodes node in
  let tag =
    match Hashtbl.find_opt rt.Lui_runtime.runtime_extension_nodes node with
    (* Match the web editor sink so document shortcuts leave its keys alone. *)
    | Some "logseq-editor" -> "textarea"
    | Some ident ->
        if String.starts_with ~prefix:"logseq-" ident
        then
          String.sub ident 7 (String.length ident - 7)
        else ident
    | None -> (
        (* Standard kinds expose HTML target semantics for delegated selectors.
           Native controls flatten the Web label/input subtree to its input. *)
        match kind with
        | Some Lui_protocol.Link -> "a"
        | Some
            ( Lui_protocol.Button | Lui_protocol.ToggleButton
            | Lui_protocol.BottomTab ) ->
            "button"
        | Some
            ( Lui_protocol.Input | Lui_protocol.TextField
            | Lui_protocol.SearchField | Lui_protocol.SecureField
            | Lui_protocol.NumberStepper | Lui_protocol.Checkbox
            | Lui_protocol.Radio | Lui_protocol.SwitchControl
            | Lui_protocol.Slider ) ->
            "input"
        | Some Lui_protocol.Textarea -> "textarea"
        | Some (Lui_protocol.Select | Lui_protocol.Combobox) -> "select"
        | Some Lui_protocol.MenuItem -> "menuitem"
        | Some
            ( Lui_protocol.FileImage | Lui_protocol.Image
            | Lui_protocol.FilePreview ) ->
            "img"
        | Some Lui_protocol.ListItem -> "li"
        | Some k -> Lui_wire_schema.node_kind_name k
        | None -> "div")
  in
  let attrs =
    (* two encodings share this slot: extension "attrs" is a JSON object
       ({name: value}); the standard DataAttrs prop is the \x1e/\x1f
       record list data_attrs_encode produces — decode each by source *)
    match ext_prop_string props "attrs" with
    | Some json -> (
        match Hashtbl.find_opt attrs_parse_cache node with
        | Some (raw, parsed) when raw = json -> parsed
        | _ ->
            let parsed =
              try Js.Json.parseExn json with _ -> Js.Json.JObject []
            in
            Hashtbl.replace attrs_parse_cache node (json, parsed);
            parsed)
    | None -> (
        match std_prop_string rt node Lui_protocol.DataAttrs with
        | Some raw ->
            Js.Json.JObject
              (List.map
                 (fun (k, v) -> (k, Js.Json.JString v))
                 (Lui_protocol.data_attrs_decode raw))
        | None -> Js.Json.JObject [])
  in
  let attrs =
    (* the typed props are the DOM attrs a real element would carry —
       delegated selectors ([aria-label], a[target=_blank]) and readers
       (tooltip label, default-action href) look for them in attrs, not
       in the prop table *)
    match attrs with
    | Js.Json.JObject kvs ->
        let kvs =
          match
            std_prop_string rt node Lui_protocol.AccessibilityLabel
          with
          | Some label -> ("aria-label", Js.Json.JString label) :: kvs
          | None -> kvs
        in
        let kvs =
          match kind with
          | Some Lui_protocol.Link ->
              let push name prop acc =
                match std_prop_string rt node prop with
                | Some v -> (name, Js.Json.JString v) :: acc
                | None -> acc
              in
              kvs
              |> push "target" Lui_protocol.TargetValue
              |> push "href" Lui_protocol.UrlValue
          | Some
              ( Lui_protocol.Image | Lui_protocol.FileImage
              | Lui_protocol.FilePreview ) -> (
              (* the browser reads an img's source through its src
                 attribute — delegated selectors and lightbox
                 collection look for it there, not in the prop table *)
              match std_prop_string rt node Lui_protocol.UrlValue with
              | Some v -> ("src", Js.Json.JString v) :: kvs
              | None -> kvs)
          | _ -> kvs
        in
        Js.Json.JObject kvs
    | other -> other
  in
  let acc_id = accessibility_id rt node props in
  let dom_id =
    match attrs with
    | Js.Json.JObject kvs -> (
        match List.assoc_opt "id" kvs with
        | Some v ->
            Option.value (Js.Json.decodeString v) ~default:acc_id
        | None -> acc_id)
    | _ -> acc_id
  in
  Js.Json.JObject
    [ ("tag", Js.Json.JString tag)
    ; ("class", Js.Json.JString (style_class rt node props))
    ; ("id", Js.Json.JString dom_id)
    ; ( "#ref"
      , Js.Json.JString
          (if dom_id <> "" then dom_id
           else Printf.sprintf "node-%d" node) )
    ; ("ref-id", Js.Json.JString dom_id)
    ; ("node-id", Js.Json.JNumber (float_of_int node))
    ; ("attrs", attrs)
    ; ( "text"
      , Js.Json.JString
          (Option.value
             (prop_string rt node props "text" Lui_protocol.TextValue)
             ~default:"") )
    ]

(* Subtree snapshots include ancestry, so each mutation invalidates them.
   Shallow snapshots depend only on their node's immutable property maps
   and kind; retain unchanged ones across epochs. Runtime ownership also
   separates applications whose generations and node ids happen to match. *)
let snapshot_epoch (rt : Lui_runtime.application) =
  ( Lui_runtime.generation rt
  , Hashtbl.length rt.Lui_runtime.runtime_extension_nodes
  , !(rt.Lui_runtime.pending_ops) )

let snapshot_epoch_ref = ref (-1, -1, [])
let snapshot_owner : Lui_runtime.application option ref = ref None
type shallow_snapshot = {
  standard_props : Lui_protocol.wire_value Lui_protocol.Property_map.t;
  extension_props : Lui_protocol.wire_value Lui_protocol.String_map.t;
  standard_kind : Lui_protocol.node_kind option;
  extension_kind : string option;
  snapshot : Js.Json.t;
}
let shallow_cache : (int, shallow_snapshot) Hashtbl.t = Hashtbl.create 1024
let subtree_cache : (int, Js.Json.t list) Hashtbl.t = Hashtbl.create 8

let standard_props rt node =
  Option.value (Hashtbl.find_opt rt.Lui_runtime.runtime_properties node)
    ~default:Lui_protocol.Property_map.empty

let shallow_current rt node cached =
  cached.standard_props == standard_props rt node
  && cached.extension_props == extension_props rt node
  && cached.standard_kind = Hashtbl.find_opt rt.Lui_runtime.mounted_nodes node
  && cached.extension_kind = Hashtbl.find_opt rt.Lui_runtime.runtime_extension_nodes node

let prune_cache cache keep =
  let stale = Hashtbl.fold (fun id value stale ->
    if keep id value then stale else id :: stale) cache [] in
  List.iter (Hashtbl.remove cache) stale

let invalidate_stale_snapshots (rt : Lui_runtime.application) =
  let epoch = snapshot_epoch rt in
  let generation,extensions,pending = epoch in
  let previous_generation,previous_extensions,previous_pending = !snapshot_epoch_ref in
  (* Rollback may replace pending operations without changing their count. *)
  let same_epoch = generation=previous_generation && extensions=previous_extensions
    && pending==previous_pending in
  let same_owner = match !snapshot_owner with Some owner -> owner == rt | None -> false in
  if not same_owner || not same_epoch then begin
    snapshot_epoch_ref := epoch;
    snapshot_owner := if Hashtbl.length rt.mounted_nodes=0
      && Hashtbl.length rt.runtime_extension_nodes=0 then None else Some rt;
    Hashtbl.reset subtree_cache;
    (* Reset ancestry snapshots even for pending edits. Retire obsolete
       cache entries at publish time. Shallow readers compare the current
       prop maps directly, including during rollback. *)
    if not same_owner || generation <> previous_generation then begin
      let alive id = Hashtbl.mem rt.Lui_runtime.mounted_nodes id
        || Hashtbl.mem rt.Lui_runtime.runtime_extension_nodes id in
      if not same_owner then Hashtbl.reset shallow_cache
      else prune_cache shallow_cache (fun id _ -> alive id);
      prune_cache attrs_parse_cache (fun id (raw, _) ->
        alive id && match ext_prop_string (extension_props rt id) "attrs" with
        | Some current -> current = raw
        | None -> false);
      Dom_ext.prune_nodes alive
    end;
    if not same_owner then Ui_dom_native.prune_tokens ()
  end

let shallow_of (rt : Lui_runtime.application) node : Js.Json.t =
  match Hashtbl.find_opt shallow_cache node with
  | Some cached when shallow_current rt node cached -> cached.snapshot
  | _ ->
      let s = ext_shallow_snapshot rt node in
      Hashtbl.replace shallow_cache node
        {standard_props=standard_props rt node; extension_props=extension_props rt node;
         standard_kind=Hashtbl.find_opt rt.mounted_nodes node;
         extension_kind=Hashtbl.find_opt rt.runtime_extension_nodes node; snapshot=s};
      s

let snapshot_ancestors (rt : Lui_runtime.application) node =
  let rec walk n depth =
    if depth >= 64 then []
    else
      match Hashtbl.find_opt rt.Lui_runtime.runtime_parents n with
      | Some parent -> shallow_of rt parent :: walk parent (depth + 1)
      | None -> []
  in
  Array.of_list (walk node 0)

let snapshot_with_ancestors rt node ancestors =
  match shallow_of rt node with
  | Js.Json.JObject kvs ->
      Js.Json.JObject (("ancestors", Js.Json.JArray ancestors) :: kvs)
  | el -> el

let ext_snapshot (rt : Lui_runtime.application) node : Js.Json.t =
  invalidate_stale_snapshots rt;
  snapshot_with_ancestors rt node (snapshot_ancestors rt node)

let collect_subtree (root : int) : Js.Json.t list =
  match !current_app with
  | None -> []
  | Some app ->
      let rt = Lui_app.runtime app in
      invalidate_stale_snapshots rt;
      (match Hashtbl.find_opt subtree_cache root with
       | Some els -> els
       | None ->
           let rec dfs node ancestors acc =
             let descendants =
               match Hashtbl.find_opt rt.Lui_runtime.runtime_children node with
               | Some kids when Lui_sequence.length kids > 0 ->
                   (* Siblings share an immutable nearest-first ancestor array. *)
                   let length = min 64 (Array.length ancestors + 1) in
                   let child_ancestors = Array.make length (shallow_of rt node) in
                   Array.blit ancestors 0 child_ancestors 1 (length - 1);
                   Lui_sequence.fold_right (fun k a -> dfs k child_ancestors a) kids acc
               | Some _ | None -> acc in
             snapshot_with_ancestors rt node ancestors :: descendants
           in
           let els = dfs root (snapshot_ancestors rt root) [] in
           Hashtbl.replace subtree_cache root els;
           els)

let node_dom_id (rt : Lui_runtime.application) node : string =
  let props = extension_props rt node in
  (* The protocol rejects "id" in standard DataAttrs. Only extension
     attributes can override the accessibility identifier. *)
  if not (Lui_protocol.String_map.mem "attrs" props)
  then accessibility_id rt node props
  else
    match shallow_of rt node with
    | Js.Json.JObject kvs ->
        Option.value (Option.bind (List.assoc_opt "id" kvs) Js.Json.decodeString)
          ~default:""
    | _ -> ""

(* Class-only selectors need a single property, even on a cold tree. *)
let node_dom_class rt node =
  style_class rt node (extension_props rt node)

let has_class_token (cls : string) (target : string) : bool =
  let n = String.length cls and m = String.length target in
  if m = 0 || m > n then false
  else
    let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' in
    let rec scan i =
      if i >= n then false
      else if is_ws cls.[i] then scan (i + 1)
      else
        let rec end_tok j =
          if j >= n || is_ws cls.[j] then j else end_tok (j + 1)
        in
        let j = end_tok i in
        if j - i = m then
          let rec eq k =
            if k = m then true
            else if cls.[i + k] = target.[k] then eq (k + 1)
            else false
          in
          if eq 0 then true else scan (j + 1)
        else scan (j + 1)
    in
    scan 0

let node_by_id (target : string) : Js.Json.t option =
  if target = "" then None
  else
    match !current_app with
    | None -> None
    | Some app ->
        let rt = Lui_app.runtime app in
        invalidate_stale_snapshots rt;
        let rec find node =
          if node_dom_id rt node = target then Some (ext_snapshot rt node)
          else
            match Hashtbl.find_opt rt.Lui_runtime.runtime_children node with
            | Some kids when Lui_sequence.length kids > 0 ->
                Lui_sequence.fold_left
                  (fun found k -> match found with Some _ -> found | None -> find k)
                  None kids
            | _ -> None
        in
        find (Lui_app.root_node app)

let nodes_by_simple_selector (ids : string list) (classes : string list) ~all
    : Js.Json.t list =
  match !current_app with
  | None -> []
  | Some app ->
      let rt = Lui_app.runtime app in
      invalidate_stale_snapshots rt;
      let matches node =
        (ids <> [] &&
         let id = node_dom_id rt node in
         id <> "" && List.mem id ids)
        || (classes <> [] &&
            let cls = node_dom_class rt node in
            cls <> "" && List.exists (has_class_token cls) classes)
      in
      if not all then
        let rec find node =
          if matches node then Some (ext_snapshot rt node)
          else
            match Hashtbl.find_opt rt.Lui_runtime.runtime_children node with
            | Some kids when Lui_sequence.length kids > 0 ->
                Lui_sequence.fold_left
                  (fun found k -> match found with Some _ -> found | None -> find k)
                  None kids
            | _ -> None
        in
        Option.to_list (find (Lui_app.root_node app))
      else
        let rec collect node acc =
          let acc =
            match Hashtbl.find_opt rt.Lui_runtime.runtime_children node with
            | Some kids when Lui_sequence.length kids > 0 ->
                Lui_sequence.fold_right collect kids acc
            | _ -> acc
          in
          if matches node then ext_snapshot rt node :: acc else acc
        in
        collect (Lui_app.root_node app) []

let collect_elements () : Js.Json.t list =
  match !current_app with
  | None -> []
  | Some app -> collect_subtree (Lui_app.root_node app)

let decode_extension_values payload =
  let json = try Yojson.Safe.from_string payload with _ -> `Null in
  match json with
  | `Assoc fields ->
      List.fold_left
        (fun map (key, value) ->
          match value with
          | `String s ->
              Lui_protocol.String_map.add key
                (Lui_protocol.StringValue s) map
          | `Bool b ->
              Lui_protocol.String_map.add key (Lui_protocol.BoolValue b)
                map
          | `Int i ->
              Lui_protocol.String_map.add key (Lui_protocol.IntValue i)
                map
          | `Float f ->
              Lui_protocol.String_map.add key
                (Lui_protocol.FloatValue f) map
          | _ -> map)
        Lui_protocol.String_map.empty fields
  | _ -> Lui_protocol.String_map.empty

let take_patches_dbg where =
  Option.iter (fun app -> invalidate_stale_snapshots (Lui_app.runtime app)) !current_app;
  let out = take_patches () in
  (match Sys.getenv_opt "LOGSEQ_PERF" with
   | Some _ ->
       Printf.eprintf "[perf] patches %s batches=%d t=%.3f\n%!" where
         (List.length out) (Unix.gettimeofday ())
   | None -> ());
  out

let app_flush_checked app =
  try ignore (Lui_app.flush app)
  with e ->
    Printf.eprintf "[flush] FAILED: %s\n%s\n%!" (Printexc.to_string e)
      (Printexc.get_backtrace ())

let flush () =
  match !current_app with
  | Some app -> app_flush_checked app
  | None -> ()

let perf_log =
  lazy (match Sys.getenv_opt "LOGSEQ_PERF" with Some _ -> true | None -> false)

let perf_ms () = Unix.gettimeofday () *. 1000.

let perf_mark name t0 =
  if Lazy.force perf_log
  then Printf.eprintf "[perf] %s %.1fms\n%!" name (perf_ms () -. t0)

(* Portable plugin autoload is gated on a settled graph context:
   activation snapshots the editing/graph state, and loading while the
   reducer has not yet absorbed Boot_graph_ready captures a repo-less
   snapshot that stays permanently stale (every read then fails its
   coherence check). The boot chain attempts autoload directly, and
   every UI flush re-checks the gate — events are constant in a live
   app, so the load lands within the first interaction frames after the
   graph is actually ready rather than racing it. *)
let plugins_booted = ref false
let plugin_graph = ref None
let plugins_ready, finish_plugins, fail_plugins = Js.Promise.pending ()

let maybe_autoload_plugins () =
  (* The startup domain can finish boot before the SDL handoff. QuickJS
     runtimes must be created on the thread that will dispatch events. *)
  if Domain.is_main_domain () && Option.exists ((<>) (Runtime.repo ())) !plugin_graph then begin
    plugin_graph := Some (Runtime.repo ());
    Plugin_local.cancel_service_calls ()
  end;
  if not !plugins_booted && Domain.is_main_domain ()
     && (Runtime.model ()).Model.repo <> None then begin
    plugins_booted := true;
    plugin_graph := Some (Runtime.repo ());
    (* Same boot-frozen gate as Plugin_host.setup: the preference only
       takes effect after a restart. *)
    if Settings_state.plugin_system_boot () then
      ignore (Ui_task.catch
        (Ui_task.bind (Plugin_packages.autoload ()) (fun _ ->
          finish_plugins (); Ui_task.resolve ()))
        (fun error -> fail_plugins error; Ui_task.resolve ()))
    else finish_plugins ()
  end

(* Plugin navigation follows the app's own route gating and alias redirects.
   Entity ids cannot route: they are local to a session. *)
let plugin_navigation_hook (target : Plugin_protocol.navigation_target) =
  let navigate target =
    if Runtime.repo () <> "" then Page_navigation.navigate_to_page target in
  match target with
  | Navigate_journal date ->
      (* The title route creates a journal that does not exist yet. *)
      let part start length = int_of_string (String.sub date start length) in
      navigate (Dates.journal_title_ymd ~y:(part 0 4) ~m:(part 5 2) ~d:(part 8 2))
  | Navigate_page (Uuid target | Page_name target) | Navigate_block (Uuid target) ->
      navigate target
  | Navigate_block (Page_name _) | Navigate_page (Entity_id _)
  | Navigate_block (Entity_id _) -> ()

let workspace_request ~titles op id before =
  let module L = Layout_model in
  let module S = Layout_state in
  match !S.st_ref with
  | Some st when st.enabled && not st.restore_pending && st.repo = (Runtime.model ()).repo &&
                 st.repo <> None && S.workspace_token () <> "" ->
      let key = S.workspace_key in
      let layout = Runtime.signal_get st.layout in
      let active = L.active layout in
      let tab id = List.find_opt (fun (w : L.workspace) -> key w.ws_id = id) layout.workspaces in
      let pane id = List.find_opt (fun (l : L.leaf) -> key l.leaf_id = id) (L.workspace_leaves active) in
      let snapshot () =
        let open Json in
        let describe (w : L.workspace) =
          let item (l : L.leaf) =
            let minimized = List.exists (fun m -> m.L.pane.leaf_id = l.leaf_id) w.minimized in
            let label = if titles then
              ["title", String (Ui_unicode.truncate_utf16 (Pane_content.payload_title None l.payload) (Ui_unicode.utf16_budget 128))]
              else [] in
            Object (["id", String (key l.leaf_id); "minimized", Bool minimized;
              "focused", Bool (l.leaf_id = w.focus)] @ label) in
          Object ["id", String (key w.ws_id); "active", Bool (w.ws_id = layout.active_ws);
            "panes", Array (Array.of_list (List.map item (L.workspace_leaves w)))] in
        Object ["tabs", Array (Array.of_list (List.map describe layout.workspaces))] in
      let apply f = f (); Ok Json.Null in
      let invalid = Error Plugin_protocol.Invalid_request in
      (match op with
       | "snapshot" -> Ok (snapshot ())
       | "openPane" when List.mem_assoc id (Plugin_popup_view.destinations ()) ->
           apply (fun () -> S.open_tool st (Core_plugins.sdk_pane id))
       | "newTab" when id = key layout.active_ws -> apply (fun () -> S.open_in_new_workspace st L.Home)
       | "split" when id = key active.focus && S.can_split active -> apply (fun () -> S.pick_split st)
       | "activateTab" | "moveTab" | "closeTab" ->
           (match tab id with
            | None -> invalid
            | Some w ->
                (match op with
                 | "activateTab" -> apply (fun () -> S.switch_workspace st w.ws_id)
                 | "closeTab" when List.length layout.workspaces > 1 ->
                     apply (fun () -> S.close_workspace st w.ws_id)
                 | "moveTab" when before = "" -> apply (fun () -> S.reorder_workspace st w.ws_id (-1))
                 | "moveTab" -> (match tab before with
                     | Some dest when dest.ws_id <> w.ws_id ->
                         apply (fun () -> S.reorder_workspace st w.ws_id dest.ws_id)
                     | _ -> invalid)
                 | _ -> invalid))
       | "focusPane" | "closePane" ->
           (match pane id with
            | Some l when op = "closePane" && List.length (L.workspace_leaves active) > 1 ->
                apply (fun () -> S.close_leaf st l.leaf_id)
            | Some l when op = "focusPane" ->
                apply (fun () -> if L.find_leaf l.leaf_id active.root = None
                  then S.restore_leaf st l.leaf_id else S.focus st l.leaf_id)
            | _ -> invalid)
       | _ -> invalid)
  | _ -> Error Plugin_protocol.Unsupported

let plugin_host_info () =
  let model = Runtime.model () in
  Json.Object
    [ ( "graph"
      , Json.Object
          [ ( "name"
            , Json.String (Option.value model.Model.repo ~default:"") ) ] )
    ; ( "preferences"
      , Json.Object
          [ ( "dateFormat"
            (* the effective format lives on the Journal class entity,
               mirrored into settings state — the config-file key is a
               fallback only *)
            , Json.String (Settings_state.value ()).Settings_state.date_format )
          ; "language", Json.String (Ui_services.doc_preferred_lang ())
          ; ( "themeMode"
            (* Model.theme_dark is never maintained; the applied
               effective mode lives in Settings_view.last_theme_mode *)
            , Json.String
                (match !Settings_view.last_theme_mode with
                 | "dark" -> "dark"
                 | _ -> "light") )
          ] )
    ; ( "viewport"
      , Json.Object
          [ "width", Json.Number (Ui_services.dom_viewport_width ())
          ; "height", Json.Number (Ui_services.dom_viewport_height ()) ] )
    ; ( "features"
      , Json.Object [ "canvasZoom", Json.Bool true ] )
    ]

let () =
  Plugin_broker.navigation_hook := Some plugin_navigation_hook;
  Plugin_broker.host_info_hook := Some plugin_host_info;
  Plugin_broker.workspace_hook := Some workspace_request;
  (* toolbar contributions render in plugins_toolbar and shortcut chords
     dispatch through the global key handler — both consumers are live *)
  Plugin_broker.chrome_wired := true

let config_changed = ref (fun () -> ())

let load_dictionary () =
  (match (I18n.init ()).Js.Promise.state with
   | Js.Promise.Resolved () -> ()
   | Js.Promise.Rejected error -> raise error
   | Js.Promise.Pending -> failwith "Native dictionary loading must finish before view construction")

let boot (window : Boot.window) =
  Graph_registry.install ();
  Native_shortcuts.install ();
  let t2 = perf_ms () in
  Graph.boot_trace := Daemon_client.boot_trace;
  ignore
    (Js.Promise.then_
       (fun () ->
         (* The attached graph worker can load the cloud list for this account. *)
         (match window with
          | Main ->
              if Runtime.repo () <> "" then Graphs_ops.ensure_remote_graphs ();
              maybe_autoload_plugins ()
          | Settings _ -> maybe_autoload_plugins (); Settings_state.poke ()
          | Quick_capture _ -> ());
         Js.Promise.resolve ())
       (Boot.run ~window ()));
  perf_mark "init.boot" t2

let initialize_unlocked ?prefers_dark ?(window = Boot.Main) platform_code host_code (payload : string) =
  let fields =
    match Yojson.Safe.from_string payload with
    | `Assoc fields -> List.sort (fun (a, _) (b, _) -> String.compare a b) fields
    | _ -> invalid_arg "Native startup capabilities must be an object"
  in
  let paints_caret, virtual_capabilities =
    match fields with
    | [ ("paintsCaret", `Bool value)
      ; ("sharedVirtualViewportVersion", `Int version)
      ] when host_code = 2 && version = 1
             && version = Lui_virtual.shared_viewport_version ->
        value, [ Lui_virtual.Shared_viewport_retention_v1 ]
    | [ ("paintsCaret", `Bool value) ] when host_code <> 2 -> value, []
    | _ ->
        invalid_arg
          "Native startup requires boolean paintsCaret and, only for SwiftUI, sharedVirtualViewportVersion=1"
  in
  Printexc.record_backtrace true;
  Option.iter Host.set_dark prefers_dark;
  Daemon_client.start_prewarm (match window with Main -> None | Quick_capture repo -> repo | Settings repo -> Some repo);
  Platform.install_ui_services ~paints_caret ~assert_owner:assert_entry_owner ~request_flush:Runtime.flush ~dom:Ui_dom_native.ops ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  load_dictionary ();
  Keyboard_capture.install ();
  plugins_booted := (match window with Quick_capture _ -> true | _ -> false);
  Queue.clear pending_batches;
  let os =
    match platform_code with
    | 1 -> Lui_protocol.MacOS
    | 2 -> Lui_protocol.IOS
    | 3 -> Lui_protocol.AndroidOS
    | 4 -> Lui_protocol.LinuxOS
    | 5 -> Lui_protocol.WindowsOS
    | _ -> Lui_protocol.GenericOS
  in
  let host_kind =
    match host_code with
    | 1 -> Lui_protocol.WebHost
    | 2 -> Lui_protocol.SwiftUIHost
    | 4 -> Lui_protocol.KotlinHost
    | _ -> Lui_protocol.GenericHost
  in
  let backend =
    { Lui_protocol.backend_profile = Lui_protocol.profile os host_kind
    ; apply_batch = enqueue_batch
    }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_codemirror.register registry;
  Logseq_katex.register registry;
  Logseq_editor.register registry;
  Settings_server_view.agent_access := Agent_controls.mcp_view;
  Native_plugins.install registry;
  let app =
    let view = match window with
      | Quick_capture _ -> View.quick_capture
      | Settings _ -> fun context model send ->
          Chrome.localized (fun () -> View.settings context model send)
      | Main -> View.view in
    Lui_app.create_with_extensions ~virtual_capabilities backend registry Model.initial
      Update.apply view
  in
  current_app := Some app;
  Dom_ext.doc_elements_provider := collect_elements;
  Dom_ext.node_by_id_provider := Some (collect_elements, node_by_id);
  Dom_ext.simple_selector_provider := Some (collect_elements, nodes_by_simple_selector);
  Dom_ext.node_alive_provider := (fun id ->
    match !current_app with
    | Some app -> Lui_runtime.node_live (Lui_app.runtime app) id
    | None -> false);
  Dom_ext.node_snapshot_provider := (fun id ->
    match !current_app with
    | Some app when Lui_runtime.node_live (Lui_app.runtime app) id ->
        Some (ext_snapshot (Lui_app.runtime app) id)
    | _ -> None);
  Dom_ext.subtree_elements_provider := collect_subtree;
  Platform.dom_handler_aliases := (fun id ->
    match !current_app with
    | Some app -> Option.value (Hashtbl.find_opt
        (Lui_app.runtime app).Lui_runtime.runtime_alias_targets id) ~default:[]
    | None -> []);
  Platform.dom_parent_of :=
    (fun id ->
      match !current_app with
      | Some app ->
          Hashtbl.find_opt
            (Lui_app.runtime app).Lui_runtime.runtime_parents id
      | None -> None);
  (* host dom-events carry only nodeId; inject "target" like the Swift
     host's snapshot attachment so document listeners (ev_target/
     el_closest) work *)
  Platform.event_target_of :=
    (fun id ->
      match !current_app with
      | Some app -> Some (ext_snapshot (Lui_app.runtime app) id)
      | None -> None);
  Platform.pre_dispatch_hook := Dom_ext.note_input_event;
  Platform.post_dispatch_hook := Dom_ext.default_event ~open_link:Plugin_slots.open_link;
  (match Sys.getenv_opt "LOGSEQ_DUMP" with
   | Some _ ->
       Platform.add_document_listener "click" (fun payload ->
           Host.dom_op "dump-frames" "{}";
           (try
              let oc = open_out "/tmp/click.json" in
              output_string oc (Js.Json.stringify payload);
              close_out oc
            with _ -> ());
           try
             let oc = open_out "/tmp/tree.json" in
             output_string oc
               (Js.Json.stringify
                  (Js.Json.array (Array.of_list (collect_elements ()))));
             close_out oc
           with _ -> ())
   | _ -> ());
  let flush_app () = app_flush_checked app in
  Runtime.app_send :=
    (fun action ->
      (match action with
       | Action.Boot_graph_ready _ | Action.Boot_failed _ | Action.Graph_closed ->
           Agent_host.invalidate ()
       | Action.Toast_push {toast_kind="error"; toast_text; _} ->
           Ui_services.log_error_message toast_text
       | _ -> ());
      let changed = Lui_app.send app action in
      Sdk_config.sync_markdown_mirror action;
      (match action with
       | Action.Boot_graph_ready _ | Action.Graph_config_loaded _ | Action.Graph_closed ->
           Keymap_data.reload_shortcuts ()
       | _ -> ());
      (match action with
       | Action.Boot_graph_ready (repo, _) when window = Main ->
          Graph_registry.register repo;
          Native_backup.start repo
       | Action.Graph_config_loaded _ -> !config_changed ()
       | Action.Graph_closed -> Native_backup.stop ()
       | _ -> ());
      if not (Runtime.flush_is_deferred ()) then flush_app ();
      changed);
  Runtime.read_model := (fun () -> Lui_app.model app);
  Runtime.app_flush := flush_app;
  Runtime.schedule_flush := (fun cb -> ignore (Host.set_timeout cb 0));
  (* OCaml-internal async completions (HTTP, timers, daemon spawn) hop
     through Host onto this thread via the host wakeup *)
  Host.set_wakeup (fun () -> wakeup ());
  Host.set_host_op (fun name payload ->
      platform_request (name ^ "\n" ^ payload));
  Resource_native.reset ();
  if host_kind = Lui_protocol.GenericHost || host_kind = Lui_protocol.SwiftUIHost then
    platform_request
      ("app-icons\n"
       ^ Js.Json.stringify
           (Js.Json.JObject
              (List.map (fun (name, svg) -> name, Js.Json.JString svg)
                 (Icons.app_icon_svgs ()))));
  (* Platform's request channel ("<op>\n<payload>") shares the same wire
     as Host's — clipboard-write, ui-state, etc. *)
  Platform.host_request := platform_request;
  let t0 = perf_ms () in
  ignore (Lui_app.start app);
  ignore (Lui_app.flush app);
  perf_mark "init.app" t0;
  let t1 = perf_ms () in
  Sdk_api.install ();
  Properties_view.install ();
  Editor_commands.install ();
  Editor_keys.install_once ();
  Menu_bar.install ();
  Menu_commands.install ();
  Asset_dom.install ();
  Router.init ();
  Rtc_flows.init ();
  perf_mark "init.installs" t1;
  boot window;
  take_patches ()

let initialize ?prefers_dark ?(window = Boot.Main) platform_code host_code payload =
  with_entry_lock (fun () ->
    initialize_unlocked ?prefers_dark ~window platform_code host_code payload)

(* NOTE: never Queue.clear pending_batches at entry — a systhread yield
   inside drain/dispatch (blocking daemon IO) can let another entry emit
   into the shared queue first; clearing here would drop those batches and
   skip a wire generation, which the host rejects as invalidBatch. *)
let dispatch_lui (event : Lui_protocol.event) =
  with_entry_lock (fun () ->
      let t0 = perf_ms () in
      (match !current_app with
       | Some app ->
           ignore (Lui_app.dispatch_event app event);
           perf_mark "dispatch_event" t0;
           let t1 = perf_ms () in
           ignore (Lui_app.flush app);
           perf_mark "flush" t1;
           maybe_autoload_plugins ();
       | None -> ());
      let t3 = perf_ms () in
      let out = take_patches_dbg "lui" in
      perf_mark "take_patches" t3;
      perf_mark "total" t0;
      out)

let appear node = dispatch_lui (Lui_protocol.Appear node)
let load node = dispatch_lui (Lui_protocol.Load node)

let press node = dispatch_lui (Lui_protocol.Press node)
let press_ex node modifiers =
  dispatch_lui (Lui_protocol.PressModifiers (node, modifiers))
let long_press node = dispatch_lui (Lui_protocol.LongPress node)

let text_changed node text =
  dispatch_lui (Lui_protocol.TextChanged (node, text))

let submit node = dispatch_lui (Lui_protocol.Submit node)
let dismiss node = dispatch_lui (Lui_protocol.Dismiss node)
let double_press node = dispatch_lui (Lui_protocol.DoublePress node)

let pointer_detail x y modifiers button target_class :
    Lui_protocol.pointer_detail =
  { x; y; modifiers; button; target_class }

let press_detail node x y modifiers button target_class =
  dispatch_lui
    (Lui_protocol.PressDetail
       (node, pointer_detail x y modifiers button target_class))

let pointer_down node x y modifiers button target_class =
  dispatch_lui
    (Lui_protocol.PointerDown
       (node, pointer_detail x y modifiers button target_class))

let pointer_up node x y modifiers button target_class =
  dispatch_lui
    (Lui_protocol.PointerUp
       (node, pointer_detail x y modifiers button target_class))

let pointer_move node x y modifiers button target_class =
  dispatch_lui
    (Lui_protocol.PointerMove
       (node, pointer_detail x y modifiers button target_class))

let pointer_cancel node x y modifiers button target_class =
  dispatch_lui
    (Lui_protocol.PointerCancel
       (node, pointer_detail x y modifiers button target_class))

let pointer_enter node = dispatch_lui (Lui_protocol.PointerEnter node)

let pointer_leave node = dispatch_lui (Lui_protocol.PointerLeave node)

let context_menu_press node x y modifiers button target_class =
  dispatch_lui
    (Lui_protocol.ContextMenuPress
       (node, pointer_detail x y modifiers button target_class))

let toggle_changed node checked =
  dispatch_lui (Lui_protocol.ToggleChanged (node, checked))

let toggle_changed_detail node checked modifiers =
  dispatch_lui (Lui_protocol.ToggleChangedDetail (node, checked, modifiers))

let radio_changed node = dispatch_lui (Lui_protocol.Change node)

let slider_changed node value =
  dispatch_lui (Lui_protocol.ValueChanged (node, value))

let scroll_completed node token outcome =
  dispatch_lui (Lui_protocol.ScrollCompleted (node, token, outcome))

let visible_range node first last =
  dispatch_lui (Lui_protocol.VisibleRange (node, first, last))

let virtual_window node generation first last pins =
  dispatch_lui (Lui_protocol.VirtualWindow (node, generation, first, last, pins))

let virtual_retention owner ticket receipt =
  dispatch_lui (Lui_protocol.VirtualRetention (owner, ticket, receipt))

let picked node payload =
  dispatch_lui (Lui_protocol.Picked (node, payload))

let navigate_previous node = dispatch_lui (Lui_protocol.NavigatePrevious node)
let navigate_next node = dispatch_lui (Lui_protocol.NavigateNext node)
let navigation_key node key shift =
  dispatch_lui (Lui_protocol.NavigationKey (node, key, shift))
let scroll_edges node at_start at_end =
  dispatch_lui (Lui_protocol.ScrollEdges (node, at_start, at_end))

let extension_event node identifier name values =
  with_entry_lock (fun () ->
      let t0 = perf_ms () in
      (match !current_app with
       | Some app -> (
           match
             Lui_runtime.extension_identifier (Lui_app.runtime app) node
           with
           | Some expected_identifier when identifier = expected_identifier ->
               ignore
                 (Lui_app.dispatch_event app
                    (Lui_protocol.ExtensionEvent
                       (node, identifier, name,
                        decode_extension_values values)));
               perf_mark "ext.dispatch" t0;
               let t1 = perf_ms () in
               ignore (Lui_app.flush app);
               Editor_actions.focus_pending ();
               ignore (Lui_app.flush app);
               perf_mark "ext.flush" t1
           | Some _ -> invalid_arg "Extension identifier does not match the mounted node"
           | None -> ())
       | None -> ());
      let t3 = perf_ms () in
      let out = take_patches_dbg "ext" in
      perf_mark "ext.take" t3;
      perf_mark "ext.total" t0;
      out)

let editor_model ?sink block_id =
  with_entry_lock (fun () ->
    match Option.bind sink Edit_view.standalone_editor with
    | Some editor -> Some (editor.read_model ())
    | None -> Editor_actions.edit_model block_id)

(* A standalone sink owns the shortcut even when the clipboard or selection
   is empty. Only a missing sink should fall through to document handlers. *)
let standalone_clipboard sink action ~read ~write =
  with_entry_lock (fun () ->
    Option.map (fun (editor : Edit_view.standalone_editor) ->
      (match action with
       | `Paste ->
         (match read () with
          | Some text when text <> "" -> editor.input (Edit_input.Insert text)
          | _ -> ())
       | `Copy | `Cut ->
         let model = editor.read_model () in
         Option.iter (fun (lo, hi) ->
           (* Cut must copy the full range that splice will remove. *)
           let lo, hi =
             if action = `Cut then
               Edit_model.snap_ref model lo ~forward:false,
               Edit_model.snap_ref model hi ~forward:true
             else lo, hi
           in
           let copied = write (String.sub model.source lo (hi - lo)) in
           if action = `Cut && copied then
             editor.input (Edit_input.Delete Del_selection))
           (Edit_model.selection_range model));
      Option.iter (fun app -> ignore (Lui_app.flush app)) !current_app;
      take_patches_dbg "standalone-clipboard")
      (Edit_view.standalone_editor sink))

let open_link_block_menu ~scope ~block_id ~ax ~atop ~abot =
  with_entry_lock (fun () ->
    (match !current_app, !(Popups_state.active) with
     | Some app, Some popups ->
         Popups_state.open_cm_link_block popups ~scope ~block_id ~ax ~atop ~abot;
         ignore (Lui_app.flush app)
     | _ -> ());
    take_patches_dbg "link-block-menu")

let enter_block_editor ~scope block_id =
  with_entry_lock (fun () ->
    Option.iter (fun app ->
      if not (Keyboard_capture.active ()) then begin
        Editor_actions.enter_edit ~scope block_id (-1);
        ignore (Lui_app.flush app)
      end) !current_app;
    take_patches_dbg "editor-entry")

let update_editor_model ?sink ?(typing = true) block_id update =
  with_entry_lock (fun () ->
      Option.iter (fun app ->
        (match Option.bind sink Edit_view.standalone_editor with
         | Some editor -> editor.update_model update
         | None ->
           let before_model = Editor_actions.edit_model block_id in
           let before = Option.map (fun (model : Edit_model.t) -> model.Edit_model.source)
               before_model in
           Editor_actions.update_model block_id update;
           (match before, Editor_state.editing () with
            | Some before, Some editing
              when editing.Editor_state.uuid = block_id
                && editing.Editor_state.buffer <> before
                && not (Editor_state.is_draft editing) ->
              Outliner_ops.schedule_save block_id editing.Editor_state.buffer;
              Popups_state.on_model_input ?before:before_model ~typing ~deleted:false block_id
            | _ -> ());
           ignore (Lui_app.flush app);
           ignore (Editor_actions.refresh_overlay block_id);
           Editor_actions.focus_pending ());
        ignore (Lui_app.flush app)) !current_app;
      take_patches_dbg "editor")

(* drain the Host mailbox on the app thread; called via the wakeup the
   OCaml side fired when async work completed *)
let pump () =
  with_entry_lock (fun () ->
      let t0 = perf_ms () in
      Host.drain_turn ();
      perf_mark "pump.drain" t0;
      let t1 = perf_ms () in
      (match !current_app with
       | Some app -> ignore (Lui_app.flush app)
       | None -> ());
      perf_mark "pump.flush" t1;
      let t3 = perf_ms () in
      let out = take_patches_dbg "pump" in
      perf_mark "pump.take" t3;
      perf_mark "pump.total" t0;
      out)

let prepare_window_close () =
  let open Promise_ext in
  let* () = Pdf.await_writes () in
  let* () = Worker_client.await_idle () in
  !(Editor_state.close_property_editor) ();
  let* () = Worker_client.await_idle () in
  (* Use the navigation barrier so input queued behind structural operations
     and saves still preparing their worker requests are also drained. *)
  let* () =
    Editor_actions.after_pending_input ~dismiss_drafts:false (fun () ->
      let* () = !(Editor_state.commit_route_draft) () in
      Worker_client.await_idle ())
  in
  (* The window can accept another annotation while editor saves drain. *)
  Pdf.await_writes ()

let pane_drop_target layout (leaf : Layout_model.leaf) hit =
  let open Layout_model in
  let editable page = not page.Model.page_recycled in
  let document uuid = match hit with
    | Some _ -> hit
    | None -> Option.map (fun id -> id, false) uuid in
  let journals () = match (Runtime.model ()).journals with
    | [page] when editable page -> document page.page_uuid
    | _ -> hit in
  if not (tiled (active layout)) && Layout_state.route_target layout = Some leaf.leaf_id then
    let model = Runtime.model () in
    match model.route, model.route_page with
    | Model.Home, _ | Model.Journals, _ -> journals ()
    | Model.Page "Recycle", _ -> None
    | (Model.Page _ | Model.Page_block _ | Model.Block_zoom _ | Model.Library), Some page
      when editable page -> document page.page_uuid
    | _ -> None
  else
    match Pane_items.find_item leaf.leaf_id with
    | Some item when editable item.page -> document item.uuid
    | None when leaf.payload = Home -> journals ()
    | _ -> None

(* Resolve the destination at mouse-up. A tool pane can own keyboard focus
   while an unrelated document is still the active route. *)
let enqueue_pane_drop ~pane hit content =
  with_entry_lock (fun () ->
    let open Layout_model in
    let ( let* ) = Option.bind in
    let destination =
      let* () = match content with
        | `Text (text, _) when String.trim text = "" -> None
        | _ -> Some () in
      let* st = !Layout_state.st_ref in
      let layout = Runtime.signal_get st.layout in
      let* leaf = find_leaf_in layout pane in
      match leaf.payload with
      | Home | Page _ | Anchored_page _ | Block _ when not (Ui_services.env_publishing ()) ->
          let* target, sibling = pane_drop_target layout leaf hit in
          Some (st, target, sibling)
      | _ -> None in
    Option.iter (fun (st, target, sibling) -> Host.enqueue (fun () ->
      Layout_state.focus st pane;
      match content with
      | `Png bytes ->
          Option.iter (fun (upload : Editor_actions.asset_upload) ->
            let upload = { upload with upload_target = target; upload_sibling = sibling;
              upload_empty = false } in
            Asset_dom.upload_png ~upload bytes)
            (Editor_actions.capture_asset_upload ~drop_target:target ())
      | `Text (text, source) ->
          let title, props =
            match source with
            | Some url when String.starts_with ~prefix:"https://" url ||
                            String.starts_with ~prefix:"http://" url ->
                text ^ "\n\n— " ^ url,
                [Wire.String "logseq.property.node/display-type", Wire.Keyword "quote"]
            | _ -> text, [] in
          let block = Wire.Map
            ([Wire.String "block/uuid", Wire.Uuid (Platform.random_uuid ());
              Wire.String "block/title", Wire.String title] @ props) in
          ignore (Outliner_ops.apply_and_refresh ~opts:(Outliner_ops.op_opts "insert-blocks")
            [Outliner_ops.insert_blocks ~bottom:(not sibling) [block] target ~sibling]))) destination;
    Option.is_some destination)

let enqueue_platform_event name payload =
  Host.enqueue (fun () -> Platform.emit_event name payload)

let enqueue_system_appearance ?(refresh = false) dark =
  Host.enqueue (fun () ->
    if refresh || Host.prefers_dark () <> dark then begin
      Host.set_dark dark;
      if Ui_services.theme_mode () = "system" then
        Settings_view.apply_theme_dom (if dark then "dark" else "light")
    end)

let platform_event payload =
  (* Swift -> OCaml event channel (window resize, appearance change,
     dom-op results, menu commands). Payload is "name\njson". *)
  match String.index_opt payload '\n' with
  | Some i ->
      let name = String.sub payload 0 i in
      let body =
        String.sub payload (i + 1) (String.length payload - i - 1)
      in
      let json =
        try Js.Json.parseExn body with _ -> Js.Json.JObject []
      in
      if name = "keychain-result" then
        let json = try Yojson.Safe.from_string body
          with Yojson.Json_error _ -> invalid_arg "Invalid keychain result encoding" in
        Platform.note_keychain_result json
      else if name = "clipboard-write-result" then
        Platform.note_clipboard_write (Yojson.Safe.from_string body)
      else if name = "navigate" then (
        let hash = match json with
          | Js.Json.JObject ["hash", Js.Json.JString hash]
            when String.starts_with ~prefix:"#/" hash -> hash
          | _ -> invalid_arg "Invalid native navigation target" in
        Host.enqueue (fun () -> Platform.set_location_hash hash))
      else if name = "window-close-request" then
        Host.enqueue (fun () ->
          let result ok error =
            platform_request ("window-close-result\n" ^ Yojson.Safe.to_string
              (`Assoc [ "ok", `Bool ok; "error", `String error ])) in
          ignore
            (Js.Promise.then_ (fun () -> result true ""; Js.Promise.resolve ())
               (prepare_window_close ())
             |> Js.Promise.catch (fun error ->
                  result false (Printexc.to_string error);
                  Js.Promise.resolve ())))
      else if name = "platform-error" then (
        let field key =
          match json with
          | Js.Json.JObject fields ->
              Option.get (Js.Json.decodeString (List.assoc key fields))
          | _ -> invalid_arg "Invalid native platform error" in
        let message = field "operation" ^ ": " ^ field "message" in
        Host.enqueue (fun () -> Toast.error message))
      else if name = "window-size" then (
        let f k =
          match json with
          | Js.Json.JObject kvs -> (
              match List.assoc_opt k kvs with
              | Some v -> Option.value (Js.Json.decodeNumber v) ~default:0.
              | None -> 0.)
          | _ -> 0.
        in
        let width = f "width" and height = f "height" in
        Host.enqueue (fun () ->
          Host.set_window_size width height;
          Platform.emit_event "resize" json))
      else if name = "window-titlebar" then (
        let invalid () = invalid_arg "Invalid native window titlebar insets" in
        let fields = match json with
          | Js.Json.JObject fields
            when List.sort String.compare (List.map fst fields) = ["height"; "left"; "right"] -> fields
          | _ -> invalid () in
        let inset key =
          match Js.Json.decodeNumber (List.assoc key fields) with
          | Some value when Float.is_finite value && value >= 0.
              && value < float_of_int max_int -> value
          | _ -> invalid () in
        let height = inset "height" and left = inset "left" and right = inset "right" in
        let top = if left > 0. || right > 0. then height else 0. in
        Host.enqueue (fun () ->
          Host.set_titlebar_left left;
          Host.set_titlebar_top top))
      else if name = "appearance" then (
        match json with
        | Js.Json.JObject kvs -> (
            match List.assoc_opt "dark" kvs with
            | Some v -> (
                match Js.Json.decodeBoolean v with
                | Some b -> Host.set_dark b
                | None -> ())
            | None -> ())
        | _ -> ())
      else if name = "native-performance-toggle" then
        Host.enqueue (fun () -> Host_metrics.toggle (); Runtime.flush ())
      else if name = "node-rect" then (
        if Dom_ext.note_node_rect json then
          Host.enqueue (fun () ->
            Editor_actions.focus_pending ();
            Editor_keys.on_native_node_rect ()))
      else if name = "node-natural-size" then (
        Dom_ext.note_node_natural_size json;
        match Dom_ext.num_prop "nodeId" json, Dom_ext.str_prop "url" json,
              Dom_ext.num_prop "width" json, Dom_ext.num_prop "height" json with
        | Some node, Some url, Some width, Some height ->
            Render_inline.image_loaded (int_of_float node) ~url
              ~width:(int_of_float width) ~height:(int_of_float height)
        | _ -> ())
      else if
        name = "caret-rect" || name = "selection-rects" || name = "offset-at"
        || name = "line-ranges" || name = "scroll-height"
      then Logseq_editor.note_measurement name json
      else if name = "clipboard-read" then (
        match json with
        | Js.Json.JObject fields ->
            let field name = List.assoc_opt name fields in
            (match field "text", field "logseq", field "error" with
             | Some (Js.Json.JString text), logseq, None ->
                 let logseq = match logseq with
                   | Some (Js.Json.JString logseq) -> Some logseq
                   | None -> None
                   | _ -> invalid_arg "Invalid clipboard-read result" in
                 Platform.note_clipboard_result
                   (Ok { Platform.text; logseq })
             | None, None, Some (Js.Json.JString message) ->
                 Platform.note_clipboard_result (Error (Failure message))
             | _ -> invalid_arg "Invalid clipboard-read result")
        | _ -> invalid_arg "Invalid clipboard-read result")
      else enqueue_platform_event name json
  | None -> ()

let document_event name payload =
  with_ordered_input_entry (fun () ->
    Platform.emit_event name (Js.Json.parseExn payload);
    let prevented = !Platform.default_prevented in
    (match !current_app with
     | Some app -> app_flush_checked app
     | None -> invalid_arg "Document event before application initialization");
    prevented, take_patches_dbg "document")

let json_number value = Yojson.Safe.to_string ~std:true (`Float value)

let live_editor_node (rt : Lui_runtime.application) uuid =
  Hashtbl.fold
    (fun node identifier found ->
      match found with
      | Some _ -> found
      | None ->
          if identifier = Editor_sink.identifier
             && ext_prop_string (extension_props rt node) "block-id" = Some uuid
          then Some node
          else None)
    rt.Lui_runtime.runtime_extension_nodes None

let keyboard_event node payload values =
  with_ordered_input_entry (fun () ->
    (* Document and conduit dispatch form one input transaction. Async
       completions must not remount the target between those phases. *)
    Platform.emit_event "keydown" (Js.Json.parseExn payload);
    let prevented = !Platform.default_prevented in
    Option.iter (fun app ->
      let rt = Lui_app.runtime app in
      (match Lui_runtime.extension_identifier rt node with
       | Some "logseq-editor" | None -> ()
       | Some _ -> invalid_arg "Keyboard target is not an editor conduit");
      let decoded = decode_extension_values values in
      let target =
        if prevented then None
        else
          match Editor_state.editing () with
          | Some editing -> (
              (* Structure work can replace the sink after the host chose
                 its key target. Route by editing identity rather than the
                 stale node id so the key still reaches the remounted sink. *)
              match live_editor_node rt editing.Editor_state.uuid with
              | Some live -> Some live
              | None -> (
                  match Lui_runtime.extension_identifier rt node with
                  | Some "logseq-editor" when Lui_runtime.node_live rt node -> Some node
                  | _ -> None))
          | None -> (
              match Lui_runtime.extension_identifier rt node with
              | Some "logseq-editor" -> Some node
              | _ -> None)
      in
      (match target with
       | Some target ->
         ignore (Lui_app.dispatch_event app
           (Lui_protocol.ExtensionEvent (target,"logseq-editor","key", decoded)))
       | None ->
           (* During a structure remount there may be no replacement sink
              yet. Apply the key through the editing session directly rather
              than dropping it; queued structure input preserves ordering. *)
           (match Editor_state.editing (), Edit_input.decode "key" decoded with
            | Some editing, Some input when not prevented ->
                Editor_keys.apply_input editing.Editor_state.uuid input
            | _ -> ()));
      ignore (Lui_app.flush app);
      (* A split can replace the editor before the next SDL event in
         this very poll. Publish its focus request with the new sink. *)
      if Option.is_some !Editor_state.pending_focus then begin
        Editor_actions.focus_pending ();
        ignore (Lui_app.flush app)
      end) !current_app;
    prevented, take_patches_dbg "keyboard")

let dispose () =
  with_entry_lock (fun () ->
    Agent_host.invalidate ();
    plugin_graph := None;
    Plugin_packages.shutdown ();
    Native_plugins.shutdown ();
    Daemon_client.dispose ();
    Native_backup.stop ();
    Editor_actions.cancel_clipboard_actions ();
    Platform.cancel_clipboard_writes ();
    Platform.cancel_keychain_requests ();
    Host.set_host_op Host.disconnected;
    Queue.clear pending_batches;
    (match !current_app with
     | Some app ->
         ignore (Lui_app.dispose app);
         invalidate_stale_snapshots (Lui_app.runtime app);
         current_app := None
     | None -> ());
    take_patches ())

let root_node () =
  match !current_app with
  | Some app -> Lui_app.root_node app
  | None -> 0

let resync _ =
  with_entry_lock (fun () ->
      let app = Option.get !current_app in
      ignore (Lui_app.flush app);
      Queue.clear pending_batches;
      Queue.add
        (Lui_runtime.resync_batch (Lui_app.runtime app)) pending_batches;
      take_patches ())
