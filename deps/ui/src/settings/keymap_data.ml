(* Shortcut catalog shared by Keymap, command labels and global dispatch.
   Default bindings have one owner; category rows carry display metadata.
   Kept as embedded JSON literals decoded once at init — the OCaml
   list/record literals emitted a cons skeleton ~30x the size of the
   data itself. Wire shape:
     [ ["c", label] | ["s", label, title] ]
   Resolved keycaps already use the host's text representation; render
   them directly, including runtime Unicode bindings. *)

type binding =
  { kind : string  (* "combo" | "separate" *)
  ; data : string  (* normalized data-shortcut-binding value *)
  ; keys : string list
  }

type row =
  { label : string
  ; title : string (* "<:id>#<handler>" label-wrap title attr *)
  ; unset : bool   (* binding nil -> "Unset" status label *)
  ; bindings : binding list
  }

type item =
  | Category of string
  | Shortcut of row

let items_json = {|
[["c","Basics"],["s","Search commands",":command-palette/toggle#global-prevent-default"],["s","Copy (copies either selection, or block reference)",":editor/copy#editor-global"],["s","Copy selections as text",":editor/copy-text#editor-global"],["s","Cut",":editor/cut#editor-global"],["s","Indent block",":editor/indent#editor-global"],["s","Create new block",":editor/new-block#block-editing-only"],["s","New line in current block",":editor/new-line#block-editing-only"],["s","Outdent block",":editor/outdent#editor-global"],["s","Quick add",":editor/quick-add#global-prevent-default"],["s","Redo",":editor/redo#global-prevent-default"],["s","Select all blocks",":editor/select-all-blocks#global-prevent-default"],["s","Select parent block",":editor/select-parent#editor-global"],["s","Undo",":editor/undo#global-prevent-default"],["s","Search pages and blocks",":go/search#global-prevent-default"],["s","Search blocks in page",":go/search-in-page#global-prevent-default"],["s","Search themes",":go/search-themes#global-prevent-default"],["c","Navigation"],["s","Collapse",":editor/collapse-block-children#editor-global"],["s","Move cursor down / Select down",":editor/down#editor-global"],["s","Expand",":editor/expand-block-children#editor-global"],["s","Move cursor left / Open selected block at beginning",":editor/left#editor-global"],["s","Move cursor right / Open selected block at end",":editor/right#editor-global"],["s","Toggle expand/collapse",":editor/toggle-block-children#editor-global"],["s","Toggle open blocks (collapse or expand all blocks)",":editor/toggle-open-blocks#global-non-editing-only"],["s","Move cursor up / Select up",":editor/up#editor-global"],["s","Go to all graphs",":go/all-graphs#global-non-editing-only"],["s","Go to all pages",":go/all-pages#global-non-editing-only"],["s","Backwards",":go/backward#global-prevent-default"],["s","Toggle flashcards",":go/flashcards#global-non-editing-only"],["s","Forwards",":go/forward#global-prevent-default"],["s","New tab",":tabs/new#global-prevent-default"],["s","Next tab",":tabs/next#global-prevent-default"],["s","Previous tab",":tabs/prev#global-prevent-default"],["s","command.tabs/split",":tabs/split#global-prevent-default"],["s","command.tabs/next-pane",":tabs/next-pane#global-prevent-default"],["s","command.tabs/prev-pane",":tabs/prev-pane#global-prevent-default"],["s","Go to home",":go/home#global-non-editing-only"],["s","Go to journals",":go/journals#global-non-editing-only"],["s","Go to keyboard shortcuts",":go/keyboard-shortcuts#global-non-editing-only"],["s","Go to next journal",":go/next-journal#global-non-editing-only"],["s","Go to previous journal",":go/prev-journal#global-non-editing-only"],["s","Go to tomorrow",":go/tomorrow#global-non-editing-only"],["c","Block editing general"],["s","Backspace / Delete backwards",":editor/backspace#block-editing-only"],["s","Rotate the TODO state",":editor/cycle-todo#editor-global"],["s","Delete / Delete forwards",":editor/delete#block-editing-only"],["s","Escape editing",":editor/escape-editing#block-editing-only"],["s","Follow link under cursor",":editor/follow-link#block-editing-only"],["s","Indent block",":editor/indent#editor-global"],["s","Move block down",":editor/move-block-down#editor-global"],["s","Move block up",":editor/move-block-up#editor-global"],["s","Move blocks to",":editor/move-blocks#editor-global"],["s","Create new block",":editor/new-block#block-editing-only"],["s","New line in current block",":editor/new-line#block-editing-only"],["s","Open link in sidebar",":editor/open-link-in-sidebar#block-editing-only"],["s","Outdent block",":editor/outdent#editor-global"],["s","Zoom in editing block / Forwards otherwise",":editor/zoom-in#block-editing-only"],["s","Zoom out editing block / Backwards otherwise",":editor/zoom-out#block-editing-only"],["c","Block command editing"],["s","Backspace / Delete backwards",":editor/backspace#block-editing-only"],["s","Delete a word backwards",":editor/backward-kill-word#block-editing-only"],["s","Move cursor backward a word",":editor/backward-word#block-editing-only"],["s","Move cursor to the beginning of a block",":editor/beginning-of-block#block-editing-only"],["s","Delete entire block content",":editor/clear-block#block-editing-only"],["s","Copy a block embed pointing to the current block",":editor/copy-embed#block-editing-only"],["s","Move cursor to the end of a block",":editor/end-of-block#block-editing-only"],["s","Delete a word forwards",":editor/forward-kill-word#block-editing-only"],["s","Move cursor forward a word",":editor/forward-word#block-editing-only"],["s","Delete line after cursor position",":editor/kill-line-after#block-editing-only"],["s","Delete line before cursor position",":editor/kill-line-before#block-editing-only"],["s","Paste text into one block at point",":editor/paste-text-in-one-block-at-point#block-editing-only"],["s","Select content below",":editor/select-down#editor-global"],["s","Select content above",":editor/select-up#editor-global"],["c","Block selection (press Esc to quit selection)"],["s","Add comment",":editor/add-comment#global-non-editing-only"],["s","Add property",":editor/add-property#global-prevent-default"],["s","Add task deadline to selected block",":editor/add-property-deadline#global-non-editing-only"],["s","Add icon",":editor/add-property-icon#global-non-editing-only"],["s","Add task priority to selected block",":editor/add-property-priority#global-non-editing-only"],["s","Add task status to selected block",":editor/add-property-status#global-non-editing-only"],["s","Add reaction",":editor/add-reaction#global-non-editing-only"],["s","Delete selected blocks",":editor/delete-selection#editor-global"],["s","Edit selected block",":editor/open-edit#editor-global"],["s","Open selected block(s) in sidebar",":editor/open-selected-blocks-in-sidebar#editor-global"],["s","Select all blocks",":editor/select-all-blocks#global-prevent-default"],["s","Select block below",":editor/select-block-down#editor-global"],["s","Select block above",":editor/select-block-up#editor-global"],["s","Select parent block",":editor/select-parent#editor-global"],["s","Set tags for selected block(s)",":editor/set-tags#global-non-editing-only"],["s","Toggle display hidden properties",":editor/toggle-display-hidden-properties#global-non-editing-only"],["c","Formatting"],["s","Bold",":editor/bold#block-editing-only"],["s","Highlight",":editor/highlight#block-editing-only"],["s","HTML Link",":editor/insert-link#global-prevent-default"],["s","Italics",":editor/italics#block-editing-only"],["s","Strikethrough",":editor/strike-through#block-editing-only"],["c","Toggle"],["s","Toggle number list",":editor/toggle-number-list#global-prevent-default"],["s","Toggle open blocks (collapse or expand all blocks)",":editor/toggle-open-blocks#global-non-editing-only"],["s","Customize appearance",":ui/customize-appearance#global-non-editing-only"],["s","Toggle highlight recent blocks",":ui/highlight-recent-blocks#global-non-editing-only"],["s","Toggle whether to display brackets",":ui/toggle-brackets#global-prevent-default"],["s","Toggle Contents in sidebar",":ui/toggle-contents#global-prevent-default"],["s","Toggle help",":ui/toggle-help#global-non-editing-only"],["s","Toggle left sidebar",":ui/toggle-left-sidebar#global-non-editing-only"],["s","Toggle right sidebar",":ui/toggle-right-sidebar#global-non-editing-only"],["s","Toggle settings",":ui/toggle-settings#global-non-editing-only"],["s","Toggle between dark/light theme",":ui/toggle-theme#global-non-editing-only"],["s","Toggle wide mode",":ui/toggle-wide-mode#global-non-editing-only"],["c","Plugins"],["c","Others"],["s","Auto-complete: Choose selected item",":auto-complete/complete#auto-complete"],["s","Auto-complete: Cmd + Enter to choose selected item",":auto-complete/meta-complete#auto-complete"],["s","Auto-complete: Select next item",":auto-complete/next#auto-complete"],["s","Auto-complete: Select previous item",":auto-complete/prev#auto-complete"],["s","Auto-complete: Open selected item in sidebar",":auto-complete/shift-complete#auto-complete"],["s","Insert youtube timestamp",":editor/insert-youtube-timestamp#block-editing-only"],["s","Add a graph",":graph/add#editor-global"],["s","Export public graph pages as HTML",":graph/export-as-html#editor-global"],["s","Select graph to open",":graph/open#editor-global"],["s","Remove a graph",":graph/remove#editor-global"],["s","Export block EDN data",":misc/export-block-data#global-non-editing-only"],["s","Export graph's tags and properties EDN data",":misc/export-graph-ontology-data#global-non-editing-only"],["s","Export page EDN data",":misc/export-page-data#global-non-editing-only"],["s","Import EDN data",":misc/import-edn-data#global-non-editing-only"],["s","Add to/remove from favorites",":page/toggle-favorite#editor-global"],["s","PDF: Close current pdf doc",":pdf/close#pdf"],["s","PDF: Search text of current pdf doc",":pdf/find#pdf"],["s","PDF: Next page of current pdf doc",":pdf/next-page#pdf"],["s","PDF: Previous page of current pdf doc",":pdf/previous-page#pdf"],["s","Open publish dialog for current page",":publish/open-dialog#global-prevent-default"],["s","Rebuild search index",":search/re-index#global-prevent-default"],["s","Clear all in the right sidebar",":sidebar/clear#global-prevent-default"],["s","Closes the top item in the right sidebar",":sidebar/close-top#global-non-editing-only"],["s","Open today's page in the right sidebar",":sidebar/open-today-page#global-prevent-default"],["s","Clear all notifications",":ui/clear-all-notifications#global-non-editing-only"]]
|}

