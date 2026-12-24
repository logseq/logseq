(* Command palette (cmdk) state + actions — mirrors
   src/main/frontend/components/cmdk/core.cljs:
   create after the first page/block match, flat data-item-index,
   keyboard/mouse highlight, debounced search-blocks.

   Portable owner for both runtimes: platform and app-module access goes
   through Cmdk_services (each runtime supplies it via cmdk_host.ml) and
   Ui_services (storage, nav hash, literal text, flush). *)

module Svs = Cmdk_services

(* tiling layout installs workspace history navigation here at startup;
   the default falls back to browser-style route history — cmdk_state
   sits below layout_state in the dependency graph *)
let nav_back_hook : (unit -> unit) ref = ref (fun () -> Ui_services.nav_back ())
let nav_fwd_hook : (unit -> unit) ref = ref (fun () -> Ui_services.nav_forward ())
(* installed by Layout_state.init — header-tab workspace commands *)
let workspace_new_hook : (unit -> unit) ref = ref (fun () -> ())
let workspace_close_hook : (unit -> unit) ref = ref (fun () -> ())
let workspace_cycle_hook : (int -> unit) ref = ref (fun _ -> ())
let workspace_index_hook : (int -> unit) ref = ref (fun _ -> ())
let pane_split_hook : (unit -> unit) ref = ref (fun () -> ())
let pane_focus_hook : (int -> unit) ref = ref (fun _ -> ())

module Find_in_page = struct
  type state =
    { query : string
    ; match_case : bool
    ; total : int
    ; current : int
    ; revision : int
    ; composing : bool
    }

  type action =
    | Query of string
    | Match_case of bool
    | Results of { revision : int; total : int }
    | Previous
    | Next
    | Clear
    | Close
    | Composing of bool

  let initial =
    { query = ""; match_case = false; total = 0; current = 0
    ; revision = 0; composing = false }

  let invalidate state =
    { state with total = 0; current = 0; revision = state.revision + 1 }

  (* The page/ref/search owner supplies results and reveals the selected match.
     Revisions retire replies across query, case and composition changes. *)
  let update state = function
    | Query query when query <> state.query -> invalidate { state with query }
    | Match_case match_case when match_case <> state.match_case ->
        invalidate { state with match_case }
    | Results { revision; total }
      when revision = state.revision && not state.composing && state.query <> "" ->
        let total = max 0 total in
        { state with total; current = if total = 0 then 0 else 1 }
    | Previous when state.total > 0 && not state.composing ->
        { state with current = if state.current <= 1 then state.total else state.current - 1 }
    | Next when state.total > 0 && not state.composing ->
        { state with current = if state.current >= state.total then 1 else state.current + 1 }
    | Clear | Close -> invalidate { state with query = ""; composing = false }
    | Composing composing when composing <> state.composing ->
        invalidate { state with composing }
    | _ -> state

  let key_action state ~shift key =
    if state.composing then None
    else match key with
      | "Escape" -> Some Close
      | "Enter" -> Some (if shift then Previous else Next)
      | _ -> None
end
module Json = Cmdk_json

let ( let* ) = Ui_task.bind

type group_id =
  | G_create
  | G_current_page
  | G_nodes
  | G_recently_updated
  | G_commands
  | G_files
  | G_filters
  | G_codes
  | G_themes

type badge_kind =
  | No_badge
  | Text_badge (* inline "Current Page" after the title (page results) *)
  | Header_badge (* "Current Page" on the header row (block results) *)


type action =
  | Create_page of string
  | Create_tag of string
  | Open_page of string (* block/uuid *)
  | Open_block of string (* block/uuid -> resolve target and reveal *)
  | Open_file of string (* file/path, e.g. logseq/config.edn *)
  | Run of string (* cljs shortcut id, e.g. "editor/move-blocks" *)
  | Set_filter of group_id
  | Select_theme of Wire.t

type item =
  { ikey : string
  ; idx : int
  ; gid : group_id
  ; ititle : string
  ; info : string option
  ; header : string option
  ; iicon : Node_icon.t option
  ; inline_icon : Node_icon.t option
  ; isc : string (* decorated shortcut display string, "" = none *)
  ; ibadge : badge_kind
  ; act : action
  ; ihl : bool (* view.hl = idx — baked in by [decorate] *)
  ; imouse : bool (* mouse-mode flag, baked in by [decorate] *)
  ; iq : string (* query that produced this item (marks source) *)
  }

type group =
  { gid : group_id
  ; gtitle : string
  ; gitems : item list
  ; gtotal : int
  ; glimit : int
  ; gexpanded : bool
  ; gfilter_active : bool (* view.filter = Some gid, baked by [decorate] *)
  }

(* FTS5 highlight markers the worker embeds in search-result titles
   (`$pfts_2lqh>$match$<pfts_2lqh$`); the view parses them for rendering,
   title comparisons strip them *)
let pfts_open = "$pfts_2lqh>$"
let pfts_close = "$<pfts_2lqh$"

let find_sub sub s start =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then -1
    else if String.sub s i m = sub then i
    else go (i + 1)
  in
  go start

(* strip the pfts markers, keeping the marked text itself *)
let strip_pfts text =
  let n = String.length text in
  let lo = String.length pfts_open and lc = String.length pfts_close in
  let buf = Buffer.create n in
  let rec go pos =
    let i = find_sub pfts_open text pos in
    if i < 0 then Buffer.add_substring buf text pos (n - pos)
    else
      let j = find_sub pfts_close text (i + lo) in
      if j < 0 then Buffer.add_substring buf text pos (n - pos)
      else begin
        Buffer.add_substring buf text pos (i - pos);
        Buffer.add_substring buf text (i + lo) (j - i - lo);
        go (j + lc)
      end
  in
  go 0;
  Buffer.contents buf

type pending_enter =
  { enter_input : string
  ; enter_fire : unit -> unit
  }

type view =
  { open_ : bool
  ; input : string
  ; results_query : string (* query that produced the current result groups —
                    prior results stay visible while a new search runs,
                    but only items associated with [input] may activate *)
  ; move_mode : bool
  ; editing_at_open : string option
  ; restore_edit_at_open : Svs.editor_target option
  ; restore_selection_at_open : Svs.selection_target option
  ; groups : group list
  ; expanded : group_id list (* groups showing their full result set *)
  ; locked : bool
  ; hl : int (* flat index of the highlighted item, -1 = none *)
  ; mouse : bool
  ; filter : group_id option
  ; filter_results : group option
  ; recents : item list
  ; files : item list
  ; edited : bool (* input was edited since open — cljs only loads the
                     filters group once :default refresh-results fires on
                     an input change, so a fresh-open blank palette shows
                     no filters *)
  ; tip : int (* 0 = filter-results, 1 = open-sidebar (cljs rand-tip) *)
  ; sidebar : bool (* cljs :sidebar? — drops the hints row and the group
                      show-more link *)
  }

(* [finish] opens the chosen document. False means the panes moved on. *)
type split_picker = { trigger : string; finish : ?anchor:string -> string -> bool }

