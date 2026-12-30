(* One wire vocabulary for the host, scoped MCP and model function tools.
   Schema validation runs in the host before a request reaches a handler. *)
module J = Yojson.Safe

type permission = App_read | Graph_read | Graph_write | Navigate
type operation =
  | Discover | Context | Panes | Focus | Plugin_actions | Open_plugin
  | Page | Block | Search | Pages | Tags | Properties
  | Open_page | Open_block
  | Insert | Tasks | Upsert | Move

let version = 1
let max_rows = 100
let max_bytes = 64 * 1024
let max_depth = 8
let max_input = 32 * 1024

let scope = function
  | App_read -> "app.read" | Graph_read -> "graph.read"
  | Graph_write -> "graph.write" | Navigate -> "app.navigate"

type shape =
  | Text of int | Uuid | Number of int * int | Flag | Choice of string list
  | Fields of (string * shape) list | Array of int * int * shape | Nullable of shape

type tool = {
  op : operation;
  name : string;
  description : Moji.t;
  permissions : permission list;
  input : shape;
  output : shape;
}

type error = Invalid of string | Unsupported | Denied | Stale | Missing
  | Limit | Conflict | Cancelled | Failed
exception Reject of error

let reject reason = raise (Reject reason)
let error = function
  | Invalid field -> "invalidArguments", "Check the schema at " ^ field
  | Unsupported -> "unsupported", "Refresh available capabilities."
  | Denied -> "denied", "Ask the user to check the grant and its source."
  | Stale -> "staleContext", "Refresh the context before continuing."
  | Missing -> "notFound", "Check the target UUID."
  | Limit -> "limitExceeded", "Reduce the query or request fewer blocks."
  | Conflict -> "conflict", "Refresh affected blocks and request a new preview."
  | Cancelled -> "cancelled", "The operation was cancelled."
  | Failed -> "unavailable", "The host could not complete the operation."

let failure reason =
  let code, recovery = error reason in
  `Assoc ["error", `Assoc ["code", `String code; "recovery", `String recovery]]