let jstr j =
  match Js.Json.decodeString j with
  | Some s -> s
  | None -> failwith "keymap_data: bad json"

let jarr j =
  match Js.Json.decodeArray j with
  | Some a -> a
  | None -> failwith "keymap_data: bad json"

type shortcut = Unbound | Disabled | Binds of string list

module Command_map = Map.Make (String)

let defaults_json = {|
[["command-palette/toggle",["mod+shift+p"]],["editor/copy",["mod+c"]],["editor/copy-text",["mod+shift+c"]],["editor/cut",["mod+x"]],["editor/indent",["tab"]],["editor/new-block",["enter"]],["editor/new-line",["shift+enter"]],["editor/outdent",["shift+tab"]],["editor/quick-add",["mod+e"]],["editor/redo",["mod+shift+z","mod+y"]],["editor/select-all-blocks",["mod+shift+a"]],["editor/select-parent",["mod+a"]],["editor/undo",["mod+z"]],["go/search",["mod+k"]],["go/search-in-page",["mod+shift+k"]],["go/search-themes",["mod+shift+i"]],["editor/collapse-block-children",["mod+up"]],["editor/down",["down","ctrl+n"]],["editor/expand-block-children",["mod+down"]],["editor/left",["left"]],["editor/right",["right"]],["editor/toggle-block-children",["mod+;"]],["editor/toggle-open-blocks",["t o"]],["editor/up",["up","ctrl+p"]],["go/all-graphs",["g shift+g"]],["go/all-pages",["g a"]],["go/backward",["mod+open-square-bracket"]],["go/flashcards",["g f","t c"]],["go/forward",["mod+close-square-bracket"]],["tabs/new",["mod+t"]],["tabs/next",["ctrl+tab","mod+shift+close-square-bracket"]],["tabs/prev",["ctrl+shift+tab","mod+shift+open-square-bracket"]],["tabs/split",["mod+\\"]],["tabs/next-pane",["mod+alt+right"]],["tabs/prev-pane",["mod+alt+left"]],["tabs/select-1",["mod+1"]],["tabs/select-2",["mod+2"]],["tabs/select-3",["mod+3"]],["tabs/select-4",["mod+4"]],["tabs/select-5",["mod+5"]],["tabs/select-6",["mod+6"]],["tabs/select-7",["mod+7"]],["tabs/select-8",["mod+8"]],["tabs/select-last",["mod+9"]],["go/home",["g h"]],["go/journals",["g j"]],["go/keyboard-shortcuts",["g s"]],["go/next-journal",["g n"]],["go/prev-journal",["g p"]],["go/tomorrow",["g t"]],["editor/backspace",["backspace"]],["editor/cycle-todo",["mod+enter"]],["editor/delete",["delete"]],["editor/escape-editing",null],["editor/follow-link",["mod+o"]],["editor/move-block-down",["mod+shift+down"]],["editor/move-block-up",["mod+shift+up"]],["editor/move-blocks",["mod+shift+m"]],["editor/open-link-in-sidebar",["mod+shift+o"]],["editor/zoom-in",["mod+.","mod+shift+."]],["editor/zoom-out",["mod+,"]],["editor/backward-kill-word",[]],["editor/backward-word",["ctrl+shift+b"]],["editor/beginning-of-block",[]],["editor/clear-block",["ctrl+l"]],["editor/copy-embed",["mod+shift+e"]],["editor/end-of-block",[]],["editor/forward-kill-word",["ctrl+w"]],["editor/forward-word",["ctrl+shift+f"]],["editor/kill-line-after",[]],["editor/kill-line-before",["ctrl+u"]],["editor/paste-text-in-one-block-at-point",["mod+shift+v"]],["editor/select-down",["shift+down"]],["editor/select-up",["shift+up"]],["editor/add-comment",["ctrl+space"]],["editor/add-property",["mod+p"]],["editor/add-property-deadline",["p d"]],["editor/add-property-icon",["p i"]],["editor/add-property-priority",["p p"]],["editor/add-property-status",["p s"]],["editor/add-reaction",["p r"]],["editor/delete-selection",["backspace","delete"]],["editor/open-edit",["enter"]],["editor/open-selected-blocks-in-sidebar",["shift+enter"]],["editor/select-block-down",["alt+down"]],["editor/select-block-up",["alt+up"]],["editor/set-tags",["p t"]],["editor/toggle-display-hidden-properties",["p a"]],["editor/bold",["mod+b"]],["editor/highlight",["mod+shift+h"]],["editor/insert-link",["mod+l"]],["editor/italics",["mod+i"]],["editor/strike-through",["mod+shift+s"]],["editor/toggle-number-list",["t n"]],["ui/customize-appearance",["c c"]],["ui/highlight-recent-blocks",["t h"]],["ui/toggle-brackets",["t b"]],["ui/toggle-contents",["alt+shift+c"]],["ui/toggle-help",["shift+/"]],["ui/toggle-left-sidebar",["t l"]],["ui/toggle-right-sidebar",["t r"]],["ui/toggle-settings",["t s","mod+,"]],["ui/toggle-theme",["t t"]],["ui/toggle-wide-mode",["t w"]],["auto-complete/complete",["enter"]],["auto-complete/meta-complete",["mod+enter"]],["auto-complete/next",["down","ctrl+n"]],["auto-complete/prev",["up","ctrl+p"]],["auto-complete/shift-complete",["shift+enter"]],["editor/insert-youtube-timestamp",["mod+shift+y"]],["graph/add",null],["graph/export-as-html",null],["graph/open",["alt+shift+g"]],["graph/remove",null],["misc/export-block-data",null],["misc/export-graph-ontology-data",null],["misc/export-page-data",null],["misc/import-edn-data",null],["page/toggle-favorite",["mod+shift+f"]],["pdf/close",["alt+x"]],["pdf/find",["alt+f"]],["pdf/next-page",["alt+n"]],["pdf/previous-page",["alt+p"]],["publish/open-dialog",["mod+m"]],["search/re-index",["mod+c mod+s"]],["sidebar/clear",["mod+c mod+c"]],["sidebar/close-top",["c t"]],["sidebar/open-today-page",["mod+shift+j"]],["ui/clear-all-notifications",null],["graph/db-add",[]],["ui/toggle-document-mode",["t d"]],["ui/select-theme-color",["t i"]],["ui/goto-plugins",["t p"]],["dev/show-block-data",null],["dev/show-block-ast",null],["dev/show-page-data",null],["dev/validate-db",null],["dev/recompute-checksum",null],["dev/export-client-ops-sqlite",null],["dev/gc-graph",null],["dev/rtc-stop",null],["dev/rtc-start",null],["dev/performance-debug",null],["cards/toggle-answers",["s"]],["cards/again",["1"]],["cards/hard",["2"]],["cards/good",["3"]],["cards/easy",["4"]]]
|}