type t =
  { vs : view Signal.state
  ; req : Ui_effect.request (* debounced result search *)
  ; reveal_req : Ui_effect.request (* selected block navigation *)
  ; recents_req : Ui_effect.request
  ; svs : Svs.t
  ; source_rows : Wire.t list ref (* retain the last search's entity metadata *)
  ; source_total : int ref
  ; source_query : string ref
  ; composing : bool ref
  ; searching : (string * int) option ref
  ; next_search : (unit -> unit) option ref
  ; pending_enter : pending_enter option ref
  ; mutable split_picker : split_picker option
  }

let initial_view =
  { open_ = false; input = ""; results_query = ""; move_mode = false; groups = []
  ; editing_at_open = None
  ; restore_edit_at_open = None
  ; restore_selection_at_open = None
  ; filter_results = None
  ; expanded = []; locked = false; hl = -1; mouse = false; filter = None
  ; recents = []; files = []; edited = false; tip = 0; sidebar = false }

let latest_vs : view Signal.signal option ref = ref None
let latest_t : t option ref = ref None

(* the palette singleton — lets keyboard shortcuts dispatch command ids
   through the same run_command path palette items take *)
let latest_st : t option ref = ref None

(* services are runtime-global — the record the first [make] receives is
   the one every later palette and every helper-level caller
   (popups_state's item_of_row/search_opts) means to use *)
let services_ref : Svs.t option ref = ref None
(* Unit tests and helper-level callers (item_of_row, badge_of) need the
   record before any palette instance exists — idempotent install. *)
let install svs =
  match !services_ref with
  | None -> services_ref := Some svs
  | Some _ -> ()

let services () =
  match !services_ref with
  | Some svs -> svs
  | None -> invalid_arg "Cmdk services not installed"

let make ?(register = true) scheduler svs : t =
  (match !services_ref with
   | None -> services_ref := Some svs
   | Some _ -> ());
  let vs = Signal.state scheduler initial_view in
  let st =
    { vs; req = Ui_effect.request (); reveal_req = Ui_effect.request ()
    ; recents_req = Ui_effect.request ()
    ; svs; source_rows = ref []; source_total = ref 0; source_query = ref ""
    ; composing = ref false; searching = ref None; next_search = ref None
    ; pending_enter = ref None; split_picker = None }
  in
  (* the modal palette is the singleton shortcuts dispatch through;
     sidebar cmdk blocks are independent and must not steal the refs *)
  if register then begin
    latest_vs := Some (Signal.value vs);
    latest_t := Some st;
    latest_st := Some st
  end;
  st

(* Signal.set stages the value as pending until the next stabilize —
   state_signal still reads the previously published value. Read pending
   first so same-tick updates (on_input -> refresh, chained set_in calls)
   see the freshest view instead of lagging one update behind. *)
let get st =
  match (Signal.state_pending st.vs) with
  | Some v -> v
  | None -> Signal.get (Signal.value st.vs)

(* whether the palette is open — chrome like the selection action-bar
   hides while it is up *)
let open_signal () =
  match !latest_vs with
  | Some vs -> Some (Signal.map (fun v -> v.open_) vs)
  | None -> None

let is_open () =
  match open_signal () with
  | Some s -> Signal.get s
  | None -> false

let starts_with_slash q = String.starts_with ~prefix:"/" q

(* View-derived flags are baked into every item and group at publish
   time so keyed rows never subscribe the view signal themselves: a row
   removed mid-flush would otherwise re-mount its branch and emit DOM
   ops for nodes that the same batch tears down. *)
let decorate (v : view) : view =
  let highlighted =
    if v.hl >= 0 || v.mouse || v.locked then v.hl
    else match List.find_map (fun g -> List.nth_opt g.gitems 0) v.groups with
      | Some { gid = G_create; _ } when v.input <> v.results_query -> -1
      | Some it -> it.idx
      | None -> -1
  in
  { v with
    groups =
      List.map
        (fun g ->
          { g with
            gfilter_active = v.filter = Some g.gid
          ; gitems =
              List.map
                (fun it ->
                  { it with
                    ihl = highlighted = it.idx
                  ; imouse = v.mouse
                  ; iq = (if it.gid = G_create then "" else v.input) })
                g.gitems })
        v.groups }

(* Runtime.signal_set: publish plus a flush so the view updates outside
   the LUI event loop (async callbacks, timers) *)
let set st v =
  Signal.set st.vs (decorate v);
  Ui_services.request_flush ()

let set_in st f = set st (f (get st))

(* Stable DOM key: every dynamic field (query, highlight, mouse state,
   position, rendered strings) republishes into the row's item_sig
   reactive props, so in-place updates are safe — a stable key can never
   re-mount dynamic branches mid-flush. Versioning the key on any of
   those fields instead remounts every result row on each keystroke or
   hover (~600 patch ops per char on a 50-item list). *)
let item_dom_key (it : item) = it.ikey

let flat_items (v : view) : item array =
  Array.of_list (List.concat_map (fun g -> g.gitems) v.groups)

let item_at v i =
  let xs = flat_items v in
  if i >= 0 && i < Array.length xs then Some xs.(i) else None

(* Master keeps the first cached action when explicit highlight is clear.
   Mouse mode affects its paint, not the default Enter action. Results
   retained from an older query stay visible while the new search runs,
   but Enter must never activate a result produced for a different query:
   query-bound items (page/block/file/theme) require [results_query = input], while
   create rows are rebuilt per keystroke and commands/filters act on the
   current input rather than on query payloads. *)
let current_item v (it : item) =
  v.results_query = v.input
  || match it.act with Set_filter _ | Run _ -> true | _ -> false

let highlighted_item v =
  match item_at v v.hl with
  | Some _ as item -> item
  | None -> if v.locked then None else item_at v 0

let actionable_highlight v =
  match highlighted_item v with
  | Some it when current_item v it -> Some it
  | _ -> None

(* -- commands -------------------------------------------------------- *)

(* cljs state/developer-mode? — the storage value may be raw "true"
   (our settings) or JSON-quoted "\"true\"" (cljs storage) *)
let dev_mode () =
  match Ui_services.storage_get "developer-mode" with
  | Some "true" | Some "\"true\"" -> true
  | _ -> false

(* cljs command-palette/history: localStorage "commands-history" is a
   JSON array of {id,timestamp}; top-commands sorts by invoke count
   descending, ties keep the :id sort order *)
let invoke_counts () : (string, int) Hashtbl.t =
  let h = Hashtbl.create 16 in
  (match Ui_services.storage_get "commands-history" with
   | None -> ()
   | Some s -> (
       try
         match Json.get_arr (Json.decode s) with
         | Some entries ->
             List.iter
               (fun e ->
                 match Json.member "id" e with
                 | Some (Json.Str id) ->
                     Hashtbl.replace h id
                       (Option.value (Hashtbl.find_opt h id)
                          ~default:0
                       + 1)
                 | _ -> ())
               entries
         | None -> ()
       with _ -> ()));
  h

let record_invoke (svs : Svs.t) (c : Svs.cmd) =
  let ts = int_of_float (svs.Svs.now_ms ()) in
  let entry =
    Json.Obj [ "id", Json.Str c.Svs.id; "timestamp", Json.Num (float_of_int ts) ]
  in
  let hist =
    match Ui_services.storage_get "commands-history" with
    | Some s -> (
        try
          match Json.get_arr (Json.decode s) with
          | Some a -> a
          | None -> []
        with _ -> [])
    | None -> []
  in
  Ui_services.storage_set "commands-history"
    (Json.encode (Json.Arr (entry :: hist)))

(* cljs top-commands: get-commands sorted by :id, then sorted by
   :invokes-count ascending and reversed — so counts end up descending
   and every equal-count run keeps reverse :id order *)
let command_table () : Svs.cmd list =
  let svs = services () in
  let counts = invoke_counts () in
  let n c = Option.value (Hashtbl.find_opt counts c.Svs.id) ~default:0 in
  (* cljs commands.cljs plugin-commands-table merges palette-registered
     plugin simple commands into the same table *)
  svs.Svs.commands () @ svs.Svs.plugin_commands ()
  |> List.filter (fun c -> (not c.Svs.dev) || dev_mode ())
  |> List.stable_sort (fun a b -> compare a.Svs.id b.Svs.id)
  |> List.stable_sort (fun a b -> compare (n a) (n b))
  |> List.rev

let cmd_label svs (c : Svs.cmd) =
  if c.Svs.i18n then svs.Svs.i18n c.Svs.label else c.Svs.label

let command_item svs (c : Svs.cmd) : item =
  { ikey = "cmd-" ^ c.Svs.id; idx = -1; gid = G_commands
  ; ititle = cmd_label svs c; info = None; header = None
  ; iicon = Some (Node_icon.tabler "command"); inline_icon = None; isc = c.Svs.sc
  ; ibadge = No_badge; act = Run c.Svs.id
  ; ihl = false; imouse = false; iq = "" }

(* Match the JavaScript whitespace and line terminators used by
   ClojureScript's string/blank?. *)
let query_is_blank input =
  let is_whitespace = function
    | 0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x20 | 0xA0 | 0x1680
    | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF -> true
    | cp -> cp >= 0x2000 && cp <= 0x200A
  in
  let length = String.length input in
  (* All whitespace code points fit in one UTF-16 code unit. *)
  let melange = Sys.backend_type = Other "Melange" in
  let rec loop offset =
    if offset = length then true
    else if melange then
      is_whitespace (Char.code input.[offset]) && loop (offset + 1)
    else
      let decoded = String.get_utf_8_uchar input offset in
      is_whitespace (Uchar.to_int (Uchar.utf_decode_uchar decoded))
      && loop (offset + Uchar.utf_decode_length decoded)
  in
  loop 0

(* cljs load-results :commands — locale + English, with initials in zh-CN. *)
let commands_matched q : Svs.cmd list =
  let svs = services () in
  let cmds = command_table () |> List.take 1000 in
  if query_is_blank q then cmds
  else
    let english (c : Svs.cmd) =
      if c.i18n then svs.Svs.i18n_en c.label else c.label in
    let locale (c : Svs.cmd) =
      if c.i18n then Option.value (svs.Svs.i18n_locale c.label) ~default:""
      else "" in
    let zh_cn = Option.fold ~none:false
      ~some:(fun language -> Ui_services.storage_unquote language = "zh-CN")
      (Ui_services.storage_get "preferred-language") in
    let fields = [english; locale] in
    let fields = if zh_cn then fields @ [fun c -> Fuzzy.hanzi_initials (locale c)]
      else fields in
    svs.Svs.fuzzy_search_multi ~extract_fns:fields ~limit:20 cmds q

let commands_items svs q : item list =
  if svs.Svs.publishing () then []
  else List.map (command_item svs) (commands_matched q)

(* -- search --------------------------------------------------------- *)

let hidden_create_names = [ "config.edn"; "custom.js"; "custom.css" ]

let create_items q =
  let svs = services () in
  if svs.Svs.publishing () then []
  else if query_is_blank q then []
  else if
    List.exists
      (fun n -> n = String.lowercase_ascii (String.trim q))
      hidden_create_names
  then []
  else if String.starts_with ~prefix:"#" q then
    let length = String.length q in
    let rec skip_hashes i =
      if i < length && q.[i] = '#' then skip_hashes (i + 1) else i
    in
    let start = skip_hashes 1 in
    let tag = String.sub q start (length - start) in
    if String.trim tag = "" then []
    else
      [ { ikey = "create-" ^ q; idx = -1; gid = G_create
        ; ititle = svs.Svs.i18n "cmdk.create/tag"
        ; info = Some (svs.Svs.i18nf "cmdk.info/create-tag" [ tag ])
        ; header = None; iicon = Some (Node_icon.tabler "new-page"); inline_icon = None; isc = ""; ibadge = No_badge
        ; act = Create_tag tag; ihl = false; imouse = false; iq = "" } ]
  else
    [ { ikey = "create-" ^ q; idx = -1; gid = G_create
      ; ititle = svs.Svs.i18n "cmdk.create/page"
      ; info = Some (svs.Svs.i18nf "cmdk.info/create-page" [ q ])
      ; header = None; iicon = Some (Node_icon.tabler "new-page"); inline_icon = None; isc = ""; ibadge = No_badge
      ; act = Create_page q; ihl = false; imouse = false; iq = "" } ]

(* cljs state/get-current-page equivalent — the :page route counts, and a
   block zoom is still a :page route there (path param = block uuid) *)
let current_page_uuid () =
  let svs = services () in
  match svs.Svs.route_is_page () with
  | true -> svs.Svs.route_page_uuid ()
  | false -> None

(* cljs `filters` — leading "Search only current page" row exists only
   when a current page is loaded *)
let filter_items () : item list =
  let svs = services () in
  let row gid label icon =
    { ikey = "filter-" ^ label; idx = -1; gid = G_filters
    ; ititle = label; info = Some (svs.Svs.i18n "cmdk.filter/add")
    ; header = None; iicon = Some (Node_icon.tabler icon); inline_icon = None; isc = ""; ibadge = No_badge
    ; act = Set_filter gid; ihl = false; imouse = false; iq = "" }
  in
  (match current_page_uuid () with
   | Some _ ->
       [ row G_current_page (svs.Svs.i18n "cmdk.filter/current-page")
           "file" ]
   | None -> [])
  @ [ row G_nodes (svs.Svs.i18n "cmdk.filter/nodes") "point-filled" ]
  @ if svs.Svs.publishing () then [] else
    [ row G_codes (svs.Svs.i18n "cmdk.filter/codes") "code"
    ; row G_commands (svs.Svs.i18n "cmdk.filter/commands") "command"
    ; row G_files (svs.Svs.i18n "cmdk.filter/files") "file"
    ; row G_themes (svs.Svs.i18n "cmdk.filter/themes") "palette" ]

let file_items paths q : item list =
  let svs = services () in
  if svs.Svs.publishing () || String.trim (Fuzzy.clean_str q) = "" then []
  else
    let paths = List.filter (fun path ->
        match String.lowercase_ascii (Filename.extension path) with
        | ".md" | ".markdown" -> false
        | _ -> true) paths
    in
    svs.Svs.fuzzy_search ~extract:(fun path -> path) ~limit:99 paths q
    |> List.map (fun path ->
           { ikey = "file-" ^ path; idx = -1; gid = G_files; ititle = path
           ; info = None; header = None; iicon = Some (Node_icon.tabler "file"); inline_icon = None; isc = ""
           ; ibadge = No_badge; act = Open_file path
           ; ihl = false; imouse = false; iq = "" })

let search_files (svs : Svs.t) repo q : item list Ui_task.t =
  if svs.Svs.publishing () || String.trim (Fuzzy.clean_str q) = "" then
    Ui_task.resolve []
  else
    let* result =
      svs.Svs.invoke "thread-api/q"
        [ Wire.String repo
        ; Wire.Array
            [ Wire.String "[:find [?path ...] :where [?file :file/path ?path]]" ]
        ]
    in
    let paths = Wire.elems result |> List.rev |> List.filter_map Wire.as_string in
    Ui_task.resolve (file_items paths q)

let str_field w k = Wire.map_get_string w k

let breadcrumb_of w =
  match Wire.get w "block.temp/breadcrumb" with
  | Some ancestors ->
      let parts = (services ()).breadcrumb_titles
          ~refs:(Wire.get w "block.temp/breadcrumb-ref-titles") ancestors in
      if parts = [] then None else Some (String.concat " / " parts)
  | None -> None

(* cljs list-item current-page-badge-placement: page results badge the
   title, block results badge the header *)
let badge_of w is_page uuid =
  match current_page_uuid () with
  | None -> No_badge
  | Some cur ->
      let row_page =
        if is_page then Some uuid
        else Wire.map_get_uuid w "block/page"
      in
      (match row_page with
       | Some p when p = cur ->
           if is_page then Text_badge else Header_badge
       | _ -> No_badge)

let node_icon_of ?(ignore_current = false) w is_page =
  Node_icon.of_entity ~ignore_current
    ~fallback:(Some (Node_icon.tabler (if is_page then "file" else "point-filled"))) w

let item_of_row w i : item =
  let uuid =
    match Wire.map_get_uuid w "block/uuid" with
    | Some u -> u
    | None -> Option.value (str_field w "block/uuid") ~default:""
  in
  let is_page =
    match Wire.get w "page?" with
    | Some (Wire.Bool b) -> b
    | _ -> false
  in
  let title =
    match
      [ str_field w "block.temp/unique-title"
      ; str_field w "block.temp/original-title"; str_field w "block/title" ]
      |> List.filter_map Fun.id
    with
    | t :: _ -> t
    | [] -> ""
  in
  { ikey = "node-" ^ uuid ^ "-" ^ string_of_int i; idx = -1
  ; gid = G_nodes; ititle = title; info = None
  ; header = (if is_page then None else breadcrumb_of w)
  ; iicon = node_icon_of ~ignore_current:true w is_page
  ; inline_icon = Node_icon.own w
  ; isc = ""; ibadge = badge_of w is_page uuid
  ; act = (if is_page then Open_page uuid else Open_block uuid)
  ; ihl = false; imouse = false; iq = "" }

let wmap kvs = Wire.Map (List.map (fun (k, v) -> (Wire.kw k, v)) kvs)

let semantic_search_enabled () =
  match !services_ref with
  | Some svs -> svs.Svs.config_bool "feature/enable-semantic-search?" false
  | None -> false

let search_opts ?page ?(code_only = false) ?(exact_built_in_properties = false)
    ~dev move_mode nodes_limit =
  wmap
    ([ ("limit", Wire.Int (if code_only then 20 else nodes_limit))
     ; ("search-limit", Wire.Int (if code_only then 300 else 100))
     ; ("enable-snippet?", Wire.Bool true)
     ; ("include-breadcrumb?", Wire.Bool true)
     ; ("include-matched-count?", Wire.Bool (page <> None || code_only || move_mode))
     ; ("feature/enable-search-remove-accents?",
        Wire.Bool ((services ()).Svs.config_bool "feature/enable-search-remove-accents?" true))
     ; ("feature/enable-semantic-search?",
        Wire.Bool (semantic_search_enabled ()))
     ; ("exact-built-in-properties?", Wire.Bool exact_built_in_properties) ]
    @ (match page with
       | Some uuid -> ["page", Wire.String uuid]
       | None -> ["built-in?", Wire.Bool true; "dev?", Wire.Bool dev])
    @ (if code_only then ["code-only?", Wire.Bool true] else [])
    @ if move_mode then [ ("page-only?", Wire.Bool true) ] else [])

(* cljs get-group-limit: nodes-ish groups page at 10, expand to 100 on
   mod+down (the filtered current-page group behaves the same) *)
let nodes_limit move_mode expanded =
  if List.mem G_nodes expanded then 100 else if move_mode then 20 else 10

let current_page_limit expanded =
  if List.mem G_current_page expanded then 100 else 10

(* include-matched-count? returns {items, matched-count}; fall back to
   a bare array if the shape differs *)
let search_rows ?(navigation = false) ?page ?(code_only = false) (svs : Svs.t) repo q move_mode nodes_limit =
  let global = page = None && not code_only && not move_mode in
  let options =
    if navigation then
      wmap [ "limit", Wire.Int (nodes_limit + 1); "built-in?", Wire.Bool true;
             "dev?", Wire.Bool (svs.Svs.dev_build ()); "enable-snippet?", Wire.Bool false;
             "feature/enable-search-remove-accents?",
             Wire.Bool (svs.Svs.config_bool "feature/enable-search-remove-accents?" true) ]
    else
      search_opts ?page ~code_only ~exact_built_in_properties:true
        ~dev:(svs.Svs.dev_build ()) move_mode
        (if global then nodes_limit + 1 else nodes_limit)
  in
  let* w =
    svs.Svs.invoke (if navigation then "thread-api/search-navigation" else "thread-api/search-blocks")
      [ Wire.String repo; Wire.String q; options ]
  in
  let rows, total =
    match w with
    | Wire.Array xs | Wire.List xs -> (xs, List.length xs)
    | Wire.Map _ ->
        let items =
          match Wire.get w "items" with
          | Some (Wire.Array xs) | Some (Wire.List xs) -> xs
          | _ -> []
        in
        ( items
        , Option.value (Wire.map_get_int w "matched-count")
            ~default:(List.length items) )
    | _ -> ([], 0)
  in
  let rows = if global then List.take nodes_limit rows else rows in
  Ui_task.resolve (rows, total)

(* number the flat item indices left-to-right, top-to-bottom *)
let renumber groups =
  let i = ref 0 in
  List.map
    (fun g ->
      let items =
        List.map
          (fun it ->
            let it = { it with idx = !i } in
            incr i;
            it)
          g.gitems
      in
      { g with gitems = items })
    groups

let row_has_tag w ident =
  match Wire.get w "block/tags" with
  | Some (Wire.List tags) | Some (Wire.Array tags) | Some (Wire.Set tags) ->
      List.exists
        (fun tag ->
          tag = Wire.Keyword ident
          || Wire.get tag "db/ident" = Some (Wire.Keyword ident))
        tags
  | _ -> false

(* Built-in properties whose titles only fuzzy-match (e.g. "Asset" →
   Page Tags / Extends / Scheduled) clutter cmdk; keep exact title hits
   and all non-property / non-built-in rows. *)
let keep_cmdk_row q w =
  let q = String.lowercase_ascii (String.trim q) in
  if q = "" then true
  else
    let built_in =
      Wire.get w "logseq.property/built-in?" = Some (Wire.Bool true)
    in
    let is_prop = row_has_tag w "logseq.class/Property" in
    if built_in && is_prop then
      match str_field w "block.temp/original-title" with
      | Some t -> String.lowercase_ascii (String.trim t) = q
      | None -> false
    else true

let run_search svs repo q move_mode limit =
  let* rows, total = search_rows svs repo q move_mode limit in
  let rows = List.filter (keep_cmdk_row q) rows in
  Ui_task.resolve (List.mapi (fun i row -> item_of_row row i) rows, total)

let row_parentless w =
  match Wire.get w "block/parent" with
  | None | Some Wire.Nil -> true
  | Some _ -> false

let row_is_library w =
  Wire.get w "logseq.property/built-in?" = Some (Wire.Bool true)
  && str_field w "block/title" = Some "Library"

let exact_page_candidate w =
  Wire.get w "page?" = Some (Wire.Bool true)
  && not (row_has_tag w "logseq.class/Tag")
  && not (row_has_tag w "logseq.class/Property")
  && (row_parentless w
      || row_has_tag w "logseq.class/Journal"
      || match Wire.get w "block.temp/breadcrumb" with
         | Some (Wire.List crumbs) | Some (Wire.Array crumbs) ->
             (match List.rev crumbs with
              | parent :: _ -> row_is_library parent
              | [] -> false)
         | _ -> false)

let page_name_sanity_lc s =
  let s = (services ()).Svs.normalize (Fuzzy.lowercase s) in
  let s =
    if String.length s > 0 && s.[0] = '/' then
      String.sub s 1 (String.length s - 1)
    else s
  in
  let n = String.length s in
  if n > 0 && s.[n - 1] = '/' then String.sub s 0 (n - 1) else s

(* Exact matching uses the original title, never snippets or namespace
   decorations. Classes, properties and namespaced children do not hide Create. *)
let node_exists ?(source_rows = []) q rows =
  let pages = Hashtbl.create (List.length rows) in
  List.iter
    (fun (it : item) ->
      match it.act with
      | Open_page uuid -> Hashtbl.replace pages uuid ()
      | _ -> ())
    rows;
  not (query_is_blank q)
  && let q = page_name_sanity_lc q in
     List.exists
       (fun w ->
         match Wire.map_get_uuid w "block/uuid", str_field w "block.temp/original-title" with
         | Some uuid, Some title ->
             Hashtbl.mem pages uuid
             && exact_page_candidate w
             && (page_name_sanity_lc title = q
                 || Wire.get w "navigation-alias?" = Some (Wire.Bool true))
         | _ -> false)
       source_rows

(* Insert only after visibility has been computed. The containing group
   keeps its identity/count/limit; the inserted item still belongs to Create.
   Mirror cljs `insert-create-after-first-match`: creation follows the first
   page/block row, even when that splits sibling matches in the same group. *)
let append_create_to_matches groups =
  match List.find_opt (fun (g : group) -> g.gid = G_create) groups with
  | None -> groups
  | Some creation when creation.gitems = [] -> groups
  | Some creation ->
      let first_match matches =
        List.find_map
          (fun g ->
            let rec find index = function
              | [] -> None
              | it :: rest ->
                  if matches it.act then Some (g.gid, index)
                  else find (index + 1) rest
            in
            find 0 g.gitems)
          groups
      in
      let matched =
        match first_match (function Open_page _ -> true | _ -> false) with
        | Some _ as matched -> matched
        | None -> first_match (function Open_block _ -> true | _ -> false)
      in
      (match matched with
       | None -> groups
       | Some (gid, item_index) ->
           List.filter_map
             (fun g ->
               if g.gid = G_create then None
               else if g.gid <> gid then Some g
               else
                 let rec insert index before = function
                   | [] -> List.rev before
                   | it :: rest ->
                       let before = it :: before in
                       if index = item_index then
                         List.rev_append before (creation.gitems @ rest)
                       else insert (index + 1) before rest
                 in
                 Some { g with gitems = insert 0 [] g.gitems })
             groups)

let visible_groups v groups =
  List.map
    (fun g ->
      if v.sidebar || v.filter = Some g.gid || g.gexpanded then g
      else { g with gitems = List.filteri (fun i _ -> i < g.glimit) g.gitems })
    groups

let cached_filters v =
  Option.to_list v.filter_results
  |> List.map (fun g -> { g with gexpanded = List.mem G_filters v.expanded })

let filter_query_parts q =
  match String.rindex_opt q '/' with
  | None -> (q, "")
  | Some i ->
      (String.trim (String.sub q 0 i),
       String.trim (String.sub q (i + 1) (String.length q - i - 1)))

let theme_items (svs : Svs.t) q =
  let installed = svs.Svs.installed_themes () in
  let name theme = Option.value (Wire.map_get_string theme "name") ~default:"" in
  let installed =
    if query_is_blank q then installed
    else svs.Svs.fuzzy_search ~extract:name ~limit:100 installed q in
  let mode =
    match Ui_services.theme_mode () with
    | "system" -> if Ui_services.theme_prefers_dark () then "dark" else "light"
    | mode -> mode
  in
  let default = wmap ["name", Wire.String (svs.Svs.i18n "theme/logseq-default");
    "pid", Wire.String "logseq-classic-theme";
    "mode", Wire.String mode; "url", Wire.Nil] in
  List.map (fun theme ->
    let field key = Option.value (Wire.map_get_string theme key) ~default:"" in
    (* cljs load-results :themes — info is "mode #pid" *)
    let info =
      let mode = field "mode" and pid = field "pid" in
      if mode = "" && pid = "" then None
      else Some (String.concat " #" [ mode; pid ])
    in
    { ikey = String.concat "\000" ["theme"; field "pid"; field "url"; name theme; field "mode"]
    ; idx = -1; gid = G_themes; ititle = name theme; info; header = None
    ; iicon = Some (Node_icon.tabler
        (if Wire.map_get_string theme "url" = svs.Svs.selected_theme_url () then "check" else "palette"))
    ; inline_icon = None; isc = ""; ibadge = No_badge; act = Select_theme theme
    ; ihl = false; imouse = false; iq = "" }) (default :: installed)

let search_groups ?(source_rows = []) v q rows total =
  let svs = services () in
  let blank = query_is_blank q in
  let create_g () =
    if node_exists ~source_rows q rows then None
    else
      Some
        { gid = G_create; gtitle = svs.Svs.i18n "cmdk.group/create"
        ; gitems = create_items q; gtotal = 1; glimit = 1
        ; gexpanded = false; gfilter_active = false }
  in
  let nodes_g () =
    { gid = G_nodes; gtitle = svs.Svs.i18n "cmdk.group/nodes"
    ; gitems = rows; gtotal = max total (List.length rows)
    ; glimit = nodes_limit v.move_mode v.expanded
    ; gexpanded = List.mem G_nodes v.expanded; gfilter_active = false }
  in
  let current_page_g () =
    let loaded = v.filter = Some G_current_page in
    let items = if loaded then List.map (fun (it : item) ->
      { it with gid = G_current_page;
        ibadge = (match it.act with Open_page _ -> Text_badge | _ -> Header_badge) }) rows else [] in
    { gid = G_current_page
    ; gtitle = svs.Svs.i18n "cmdk.group/current-page"
    ; gitems = items
    ; gtotal = if loaded then max total (List.length items) else 0
    ; glimit = current_page_limit v.expanded
    ; gexpanded = List.mem G_current_page v.expanded
    ; gfilter_active = v.filter = Some G_current_page }
  in
  let commands_g () =
    let items = commands_items svs q in
    { gid = G_commands; gtitle = svs.Svs.i18n "cmdk.group/commands"
    ; gitems = items; gtotal = List.length items
    ; glimit = 5; gexpanded = List.mem G_commands v.expanded
    ; gfilter_active = false }
  in
  let files_g () =
    let items = v.files in
    { gid = G_files; gtitle = svs.Svs.i18n "cmdk.group/files"
    ; gitems = items; gtotal = List.length items
    ; glimit = 5; gexpanded = List.mem G_files v.expanded
    ; gfilter_active = false }
  in
  let filters_g () =
    let _, suffix = filter_query_parts q in
    let items = filter_items () in
    let items = if suffix = "" then items
      else svs.Svs.fuzzy_search ~extract:(fun (it : item) -> it.ititle) ~limit:100 items suffix in
    { gid = G_filters; gtitle = svs.Svs.i18n "cmdk.group/filters"
    ; gitems = items; gtotal = List.length items
    ; glimit = 5; gexpanded = List.mem G_filters v.expanded
    ; gfilter_active = false }
  in
  let recents_g () =
    let items =
      if blank then v.recents
      else
        svs.Svs.fuzzy_search ~extract:(fun it -> strip_pfts it.ititle)
          ~limit:99 v.recents q
    in
    { gid = G_recently_updated; gtitle = svs.Svs.i18n "cmdk.group/recently-updated"
    ; gitems = items; gtotal = List.length items
    ; glimit = 5; gexpanded = List.mem G_recently_updated v.expanded
    ; gfilter_active = false }
  in
  (* cljs emits the "Search only current page" row only on page
     routes — no page, no group *)
  let cp () =
    if current_page_uuid () <> None then [ current_page_g () ] else []
  in
  let codes_g () =
    { gid = G_codes; gtitle = svs.Svs.i18n "cmdk.group/codes"
    ; gitems = List.map (fun (it : item) -> {it with gid = G_codes}) rows
    ; gtotal = max total (List.length rows); glimit = 5
    ; gexpanded = List.mem G_codes v.expanded; gfilter_active = true } in
  let themes_g () =
    let items = theme_items svs q in
    { gid = G_themes; gtitle = svs.Svs.i18n "cmdk.group/themes"
    ; gitems = items; gtotal = List.length items; glimit = 5
    ; gexpanded = List.mem G_themes v.expanded; gfilter_active = true } in
  let starts_slash = starts_with_slash q in
  let has_slash =
    starts_slash
    || (try ignore (String.index q '/'); true with Not_found -> false)
  in
  if v.move_mode then [ nodes_g () ]
  else match v.filter with
  | Some G_nodes when starts_slash ->
      (* The active chip hides the cached filter rows while keyboard
         navigation and activation still use the ordered results. *)
      cached_filters v @ cp () @ [ nodes_g () ]
  | Some gid ->
      let only =
        match gid with
        | G_nodes -> cp () @ [ nodes_g () ]
        | G_current_page -> [ current_page_g () ]
        | G_commands -> [ commands_g () ]
        | G_files -> [ files_g () ]
        | G_codes -> [ codes_g () ]
        | G_themes -> [ themes_g () ]
        | G_create | G_recently_updated | G_filters -> []
      in
      (* cljs filtered order starts with the group followed by Create;
         insertion below can move Create after the first matching row. *)
      only @ Option.to_list (create_g ())
  | None ->
      (* Create follows commands/files unless a visible page/block matches;
         slash-prefixed queries reorder to filters, current-page, nodes. *)
      if starts_slash then filters_g () :: cp () @ [ nodes_g () ]
      else if has_slash then
        cp () @ [ nodes_g (); files_g () ]
        @ Option.to_list (create_g ()) @ [ filters_g () ]
      else if blank then
        cp () @ [ recents_g () ]
      else
        cp () @ [ nodes_g (); recents_g (); commands_g (); files_g () ]
        @ Option.to_list (create_g ()) @ [ filters_g () ]

let group_order ?(source_rows = []) v q rows total =
  search_groups ~source_rows v q rows total
  |> visible_groups v |> append_create_to_matches

(* Search row keys include the row's result position, so they cannot carry
   identity across a reordered async result set. Page/block identity is the
   target uuid; other item kinds already use position-independent keys. *)
let same_item_identity (previous : item) (it : item) =
  previous.gid = it.gid
  && (match previous.act, it.act with
      | Open_page a, Open_page b | Open_block a, Open_block b -> a = b
      | _ -> previous.ikey = it.ikey)

let apply_results ?(source_rows = []) ?files ?(keep_highlight = false)
    ?(provisional = false) st q move_mode expanded rows total =
  ignore move_mode;
  ignore expanded;
  set_in st (fun v ->
      if v.input <> q then v (* stale — input moved on *)
      else
        let v = { v with files = Option.value files ~default:v.files } in
        let () = st.source_rows := source_rows in
        let () = st.source_total := total in
        let () = st.source_query := q in
        let highlighted =
          if keep_highlight && (v.locked || v.mouse) then
            Array.find_opt (fun (it : item) -> it.idx = v.hl) (flat_items v)
          else None
        in
        let all_groups = search_groups ~source_rows v q rows total in
        let filter_results =
          if v.move_mode then None
          else if v.filter = None then List.find_opt (fun g -> g.gid = G_filters) all_groups
          else v.filter_results
        in
        let groups =
          visible_groups v all_groups |> append_create_to_matches
          |> List.filter (fun g -> g.gitems <> [])
          |> renumber
        in
        let selected =
          Option.bind highlighted (fun previous ->
              List.find_map (fun g ->
                  List.find_opt (fun (it : item) ->
                      same_item_identity previous it)
                    g.gitems) groups)
        in
        let hl = match selected, groups with
          | Some it, _ -> it.idx
          | None, _ when v.locked -> -1
          | None, { gitems = it :: _; _ } :: _ -> it.idx
          | _ -> -1
        in
        if provisional then { v with locked = false; groups; filter_results; hl = -1; results_query = "" }
        else { v with groups; hl; filter_results; results_query = q })

(* cljs load-results :initial — recently-updated pages from storage ids *)

(* Decode.page_of_summary in miniature: uuid + title are the only fields
   cmdk reads off the wire summary *)
let page_of_wire w =
  let uuid =
    match Wire.map_get_uuid w "block/uuid" with
    | Some u -> Some u
    | None -> str_field w "block/uuid"
  in
  match uuid with
  | Some u -> (
      match str_field w "block/title" with
      | Some t -> Some (u, t)
      | None -> None)
  | None -> None

let recents_item_of_wire w =
  match page_of_wire w with
  | Some (uuid, title) ->
      let title = Option.value (str_field w "navigation-title") ~default:title in
      Some
        { ikey = "recent-" ^ uuid; idx = -1; gid = G_recently_updated
        ; ititle = title; info = None; header = None
        ; iicon = node_icon_of w true; inline_icon = None; isc = ""
        ; ibadge = No_badge (* cljs recent-page-items never sets
                               :current-page? *)
        ; act = Open_page uuid
        ; ihl = false; imouse = false; iq = "" }
  | None -> None

let load_recents st repo =
  let gen = Ui_effect.issue st.recents_req in
  let ids =
    Wire.List
      (List.map
         (fun i -> Wire.Int i)
         (st.svs.Svs.sidebar_recent_ids repo))
  in
  ignore
    ((let* w =
       st.svs.Svs.invoke "thread-api/get-recent-pages"
         [ Wire.String repo; ids ]
     in
     let items =
       match w with
       | Wire.Array xs | Wire.List xs ->
           List.filter_map recents_item_of_wire xs
       | _ -> []
     in
     if Ui_effect.is_current st.recents_req gen
        && st.svs.Svs.repo () = Some repo && (get st).open_ then (
       set_in st (fun v -> { v with recents = items });
       let v = get st in
       if not !(st.composing) && v.results_query = v.input && v.input = !(st.source_query) then (
         let source_rows = !(st.source_rows) in
         let rows = List.mapi (fun i row -> item_of_row row i) source_rows in
         apply_results ~source_rows ~keep_highlight:true st
           v.input v.move_mode v.expanded rows !(st.source_total)));
     Ui_task.resolve ())  |> fun t -> Ui_task.catch t (fun _ -> Ui_task.resolve ()))

let search_debounce_ms = 30

(* Queue only worker searches. File completion is independent and must never
   occupy the slot needed by the next committed query. *)
let enqueue_search st repo gen current work =
  let owner = repo, gen in
  let start () =
    if current () then begin
      st.searching := Some owner;
      ignore
        (let* () = Ui_task.catch (work ()) (fun e ->
             if current () then st.pending_enter := None;
             st.svs.Svs.console_error "cmdk search failed" e;
             Ui_task.resolve ()) in
         if !(st.searching) = Some owner then begin
           st.searching := None;
           let next = !(st.next_search) in
           st.next_search := None;
           Option.iter (fun run -> run ()) next
         end;
         Ui_task.resolve ())
    end
  in
  match !(st.searching) with
  | Some (graph, _) when graph = repo -> st.next_search := Some start
  | _ -> st.next_search := None; start ()

let refresh ?(clear = true) ?(coalesce = false) st =
  let v = get st in
  let gen = Ui_effect.issue st.req in
  if clear then begin
    st.pending_enter := None;
    apply_results ~provisional:true ~files:[] st v.input v.move_mode v.expanded [] 0
  end;
  match st.svs.Svs.repo () with
  | None -> ()
  | Some repo ->
      let revision = st.svs.Svs.search_revision () in
      let route = st.svs.Svs.route_page_uuid () in
      let current () =
        let now = get st in
        Ui_effect.is_current st.req gen && not !(st.composing) && now.open_
        && now.input = v.input && now.filter = v.filter && now.move_mode = v.move_mode
        && st.svs.Svs.repo () = Some repo && st.svs.Svs.search_revision () = revision
        && (v.filter <> Some G_current_page || st.svs.Svs.route_page_uuid () = route)
      in
      let blank = query_is_blank v.input in
      let navigate = (clear || v.results_query <> v.input) && not blank && not v.move_mode && not (st.svs.Svs.publishing ())
        && (v.filter = None || v.filter = Some G_nodes) && not (starts_with_slash v.input) in
      let publish source_rows total files =
        if current () then begin
          let rows = List.mapi (fun i row -> item_of_row row i) source_rows in
          if v.input <> !(st.source_query) then st.svs.Svs.reset_search_scroll ();
          apply_results ~source_rows ~files ~keep_highlight:true
            st v.input v.move_mode v.expanded rows total;
          match !(st.pending_enter) with
          | Some pending when pending.enter_input = v.input ->
              st.pending_enter := None;
              pending.enter_fire ()
          | _ -> ()
        end
      in
      let body () =
        let files =
          match v.filter with
          | (None | Some G_files) when not blank ->
              Ui_task.catch (search_files st.svs repo v.input) (fun e ->
                  st.svs.Svs.console_error "cmdk file search failed" e;
                  Ui_task.resolve [])
          | _ -> Ui_task.resolve []
        in
        let* (source_rows, total) =
          if blank then Ui_task.resolve ([], 0)
          else match v.filter with
          | Some (G_commands | G_files | G_filters | G_themes) -> Ui_task.resolve ([], 0)
          | Some G_current_page ->
              (match st.svs.Svs.route_page_uuid () with
               | None -> Ui_task.resolve ([], 0)
               | Some uuid ->
                   let* node = st.svs.Svs.invoke "thread-api/pull"
                     [Wire.String repo;
                      Wire.Array [Wire.kw "block/uuid";
                        wmap ["block/page", Wire.Array [Wire.kw "block/uuid"]]];
                      Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]] in
                   let page = Option.bind (Wire.get node "block/page") (fun page ->
                     match Wire.as_uuid page with
                     | Some _ as uuid -> uuid
                     | None -> Wire.map_get_uuid page "block/uuid") in
                   let page = match page with
                     | Some _ -> page
                     | None -> Wire.map_get_uuid node "block/uuid" in
                   match page with
                   | None -> Ui_task.resolve ([], 0)
                   | Some page when current () ->
                       search_rows ~page st.svs repo v.input false (current_page_limit v.expanded)
                   | Some _ -> Ui_task.resolve ([], 0))
          | Some G_codes -> search_rows ~code_only:true st.svs repo v.input false 20
          | _ -> search_rows st.svs repo v.input v.move_mode (nodes_limit v.move_mode v.expanded)
        in
        if current () then begin
          let rows = List.filter (keep_cmdk_row v.input) source_rows in
          (* With no nodes a file can still displace Create as the Enter target. *)
          let wait_for_files = v.filter = Some G_files || (v.filter = None && rows = []) in
          if not wait_for_files then publish rows total [];
          if v.filter = None || v.filter = Some G_files then
            ignore (let* items = files in
                    if items <> [] || wait_for_files then publish rows total items;
                    Ui_task.resolve ())
        end;
        Ui_task.resolve ()
      in
      let ready = ref (not coalesce) and verified = ref (not navigate) in
      let dispatch () =
        if !ready && !verified && current () then enqueue_search st repo gen current body
      in
      if coalesce then st.svs.Svs.set_timeout (fun () -> ready := true; dispatch ()) search_debounce_ms;
      if navigate then
        enqueue_search st repo gen current (fun () ->
            let* rows, total = search_rows ~navigation:true st.svs repo v.input false
                (nodes_limit false v.expanded) in
            let rows = List.filter (keep_cmdk_row v.input) rows in
            if rows <> [] then publish rows total [];
            verified := true;
            dispatch ();
            Ui_task.resolve ())
      else dispatch ();
      if v.sidebar && v.filter = None then load_recents st repo

(* the create row must not depend on the worker search resolving *)
let upsert_create ?(source_rows = []) v =
  let others =
    v.groups
    |> List.filter (fun (g : group) ->
           g.gid <> G_create && (v.filter <> Some G_nodes || g.gid <> G_filters))
    |> List.map (fun g ->
           { g with gitems = List.filter (fun (it : item) -> it.gid <> G_create) g.gitems })
  in
  (* This runs on each keystroke before the debounced search. Only pages
     can hide Create, so avoid rendering cached block breadcrumbs here. *)
  let rows = List.filter exact_page_candidate source_rows
    |> List.mapi (fun i w -> item_of_row w i) in
  let items = if node_exists ~source_rows v.input rows then [] else create_items v.input in
  let g =
    { gid = G_create; gtitle = ""; gitems = items
    ; gtotal = 0; glimit = 1; gexpanded = false; gfilter_active = false }
  in
  let rec before_filters before = function
    | [] -> List.rev_append before [ g ]
    | ({ gid = G_filters; _ } :: _ as rest) -> List.rev_append before (g :: rest)
    | other :: rest -> before_filters (other :: before) rest
  in
  let groups =
    if starts_with_slash v.input then
      if v.filter = Some G_nodes then visible_groups v (cached_filters v) @ others
      else others
    else match v.filter with
      | Some _ -> others @ [ g ]
      | None -> before_filters [] others
  in
  { v with
    groups = groups |> append_create_to_matches
             |> List.filter (fun g -> g.gitems <> []) |> renumber
  }

let on_input st q =
  let previous = get st in
  if previous.input <> q || not previous.edited then begin
    ignore (Ui_effect.issue st.req);
    ignore (Ui_effect.issue st.reveal_req);
    st.pending_enter := None;
    set_in st (fun v ->
        let v = { v with input = q; edited = true; hl = -1; locked = false;
                         mouse = false; results_query = "" } in
        if v.move_mode || !(st.composing) then v else upsert_create v);
    if not !(st.composing) then refresh ~clear:false ~coalesce:true st
  end

let on_composition st composing =
  if (get st).open_ && composing <> !(st.composing) then begin
    st.composing := composing;
    st.pending_enter := None;
    ignore (Ui_effect.issue st.req);
    ignore (Ui_effect.issue st.reveal_req);
    if not composing then begin
      set_in st (fun v -> if v.move_mode then v else upsert_create v);
      refresh ~clear:false ~coalesce:true st
    end
  end

(* -- open/close ------------------------------------------------------ *)

let cancel_requests st =
  st.composing := false;
  st.next_search := None;
  st.pending_enter := None;
  ignore (Ui_effect.issue st.req);
  ignore (Ui_effect.issue st.reveal_req);
  ignore (Ui_effect.issue st.recents_req)

let open_palette ?(move = false) st =
  cancel_requests st;
  (* publish the reset view before opening: the mount reads derived signals
     whose republish lags the source publish by one stabilize round, so
     this separate flush guarantees every derived map already carries the
     values the modal must mount with — a stale mount remounts
     mid-stabilize and emits create+drop ops for the same extension nodes
     in one batch, which the store/dom replay cannot survive *)
  let svs = st.svs in
  let tip = if svs.Svs.random () < 0.5 then 0 else 1 in
  (* Mounting the dialog commits and exits the editor. Keep the logical
     edit target so canceling the transient palette can re-enter it; the
     UUID alone remains the move-blocks fallback. *)
  let restore_edit_at_open =
    if svs.Svs.editor_ready () then svs.Svs.editing_target () else None in
  (* Selection has no focused host element, so capture the same logical
     snapshot the dialog focus-return stack uses before modal focus or the
     opening pointer can displace it. *)
  let restore_selection_at_open =
    if svs.Svs.editor_ready () then svs.Svs.selection_target () else None in
  let editing_at_open =
    Option.map (fun target -> target.Svs.target_uuid) restore_edit_at_open in
  set_in st (fun v ->
          { v with groups = []; hl = -1; recents = []; files = []
          ; editing_at_open
          ; restore_edit_at_open
          ; restore_selection_at_open
          ; input = (if move then "" else v.input)
          ; move_mode = move
          ; mouse = false
          ; edited = false
          ; filter_results = None
          (* cljs move-selected-blocks opens via go-to-search! :nodes,
             which pins the nodes filter — keeps recents/filters out *)
          ; filter = (if move then Some G_nodes else None)
          ; tip });
  set_in st (fun v -> { v with open_ = true });
  let q = (get st).input in
  (* prime synchronously so commands show before the search lands *)
  apply_results st q move [] [] 0;
  refresh st;
  (match svs.Svs.repo () with
   | Some repo -> load_recents st repo
   | None -> ());
  (* focus+fill on mount — the host retries until the modal input exists *)
  svs.Svs.focus_input_init q

let close st =
  st.split_picker <- None;
  cancel_requests st;
  set_in st (fun v ->
      { v with open_ = v.sidebar
      ; editing_at_open = None
      ; restore_edit_at_open = None
      ; restore_selection_at_open = None
      ; input = (if v.sidebar then v.input else "")
      ; filter = (if v.sidebar then v.filter else None) })

let clear_filter st =
  set_in st (fun v -> { v with filter = None });
  refresh st

(* A sidebar search owns its query and loads recent pages independently. *)
let make_sidebar scheduler svs q : t =
  let st = make ~register:false scheduler svs in
  set_in st (fun v -> { v with input = q; edited = true; sidebar = true;
    open_ = true });
  refresh st;
  st

(* Pin the whole query independently of the highlighted result. *)
let open_search_sidebar st =
  let v = get st in
  close st;
  st.svs.Svs.sidebar_add_search v.input

let clear_or_close st =
  ignore (Ui_effect.issue st.reveal_req);
  let v = get st in
  (* cljs esc: move mode never clears its pinned nodes filter — blank input
     closes the dialog, non-blank just clears the text *)
  if Option.is_some st.split_picker then (close st; true)
  else if v.filter <> None && not v.move_mode then (clear_filter st; true)
  else if query_is_blank v.input then (close st; true)
  else (
    set_in st (fun v -> { v with input = "" });
    st.svs.Svs.set_input_value "";
    refresh st;
    true)

(* -- highlight ------------------------------------------------------- *)

let set_hl st i mouse =
  if (get st).hl <> i then st.pending_enter := None;
  set_in st (fun v -> { v with hl = i; mouse; locked = not mouse && i >= 0 })

let move_hl st dir =
  let v = get st in
  let xs = flat_items v in
  let n = Array.length xs in
  if n > 0 then
    let i =
      let base =
        if v.hl >= 0 then v.hl
        else if not v.mouse && not v.locked then 0
        else if dir > 0 then -1 else 0 in
      ((base + dir) mod n + n) mod n
    in
    set_hl st i false;
    st.svs.Svs.scroll_row_index i

let toggle_expand st gid expand =
  set_in st (fun v ->
      { v with
        expanded =
          if expand then
            if List.mem gid v.expanded then v.expanded
            else gid :: v.expanded
          else List.filter (fun g -> g <> gid) v.expanded });
  let v = get st in
  let keep_nodes = v.locked && v.results_query = v.input in
  refresh ~clear:(not keep_nodes) st

(* -- run actions ----------------------------------------------------- *)

let toast st msg cls = st.svs.Svs.toast msg cls

let goto_page ?anchor st _repo uuid =
  (* navigation intent: commit and close any in-progress edit so the old
     page stops rendering an editor during the async load gap (e2e
     waits on .editor-visible and must not see the stale one) *)
  st.svs.Svs.exit_edit ();
  (* cljs redirect-to-page! adds the page to recents — mark the nav so
     the sidebar pushes it once the page loads *)
  st.svs.Svs.mark_nav ();
  (* one navigation path: set the hash and let the router's hashchange
     resolve drive Navigate_to + load (a manual prefetch here double-
     fetched and bypassed nav_hash's ?graph-id) *)
  let hash = st.svs.Svs.nav_hash ("#/page/" ^ uuid) in
  let hash = match anchor with
    | Some anchor -> hash ^ (if String.contains hash '?' then "&" else "?")
        ^ "anchor=" ^ anchor
    | None -> hash in
  if Ui_services.nav_hash () = hash then
    Option.iter st.svs.Svs.jump_to_anchor anchor
  else Ui_services.nav_set_hash hash

type block_reveal =
  { target_uuid : string
  ; page_uuid : string option
  ; zoom : bool
  }

let page_uuid_of_block block =
  Option.bind (Wire.get block "block/page") (fun page ->
    match Wire.as_uuid page with
    | Some _ as uuid -> uuid
    | None -> Wire.map_get_uuid page "block/uuid")

let resolve_block_reveal st repo uuid =
  let invoke name args = st.svs.Svs.invoke name (Wire.String repo :: args) in
  let entity_fields = function
    | Wire.Tagged ("datascript/Entity", fields) -> fields
    | fields -> fields in
  let* response = invoke "thread-api/get-blocks"
    [Wire.Array [wmap ["id", Wire.Uuid uuid;
      "opts", wmap ["children?", Wire.Bool false]]]] in
  match Wire.elems response with
  | [pair] -> (match Wire.block_of_pair pair with
    | Some (Wire.Map _ as original) ->
        let id = match Wire.get original "db/id" with
          | Some id -> id
          | None -> failwith "CmdK block is missing db/id" in
        let* parents = invoke "thread-api/get-block-parents" [id; Wire.Int 1000] in
        let parents = List.map entity_fields (Wire.elems parents) in
        (* Parents are root-first. Only ancestors participate in the
           property-origin redirect; their original chain decides zoom. *)
        let origin_parent = List.find_map (fun parent ->
          match Wire.get parent "logseq.property/created-from-property" with
          | None | Some Wire.Nil | Some (Wire.Bool false) -> None
          | Some _ -> (match Wire.get parent "block/parent" with
            | None | Some Wire.Nil -> None
            | Some parent -> Some (entity_fields parent))) parents in
        let* origin = match origin_parent with
          | None -> Ui_task.resolve Wire.Nil
          | Some parent when Wire.map_get_uuid parent "block/uuid" <> None ->
              Ui_task.resolve parent
          | Some parent ->
              let id = match parent with
                | (Wire.Int _ | Wire.Int64 _) as id -> id
                | parent -> (match Wire.get parent "db/id" with
                  | Some id -> id
                  | None -> failwith "CmdK property-origin parent is missing db/id") in
              invoke "thread-api/pull"
                [Wire.Array [Wire.kw "db/id"; Wire.kw "block/uuid";
                  wmap ["block/page", Wire.Array [Wire.kw "block/uuid"]]]; id] in
        let target = if origin = Wire.Nil then original else origin in
        let target_uuid = match Wire.map_get_uuid target "block/uuid" with
          | Some uuid -> uuid
          | None -> failwith "CmdK reveal target is missing block/uuid" in
        let* page_uuid = match page_uuid_of_block target with
          | Some _ as page -> Ui_task.resolve page
          | None ->
              let* block = invoke "thread-api/pull"
                [Wire.Array [wmap ["block/page", Wire.Array [Wire.kw "block/uuid"]]];
                 Wire.Array [Wire.kw "block/uuid"; Wire.Uuid target_uuid]] in
              Ui_task.resolve (page_uuid_of_block block) in
        let zoom = List.exists (fun parent ->
          Wire.get parent "block/collapsed?" = Some (Wire.Bool true)) parents in
        Ui_task.resolve (Some {target_uuid; page_uuid; zoom})
    | _ -> Ui_task.resolve None)
  | _ -> Ui_task.resolve None

let goto_today_journal st repo =
  let day = st.svs.Svs.today_journal_day () in
  let* page_w =
    st.svs.Svs.invoke "thread-api/get-journal-page-by-day"
      [ Wire.String repo; Wire.Int day ]
  in
  match page_of_wire page_w with
  | None -> Ui_task.resolve ()
  | Some (uuid, _) -> (
      goto_page st repo uuid;
      Ui_task.resolve ())

(* worker create-page/create-class ops return the new entity's uuid as
   [:op-name uuid] *)
let created_uuid w =
  match Wire.get w "result" with
  | Some (Wire.Array [ _; Wire.Uuid u ]) -> Some u
  | Some (Wire.List [ _; Wire.Uuid u ]) -> Some u
  | _ -> None

let apply_create st op label on_ok =
  match st.svs.Svs.repo () with
  | None -> ()
  | Some repo ->
      (* navigation intent: commit and close any in-progress edit so the
         old page stops rendering an editor during the async gap (e2e
         waits on .editor-visible and must not see the stale one) *)
      st.svs.Svs.exit_edit ();
      ignore
        ((let* w =
           Outliner_request.submit ~origin:User_edit
             (fun name graph ops opts -> st.svs.Svs.invoke name [graph; ops; opts])
             (Wire.String repo) (Wire.Array [op]) (Wire.Map [])
         in
         match created_uuid w with
         | Some uuid -> on_ok repo uuid
         | None -> Ui_task.resolve ())  |> fun t -> Ui_task.catch t (fun e ->
                st.svs.Svs.console_error label e;
                Ui_task.resolve ()))

let navigate ?(split : (?anchor:string -> string -> bool) option) ?anchor st repo uuid =
  match split with
  | None -> goto_page ?anchor st repo uuid
  | Some finish ->
      st.svs.Svs.exit_edit ();
      st.svs.Svs.mark_nav ();
      ignore (finish ?anchor uuid)

let create_page ?split st title =
  apply_create st
    (st.svs.Svs.create_page_op title)
    "cmdk create-page failed"
    (fun repo uuid ->
      if st.svs.Svs.repo () <> Some repo then Ui_task.resolve ()
      else begin
      (* a fresh page has no blocks; append_block inserts the first
         block and enters edit mode on it — wait for the navigation's
         Page_loaded so it lands on the new page *)
      (* Page_loaded effects run before the reducer commits the new
         route_page, so append_block called inline still sees the
         previous route (no page / the old page) and silently does
         nothing — the new page opened with no editing block and the
         first keystrokes were lost. Defer one tick so it reads the
         loaded page. *)
      st.svs.Svs.on_page_loaded uuid (fun () ->
          st.svs.Svs.set_timeout (fun () -> st.svs.Svs.append_block ()) 0);
      navigate ?split st repo uuid;
      Ui_task.resolve ()
      end)

let create_tag st title =
  apply_create st
    (st.svs.Svs.create_class_op title)
    "cmdk create-tag failed"
    (fun repo uuid ->
      if st.svs.Svs.repo () <> Some repo then Ui_task.resolve ()
      else
        let* tag =
          st.svs.Svs.invoke "thread-api/pull"
            [ Wire.String repo; Wire.Array [ Wire.kw "db/id" ];
              Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid uuid ] ]
        in
        if st.svs.Svs.repo () = Some repo then (
          let db_id = Option.bind (Wire.get tag "db/id") Wire.as_int in
          match db_id with
          | Some db_id -> st.svs.Svs.open_tag_dialog ~uuid ~db_id ~title
          | None -> Ui_services.log_error "cmdk created tag has no database ID");
        Ui_task.resolve ())

(* cljs developer/validate-db only invokes the worker; success/error
   toasts come from the worker :notification broadcast (same English
   copy as master). Do not duplicate hardcoded English here. *)
let validate_graph st repo =
  ignore
    ((let* _ =
       st.svs.Svs.invoke "thread-api/validate-db" [ Wire.String repo; Wire.Map [] ]
     in
     Ui_task.resolve ())  |> fun t -> Ui_task.catch t (fun e ->
            st.svs.Svs.console_error "validate-db failed" e;
            Ui_task.resolve ()))

(* "Move blocks to" trigger: move the selection (or the editing block)
   to the bottom of the chosen page — cljs editor/move-blocks trigger *)
let run_move st target =
  let uuids =
    if st.svs.Svs.editor_ready () then
      (* document order, not String_set uuid order — the worker applies
         move-blocks in the given order *)
      match st.svs.Svs.selected_uuids () with
      | [] -> Option.to_list (get st).editing_at_open
      | sel -> sel
    else []
  in
  close st;
  if uuids <> [] then (
    st.svs.Svs.clear_selection ();
    (* committing the dirty editing buffer must run before the move —
       move-blocks carries no titles, and apply would cancel the
       debounced save and lose it *)
    if st.svs.Svs.editor_ready () && st.svs.Svs.editing_uuid () <> None then
      st.svs.Svs.exit_edit ();
    ignore
      (st.svs.Svs.apply_ops
         [ st.svs.Svs.move_blocks_bottom_op uuids target ]))


(* :editor/add-reaction — applies to the block selection (or the block
   being edited); the picker anchors on the first target's row *)
let target_uuids st : string list =
  let sel = st.svs.Svs.selected_set () in
  if sel <> [] then sel
  else
    match st.svs.Svs.editing_uuid () with
    | Some e -> [ e ]
    | None -> []

let run_add_reaction st =
  close st;
  match target_uuids st with
  | [] -> ()
  | uuids -> (
      (* cljs icon-search {:tabs [[:emoji]] :default-tab :emoji} —
         the reaction picker is emoji-only, anchored on the first
         target's row *)
      st.svs.Svs.pick_emoji ~block_uuid:(List.hd uuids)
        ~on_chosen:(fun emoji_id ->
          ignore
            (st.svs.Svs.apply_ops
               (List.map
                  (fun u ->
                    st.svs.Svs.mk_op "toggle-reaction"
                      [ Wire.Uuid u; Wire.String emoji_id
                      ; Wire.Nil ])
                  uuids))))

(* :editor/add-comment — cljs add-comment-to-current-context! *)
let run_add_comment st _repo =
  close st;
  st.svs.Svs.add_comment ()

(* :editor/add-property-icon — cljs opens the property dialog on
   :logseq.property/icon, whose editing cell is the icon picker; LUI
   opens the same picker chrome directly on the anchored block *)
let run_add_property_icon st =
  close st;
  match target_uuids st with
  | [] -> ()
  | uuids ->
      ignore
        (let* has_icon =
           st.svs.Svs.entity_has_prop ~uuid:(List.hd uuids)
             ~prop:"logseq.property/icon"
         in
         st.svs.Svs.pick_icon ~block_uuid:(List.hd uuids) ~del:has_icon
           ~on_chosen:(fun c ->
             let op_for u =
               match c with
               | Svs.Icon_remove ->
                   st.svs.Svs.mk_op "remove-block-property"
                     [ Wire.Uuid u
                     ; Wire.Keyword "logseq.property/icon" ]
               | Svs.Icon_emoji id ->
                   st.svs.Svs.mk_op "set-block-property"
                     [ Wire.Uuid u
                     ; Wire.Keyword "logseq.property/icon"
                     ; Wire.Map
                         [ Wire.Keyword "type", Wire.Keyword "emoji"
                         ; Wire.Keyword "id", Wire.String id ] ]
               | Svs.Icon_tabler (id, color) ->
                   st.svs.Svs.mk_op "set-block-property"
                     [ Wire.Uuid u
                     ; Wire.Keyword "logseq.property/icon"
                     ; Wire.Map
                         ([ Wire.Keyword "type"
                          , Wire.Keyword "tabler-icon"
                          ; Wire.Keyword "id", Wire.String id ]
                         @ (match color with
                            | Some c ->
                                [ Wire.Keyword "color"
                                , Wire.String c ]
                            | None -> [])) ]
             in
             ignore
               (st.svs.Svs.apply_ops (List.map op_for uuids)));
         Ui_task.resolve ())

(* palette dispatch for commands that map onto existing editor/sidebar/
   settings actions; None when the id has no local equivalent *)
let editor_action st cid : (unit -> unit) option =
  let first_target f () =
    match target_uuids st with u :: _ -> f u | [] -> ()
  in
  match cid with
  | "editor/indent" -> Some (fun () -> st.svs.Svs.indent true)
  | "editor/outdent" -> Some (fun () -> st.svs.Svs.indent false)
  | "editor/delete-selection" -> Some (fun () -> st.svs.Svs.delete_selection ())
  | "editor/select-all-blocks" -> Some (fun () -> st.svs.Svs.select_all ())
  | "editor/select-parent" ->
      Some
        (first_target (fun u ->
             match st.svs.Svs.find_parent_uuid u with
             | Some p -> st.svs.Svs.select_single p
             | None -> ()))
  | "editor/open-edit" ->
      Some st.svs.Svs.open_selected_block
  | "editor/open-selected-blocks-in-sidebar" ->
      Some (fun () -> st.svs.Svs.sidebar_open_uuids (target_uuids st))
  | "editor/toggle-open-blocks" -> Some (fun () -> st.svs.Svs.toggle_open_blocks ())
  | "editor/cycle-todo" ->
      Some
        (fun () -> st.svs.Svs.cycle_todo (target_uuids st))
  | "editor/undo" -> Some (fun () -> st.svs.Svs.undo ())
  | "editor/redo" -> Some (fun () -> st.svs.Svs.redo ())
  | "editor/quick-add" -> Some (fun () -> st.svs.Svs.quick_add ())
  | "editor/copy" -> Some (fun () -> st.svs.Svs.copy_selection ())
  | "editor/copy-text" -> Some st.svs.Svs.copy_selection_text
  | "editor/cut" ->
      Some st.svs.Svs.cut_selection
  | "editor/up" | "editor/down" | "editor/left" | "editor/right"
  | "editor/select-up" | "editor/select-down"
  | "editor/select-block-up" | "editor/select-block-down"
  | "editor/move-block-up" | "editor/move-block-down"
  | "editor/collapse-block-children" | "editor/expand-block-children"
  | "editor/toggle-block-children"
  | "editor/copy-page-url" | "window/close"
  | "editor/insert-link" | "editor/new-block" | "editor/new-line"
  | "editor/backspace" | "editor/delete" | "editor/escape-editing"
  | "editor/follow-link" | "editor/open-link-in-sidebar" | "editor/zoom-in"
  | "editor/zoom-out" | "editor/backward-kill-word" | "editor/backward-word"
  | "editor/beginning-of-block" | "editor/clear-block" | "editor/copy-embed"
  | "editor/end-of-block" | "editor/forward-kill-word" | "editor/forward-word"
  | "editor/kill-line-after" | "editor/kill-line-before"
  | "editor/paste-text-in-one-block-at-point" | "editor/bold" | "editor/highlight"
  | "editor/italics" | "editor/strike-through" | "editor/insert-youtube-timestamp" ->
      Some (fun () -> st.svs.Svs.editor_command cid)
  | "editor/toggle-display-hidden-properties" ->
      Some (fun () -> st.svs.Svs.toggle_hidden_props ())
  | _ -> None

let shortcut_action cid : (unit -> unit) option =
  match !latest_st with
  | None -> None
  | Some st -> (
  match cid with
  | "page/toggle-favorite" -> Some st.svs.Svs.sidebar_toggle_favorite
  | "misc/copy" -> Some (fun () -> st.svs.Svs.copy_selection ())
  | "go/backward" -> Some (fun () -> !nav_back_hook ())
  | "go/forward" -> Some (fun () -> !nav_fwd_hook ())
  | "tabs/new" -> Some (fun () -> !workspace_new_hook ())
  | "tabs/close" -> Some (fun () -> !workspace_close_hook ())
  | "tabs/next" -> Some (fun () -> !workspace_cycle_hook 1)
  | "tabs/prev" -> Some (fun () -> !workspace_cycle_hook (-1))
  | "tabs/next-pane" -> Some (fun () -> !pane_focus_hook 1)
  | "tabs/prev-pane" -> Some (fun () -> !pane_focus_hook (-1))
  | "tabs/select-1" -> Some (fun () -> !workspace_index_hook 0)
  | "tabs/select-2" -> Some (fun () -> !workspace_index_hook 1)
  | "tabs/select-3" -> Some (fun () -> !workspace_index_hook 2)
  | "tabs/select-4" -> Some (fun () -> !workspace_index_hook 3)
  | "tabs/select-5" -> Some (fun () -> !workspace_index_hook 4)
  | "tabs/select-6" -> Some (fun () -> !workspace_index_hook 5)
  | "tabs/select-7" -> Some (fun () -> !workspace_index_hook 6)
  | "tabs/select-8" -> Some (fun () -> !workspace_index_hook 7)
  | "tabs/select-last" -> Some (fun () -> !workspace_index_hook 8)
  | "sidebar/clear" -> Some st.svs.Svs.sidebar_clear
  | "sidebar/close-top" -> Some st.svs.Svs.sidebar_close_top
  | "ui/toggle-contents" -> Some st.svs.Svs.sidebar_ensure_contents
  | "ui/select-theme-color" ->
      Some
        (fun () ->
          (* cljs show-themes-modal! true → open-select-theme! *)
          st.svs.Svs.open_themes_select ())
  | "ui/customize-appearance" ->
      Some
        (fun () ->
          (* cljs :ui/toggle-appearance — appearance popup anchored to
             the toolbar dots trigger *)
          st.svs.Svs.appearance_popup ())
  | _ -> editor_action st cid
  )

let rec run_item ?(destination = `Current) st it =
  st.pending_enter := None;
  let v = get st in
  if not !(st.composing) && current_item v it then begin
  let reveal_gen = Ui_effect.issue st.reveal_req in
  let repo = st.svs.Svs.repo () in
  (* Closing the picker clears its intent. Commit it only once the selected
     destination is known and the request is still current. *)
  let split = if destination = `Current then Option.map (fun p -> p.finish) st.split_picker else None in
  let navigate ?anchor repo uuid = navigate ?split ?anchor st repo uuid in
  (match v.move_mode, destination, it.act with
   | true, _, (Open_page target | Open_block target) -> run_move st target
   | false, `Tab, (Open_page uuid | Open_block uuid) ->
       close st;
       st.svs.Svs.layout_open_tab_uuid uuid
   | false, `Sidebar, (Open_page uuid | Open_block uuid) ->
       close st;
       st.svs.Svs.sidebar_open_uuid uuid
   | _ -> (
   match it.act with
   | Create_page title ->
       close st;
       create_page ?split st title
   | Create_tag title ->
       close st;
       create_tag st title
   | Open_page uuid ->
       close st;
       Option.iter (fun repo -> navigate repo uuid) repo
   | Open_block uuid ->
       Option.iter
         (fun repo ->
           ignore
             (let* reveal = resolve_block_reveal st repo uuid in
              if Ui_effect.is_current st.reveal_req reveal_gen
                 && st.svs.Svs.repo () = Some repo then
                Option.iter (fun reveal ->
                  if reveal.zoom then navigate repo reveal.target_uuid
                  else Option.iter (fun page ->
                    navigate ~anchor:("ls-block-" ^ reveal.target_uuid) repo page)
                    reveal.page_uuid;
                  (* An embedded search stays open and its filter refresh
                     can finish independently of the committed navigation. *)
                  if not v.sidebar then close st) reveal;
              Ui_task.resolve ()))
         repo
   | Set_filter gid ->
       let input, _ = filter_query_parts v.input in
       set_in st (fun v ->
           { v with filter = Some gid; input; hl = -1; mouse = false });
       st.svs.Svs.set_input_value input;
       st.svs.Svs.focus_search_input ();
       st.svs.Svs.reset_search_scroll ();
       refresh st
   | Select_theme theme ->
       st.svs.Svs.select_theme theme;
       close st
   | Run cid ->
       (* cljs command-palette/invoke-command — history only for palette
          picks, not for shortcut dispatch_id *)
       (match
          List.find_opt (fun c -> c.Svs.id = cid)
            (st.svs.Svs.commands () @ st.svs.Svs.plugin_commands ())
        with
        | Some c -> record_invoke st.svs c
        | None -> ());
       run_with_lifecycle st repo cid
   | Open_file path ->
       close st;
       st.svs.Svs.exit_edit ();
       Ui_services.nav_set_hash
         (st.svs.Svs.nav_hash ("#/file/" ^ Ui_services.uri_encode_component path))))
  end

(* cljs invoke-command: record the invoke in "commands-history" then
   dispatch the shortcut's :f. Many cljs handlers need an editing
   context the open palette lacks; they degrade to close+no-op like
   cljs does when the context is missing *)
and run_command st repo (cid : string) =
  if String.length cid > 7 && String.sub cid 0 7 = "plugin." then (
    (* plugin simple command — cljs handle-exec →
       LSPluginCore.hookEditor(eventKey, payload) *)
    close st;
    st.svs.Svs.exec_palette_command cid)
  else
  let nav hash =
    (* navigation intent, same as goto_page: commit and close any
       in-progress edit — go/journals etc. can target the current route,
       where the hash no-ops and no later hook clears the editor *)
    st.svs.Svs.exit_edit ();
    close st;
    let target_hash = st.svs.Svs.nav_hash hash in
    (* Setting an identical hash emits no navigation event. *)
    let same = Ui_services.nav_hash () = target_hash in
    Ui_services.nav_set_hash target_hash;
    if same then st.svs.Svs.resolve_route ()
  in
  let goto_journal_day day =
    match repo with
    | Some repo ->
        ignore
          (let* w =
            st.svs.Svs.invoke "thread-api/get-journal-page-by-day"
              [ Wire.String repo; Wire.Int day ]
          in
          match page_of_wire w with
          | Some (u, _) ->
              goto_page st repo u;
              Ui_task.resolve ()
          | None ->
              (* cljs redirect-to-journal!: a journal that doesn't exist
                 yet goes through page/<create! — materialize it like the
                 palette's create_page (worker infers block/journal-day
                 from the title) *)
              let title = st.svs.Svs.journal_title_of_day day in
              create_page st title;
              (* cljs :journal/insert-today -> today-journal-created *)
              if day = st.svs.Svs.today_journal_day () then
                st.svs.Svs.hook_app "today-journal-created";
              Ui_task.resolve ())
    | None -> ()
  in
  let rel_journal delta = (* today's journal +/- delta days *)
    close st;
    goto_journal_day (st.svs.Svs.rel_journal_day delta)
  in
  let cur_day () = st.svs.Svs.route_page_journal_day () in
  (* cljs add-history lives only in command-palette/invoke-command —
     keyboard shortcuts call the handler :fn directly and must not
     pollute commands-history (otherwise Alt+Shift+I / mod+shift+k
     reorder the palette ahead of Toggle wide mode). *)
  match cid with
  | "tabs/split" ->
      (* The picker takes the place of the palette it was chosen from. *)
      close st;
      !pane_split_hook ()
  | "editor/move-blocks" ->
      (* stay open in move-blocks mode; cljs go-to-search! :nodes scopes
         the palette to the nodes group — no recents/filters *)
      set_in st (fun v ->
          { v with move_mode = true; filter = Some G_nodes; input = "" });
      st.svs.Svs.set_input_value "";
      st.svs.Svs.focus_search_input ();
      refresh st
  | "go/search" -> () (* keep palette open on the input *)
  | "go/search-in-page" ->
      set_in st (fun v ->
          { v with filter = Some G_current_page; input = "" });
      st.svs.Svs.set_input_value "";
      refresh st
  | "go/search-themes" ->
      set_in st (fun v ->
          { v with filter = Some G_themes; input = "" });
      st.svs.Svs.set_input_value "";
      refresh st
  | "go/home" -> nav "#/"
  | "go/journals" ->
      (* cljs go-to-journals! — #/all-journals when a default-home page
         owns #/ *)
      ignore
        (let* hash = st.svs.Svs.journals_target () in
         Ui_task.resolve (nav hash))
  | "go/all-graphs" -> nav "#/graphs"
  | "go/all-pages" -> nav "#/all-pages"
  | "ui/toggle-settings" ->
      (* cljs toggle-settings-modal! — toggles the settings dialog,
         not the #/settings route *)
      close st;
      if st.svs.Svs.dialogs_is_open "settings" then
        st.svs.Svs.dialogs_close "settings"
      else st.svs.Svs.dialogs_open "settings"
  | "go/keyboard-shortcuts" ->
      (* cljs open-settings! :keymap — settings dialog on the keymap tab *)
      close st;
      st.svs.Svs.settings_open_at "keymap";
      st.svs.Svs.dialogs_open "settings"
  | "sidebar/open-today-page" ->
      close st;
      st.svs.Svs.sidebar_open_today ()
  | "go/tomorrow" -> rel_journal 1
  | "go/next-journal" -> (
      close st;
      let day = Option.value (cur_day ()) ~default:(st.svs.Svs.today_journal_day ()) in
      goto_journal_day (st.svs.Svs.shift_journal_day day 1))
  | "go/prev-journal" -> (
      close st;
      let day = Option.value (cur_day ()) ~default:(st.svs.Svs.today_journal_day ()) in
      goto_journal_day (st.svs.Svs.shift_journal_day day (-1)))
  | "graph/add" -> nav "#/graphs"
  | "graph/open" | "graph/remove" ->
      close st;
      st.svs.Svs.dialogs_open (if cid = "graph/open" then "graph-open" else "graph-remove")
  | "graph/db-add" ->
      close st;
      st.svs.Svs.dialogs_open "new-graph"
  | "graph/export-as-html" ->
      close st;
      st.svs.Svs.export_graph_html ()
  | "publish/open-dialog" -> close st; st.svs.Svs.publish_page ()
  | "search/re-index" ->
      close st;
      Option.iter (fun repo ->
        st.svs.Svs.search_index_notice repo;
        ignore (st.svs.Svs.invoke
          "thread-api/search-build-blocks-indice-in-worker"
          [Wire.String repo; Wire.Bool true])) repo
  | "ui/clear-all-notifications" -> close st; st.svs.Svs.clear_notifications ()
  | "misc/export-block-data" ->
      close st;
      st.svs.Svs.export_data "block" (List.nth_opt (target_uuids st) 0)
  | "misc/export-page-data" ->
      close st;
      let page_uuid =
        if st.svs.Svs.route_is_block_zoom () then None
        else st.svs.Svs.route_page_uuid ()
      in
      st.svs.Svs.export_data "page" page_uuid
  | "misc/export-graph-ontology-data" ->
      close st; st.svs.Svs.export_data "graph-ontology" None
  | "misc/import-edn-data" -> close st; st.svs.Svs.import_data ()
  | "dev/show-block-data" | "dev/show-block-ast" ->
      close st;
      st.svs.Svs.show_data cid (List.nth_opt (target_uuids st) 0)
  | "dev/show-page-data" ->
      close st; st.svs.Svs.show_data cid (List.nth_opt (target_uuids st) 0)
  | "dev/recompute-checksum" | "dev/export-client-ops-sqlite" ->
      close st; st.svs.Svs.export_data cid None
  | "dev/performance-debug" ->
      let on =
        match Ui_services.storage_get "dev-performance-bar" with
        | Some "true" | Some "1" -> true
        | _ -> false
      in
      Ui_services.storage_set "dev-performance-bar" (if on then "false" else "true");
      close st
  | "dev/gc-graph" ->
      close st;
      Option.iter (fun repo -> ignore (st.svs.Svs.invoke "thread-api/gc-graph"
        [Wire.String repo])) repo
  | "dev/validate-db" ->
      close st;
      Option.iter (validate_graph st) repo
  | "dev/rtc-start" -> (
      close st;
      match repo with Some r -> st.svs.Svs.rtc_start r | None -> ())
  | "dev/rtc-stop" ->
      close st;
      st.svs.Svs.rtc_stop ()
  | "ui/toggle-left-sidebar" ->
      close st;
      st.svs.Svs.toggle_left_sidebar ()
  | "ui/toggle-right-sidebar" ->
      close st;
      st.svs.Svs.toggle_right_sidebar ()
  | "ui/toggle-help" ->
      close st;
      st.svs.Svs.toggle_help ()
  | "ui/goto-plugins" ->
      (* cljs goto-plugins-dashboard! — plugins dialog *)
      close st;
      st.svs.Svs.dialogs_open "plugins"
  | "ui/toggle-wide-mode" ->
      close st;
      st.svs.Svs.settings_toggle_wide ()
  | "ui/toggle-document-mode" ->
      close st;
      st.svs.Svs.settings_toggle_document ()
  | "ui/highlight-recent-blocks" ->
      close st;
      st.svs.Svs.settings_toggle_recent ()
  | "ui/toggle-theme" ->
      close st;
      st.svs.Svs.settings_toggle_theme ()
  | "editor/add-property" ->
      close st;
      st.svs.Svs.open_property_dialog ()
  (* cljs :editor/new-property {:property-key _} — the named property's
     dedicated picker, not the generic property sheet *)
  | "editor/add-property-deadline" | "editor/add-property-status"
  | "editor/add-property-priority" | "editor/set-tags" ->
      close st;
      (match target_uuids st with
       | _ :: _ as uuids ->
           st.svs.Svs.open_named_property ~uuids
             ~ident:
               (match cid with
                | "editor/add-property-deadline" ->
                    "logseq.property/deadline"
                | "editor/add-property-status" ->
                    "logseq.property/status"
                | "editor/add-property-priority" ->
                    "logseq.property/priority"
                | _ -> "block/tags")
       | [] -> ())
  | "editor/add-property-icon" -> run_add_property_icon st
  | "editor/add-reaction" -> run_add_reaction st
  | "editor/add-comment" -> run_add_comment st repo
  | "go/flashcards" ->
      close st;
      st.svs.Svs.sidebar_toggle_cards ()
  | "editor/toggle-number-list" ->
      close st;
      st.svs.Svs.toggle_own_list (st.svs.Svs.selected_uuids ())
  | "ui/toggle-brackets" ->
      close st;
      st.svs.Svs.config_toggle "ui/show-brackets?" true
  | _ -> (
      (match shortcut_action cid with
       | Some f -> f ()
       | None -> ());
      if (get st).open_ then close st)


(* cljs hook-lifecycle-fn! — before/after-command-invoked:<cid> wraps
   every command dispatch (palette pick, shortcut, invoke_external_ *)
and run_with_lifecycle st repo (cid : string) =
  st.svs.Svs.hook_app ("before-command-invoked:" ^ cid);
  run_command st repo cid;
  st.svs.Svs.hook_app ("after-command-invoked:" ^ cid)


(* Enter typed while the current query is still unresolved must not fall
   through to the always-actionable Create row, nor silently activate a stale
   page/block row. Register the keypress against the input and consume it when
   that query's verified results land. *)
let results_pending v =
  not (query_is_blank v.input) && v.results_query <> v.input

let rec run_highlighted ?(destination = `Current) st =
  let v = get st in
  let defer () =
    if v.open_ && not !(st.composing) then
      st.pending_enter := Some
        { enter_input = v.input; enter_fire = (fun () -> run_highlighted ~destination st) }
  in
  let wait_for_results it =
    results_pending v
    && (match it.act with
        | Create_page _ | Create_tag _ -> true
        | Open_page _ | Open_block _ | Open_file _ | Select_theme _ -> true
        | Set_filter _ | Run _ -> false)
  in
  if not !(st.composing) then match highlighted_item v with
  | Some it when wait_for_results it -> defer ()
  | Some it -> run_item ~destination st it
  | None when results_pending v -> defer ()
  | None -> ()

let copy_highlighted_ref st =
  let v = get st in
  match actionable_highlight v with
  | Some { act = Open_page uuid | Open_block uuid; _ } ->
      Ui_services.clipboard_copy ("[[" ^ uuid ^ "]]");
      close st;
      true
  | _ -> false

let open_current_item_link st =
  let warn key = st.svs.Svs.toast (st.svs.Svs.i18n key) "warning" in
  let open_link key = function
    | Some "" -> Ui_services.env_open_url "about:blank"
    | Some link -> Ui_services.env_open_url link
    | None -> warn key in
  let v = get st in
  match st.svs.Svs.repo (), actionable_highlight v with
  | Some repo, Some { act = Open_page uuid; _ } ->
      ignore (let* result = st.svs.Svs.invoke "thread-api/get-first-url-property-value"
        [Wire.String repo; Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]] in
        open_link "cmdk.error/no-page-link" (Wire.as_string result);
        Ui_task.resolve ())
  | Some repo, Some { act = Open_block uuid; _ } ->
      ignore (let* result = st.svs.Svs.invoke "thread-api/pull"
        [Wire.String repo; Wire.Array [Wire.kw "block/title"];
         Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]] in
        open_link "cmdk.error/no-block-link"
          (Option.bind (Wire.map_get_string result "block/title") st.svs.Svs.first_url);
        Ui_task.resolve ())
  | _ -> warn "cmdk.error/no-search-item-link"

(* keyboard-shortcut entry point: run a command id exactly as the
   palette would. Palette-shaped commands open the palette in the right
   mode first; everything else dispatches straight through run_command *)
let open_commands st =
  open_palette st;
  set_in st (fun v -> {v with filter = Some G_commands; input = ""});
  st.svs.Svs.set_input_value "";
  refresh st

let dispatch_id (cid : string) =
  match !latest_st with
  | Some st -> (
      match cid with
      | "go/search" -> if not (get st).open_ then open_palette st
      | "command-palette/toggle" ->
          if (get st).open_ then close st
          else open_commands st
      | "go/search-in-page" | "editor/move-blocks" | "go/search-themes" ->
          if not (get st).open_ then open_palette st;
          run_with_lifecycle st (st.svs.Svs.repo ()) cid
      | _ -> run_with_lifecycle st (st.svs.Svs.repo ()) cid)
  | None -> ()

(* group of the currently highlighted item (for mod+down expand) *)
let hl_group st =
  let v = get st in
  Option.map (fun (it : item) -> it.gid) (highlighted_item v)

(* open the current palette without a handle — global shortcuts
   (mod+k, mod+shift+p) fire before any caller holds st *)
let open_latest ?(move = false) () =
  match !latest_t with
  | Some st ->
      (* Move mode switches an already open palette over. *)
      if (get st).open_ && not move then () else open_palette ~move st
  | None -> ()

let pick_split ~trigger finish =
  match !latest_t with
  | Some st when not (get st).open_ ->
      st.split_picker <- Some { trigger; finish };
      open_palette st
  | _ -> ()

(* mod+shift+k (go/search-in-page): the command-table arm only scopes an
   already-open palette; the chord must also open it when closed *)
let open_in_page () =
  match !latest_t with
  | Some st ->
      if not (get st).open_ then open_palette st;
      set_in st (fun v -> { v with filter = Some G_current_page; input = "" });
      st.svs.Svs.set_input_value "";
      refresh st
  | None -> ()
