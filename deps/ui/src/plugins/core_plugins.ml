(* Built-ins are part of the application. Their graph preferences are
   independent of the switch for third-party plugin runtimes. *)
type id = Layout | Left_sidebar | Flashcards | Chats | Browser | Terminal | Native of string

type plugin = {
  id : id;
  key : string;
  label : string;
  description : string;
  config : string;
}

let catalog =
  [ { id = Layout; key = "layout"; label = "settings.core-plugins/layout";
      description = "settings.core-plugins/layout-desc"; config = "feature/enable-layout?" }
  ; { id = Left_sidebar; key = "left-sidebar"; label = "settings.core-plugins/left-sidebar";
      description = "settings.core-plugins/left-sidebar-desc"; config = "feature/enable-left-sidebar?" }
  ; { id = Flashcards; key = "cards"; label = "settings.features/enable-flashcards";
      description = "settings.core-plugins/flashcards-desc"; config = "feature/enable-flashcards?" }
  ; { id = Chats; key = "chats"; label = "settings.core-plugins/chats";
      description = "settings.core-plugins/chats-desc"; config = "feature/enable-chats?" }
  ; { id = Browser; key = "browser"; label = "settings.core-plugins/browser";
      description = "settings.core-plugins/browser-desc"; config = "feature/enable-browser?" }
  ; { id = Terminal; key = "terminal"; label = "settings.core-plugins/terminal";
      description = "settings.core-plugins/terminal-desc"; config = "feature/enable-terminal?" } ]

let native = Hashtbl.create 4

let register_native ~namespace ~key ~label ~description ~config ~requires ~title =
  let id = Native namespace in
  Hashtbl.replace native namespace ({id; key; label; description; config}, requires, title);
  id

let is_native namespace = Hashtbl.mem native namespace

let native_title namespace data =
  Option.map (fun (_, _, title) -> title data) (Hashtbl.find_opt native namespace)

let default_enabled = function Native _ -> false | _ -> true

let supported = function
  | Native key -> Platform.desktop && Hashtbl.mem native key
  | Layout | Left_sidebar | Flashcards -> true
  | Chats -> Platform.supports_chats ()
  | Browser | Terminal -> Platform.desktop

let available () =
  let extras = Hashtbl.fold (fun _ (plugin, _, _) acc -> plugin :: acc) native [] in
  List.filter (fun p -> supported p.id) (catalog @ extras)

let rec enabled id model =
  supported id &&
  match id with
  | Native key ->
      let plugin, requires, _ = Hashtbl.find native key in
      List.for_all (fun dep -> enabled dep model) requires &&
      Wire.get model.Model.graph_config plugin.config = Some (Wire.Bool true)
  | Left_sidebar -> Model.sidebar_enabled model
  | Flashcards -> Model.flashcards_enabled model
  | _ ->
      let plugin = List.find (fun p -> p.id = id) catalog in
      Wire.get model.Model.graph_config plugin.config <> Some (Wire.Bool false)

let name = function
  | Native key -> key
  | Left_sidebar -> "Left sidebar"
  | Chats -> "Chats"
  | Flashcards -> "Flashcards" | Browser -> "Browser" | Terminal -> "Terminal" | Layout -> "Layout"

let picker = Layout_model.Plugin ("logseq.split-search", None)
let chats = Layout_model.Plugin ("logseq.chats", None)
let cards = Layout_model.Plugin ("logseq.flashcards", None)

(* None is the Help menu. An empty Handbook path is the searchable index. *)
let help = Layout_model.Plugin ("logseq.handbook", None)
let handbook key = Layout_model.Plugin ("logseq.handbook", Some key)
let is_handbook = function Layout_model.Plugin ("logseq.handbook", _) -> true | _ -> false

let terminal_ids layout =
  let module L = Layout_model in
  let collect ids = function L.Terminal id -> id :: ids | _ -> ids in
  let visit ids (leaf : L.leaf) =
    List.fold_left (fun ids (h : L.hist) -> collect ids h.h_payload)
      (collect ids leaf.payload) (leaf.back @ leaf.fwd) in
  List.fold_left (fun ids (w : L.workspace) ->
    let ids = List.fold_left visit ids (L.workspace_leaves w) in
    List.fold_left (fun ids (f : L.floating) -> visit ids f.flo_leaf) ids w.floating)
    [] layout.L.workspaces

let sdk_pane key = Layout_model.Plugin ("logseq.sdk-pane", Some key)
let owns_pane = function
  | Layout_model.Plugin (key, _) when is_native key -> true
  | Layout_model.Plugin ("logseq.sdk-pane", Some _) -> true
  | payload -> is_handbook payload || payload = chats || payload = picker || payload = cards || Layout_model.is_tool_payload payload