let default_shortcuts =
  Array.fold_left
    (fun result entry ->
      match jarr entry with
      | [| id; value |] ->
          let binding =
            match Js.Json.decodeNull value with
            | Some _ -> Unbound
            | None ->
                (match Array.to_list (Array.map jstr (jarr value)) with
                 | [] -> Disabled
                 | bindings -> Binds bindings)
          in
          Command_map.add (jstr id) binding result
      | _ -> invalid_arg "Keymap_data: invalid default shortcut")
    Command_map.empty (jarr (Js.Json.parseExn defaults_json))

let non_mac_default_shortcuts =
  List.fold_left
    (fun result (id, bindings) -> Command_map.add id (Binds bindings) result)
    default_shortcuts
    [ "editor/clear-block", ["alt+l"]
    ; "editor/kill-line-before", ["alt+u"]
    ; "editor/kill-line-after", ["alt+k"]
    ; "editor/beginning-of-block", ["alt+a"]
    ; "editor/end-of-block", ["alt+e"]
    ; "editor/forward-word", ["alt+f"]
    ; "editor/backward-word", ["alt+b"]
    ; "editor/forward-kill-word", ["alt+d"]
    ; "editor/backward-kill-word", ["alt+w"]
    ; "editor/move-block-up", ["alt+shift+up"]
    ; "editor/move-block-down", ["alt+shift+down"]
    ; "editor/zoom-in", ["alt+right"]
    ; "editor/zoom-out", ["alt+left"]
    ; "editor/add-property", ["ctrl+alt+p"]
    ; "go/search-themes", ["alt+shift+i"]
    ; "sidebar/open-today-page", ["alt+shift+j"]
    ; "ui/toggle-settings", ["t s"]
    ; "editor/quick-add", ["mod+alt+e"]
    ]

