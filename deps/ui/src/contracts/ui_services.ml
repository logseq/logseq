type storage = {
  get : string -> string option;
  set : string -> string -> unit;
  remove : string -> unit;
}

type presentation_rate = Unavailable | Idle | Measuring | Measured of float

type native_performance_sample = { fps : presentation_rate; panel_open : bool }

type native_performance = {
  current : unit -> native_performance_sample;
  subscribe : (native_performance_sample -> unit) -> (unit -> unit);
  toggle_panel : unit -> unit;
}

(* Desktop API/MCP server control surface. The implementation is
   registered only by the native desktop app; browser builds observe
   [desktop_server () = None]. Status strings mirror the Electron
   renderer contract: starting/running/closing/closed/error/stopped. *)
type server_token = {
  server_token_name : string;
  server_token_value : string;
}

type server_state = {
  server_status : string;
  server_error : string option;
  server_host : string;
  server_port : int;
  server_tokens : server_token list;
  server_autostart : bool;
  server_mcp_enabled : bool;
  server_feature_enabled : bool;
}

type server_config_patch = {
  patch_host : string option;
  patch_port : int option;
  patch_tokens : server_token list option;
  patch_autostart : bool option;
  patch_mcp_enabled : bool option;
}

type desktop_server = {
  server_get_state : unit -> server_state;
  server_subscribe : (server_state -> unit) -> (unit -> unit);
  server_start : unit -> (unit, string) result;
  server_stop : unit -> (unit, string) result;
  server_restart : unit -> (unit, string) result;
  server_set_config : server_config_patch -> (unit, string) result;
  server_set_feature_enabled : bool -> unit;
  server_set_mcp_enabled : bool -> (unit, string) result;
}

(* Application tokens delivered to the body scope on both hosts.
   Global mode/accent declarations are owned by the shared CSS palette. *)
type theme_snapshot = {
  mode : string;
  vars : (string * string) list;
  palette_overrides : (string * string) list;
}

(* Semantic theme service. Preference persistence keeps the existing raw
   storage format (cljs-quoted values under "system-theme?"/"theme") —
   callers pass and receive plain semantic values like "dark". *)
type theme = {
  mode : unit -> string;
  (* Current preference: "light" | "dark" | "system". *)
  system_default : unit -> bool;
  (* Whether "system" is the default mode on this host (desktop platforms). *)
  prefers_dark : unit -> bool;
  (* Live host appearance query — re-read on every call so a system change
     resolves the current effective mode. *)
  set_system_pref : bool -> unit;
  (* Persist the system-follow flag. *)
  set_theme_pref : string -> unit;
  (* Persist the effective theme ("dark" | "light"). *)
  apply_dataset : string -> unit;
  (* Document data attributes for the effective mode (data-theme). *)
  apply_classes : string -> unit;
  (* Document/body class swap for the effective mode. *)
  apply_snapshot : theme_snapshot -> unit;
  (* Deliver the resolved theme snapshot for the effective mode: the
     shared layer owns the token values ([Ui_theme.snapshot]); the
     platform applies them to the body token scope on Web and native.
     Global mode/accent variables come from the shared CSS palette. *)
}

(* Semantic navigation service — one hash route plus history and quiet
   replacement, matching the browser contract the native host emulates. *)
type nav = {
  hash : unit -> string;
  set_hash : string -> unit;
  (* Push a destination: updates the hash and notifies observers. *)
  replace_hash : string -> unit;
  (* Quiet rewrite: no history entry and no observer notification. *)
  cancel_navigation : string -> unit;
  (* Restore the outgoing entry after rejecting a navigation. *)
  pop_hash : unit -> string option;
  back : unit -> unit;
  forward : unit -> unit;
  on_change : (unit -> unit) -> unit;
  subscribe_change : (unit -> unit) -> (unit -> unit);
  (* Fires on hash changes only — navigation observers that must not also
     react to the imperative "ls:navigate" re-dispatch. *)
  on_navigate : (unit -> unit) -> unit;
  (* Fires on hash changes AND on the "ls:navigate" custom navigation event
     (imperative navigation that must resolve even when the hash repeats). *)
  search : unit -> string;
  query_param : string -> string option;
  hash_query_param : string -> string option;
  decode_uri : string -> string;
  reload : unit -> unit;
  (* Absolute-URL fields for share/link construction. Hosts without a
     public origin (native apps) return "" — the "open in another tab"
     surface degrades to the graph fragment, as before. *)
  origin : unit -> string;
  pathname : unit -> string;
}