let rec schema shape : J.t =
  let kind name fields = `Assoc (("type", `String name) :: fields) in
  match shape with
  | Text n -> kind "string" ["minLength", `Int 1; "maxLength", `Int n]
  | Uuid -> kind "string" ["format", `String "uuid"]
  | Flag -> kind "boolean" []
  | Number (low, high) -> kind "integer" ["minimum", `Int low; "maximum", `Int high]
  | Choice values -> kind "string" ["enum", `List (List.map (fun s -> `String s) values)]
  | Fields fields ->
      kind "object" ["properties", `Assoc (List.map (fun (k, v) -> k, schema v) fields);
        "required", `List (List.map (fun (k, _) -> `String k) fields);
        "additionalProperties", `Bool false]
  | Array (minimum, maximum, t) -> kind "array"
      ["items", schema t; "minItems", `Int minimum; "maxItems", `Int maximum]
  | Nullable t -> `Assoc ["anyOf", `List [schema t; kind "null" []]]

let within_limit s max =
  let rec loop at left =
    if at = String.length s then true
    else if left = 0 then false
    else
      let scalar = String.get_utf_8_uchar s at in
      Uchar.utf_decode_is_valid scalar &&
      loop (at + Uchar.utf_decode_length scalar) (left - 1) in
  loop 0 max

let validate shape (json : J.t) =
  let rec check path shape value =
    match shape, value with
    | Uuid, `String uuid when Wire.is_canonical_uuid_string uuid -> ()
    | Text max, `String s when s <> "" && within_limit s max -> ()
    | Choice values, `String s when List.mem s values -> ()
    | Number (lo, hi), `Int i when i >= lo && i <= hi -> ()
    | Flag, `Bool _ | Nullable _, `Null -> ()
    | Nullable t, v -> check path t v
    | Fields fields, `Assoc pairs ->
        List.iter (fun (key, t) ->
          let path = path ^ "." ^ key in
          match List.assoc_opt key pairs with
          | None -> reject (Invalid path)
          | Some v -> check path t v) fields;
        if List.length fields <> List.length pairs then reject (Invalid path)
    | Array (minimum, maximum, t), `List items ->
        let count = List.length items in
        if count < minimum || count > maximum then reject (Invalid path);
        List.iteri (fun i -> check (Printf.sprintf "%s[%d]" path i) t) items
    | _ -> reject (Invalid path)
  in
  check "$" shape json

let id = Number (0, 2_147_483_647)
let handle = Text 128
let pane_shape = Fields [
  "paneId", id; "kind", Text 32; "documentId", Nullable Uuid; "focused", Flag ]
let pane_result = Fields ["workspaceId", id; "paneId", id]
let summary = Fields ["uuid", Uuid; "title", Nullable (Text max_bytes); "depth", Number (0,max_depth)]
let batch = Fields ["items", Array (0, max_rows, summary);
  "truncated", Nullable (Choice ["rows"; "bytes"; "depth"; "time"])]
let limits = Fields ["rows", id; "depth", id; "bytes", id; "milliseconds", id]
let metadata = Fields ["name", Text 48; "version", id; "scopes", Array (0, 4, Text 32)]
let receipt = Fields ["key", handle; "changed", Array (0, max_rows, Uuid); "revision", handle]

let tool_description tool = Moji.Utf8.to_string tool.description

let tools =
  let tool op name description permissions fields output =
    let fields = match op with
      | Discover | Context -> fields
      | _ -> ("context", handle) :: fields in
    let description = Result.get_ok (Moji.Utf8.of_string description) in
    { op; name; description; permissions; input = Fields fields; output }
  in
  let read op name description inputs =
    tool op name description [Graph_read] inputs batch in
  let open_document op name =
    tool op name "Open an authorized document in a pane or beside it."
      [Graph_read; Navigate] ["uuid", Uuid; "paneId", id; "split", Flag] pane_result in
  let change op name description fields =
    tool op name description [Graph_read; Graph_write] (("key", handle) :: fields) receipt in
  [tool Discover "listCapabilities" "Get the current context handle, granted scopes and limits." [] []
     (Fields ["context", handle; "version", id; "operations", Array (0, 32, metadata);
              "scopes", Array (0, 4, Text 32); "limits", limits]);
   tool Context "getAppContext" "Get the bound source pane, selection and focused pane." [App_read] []
     (Fields ["context", handle; "version", Text 128; "platform", Text 24;
       "locale", Text 64; "theme", Choice ["light"; "dark"]; "workspaceId", id;
       "focusedPaneId", id; "sourcePaneId", id; "documentId", Nullable Uuid;
       "selection", Array (0, max_rows, Uuid); "selectionTruncated", Flag;
       "revision", handle; "corePlugins", Array (0, 64, Text 80)]);
   tool Panes "listPanes" "List visible panes in the current workspace." [App_read] []
     (Fields ["panes", Array (0, max_rows, pane_shape); "truncated", Flag]);
   tool Focus "focusPane" "Focus a visible pane in this workspace." [App_read; Navigate]
     ["paneId", id] pane_result;
   tool Plugin_actions "listPluginActions" "List enabled plugin panes that explicitly allow navigation."
     [App_read; Navigate] []
     (Fields ["actions", Array (0, max_rows, Fields ["target", Text 193; "effect", Choice ["openPane"]]);
              "truncated", Flag]);
   tool Open_plugin "openPluginPane" "Focus an open plugin pane or add it beside the source pane."
     [App_read; Navigate] ["target", Text 193] pane_result;
   read Page "getPage" "Read the page and its descendants in outline order." ["uuid", Uuid];
   read Block "getBlock" "Read a block and its descendants in outline order." ["uuid", Uuid];
   read Search "searchBlocks" "Find blocks by text in the granted scope." ["query", Text 256];
   read Pages "listPages" "List accessible pages." [];
   read Tags "listTags" "List accessible tags." [];
   read Properties "listProperties" "List accessible properties." [];
   open_document Open_page "openPage"; open_document Open_block "openBlock";
   change Insert "insertBlockTree" "Append plain titles in preorder. Start depth at zero. Requires user approval."
     ["targetId", Uuid; "blocks", Array (1, max_rows, Fields ["title", Text 8192; "depth", Number (0,max_depth)])];
   change Tasks "createTasks" "Create unchecked TODO tasks under a page or block. Requires user approval."
     ["targetId", Uuid; "titles", Array (1, max_rows, Text 8192)];
   change Upsert "upsertNodes" "Create a page with null UUID or update a plain block title. Requires user approval."
     ["nodes", Array (1, max_rows, Fields ["uuid", Nullable Uuid; "title", Text 8192])];
   change Move "moveBlocks" "Preview moving blocks under a target. Requires user approval."
     ["targetId", Uuid; "blockIds", Array (1, max_rows, Uuid)] ]

let describe tool =
  `Assoc ["name", `String tool.name; "version", `Int version;
          "scopes", `List (List.map (fun p -> `String (scope p)) tool.permissions)]