let quick_capture_id = "window/quick-capture"

type global_hotkey = { modifiers : int; key : string }

let quick_capture_support = ref None
let quick_capture_enabled () = Option.is_some !quick_capture_support

let default_shortcut id =
  match id with
  | "editor/quick-add" when Platform.desktop -> Unbound
  | "tabs/close" -> Binds ["mod+w"]
  | "window/close" -> Binds ["mod+shift+w"]
  | "window/quick-capture" -> Binds ["mod+shift+l"]
  | "editor/copy-page-url" -> Unbound
  | _ -> Command_map.find id
    (if Ui_services.env_is_mac () then default_shortcuts
     else non_mac_default_shortcuts)
let user_shortcuts = ref Command_map.empty
let has_custom_shortcuts () = not (Command_map.is_empty !user_shortcuts)
let shortcut_revision = ref 0
let revision () = !shortcut_revision
let shortcut_listeners : (int -> unit) list ref = ref []

let on_shortcuts_changed ?scope notify =
  shortcut_listeners := notify :: !shortcut_listeners;
  Option.iter (fun scope -> Signal.on_dispose scope (fun () ->
    shortcut_listeners := List.filter (fun listener -> listener != notify) !shortcut_listeners)) scope

exception Invalid_shortcut_entry

let invalid_shortcuts_warning_reported = ref false

let report_invalid_preference key =
  if not !invalid_shortcuts_warning_reported then begin
    invalid_shortcuts_warning_reported := true;
    Toast.warning_when_ready (I18n.tf "settings.preference/invalid-ignored" [ key ])
  end

let parse_user_shortcuts wire =
  let invalid = ref false in
  let entries =
    match wire with
    | Wire.Map entries -> entries
    | _ -> invalid := true; []
  in
  let stroke = function
    | Wire.String value when String.trim value <> "" ->
        String.lowercase_ascii (String.trim value)
    | _ -> raise Invalid_shortcut_entry
  in
  let configured =
    List.fold_left
      (fun result (key, value) ->
         match value with
         | Wire.Nil -> result
         | _ -> (
             try
               let id =
                 match key with
                 | Wire.Keyword id | Wire.String id -> id
                 | _ -> raise Invalid_shortcut_entry
               in
               match value with
               | Wire.Bool false -> Command_map.add id Disabled result
               | Wire.String _ -> Command_map.add id (Binds [ stroke value ]) result
               | Wire.Array values | Wire.List values ->
                   let binding =
                     match List.map stroke values with
                     | [] -> Disabled
                     | bindings -> Binds bindings
                   in
                   Command_map.add id binding result
               | _ -> raise Invalid_shortcut_entry
             with Invalid_shortcut_entry ->
               invalid := true;
               result))
      Command_map.empty entries
  in
  configured, !invalid