(* Document/app chrome state the shared layer publishes. *)
type doc = {
  set_lang : string -> unit;
  (* Preferred-language preference read/write, quoted internally. *)
  preferred_lang : unit -> string;
  set_lang_pref : string -> unit;
  set_data : string -> string -> unit;
  rm_data : string -> unit;
  (* Arbitrary document data-* attributes (accent color, font) — same
     channel theme_apply_dataset uses for "theme". *)
  set_title : string -> unit;
  (* Window title — a no-op where the host owns the window chrome. *)
  reload : unit -> unit;
  (* Restart the whole document/renderer when the host has a distinct
     process-level restart path; otherwise same effect as reload. *)
  restart : unit -> unit;
}

(* Wall-clock fields in the host's local timezone. [month] is the
   calendar month (1-12), [day] the day of month, [wday] the weekday
   (0 = Sunday). of_fields must normalize overflow the way the JS Date
   constructor/setters do (e.g. month 13 -> January of year+1,
   day 0 -> last day of the previous month). *)
type date_fields = {
  year : int;
  month : int;
  day : int;
  wday : int;
  hours : int;
  minutes : int;
  seconds : int;
  ms : int;
}

type time = {
  now : unit -> float;
  local_fields : float -> date_fields;
  of_fields : date_fields -> float;
  parse : string -> float option;
  fmt_date : float -> string;
  (* Short locale date ("Oct 9, 2026" shape) — the cljs
     toLocaleDateString(undefined, {year numeric, month short,
     day numeric}) rendering. *)
}

(* Host log channel. Values pass through uninterpreted — each runtime
   formats them however its console/log sink does (web console objects,
   native stderr). *)
type log = {
  error : 'a. 'a -> unit;
  info : 'a. 'a -> unit;
  error_message : string -> unit;
  (* Plain error messages must remain observable on hosts without an
     object-console formatter. *)
}

(* Timing instrumentation for perf marks — a debug sink, never parsed. *)
type perf = { mark : string -> unit }

type uri = { encode_component : string -> string }

(* Clipboard ops are best-effort host requests; the task resolves when
   the host confirms. copy is the fire-and-forget plain-text write. *)
type block_clipboard = { text : string; html : string; logseq : string }

type clipboard = {
  supports_html : bool;
  copy : string -> unit;
  write_text : string -> unit Ui_task.t;
  write_blocks : cut:bool -> block_clipboard Ui_task.t -> unit Ui_task.t;
  read_blocks : (unit -> string option Ui_task.t) option;
  read_text : unit -> string Ui_task.t;
}

(* Per-tab/session storage — browser sessionStorage semantics: the
   values live only for the host session. *)
type session = {
  get : string -> string option;
  set : string -> string -> unit;
}

(* Editor model offset unit system: U16 — host layout offsets count
   UTF-16 code units; Bytes — host works on UTF-8 bytes. *)
type edit_units = [ `U16 | `Bytes ]

(* Host environment facts and capabilities — booleans are live queries,
   not snapshots. *)
