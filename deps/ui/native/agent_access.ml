(* Keep authority in host closures. Context handles identify a snapshot only.
   A caller never supplies a window, graph, principal or permission set. *)
open Agent_contract
module J = Yojson.Safe

type principal = Chats of int | Mcp
type root = Whole_graph | Subtree of string
type pane = { id : int; kind : string; document : string option }
type snapshot = {
  window : string;
  generation : int;
  repo : string;
  workspace : int;
  focus : int;
  panes : pane list;
  selection : int * string list;
  revision : int;
  enabled : string list;
  plugin_panes : (string * int option) list;
  platform : string;
  theme : string;
  locale : string;
  version : string;
  layout : bool;
}
type grant = {
  principal : principal;
  binding : string * int * string * int;
  source : pane;
  permissions : permission list;
  root : root;
  live : bool Atomic.t;
  mutable context : (snapshot * string) option;
}

let binding s = s.window, s.generation, s.repo, s.workspace
let find_pane s id = List.find_opt (fun p -> p.id = id) s.panes
let allows g p = List.mem p g.permissions

let grant ~principal ~source ~permissions ~root s =
  if s.repo = "" || permissions = [] ||
    (List.mem Graph_write permissions && not (List.mem Graph_read permissions)) then reject Denied;
  let pane = match find_pane s source with
    | None -> reject Stale
    | Some p -> p in
  (match root with Subtree id when pane.document <> Some id || not (Wire.is_canonical_uuid_string id) -> reject Denied | _ -> ());
  { principal; binding = binding s; source = pane; root; permissions;
    live = Atomic.make true; context = None }

let revoke g = Atomic.set g.live false; g.context <- None

let check g s =
  if not (Atomic.get g.live) then reject Denied;
  if binding s <> g.binding || find_pane s g.source.id <> Some g.source ||
     (match g.principal with
      | Chats id -> not (List.mem "chats" s.enabled) ||
          not (List.exists (fun p -> p.id = id && p.kind = "chats") s.panes)
      | Mcp -> false)
  then (revoke g; reject Stale)

let context g s =
  check g s;
  match g.context with
  | Some (before, key) when before = s -> key
  | _ ->
      let key = Native_server_config.random_hex 16 in
      g.context <- Some (s, key);
      key

let require_current g s supplied =
  check g s;
  match g.context with
  | Some (before, key) when supplied = key && before = s -> ()
  | _ -> reject Stale

let visible g uuid =
  allows g Graph_read &&
    (match g.root with Whole_graph -> true | Subtree id -> id = uuid)

let document g pane = match pane.document with
  | Some uuid when visible g uuid -> `String uuid
  | _ -> `Null

let strings values = `List (List.map (fun s -> `String s) values)
let deadline_ms = 5000

let available ~implemented g s =
  List.filter (fun tool ->
    List.mem tool.op implemented && List.for_all (allows g) tool.permissions &&
    (match tool.op with
     | Focus | Open_page | Open_block -> s.layout
     | Plugin_actions | Open_plugin -> s.layout && s.plugin_panes <> []
     | Pages | Tags | Properties -> g.root = Whole_graph
     | _ -> true)) tools

let describe_access g s operations =
  `Assoc [
    "context", `String (context g s);
    "version", `Int version;
    "operations", `List (List.map describe operations);
    "scopes", strings (List.map scope g.permissions);
    "limits", `Assoc ["rows", `Int max_rows; "depth", `Int max_depth;
                       "bytes", `Int max_bytes; "milliseconds", `Int deadline_ms]]

let describe_context ~selection g s =
  let owner, selected = s.selection in
  let ids =
    if owner = g.source.id && allows g Graph_read then
      selection else [] in
  `Assoc [
    "context", `String (context g s);
    "version", `String s.version; "platform", `String s.platform;
    "locale", `String s.locale; "theme", `String s.theme;
    "workspaceId", `Int s.workspace; "focusedPaneId", `Int s.focus;
    "sourcePaneId", `Int g.source.id; "documentId", document g g.source;
    "selection", strings (List.take max_rows ids);
    "selectionTruncated", `Bool (owner = g.source.id && allows g Graph_read && List.compare_length_with selected max_rows > 0);
    "revision", `String (string_of_int s.revision); "corePlugins", strings s.enabled]

let panes g s =
  let row p = `Assoc ["paneId", `Int p.id; "kind", `String p.kind;
                         "documentId", document g p; "focused", `Bool (p.id = s.focus)] in
  `Assoc ["panes", `List (List.map row (List.take max_rows s.panes));
          "truncated", `Bool (List.length s.panes > max_rows)]

let plugin_actions s =
  let row (key, _) = `Assoc ["target", `String key; "effect", `String "openPane"] in
  `Assoc ["actions", `List (List.map row (List.take max_rows s.plugin_panes));
          "truncated", `Bool (List.length s.plugin_panes > max_rows)]

let authorize ~implemented g s name args =
  check g s;
  let tool = match List.find_opt (fun t -> t.name = name) tools with
    | Some t -> t | None -> reject Unsupported in
  if not (List.for_all (allows g) tool.permissions) then reject Denied;
  let operations = available ~implemented g s in
  if not (List.memq tool operations) then reject Unsupported;
  if String.length (J.to_string args) > max_input then reject Limit;
  validate tool.input args;
  (match tool.op with
   | Discover | Context | Insert | Tasks | Move | Upsert -> ()
   | _ -> require_current g s J.Util.(args |> member "context" |> to_string));
  tool, operations

let checked_output tool value =
  if String.length (J.to_string value) > max_bytes then reject Limit;
  (try validate tool.output value with Reject (Invalid _) -> reject Failed);
  value