let parse_stored_shortcuts text =
  try parse_user_shortcuts (Edn.parse text)
  with Edn.Parse_error _ -> Command_map.empty, true

let profile_shortcuts = ref None

let read_storage = ref (fun () ->
  let configured, invalid = match Ui_services.storage_get "ls-shortcuts" with
    | None -> Command_map.empty, false
    | Some value -> parse_stored_shortcuts value in
  configured, invalid, None)

let reload_shortcuts () =
  let configured, invalid, profile = !read_storage () in
  profile_shortcuts := profile;
  if invalid then report_invalid_preference "ls-shortcuts";
  if not (Command_map.equal (=) configured !user_shortcuts) then begin
    user_shortcuts := configured;
    incr shortcut_revision;
    List.iter (fun notify -> notify !shortcut_revision) !shortcut_listeners
  end

let strokes ~mac value =
  String.split_on_char ' ' value |> List.filter ((<>) "")
  |> List.map (fun stroke ->
      String.split_on_char '+' stroke
      |> List.map (function
        | "mod" -> if mac then "meta" else "ctrl"
        | "cmd" | "command" -> "meta"
        | "control" -> "ctrl"
        | "option" -> "alt"
        | key -> key)
      |> String.concat "+")

let canonical_binding binding =
  strokes ~mac:(Ui_services.env_is_mac ()) binding |> List.map Keymap_record.canonical

let same_binding a b = canonical_binding a = canonical_binding b

let shortcut_in configured id =
  match Command_map.find_opt id configured with
  | Some binding -> binding
  | None when id = "tabs/close" ->
      (match default_shortcut id, Command_map.find_opt "window/close" configured with
       | Binds [key], Some (Binds keys) when List.exists (same_binding key) keys -> Disabled
       | default, _ -> default)
  | None -> default_shortcut id

let effective_shortcut id = shortcut_in !user_shortcuts id

let tooltip_keys id =
  match effective_shortcut id with
  | Unbound | Disabled | Binds [] -> ""
  | Binds (binding :: _) ->
      String.split_on_char ' ' binding
      |> List.concat_map Keymap_record.keycaps
      |> String.concat " "

let tooltip_attrs id =
  let binding = match effective_shortcut id with
    | Binds (binding :: _) -> binding
    | Unbound | Disabled | Binds [] -> "" in
  let keys = tooltip_keys id in
  ["data-tooltip-shortcut", "true"; "data-tooltip-binding", binding]
  @ (if keys = "" then [] else ["data-tooltip-keys", keys])

let command_id title =
  let title = String.sub title 1 (String.length title - 1) in
  match String.index_opt title '#' with
  | Some index -> String.sub title 0 index
  | None -> title

let binding_of_data ~mac value =
  let strokes = strokes ~mac value in
  let data = String.concat " " strokes in
  let combo = List.exists (fun stroke -> String.contains stroke '+') strokes in
  let kind = if combo && List.length strokes > 1 then "chord"
    else if combo then "combo" else "separate" in
  let keys = if kind = "chord" then []
    else List.concat_map (fun stroke ->
        if stroke = "shift+/" then ["?"] else Keymap_record.keycaps stroke) strokes in
  { kind; data; keys }

let row_with_shortcut ~mac row = function
  | Unbound -> { row with unset = true; bindings = [] }
  | Disabled -> { row with unset = false; bindings = [] }
  | Binds bindings ->
      { row with unset = false; bindings = List.map (binding_of_data ~mac) bindings }

let custom row = Command_map.mem (command_id row.title) !user_shortcuts

let quick_capture_hotkey binding =
  match !quick_capture_support, canonical_binding binding with
  | Some supports_key, [stroke] ->
      let modifiers, keys = String.split_on_char '+' stroke
        |> List.fold_left (fun (mods, keys) -> function
            | "meta" -> mods lor 1, keys
            | "ctrl" -> mods lor 2, keys
            | "alt" -> mods lor 4, keys
            | "shift" -> mods lor 8, keys
            | key -> mods, key :: keys) (0, []) in
      (match keys with
       | [key] when modifiers land 7 <> 0 && supports_key key ->
           Some { modifiers; key }
       | _ -> None)
  | _ -> None

let effective_quick_capture_hotkey () =
  match effective_shortcut quick_capture_id with
  | Binds [binding] -> quick_capture_hotkey binding
  | _ -> None

let stroke ~key ~meta ~ctrl ~shift ~alt =
  let normalized = Shortcut_key.normalize key in
  let shift = shift || ((meta || ctrl) && String.length key = 1 && key <> normalized) in
  let normalized = match normalized with
    | "arrowup" -> "up" | "arrowdown" -> "down"
    | "arrowleft" -> "left" | "arrowright" -> "right"
    | " " -> "space" | "[" -> "open-square-bracket" | "]" -> "close-square-bracket"
    | key -> key in
  String.concat "+"
    ((if ctrl then ["ctrl"] else []) @ (if meta then ["meta"] else [])
     @ (if alt then ["alt"] else []) @ (if shift then ["shift"] else []) @ [normalized])

let matches_key id ~key ~meta ~ctrl ~shift ~alt =
  let stroke = stroke ~key ~meta ~ctrl ~shift ~alt in
  match effective_shortcut id with
  | Binds bindings -> List.exists (fun binding -> same_binding binding stroke) bindings
  | _ -> false