type env = {
  publishing : unit -> bool;
  (* Static publishing-export build (window.logseq_db present). *)
  dev_build : unit -> bool;
  (* Development build flag. *)
  rtc_test_mode : unit -> bool;
  (* ?rtc-test=true query flag. *)
  online : unit -> bool;
  (* Host reports network reachability (navigator.onLine). *)
  is_mac : unit -> bool;
  (* macOS host platform detection. *)
  user_agent : unit -> string;
  language : unit -> string;
  native_drag : unit -> bool;
  (* The host drives block drags itself (no HTML5 drag layer). *)
  native_block_controls : unit -> bool;
  (* The host implements block-control behavior without relying on the
     application stylesheet's control-visibility rules. *)
  css_transform_icons : unit -> bool;
  (* The stylesheet supplies disclosure-icon state transforms; without
     it views must swap the icon itself. *)
  edit_units : unit -> edit_units;
  random_uuid : unit -> string;
  open_url : string -> unit;
  (* Open an external URL in the system browser. *)
  resource_url : string -> string;
  (* Resolve a bundled application resource to a URL the host can load. *)
  paints_caret : unit -> bool;
  (* The host paints the editor caret itself from its own glyph layout
     (native); the shared overlay caret must not double-draw. *)
  component_menus : unit -> bool;
  (* Use standard LUI menu components instead of the web's custom popover. *)
  reduced_motion : unit -> bool;
  css_animations : unit -> bool;
  (* The host runs stylesheet animations. Without them, a shared editor
     caret owns its scoped blink timer unless the host paints the caret. *)
}

(* Host timers — the same setTimeout/clearTimeout contract the DOM API
   exposes, so shared code never reaches for window.*)
type timers = {
  after_paint : (unit -> unit) -> unit;
  timeout : (unit -> unit) -> int -> int;
  clear_timeout : int -> unit;
  interval : (unit -> unit) -> int -> int;
  clear_interval : int -> unit;
  debounce : int -> (unit -> unit) -> unit;
  (* Returns a scheduler that restarts the delay on every call. *)
  later : ms:int -> (unit -> unit) -> unit;
}

(* A picked/dropped/host file as an opaque handle — impls keep the
   underlying host file inside the closures. *)
type file = {
  file_name : string;
  file_parent_name : string option;
  file_size : float;
  (* Inside the selected directory, '/'-separated, without the root name,
     absolute prefixes, empty segments, '.' or '..'. Single files use None. *)
  file_relative_path : string option;
  (* Epoch milliseconds; None when the host cannot supply a timestamp. *)
  file_last_modified : float option;
  (* Native absolute filesystem path when the host can supply one. *)
  file_fs_path : string option;
  file_text : unit -> string Ui_task.t;
  (* Raw bytes as a binary string — the Wire.Binary payload shape. *)
  file_binary : unit -> string Ui_task.t;
}

(* File System Access handles as op-records (web only —
   [dir_picker_supported] gates every use; native impls fail fast). *)
type fs_dir = {
  dir_id : int;
  (* Host-assigned handle — relates the dir record to the impl's own
     host handle table (fh_move needs the destination's raw handle). *)
  dir_name : string;
  get_dir : string -> fs_dir Ui_task.t;
  get_file : string -> fs_file Ui_task.t;
  truncate_old_versions : unit -> unit Ui_task.t;
}

and fs_file = {
  fh_file : unit -> file Ui_task.t;
  fh_move : fs_dir -> string -> unit Ui_task.t;
  fh_writable : unit -> fs_writable Ui_task.t;
}

and fs_writable = {
  w_write : string -> unit Ui_task.t;
  w_close : unit -> unit Ui_task.t;
}

(* File-system access — the picker/download surface plus the
   File System Access directory-backup handle flow. *)
type files = {
  pick_files :
       ?accept:string
    -> ?multiple:bool
    -> ?directory:bool
    -> (file list -> unit)
    -> unit;
  download_text : filename:string -> mime:string -> string -> unit;
  download_binary : filename:string -> mime:string -> string -> unit;
  inflate_raw : expected_size:int -> string -> string Ui_task.t;
  dir_picker_supported : unit -> bool;
  show_dir_picker : unit -> fs_dir Ui_task.t;
}

(* Typed host-DOM boundary (folded from the temporary Ui_dom contract):
   event targets as opaque elements with a few accessors, host metrics,
   and the cross-area dispatch channel. Element handles never expose Js
   values — each runtime renders an event/target snapshot into these
   accessors. *)
type el = {
  token : int;
  (* Host-assigned element handle — lets an impl relate two els it built
     (contains, scroll_row_into_view) without exposing host payloads.
     The host keeps the mapping alive while the handle is reachable. *)
  closest : string -> el option;
  attr : string -> string option;
  rect : unit -> float * float * float * float; (* x, y, width, height *)
  (* Synchronous layout visibility, including the active ViewThatFits candidate. *)
  has_layout_box : unit -> bool;
  rect_pending : unit -> bool;
  (* True while the element's rect is still awaiting an async host
     measurement — distinct from a genuinely measured zero rect, which
     callers should treat as final instead of retrying. Synchronous
     hosts (web) always answer false. *)
  set_style : string -> string -> unit;
  add_class : string -> unit;
  remove_class : string -> unit;
  offset_width : unit -> float;
  focus : unit -> unit;
  (* Focus the element and move a text caret to the end (best effort). *)
  select_text : unit -> unit;
  set_selection_range : int -> int -> unit;
  set_attr : string -> string -> unit;
  rm_attr : string -> unit;
  value : unit -> string;
  set_value : string -> unit;
  set_text : string -> unit;
  (* Replace the element's text content. *)
  checked : unit -> bool;
  set_checked : bool -> unit;
  contains : el -> bool;
  connected : unit -> bool;
  click : unit -> unit;
  scroll_into_view : unit -> unit;
  scroll_into_view_nearest : unit -> unit;
  scroll_by : float -> float -> unit;
  scroll_top : unit -> float;
  set_scroll_top : ?clamp:bool -> float -> unit;
  scroll_height : unit -> float;
  client_height : unit -> float;
  scroll_width : unit -> float;
  id : unit -> string;
  tag : unit -> string;
  editable : unit -> bool;
  (* Text-entry element: textarea/input/select or contenteditable. *)
  query : string -> el option;
  query_all : string -> el list;
  files : unit -> file list;
  (* <input type=file> selections. *)
  style_prop : string -> string;
  (* Computed style property — "" where the host has no stylesheets. *)
}

type clipboard_snapshot = {
  clipboard_formats : (string * string) list;
  clipboard_items : (string * string) list;
  clipboard_files : (string * string * float) list;
}

let empty_clipboard_snapshot =
  {clipboard_formats=[];clipboard_items=[];clipboard_files=[]}

type ev = {
  x : float;
  y : float;
  shift : bool;
  meta : bool;
  ctrl : bool;
  alt : bool;
  composing : bool;
  key : string option;
  key_char : string option;
  (* The literal character this keystroke inserts, when it's a single
     char — DOM `key` on web (already shift-applied), the host's
     keyChar on native (where `key` stays the physical key name). *)
  buttons : int;
  button : int;
  repeat : bool;
  movement_x : float;
  movement_y : float;
  default_prevented : bool;
  target : el option;
  touches : (float * float) list;
  detail : string -> string option;
  detail_json : string -> Json.t option;
  clipboard_get : string -> string;
  (* clipboardData.getData <mime> — "" without data. *)
  clipboard_snapshot : unit -> clipboard_snapshot;
  (* Inspect the current paste payload on demand, without reading file contents. *)
  clipboard_set : string -> string -> unit;
  data_transfer_get : string -> string;
  files : file list;
  (* Files carried by paste/drop events (clipboardData.files,
     dataTransfer.files). *)
  has_files : bool;
  (* File drag/paste intent, including protected dragover events whose
     file list is hidden while dataTransfer.types still contains Files. *)
  prevent_default : unit -> unit;
  stop_propagation : unit -> unit;
  stop_immediate : unit -> unit;
}

type dom = {
  on_document_event : ?capture:bool -> string -> (ev -> unit) -> unit;
  subscribe_document_event : ?capture:bool -> string -> (ev -> unit) -> (unit -> unit);
  (* Document-level event subscription (custom "ls:*" events and input
     events) — the typed [ev] snapshot replaces raw event access. *)
  on_window_event : string -> (ev -> unit) -> unit;
  (* Window-level subscription (resize, visibilitychange relays). *)
  subscribe_window_event : string -> (ev -> unit) -> (unit -> unit);
  query : string -> el option;
  query_all : string -> el list;
  by_id : string -> el option;
  measure_rect : [ `Id of string | `Element of el ] -> (float * float * float * float) Ui_task.t;
  active_element : unit -> el option;
  element_at : float -> float -> el option;
  center_x : el -> float;
  text_selection : [ `Current | `At of float * float | `Copy ] -> string option;
  select_all_text : unit -> unit;
  clear_text_selection : unit -> unit;
  doc_root : unit -> el;
  body : unit -> el;
  viewport_width : unit -> float;
  viewport_height : unit -> float;
  device_pixel_ratio : unit -> float;
  document_visible : unit -> bool;
  dispatch : string -> unit;
  (* Cross-area custom event, payload-less (detail = null). *)
  dispatch_json : string -> Json.t -> unit;
  (* Cross-area custom event with a JSON detail payload — the
     CustomEvent contract. *)
  emit_json : string -> string -> unit;
  (* Re-dispatch a host-emitted synthetic event with a raw JSON payload
     (the payload IS the event's json object, not wrapped in detail).
     Malformed payloads dispatch null. Unreachable on web — hosts never
     synthesize dom-events there — so the web impl is a no-op. *)
  open_dialog : string -> unit;
  (* Publish "ls:open-dialog" with the dialog name. *)
  confirm : string -> bool;
  (* Synchronous confirm dialog; false on hosts without one. *)
  scroll_row_into_view : scroller:el -> row:el -> unit;
  (* Keep [row] visible inside [scroller] (autocomplete menus). *)
  scroll_table_cell_into_view : el -> unit;
  (* Reveal an unpinned cell reached by directional table navigation. *)
  select_contents : el -> unit;
  (* Select an element's rendered text without focusing it, enabling the
     platform copy shortcut for custom non-editable selection surfaces. *)
  ensure_fixups : unit -> unit;
  (* Register DOM content fixups (hidden delimiters, internal attrs) —
     a no-op on hosts that render source directly. *)
  (* Block selection as uuid list — empty where the host has no block
     selection concept. *)
}

type t = {
  storage : storage;
  native_performance : native_performance option;
  request_flush : unit -> unit;
  assert_owner : unit -> unit;
  theme : theme;
  nav : nav;
  doc : doc;
  time : time;
  log : log;
  perf : perf;
  uri : uri;
  clipboard : clipboard;
  session : session;
  env : env;
  dom : dom;
  timers : timers;
  files : files;
}

let registered_desktop_server : desktop_server option ref = ref None
let register_desktop_server server = registered_desktop_server := Some server
let desktop_server () = !registered_desktop_server

let installed : t option ref = ref None
let install services = match !installed with
  | Some _ -> invalid_arg "UI services already installed"
  | None -> services.assert_owner (); installed := Some services
let get () = match !installed with
  | None -> invalid_arg "UI services not installed"
  | Some services -> services.assert_owner (); services

let storage_get key = (get ()).storage.get key
let storage_set key value = (get ()).storage.set key value
let storage_remove key = (get ()).storage.remove key

(* cljs storage.cljs reads with reader/read-string and writes pr-str,
   so cljs-stored strings appear double-quoted ("\"en\""). Strip/add
   that quoting at the storage boundary — pure helpers shared by every
   runtime. *)
let storage_unquote s =
  let len = String.length s in
  if len >= 2 && String.get s 0 = '"' && String.get s (len - 1) = '"' then
    String.sub s 1 (len - 2)
  else s

let storage_quote v = "\"" ^ v ^ "\""

let request_flush () = (get ()).request_flush ()
let native_performance () = (get ()).native_performance

let theme_mode () = (get ()).theme.mode ()
let theme_system_default () = (get ()).theme.system_default ()
let theme_prefers_dark () = (get ()).theme.prefers_dark ()
let theme_set_system_pref v = (get ()).theme.set_system_pref v
let theme_set_pref v = (get ()).theme.set_theme_pref v
let theme_apply_dataset v = (get ()).theme.apply_dataset v
let theme_apply_classes v = (get ()).theme.apply_classes v
let theme_apply_snapshot v = (get ()).theme.apply_snapshot v

let nav_hash () = (get ()).nav.hash ()
let nav_set_hash h = (get ()).nav.set_hash h
let nav_cancel_navigation h = (get ()).nav.cancel_navigation h
let nav_replace_hash h = (get ()).nav.replace_hash h
let nav_pop_hash () = (get ()).nav.pop_hash ()
let nav_back () = (get ()).nav.back ()
let nav_forward () = (get ()).nav.forward ()
let nav_on_change f = (get ()).nav.on_change f
let nav_subscribe_change ~scope f =
  Signal.on_dispose scope ((get ()).nav.subscribe_change f)
let nav_on_navigate f = (get ()).nav.on_navigate f
let nav_search () = (get ()).nav.search ()
let nav_query_param n = (get ()).nav.query_param n
let nav_hash_query_param n = (get ()).nav.hash_query_param n
let nav_decode_uri s = (get ()).nav.decode_uri s
let nav_reload () = (get ()).nav.reload ()
let nav_origin () = (get ()).nav.origin ()
let nav_pathname () = (get ()).nav.pathname ()

let doc_set_lang l = (get ()).doc.set_lang l
let doc_preferred_lang () = (get ()).doc.preferred_lang ()
let doc_set_lang_pref l = (get ()).doc.set_lang_pref l
let doc_set_data name value = (get ()).doc.set_data name value
let doc_rm_data name = (get ()).doc.rm_data name
let doc_set_title t = (get ()).doc.set_title t
let doc_reload () = (get ()).doc.reload ()
let doc_restart () = (get ()).doc.restart ()

let time_now () = (get ()).time.now ()
let time_local_fields ms = (get ()).time.local_fields ms
let time_of_fields f = (get ()).time.of_fields f
let time_parse s = (get ()).time.parse s
let time_fmt_date ms = (get ()).time.fmt_date ms

let log_error v = (get ()).log.error v
let log_error_message message = (get ()).log.error_message message
let log_info v = (get ()).log.info v
let perf_mark name = (get ()).perf.mark name
let uri_encode_component s = (get ()).uri.encode_component s
let clipboard_copy s = (get ()).clipboard.copy s
let clipboard_write_text s = (get ()).clipboard.write_text s
let clipboard_write_blocks ~cut data = (get ()).clipboard.write_blocks ~cut data
let clipboard_supports_html () = (get ()).clipboard.supports_html
let clipboard_read_blocks () = (get ()).clipboard.read_blocks
let clipboard_read_text () = (get ()).clipboard.read_text ()
let session_get k = (get ()).session.get k
let session_set k v = (get ()).session.set k v

let env_publishing () = (get ()).env.publishing ()
let env_dev_build () = (get ()).env.dev_build ()
let env_rtc_test_mode () = (get ()).env.rtc_test_mode ()
let env_online () = (get ()).env.online ()
let env_is_mac () = (get ()).env.is_mac ()
let env_user_agent () = (get ()).env.user_agent ()
let env_language () = (get ()).env.language ()
let env_native_drag () = (get ()).env.native_drag ()
let env_native_block_controls () = (get ()).env.native_block_controls ()
let env_css_transform_icons () = (get ()).env.css_transform_icons ()
let env_edit_units () = (get ()).env.edit_units ()
let env_random_uuid () = (get ()).env.random_uuid ()
let env_open_url u = (get ()).env.open_url u
let env_resource_url path = (get ()).env.resource_url path
let env_paints_caret () = (get ()).env.paints_caret ()
let env_component_menus () = (get ()).env.component_menus ()
let env_reduced_motion () = (get ()).env.reduced_motion ()
let env_css_animations () = (get ()).env.css_animations ()

let dom_on_document_event ?capture name f = (get ()).dom.on_document_event ?capture name f
let dom_subscribe_document_event ~scope ?capture name f =
  Signal.on_dispose scope ((get ()).dom.subscribe_document_event ?capture name f)
let dom_subscribe_field_key ?(unmodified = false) ~scope ~identifier handle =
  dom_subscribe_document_event ~scope ~capture:true "keydown" (fun event ->
    if not event.composing && not event.default_prevented &&
       not (unmodified && (event.ctrl || event.meta || event.shift || event.alt)) &&
       Option.fold ~none:false ~some:(fun el -> el.closest ("#" ^ identifier) <> None) event.target &&
       Option.fold ~none:false ~some:handle event.key then begin
      event.prevent_default ();
      event.stop_immediate ()
    end)

let dom_subscribe_activation ~scope ~accepts activate =
  let accepts_event event =
    Option.fold ~none:false ~some:accepts event.target
  in
  dom_subscribe_document_event ~scope ~capture:true "click" (fun event ->
    if event.button = 0 && accepts_event event then activate ());
  dom_subscribe_document_event ~scope ~capture:true "keydown" (fun event ->
    if not event.composing then
      match event.key with
      | Some ("Enter" | " " | "Space" | "Spacebar") when accepts_event event ->
          event.prevent_default ();
          event.stop_propagation ();
          if not event.repeat then activate ()
      | _ -> ())
let dom_on_window_event name f = (get ()).dom.on_window_event name f

let viewport_width_signal ~scheduler ~scope =
  let width = Signal.state scheduler ((get ()).dom.viewport_width ()) in
  let cancel = (get ()).dom.subscribe_window_event "resize" (fun _ ->
    Signal.set width ((get ()).dom.viewport_width ());
    request_flush ()) in
  Signal.on_dispose scope (fun () -> cancel (); Signal.dispose_signal (Signal.value width));
  Signal.value width
let dom_query sel = (get ()).dom.query sel
let viewport_height_signal ~scheduler ~scope =
  let height = Signal.state scheduler ((get ()).dom.viewport_height ()) in
  let cancel = (get ()).dom.subscribe_window_event "resize" (fun _ ->
    Signal.set height ((get ()).dom.viewport_height ());
    request_flush ()) in
  Signal.on_dispose scope (fun () -> cancel (); Signal.dispose_signal (Signal.value height));
  Signal.value height
let dom_query_all sel = (get ()).dom.query_all sel
let dom_focus_body () =
  let body = (get ()).dom.body () in
  let tabindex = body.attr "tabindex" in
  body.set_attr "tabindex" "-1";
  body.focus ();
  match tabindex with
  | Some value -> body.set_attr "tabindex" value
  | None -> body.rm_attr "tabindex"
let dom_by_id id = (get ()).dom.by_id id
let dom_measure_rect id = (get ()).dom.measure_rect (`Id id)
let dom_measure_element el = (get ()).dom.measure_rect (`Element el)
let dom_active_element () = (get ()).dom.active_element ()
let dom_element_at x y = (get ()).dom.element_at x y
let dom_center_x el = (get ()).dom.center_x el
let dom_text_selection ?at () =
  (get ()).dom.text_selection (match at with None -> `Current | Some (x,y) -> `At (x,y))
let dom_selection_copy () = (get ()).dom.text_selection `Copy
let dom_select_all_text () = (get ()).dom.select_all_text ()
let dom_clear_text_selection () = (get ()).dom.clear_text_selection ()
let dom_root () = (get ()).dom.doc_root ()
let dom_body () = (get ()).dom.body ()
let dom_viewport_width () = (get ()).dom.viewport_width ()
let dom_viewport_height () = (get ()).dom.viewport_height ()
let dom_device_pixel_ratio () = (get ()).dom.device_pixel_ratio ()
let dom_document_visible () = (get ()).dom.document_visible ()
let dom_dispatch name = (get ()).dom.dispatch name
let dom_dispatch_json name detail = (get ()).dom.dispatch_json name detail
let dom_emit_json name payload = (get ()).dom.emit_json name payload
let dom_open_dialog name = (get ()).dom.open_dialog name
let dom_confirm msg = (get ()).dom.confirm msg
let dom_scroll_row_into_view ~scroller ~row =
  (get ()).dom.scroll_row_into_view ~scroller ~row
let dom_scroll_table_cell_into_view cell =
  (get ()).dom.scroll_table_cell_into_view cell
let dom_select_contents el = (get ()).dom.select_contents el
let dom_ensure_fixups () = (get ()).dom.ensure_fixups ()

let after_paint f = (get ()).timers.after_paint f
let timers_timeout f ms = (get ()).timers.timeout f ms

let with_measured_rects ~is_current ~pending f =
  let rec wait remaining =
    if is_current () then
      if remaining > 0 && pending () then
        ignore (timers_timeout (fun () -> wait (remaining - 1)) 32)
      else f ()
  in
  wait 4

let timers_clear_timeout id = (get ()).timers.clear_timeout id
let timers_interval f ms = (get ()).timers.interval f ms
let timers_clear_interval id = (get ()).timers.clear_interval id
let timers_debounce ms = (get ()).timers.debounce ms
let timers_later ~ms f = (get ()).timers.later ~ms f

let files_pick_files ?accept ?multiple ?directory on_files =
  (get ()).files.pick_files ?accept ?multiple ?directory on_files
let files_download_text ~filename ~mime text =
  (get ()).files.download_text ~filename ~mime text
let files_download_binary ~filename ~mime data =
  (get ()).files.download_binary ~filename ~mime data
let files_inflate_raw ~expected_size s = (get ()).files.inflate_raw ~expected_size s
let files_dir_picker_supported () = (get ()).files.dir_picker_supported ()
let files_show_dir_picker () = (get ()).files.show_dir_picker ()