type chord = { mutable sequence : string list; mutable time : float; mutable version : int }
type key_match = No_match | Prefix | Command of string

let chord () = {sequence = []; time = 0.; version = -1}
let reset_chord chord = chord.sequence <- []

let match_key ?timeout_ms chord ~ids ~key ~meta ~ctrl ~shift ~alt =
  if List.mem key [""; "Shift"; "Control"; "Alt"; "Meta"; "CapsLock"; "Dead"] then No_match
  else
    let now = Ui_services.time_now () in
    let elapsed = now -. chord.time in
    let expired = match timeout_ms with
      | Some limit -> elapsed >= limit
      | None -> elapsed > 1000. in
    if chord.version <> revision () || expired then reset_chord chord;
    chord.version <- revision ();
    let stroke = canonical_binding (stroke ~key ~meta ~ctrl ~shift ~alt) in
    let table = List.concat_map (fun id -> match effective_shortcut id with
      | Binds bindings -> List.map (fun binding -> id, canonical_binding binding) bindings
      | _ -> []) ids in
    let rec prefix a b = match a, b with
      | [], _ -> true | x :: xs, y :: ys when x = y -> prefix xs ys | _ -> false in
    let candidate = chord.sequence @ stroke in
    let candidate = if List.exists (fun (_, binding) -> prefix candidate binding) table
      then candidate else stroke in
    let longer = List.exists (fun (_, binding) -> candidate <> binding && prefix candidate binding) table in
    chord.sequence <- (if longer then candidate else []);
    chord.time <- now;
    match List.find_opt (fun (_, binding) -> binding = candidate) table with
    | Some (id, _) -> Command id
    | None -> if longer then Prefix else No_match

let match_event ?(editing = false) chord ~ids ev =
  if ev.Ui_services.composing || ev.Ui_services.default_prevented
     || (editing && Shortcut_key.text_event ev) then
    (reset_chord chord; No_match)
  else
    match_key chord ~ids ~key:(Option.value ev.key ~default:"")
      ~meta:ev.meta ~ctrl:ev.ctrl ~shift:ev.shift ~alt:ev.alt

let encode_changes ~inherited configured changes =
  let binding_set bindings =
    List.map canonical_binding bindings |> List.sort_uniq compare
  in
  let configured = List.fold_left (fun configured (id, binding) ->
    (match binding with
     | Some (Binds values) when id = quick_capture_id && quick_capture_enabled () ->
         if (match values with [value] -> Option.is_none (quick_capture_hotkey value) | _ -> true)
         then invalid_arg "Keymap_data: invalid global shortcut"
     | _ -> ());
    let matches_default = function
      | Binds bindings ->
          (match default_shortcut id with
           | Binds defaults -> binding_set bindings = binding_set defaults
           | Unbound | Disabled -> false)
      | Unbound | Disabled -> false
    in
    match binding with
    | None -> Command_map.remove id configured
    | Some binding when matches_default binding && Wire.get inherited id = None ->
        Command_map.remove id configured
    | Some binding -> Command_map.add id binding configured)
      configured changes
  in
  let entries = Command_map.bindings configured |> List.map (fun (id, binding) ->
      Wire.Keyword id,
      match binding with
      | Unbound -> Wire.Nil
      | Disabled -> Wire.Bool false
      | Binds bindings -> Wire.Array (List.map (fun value -> Wire.String value) bindings)) in
  Wire.Map entries

(* Native windows share one profile. The host holds the file lock across
   the reload, conflict calculation and write, including the undo snapshot. *)
type bindings = (Command_map.key * shortcut option) list
type patch = (Command_map.key * Wire.t option * Wire.t option) list
type sources = { repo : string; global : patch; graph : patch }
type snapshot = Local of bindings | Scoped of sources
type compute = inherited:Wire.t -> shortcut Command_map.t -> Wire.t * bindings

let update_storage = ref (fun ~restore:_ ~on_saved (compute : compute) ->
  let data, previous = compute ~inherited:(Wire.Map []) !user_shortcuts in
  Ui_services.storage_set "ls-shortcuts" (Edn.to_string data);
  on_saved (Local previous))

let edit_shortcuts ?expected ?restore ~on_saved make_changes =
  reload_shortcuts ();
  Option.iter (fun rev -> if rev <> revision () then
    invalid_arg "Cannot undo a stale shortcut change") expected;
  !update_storage ~restore ~on_saved:(fun snapshot ->
    reload_shortcuts ();
    on_saved snapshot) (fun ~inherited configured ->
      let changes = make_changes configured in
      let previous = List.map (fun (id, _) -> id, Command_map.find_opt id configured) changes in
      encode_changes ~inherited configured changes, previous)

let save_shortcuts changes =
  edit_shortcuts ~on_saved:ignore (fun _ -> changes)

let undo_shortcuts ?expected ?(on_saved=ignore) snapshot =
  match snapshot with
  | Local previous -> edit_shortcuts ?expected ~on_saved (fun _ -> previous)
  | Scoped sources -> edit_shortcuts ?expected ~restore:sources ~on_saved (fun _ -> [])

let decode_item j =
  let a = jarr j in
  match jstr a.(0) with
  | "c" -> Category (jstr a.(1))
  | "s" ->
      let row = { label = jstr a.(1); title = jstr a.(2); unset = false; bindings = [] } in
      Shortcut row
  | _ -> failwith "keymap_data: item"

let items : item list =
  Array.to_list
    (Array.map decode_item (jarr (Js.Json.parseExn items_json)))

(* Master registers these under shortcut.handler/global-non-editing-only
   but omits them from *category Keymap lists. Bindings stay active;
   Settings → Keymap does not show them. *)
let hidden_handler_rows : row list =
  [ { label = "command.ui/toggle-document-mode"
    ; title = ":ui/toggle-document-mode#global-non-editing-only"
    ; unset = false; bindings = [] }
  ; { label = "command.ui/goto-plugins"
    ; title = ":ui/goto-plugins#global-non-editing-only"
    ; unset = false; bindings = [] }
  ; { label = "command.ui/select-theme-color"
    ; title = ":ui/select-theme-color#global-non-editing-only"
    ; unset = false; bindings = [] }
  ]

let resolve_items ?(configured = !user_shortcuts) ~mac base =
  List.map (function
    | Category _ as item -> item
    | Shortcut row -> Shortcut (row_with_shortcut ~mac
        row (shortcut_in configured (command_id row.title)))) base

let cached_items = ref None

let current_items () =
  let mac = Ui_services.env_is_mac () in
  match !cached_items with
  | Some (revision, platform_mac, items)
    when revision = !shortcut_revision && platform_mac = mac -> items
  | _ ->
      let items = match items with
        | Category "Basics" :: rest when quick_capture_enabled () ->
            Category "Global" :: Shortcut { label = "command.window/quick-capture";
              title = ":window/quick-capture#system-global"; unset = false; bindings = [] } :: Category "Basics" :: rest
        | _ -> items in
      let items = items @ if Platform.desktop then List.map (fun (id, handler) ->
          Shortcut {label = "command." ^ id; title = ":" ^ id ^ "#" ^ handler;
            unset = false; bindings = []})
          ["tabs/close", "global-prevent-default";
           "window/close", "global-prevent-default";
           "editor/copy-page-url", "global-non-editing-only"] else [] in
      let resolved = resolve_items ~mac items in
      cached_items := Some (!shortcut_revision, mac, resolved);
      resolved

(* Keymap UI catalog + handler-only rows used by chord dispatch. *)
let dispatch_items () =
  let mac = Ui_services.env_is_mac () in
  current_items ()
  @ resolve_items ~mac (List.map (fun row -> Shortcut row) hidden_handler_rows)

type filter = All | Custom | Unset | Disabled

let disabled row =
  not row.unset && row.bindings = []

let accepts filter row =
  match filter with
  | All -> true
  | Custom -> custom row
  | Unset -> row.unset
  | Disabled -> disabled row

module Command_set = Set.Make (String)

let unique_rows items =
  let _, rows =
    List.fold_left
      (fun (seen, rows) -> function
        | Shortcut row when not (Command_set.mem row.title seen) ->
            (Command_set.add row.title seen, row :: rows)
        | _ -> (seen, rows))
      (Command_set.empty, []) items
  in
  List.rev rows

let rec binding_prefix a b = match a, b with
    | [], _ -> true
    | x :: xs, y :: ys when x = y -> binding_prefix xs ys
    | _ -> false

let bindings_overlap a b =
  let a, b = canonical_binding a, canonical_binding b in
  a <> [] && b <> [] && (binding_prefix a b || binding_prefix b a)

let handler row =
  match String.index_opt row.title '#' with
  | Some index -> String.sub row.title (index + 1) (String.length row.title - index - 1)
  | None -> invalid_arg "Keymap_data: shortcut has no handler"

let global_handler = function
  | "editor-global" | "block-editing-only" | "global-non-editing-only"
  | "global-prevent-default" | "misc" -> true
  | _ -> false

let cached_handlers = ref None

let command_handler id =
  let items = current_items () in
  let handlers = match !cached_handlers with
    | Some (source, handlers) when source == items -> handlers
    | _ ->
        let handlers = Hashtbl.create 128 in
        dispatch_items () |> unique_rows |> List.iter (fun row ->
          let id = command_id row.title in
          if not (Hashtbl.mem handlers id) then Hashtbl.add handlers id (handler row));
        cached_handlers := Some (items, handlers);
        handlers in
  Hashtbl.find_opt handlers id

let coactive a b =
  let editing = function "editor-global" | "block-editing-only" -> true | _ -> false in
  not ((editing a && b = "global-non-editing-only")
       || (editing b && a = "global-non-editing-only"))

type conflicts = { exact : row list; prefix : row list; cross_context : row list }

let bindings_in configured id = match shortcut_in configured id with Binds bindings -> bindings | _ -> []

let binding_conflicts_in ?profile configured id binding =
  let items = dispatch_items () in
  let rows = unique_rows (if configured == !user_shortcuts then items
    else resolve_items ~mac:(Ui_services.env_is_mac ()) ~configured items) in
  let group = handler (List.find (fun row -> command_id row.title = id) rows) in
  let same_context other =
    group = "system-global" || other = "system-global"
    || group = other || (group = "pdf" && other = "global-prevent-default")
    || (global_handler group && global_handler other && coactive group other)
  in
  let candidate = canonical_binding binding in
  List.fold_right (fun row result ->
    if candidate = [] || command_id row.title = id then result
    else
      let other = handler row in
      (* Preview both scopes before accepting a reassignment. Each write
         still computes changes against its own bindings only. *)
      let bound predicate =
        List.exists (fun shortcut -> predicate binding shortcut.data) row.bindings ||
        Option.exists (fun global ->
          List.exists (predicate binding) (bindings_in global (command_id row.title))) profile in
      let exact = bound same_binding in
      if exact && same_context other then { result with exact = row :: result.exact }
      else if exact && not (global_handler group && global_handler other)
      then { result with cross_context = row :: result.cross_context }
      else if (group = other || group = "system-global" || other = "system-global")
        && bound bindings_overlap
      then { result with prefix = row :: result.prefix }
      else result) rows { exact = []; prefix = []; cross_context = [] }

let binding_conflicts id binding = binding_conflicts_in ?profile:!profile_shortcuts !user_shortcuts id binding

let conflicting_rows id binding =
  let conflicts = binding_conflicts id binding in
  conflicts.exact @ conflicts.prefix

let bindings id = bindings_in !user_shortcuts id

let already_bound id binding =
  let candidate = canonical_binding binding in
  List.exists (fun value ->
    let sequence = canonical_binding value in
    sequence = candidate || match sequence, candidate with
      | [head], first :: _ | first :: _, [head] -> head = first
      | _ -> false) (bindings id)

let custom_binding_exists binding =
  Command_map.exists (fun id _ -> already_bound id binding) !user_shortcuts

let binding_value values : shortcut option =
  Some (match values with [] -> Disabled | bindings -> Binds bindings)

let remove_binding ?(on_saved=ignore) id value =
  edit_shortcuts ~on_saved (fun configured ->
    let before = bindings_in configured id in
    let after = List.filter (fun other -> not (same_binding value other)) before in
    if before = after then [] else [id, binding_value after])

let reassign_binding ?(on_saved=ignore) id value =
  if canonical_binding value = [] then invalid_arg "Keymap_data: empty shortcut";
  edit_shortcuts ~on_saved (fun configured ->
    let conflicts = (binding_conflicts_in configured id value).exact in
    let changes = List.map (fun row ->
        let peer = command_id row.title in
        peer, binding_value (List.filter (fun binding -> not (same_binding value binding))
          (bindings_in configured peer))) conflicts in
    let previous = if id = quick_capture_id then [] else bindings_in configured id in
    if List.exists (same_binding value) previous then changes
    else (id, Some (Binds (previous @ [value]))) :: changes)

let reset_binding ?(on_saved=ignore) id =
  edit_shortcuts ~on_saved (fun configured ->
    let defaults = match default_shortcut id with Binds values -> values | _ -> [] in
    let peers = List.concat_map (fun value -> (binding_conflicts_in configured id value).exact) defaults
      |> List.sort_uniq (fun a b -> String.compare a.title b.title) in
    let changes = List.filter_map (fun row ->
        let peer = command_id row.title in
        let peer_defaults = match default_shortcut peer with Binds values -> values | _ -> [] in
        let strip value = List.exists (same_binding value) defaults
          && not (List.exists (same_binding value) peer_defaults) in
        let before = bindings_in configured peer in
        let after = List.filter (fun value -> not (strip value)) before in
        if before = after then None else Some (peer, binding_value after)) peers in
    (id, None) :: changes)

let command_name row =
  let title = String.sub row.title 1 (String.length row.title - 1) in
  let id =
    match String.index_opt title '#' with
    | Some index -> String.sub title 0 index
    | None -> title
  in
  match String.rindex_opt id '/' with
  | Some index -> String.sub id (index + 1) (String.length id - index - 1)
  | None -> id

let query_items ~query ~label =
  let query = String.trim query in
  let by_key =
    if String.contains query '+' then
      Some (String.lowercase_ascii query |> String.split_on_char '+'
        |> List.map String.trim |> String.concat "+")
    else None in
  let flush category rows result =
    let rows = List.rev rows in
    let rows =
      match by_key with
      | Some key -> List.filter (fun row -> List.exists (fun b -> same_binding key b.data) row.bindings) rows
      | None when query = "" -> rows
      | None ->
        Fuzzy.fuzzy_search ~limit:max_int
          ~extract:(fun row -> command_name row ^ " " ^ label row)
          rows query
    in
    match (category, rows) with
    | Some category, _ when query = "" || rows <> [] ->
        List.rev_append
          (Category category :: List.map (fun row -> Shortcut row) rows)
          result
    | _ -> result
  in
  let category, rows, result =
    List.fold_left
      (fun (category, rows, result) -> function
        | Category next -> (Some next, [], flush category rows result)
        | Shortcut row -> (category, row :: rows, result))
      (None, [], [])
      (current_items ())
  in
  let matched = List.rev (flush category rows result) in
  if query = "" then matched
  else unique_rows matched |> List.map (fun row -> Shortcut row)

let count ?(query = "") ?(label = fun row -> row.label) filter =
  query_items ~query ~label |> unique_rows
  |> List.fold_left
       (fun count row -> if accepts filter row then count + 1 else count)
       0

let matches_keystroke row keystroke =
  let rec prefix a b = match a, b with
    | [], _ -> true
    | x :: xs, y :: ys when x = y -> prefix xs ys
    | _ -> false
  in
  List.exists (fun binding -> prefix (canonical_binding keystroke)
      (canonical_binding binding.data)) row.bindings

let visible_items ~keep ~keystroke ~query ~filter ~label =
  let matched = query_items ~query ~label in
  if filter = All && keystroke = "" && String.trim query = "" then matched
  else
    unique_rows matched
    |> List.filter_map (fun row ->
        if
          keep row
          || (accepts filter row
              && (keystroke = "" || matches_keystroke row keystroke))
        then Some (Shortcut row)
        else None)
