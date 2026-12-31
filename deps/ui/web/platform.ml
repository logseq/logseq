(* Browser platform services: storage, location/history, navigator,
   console/timing, crypto/pfs — everything that is NOT DOM element FFI
   (that lives in Web_dom). *)

let ( let* ) promise f = Js.Promise.then_ f promise

(* Vite release and desktop builds define logseq_dev=false. *)
let dev_build : bool =
  [%mel.raw "typeof logseq_dev !== 'undefined' && logseq_dev"]

let keychain_request _action _payload =
  Js.Promise.resolve (Wire.Map [ Wire.kw "supported?", Wire.Bool false ])

let restore_auth () = Js.Promise.resolve (Ok ())
let has_saved_auth_recovery () = false
let restore_saved_auth () = Js.Promise.resolve (Ok false)


type loc

external published_db : string option = "logseq_db"
  [@@mel.scope "globalThis"] [@@mel.return nullable]

external published_state : string option = "logseq_state"
  [@@mel.scope "globalThis"] [@@mel.return nullable]

let publishing () = published_db <> None
let desktop = false
let read_app_log = None
external webview_host : Js.Json.t option = "luiDesktop"
  [@@mel.scope "globalThis"] [@@mel.return nullable]
let supports_chats () = Option.is_none webview_host
let global_config_contents () = Js.Promise.resolve None

let measure_text_width : string -> string -> string array -> float option =
  [%mel.raw {|
    (function () {
      let context;
      return function (family, size, labels) {
        if (typeof document === "undefined" || !document.body) return;
        if (!context) {
          const canvas = document.createElement("canvas");
          if (!canvas.getContext) return;
          context = canvas.getContext("2d");
          if (!context) return;
        }
        const style = getComputedStyle(document.body);
        const resolve = (value, fallback) => {
          const match = /^var\((--[^)]+)\)$/.exec(value);
          return match ? style.getPropertyValue(match[1]).trim() || fallback : value;
        };
        let fontSize = resolve(size, style.fontSize);
        if (/^[\d.]+em$/.test(fontSize)) fontSize = parseFloat(fontSize) * parseFloat(style.fontSize) + "px";
        if (/^[\d.]+rem$/.test(fontSize)) {
          fontSize = parseFloat(fontSize) * parseFloat(getComputedStyle(document.documentElement).fontSize) + "px";
        }
        context.font = "400 " + fontSize + " " + resolve(family, style.fontFamily);
        let width = 0;
        for (const label of labels) {
          width = Math.max(width, context.measureText(label).width);
        }
        return width;
      };
    })()
  |}]

let text_width ~font_family ~font_size labels =
  measure_text_width font_family font_size (Array.of_list labels)

external require_lazy_assets : string -> Js.Json.t = "require"
external load_dict_chunk : Js.Json.t -> string -> string Js.Promise.t
  = "loadDictFile" [@@mel.send]

let load_dict_file file =
  load_dict_chunk (require_lazy_assets "lui-shims/lazy-assets") file

external location_obj : loc = "location"

external hash_of : loc -> string = "hash" [@@mel.get]

let location_hash () = hash_of location_obj

external set_hash : loc -> string -> unit = "hash" [@@mel.set]

let set_location_hash s = set_hash location_obj s

external search_of : loc -> string = "search" [@@mel.get]

let location_search () = search_of location_obj

external reload_loc : loc -> unit = "reload" [@@mel.send]

let location_reload () = reload_loc location_obj

external location_origin : string = "location.origin"

external location_pathname : string = "location.pathname"

external local_storage_obj : Js.Json.t option = "localStorage"
  [@@mel.scope "globalThis"] [@@mel.return nullable]

external ls_get_item : Js.Json.t -> string -> string option = "getItem"
  [@@mel.send] [@@mel.return nullable]

external ls_set_item : Js.Json.t -> string -> string -> unit = "setItem"
  [@@mel.send]

external ls_remove_item : Js.Json.t -> string -> unit = "removeItem"
  [@@mel.send]

(* localStorage is absent outside the browser (node test runner) *)
let local_storage_get k =
  match local_storage_obj with
  | Some s -> ls_get_item s k
  | None -> None

let local_storage_set k v =
  match local_storage_obj with Some s -> ls_set_item s k v | None -> ()

let local_storage_remove k =
  match local_storage_obj with Some s -> ls_remove_item s k | None -> ()

let save_auth_tokens id access refresh =
  Ui_services.storage_set "id-token" id;
  Ui_services.storage_set "access-token" access;
  if refresh <> "" then Ui_services.storage_set "refresh-token" refresh;
  Js.Promise.resolve ()

let clear_auth_tokens () =
  List.iter Ui_services.storage_remove [ "id-token"; "access-token"; "refresh-token" ];
  Js.Promise.resolve ()

(* cljs storage.cljs reads with reader/read-string and writes pr-str,
   so cljs-stored strings appear double-quoted ("\"en\""). Strip/add
   that quoting at the storage boundary. *)
let storage_unquote s =
  let len = String.length s in
  if len >= 2 && String.get s 0 = '"' && String.get s (len - 1) = '"' then
    String.sub s 1 (len - 2)
  else s

let storage_quote v = "\"" ^ v ^ "\""

(* sessionStorage — cljs graph_tab.cljs persists the per-tab graph so a
   reload restores it; absent outside the browser *)
external session_storage_obj : Js.Json.t option = "sessionStorage"

let session_storage_get k =
  match session_storage_obj with
  | Some s -> ls_get_item s k
  | None -> None

let session_storage_set k v =
  match session_storage_obj with Some s -> ls_set_item s k v | None -> ()

external console_log : 'a -> unit = "log" [@@mel.scope "console"]
external console_error : 'a -> unit = "error" [@@mel.scope "console"]

external date_now_ms : unit -> float = "now" [@@mel.scope "Date"]

(* editor model unit system: U16 — Melange strings and DOM offsets
   both count UTF-16 code units *)
let edit_units = `U16

external make_date : float -> Js.Json.t = "Date" [@@mel.new]

external date_to_string : Js.Json.t -> string = "toLocaleString"
  [@@mel.send]

(* cljs i18n/locale-format-date: d.toLocaleDateString(locale,
   {year numeric, month short, day numeric}) e.g. "Sep 28, 2026";
   undefined locale = runtime default *)
let date_to_localedate : Js.Json.t -> string =
  [%mel.raw
    "function (d) { return d.toLocaleDateString(undefined, \
     { year: 'numeric', month: 'short', day: 'numeric' }) }"]

let fmt_time ms = date_to_localedate (make_date ms)

external perf_now : unit -> float = "now" [@@mel.scope "performance"]

let perf_mark_raw : string -> unit =
  [%mel.raw
    "function (n) { \
       var t = performance.now(); \
       if (window.__navEvents) window.__navEvents.push([n, t]); \
       if (window.__editorPerf && n.indexOf('editor:') === 0) \
         console.debug('PERF editor', n, t); }"]

let perf_mark name = if dev_build then perf_mark_raw name

let perf_time (name : string) (f : unit -> 'a) : 'a =
  if not dev_build then f ()
  else
    let t0 = perf_now () in
    let result = f () in
    let elapsed = perf_now () -. t0 in
    if elapsed > 1.0 then perf_mark (name ^ ":" ^ string_of_float elapsed);
    result

external error_message :
  Js.Promise.error -> string Js.Nullable.t = "message" [@@mel.get]

(* Melange wraps JS rejections as Js.Exn.Error whose payload is the real
   error in field _1 *)
external error_inner : Js.Promise.error -> 'a = "_1" [@@mel.get]

(* The rejection value itself, for when it is a plain JS object (e.g. a
   pdfjs Error thrown without an OCaml wrapper) *)
external error_obj : Js.Promise.error -> Js.Json.t = "%identity"

type url_search_params

external new_url_search_params : string -> url_search_params
  = "URLSearchParams" [@@mel.new]

external search_params_get :
  url_search_params -> string -> string option = "get"
  [@@mel.send] [@@mel.return nullable]

let query_param name =
  match location_search () with
  | "" -> None
  | search -> search_params_get (new_url_search_params search) name

(* query param inside the location hash: "#/page/x?graph-id=u" *)
let hash_query_param name =
  match location_hash () with
  | "" -> None
  | h -> (
      match String.index_opt h '?' with
      | Some i ->
          search_params_get
            (new_url_search_params
               (String.sub h (i + 1) (String.length h - i - 1)))
            name
      | None -> None)

(* rewrite the hash in place (no history entry, no hashchange) *)
external replace_state :
  Js.Json.t -> string -> string -> unit = "replaceState"
  [@@mel.scope "history"]

let replace_url_fragment hash = replace_state Js.Json.null "" hash

external add_window_listener : string -> (Js.Json.t -> unit) -> unit
  = "addEventListener" [@@mel.scope "window"]

external remove_window_listener : string -> (Js.Json.t -> unit) -> unit
  = "removeEventListener" [@@mel.scope "window"]

external browser_open_url : string -> unit = "open" [@@mel.scope "window"]

let parses_url value =
  match Webapi.Url.make value with
  | exception _ -> false
  | _ -> true

let is_file_url s =
  String.length s >= 5 && String.lowercase_ascii (String.sub s 0 5) = "file:"

let open_url url = browser_open_url url

let on_hash_change f = add_window_listener "hashchange" (fun _ -> f ())

external history_back : unit -> unit = "back" [@@mel.scope "history"]
external history_forward : unit -> unit = "forward" [@@mel.scope "history"]

let clipboard_write_blob : Webapi.Blob.t -> unit Js.Promise.t =
  [%mel.raw
    "function (b) {        return navigator.clipboard.write([new ClipboardItem({'image/png': b})])      }"]

external clipboard_write_text : string -> unit Js.Promise.t = "writeText"
  [@@mel.scope ("navigator", "clipboard")]

external clipboard_read_text : unit -> string Js.Promise.t = "readText"
  [@@mel.scope ("navigator", "clipboard")]

type clipboard_item

external clipboard_item_constructor : clipboard_item Js.Undefined.t = "ClipboardItem"
  [@@mel.scope "globalThis"]
external clipboard_item : Webapi.Blob.t Js.Promise.t Js.Dict.t -> clipboard_item
  = "ClipboardItem" [@@mel.new]
external supports_custom_format : string -> bool = "supports"
  [@@mel.scope "ClipboardItem"]
external has_supports : (string -> bool) Js.Undefined.t = "supports"
  [@@mel.scope "ClipboardItem"]
external clipboard_write : clipboard_item array -> unit Js.Promise.t = "write"
  [@@mel.scope ("navigator", "clipboard")]
external clipboard_read : unit -> clipboard_item array Js.Promise.t = "read"
  [@@mel.scope ("navigator", "clipboard")]
external clipboard_types : clipboard_item -> string array = "types" [@@mel.get]
external clipboard_get_type : clipboard_item -> string -> Webapi.Blob.t Js.Promise.t
  = "getType" [@@mel.send]
external clipboard_blob : string array -> string Js.Dict.t -> Webapi.Blob.t
  = "Blob" [@@mel.new]
external clipboard_blob_text : Webapi.Blob.t -> string Js.Promise.t = "text" [@@mel.send]

let logseq_mime = "application/logseq"
let web_logseq_mime = "web " ^ logseq_mime
let has_clipboard_item () = Option.is_some (Js.Undefined.toOption clipboard_item_constructor)
let supports_logseq_clipboard () =
  has_clipboard_item () && Option.is_some (Js.Undefined.toOption has_supports)
  && supports_custom_format web_logseq_mime

let clipboard_item ~include_logseq
    (data : Ui_services.block_clipboard Js.Promise.t) =
  let item = Js.Dict.empty () in
  let put key mime get =
    let options = Js.Dict.fromList ["type", mime] in
    Js.Dict.set item key
      (let* content = data in
       Js.Promise.resolve (clipboard_blob [|get content|] options))
  in
  put "text/plain" "text/plain" (fun content -> content.text);
  put "text/html" "text/html" (fun content -> content.Ui_services.html);
  if include_logseq then
    put web_logseq_mime logseq_mime (fun content -> content.logseq);
  clipboard_item item

external set_timeout : (unit -> unit) -> int -> int = "setTimeout"
  [@@mel.scope "globalThis"]

let clipboard_write_timeout timeout_ms : 'a Js.Promise.t =
  Js.Promise.make (fun ~resolve:_ ~reject ->
    ignore
      (set_timeout
         (fun () -> reject (Failure "clipboard write timed out") [@u])
         timeout_ms))

let clipboard_write_with_timeout primary timeout_ms =
  Js.Promise.race [|primary; clipboard_write_timeout timeout_ms|]

let clipboard_write_with_fallback primary fallback timeout_ms =
  Js.Promise.catch (fun _error -> fallback ())
    (clipboard_write_with_timeout primary timeout_ms)

let clipboard_write_blocks ~cut (data : Ui_services.block_clipboard Js.Promise.t) =
  if not (has_clipboard_item ()) then
    let* content = data in
    clipboard_write_text content.text
  else
    let include_logseq = supports_logseq_clipboard () in
    let primary = clipboard_write [|clipboard_item ~include_logseq data|] in
    if include_logseq then
      if cut then
        (* A plain/HTML cut cannot preserve block identity across tabs. Let the
           structured write fail instead of deleting the originals and reporting
           a lossy clipboard write as successful. Do not turn a slow write into
           a failure here: the browser write cannot be cancelled, so a timeout
           could race a late success. The editor separately warns while the
           write remains pending. *)
        primary
      else
        (* Chromium can accept web custom formats in feature detection yet reject or
           leave their clipboard-write promise pending forever on Linux. Keep the rich
           write racing, but fall back to the standard formats so copy never
           silently leaves stale clipboard contents behind. *)
        clipboard_write_with_fallback primary
          (fun () -> clipboard_write [|clipboard_item ~include_logseq:false data|])
          500
    else primary

let clipboard_read_blocks () =
  let* items = clipboard_read () in
  match Array.find_opt
          (fun item -> Array.exists ((=) web_logseq_mime) (clipboard_types item))
          items with
  | None -> Js.Promise.resolve None
  | Some item ->
      let* blob = clipboard_get_type item web_logseq_mime in
      let* content = clipboard_blob_text blob in
      Js.Promise.resolve (Some content)

let copy_to_clipboard s = ignore (clipboard_write_text s)

external decode_uri : string -> string = "decodeURIComponent"

let legacy_graph_dir_pattern = Js.Re.fromString "[+](?:[+]|3A[+])"

type invalid_graph_name_reason =
  | Name_too_long
  | Db_version_prefix
  | Reserved_name

let db_version_prefix = "logseq_db_"

let decode_graph_dir_name name =
  match Js.Re.exec ~str:name legacy_graph_dir_pattern with
  | Some _ -> None
  | None ->
      (try
         let decoded = decode_uri (String.concat "%" (String.split_on_char '~' name)) in
         if decoded <> "" && decoded = String.trim decoded then Some decoded else None
       with _ -> None)

external encode_uri_component : string -> string = "encodeURIComponent"

let media_url src = src
(* ZIP data and generated dictionaries use byte strings, while DOM and
   worker text on the web uses UTF-16 strings. *)
type text_encoder
type text_decoder

external text_encoder : unit -> text_encoder = "TextEncoder" [@@mel.new]
external encode_text : text_encoder -> string -> Js.Typed_array.Uint8Array.t =
  "encode" [@@mel.send]

let encode_utf8_bytes text =
  let bytes = encode_text (text_encoder ()) text in
  String.init (Js.Typed_array.Uint8Array.length bytes) (fun i ->
    Char.chr (Js.Typed_array.Uint8Array.unsafe_get bytes i))

(* Match Graph_dir.pool_name, including removal of embedded version prefixes.
   The reserved separators are already rejected by the name validator. *)
let graph_name_too_long name =
  let graph =
    Js.String.split ~sep:db_version_prefix name |> Array.to_list |> String.concat "" |> String.trim
  in
  Js.Typed_array.Uint8Array.length (encode_text (text_encoder ()) (".logseq-pool-" ^ graph)) > 255

(* Browser pool names remove every db-version-prefix occurrence, so even an
   embedded occurrence collapses distinct graph identities and list-db cannot
   return the same repository name. POSIX dot segments are not graph directories
   either: LightningFS normalizes "/./assets" and "/../assets" to the shared
   root-level "/assets". *)
let validate_graph_name name =
  if graph_name_too_long name then Some Name_too_long
  else if Js.String.includes ~search:db_version_prefix name then
    Some Db_version_prefix
  else if name = "." || name = ".." then Some Reserved_name
  else None

external text_decoder : string -> < ignoreBOM : bool > Js.t -> text_decoder =
  "TextDecoder" [@@mel.new]
external decode_text : text_decoder -> Js.Typed_array.Uint8Array.t -> string =
  "decode" [@@mel.send]

let decode_utf8_bytes ?(preserve_bom = false) bytes =
  let data = Js.Typed_array.Uint8Array.fromLength (String.length bytes) in
  String.iteri (fun i c -> Js.Typed_array.Uint8Array.unsafe_set data i (Char.code c)) bytes;
  decode_text (text_decoder "utf-8" [%mel.obj { ignoreBOM = preserve_bom }]) data

external js_get : Js.Json.t -> string -> Js.Json.t = "" [@@mel.get_index]

(* base name for the same accessor — shared src calls Platform.json_prop *)
let json_prop = js_get

(* native hosts re-dispatch synthetic events through Platform.emit_event;
   on web the real DOM event already reaches document listeners — the
   shared sink trampoline calls this only for a host-emitted dom-event,
   which never fires here *)
let emit_event (_ : string) (_ : Js.Json.t) : unit = ()

(* register_dom_handler/unregister_dom_handlers are the native hosts'
   imperative dom-event registry (bubble walk over node ids). On the web
   the same coverage comes from `el ~events:` wiring real DOM listeners
   on extension elements — plain LUI kinds expose no element lookup
   here, so these are no-ops like emit_event. *)
let register_dom_handler (_ : int) ~events:(_ : string)
    (_ : string -> string option -> unit) =
  ()

let unregister_dom_handlers (_ : int) : unit = ()

(* web block drags run through dnd-kit pointer sensors (Block_dnd); the
   native surface has no HTML5 drag and drives the gesture itself
   (editor_keys' mousedown/mousemove path listens only when true) *)
let native_drag () = false

(* the web reveals the fold caret on row hover — keep the collapsed-
   only signal behavior here *)
let native_block_controls () = false

(* web CSS rotates disclosure icons in place (e.g.
   .sidebar-content-group.is-expand .hd .more); views render a single
   base icon and the transform supplies the state *)
let css_transform_icons () = true

let set_document_title : string -> unit =
  [%mel.raw "function (t) { document.title = t }"]

external navigator_ : Js.Json.t = "navigator"
external navigator_platform : Js.Json.t -> string = "platform" [@@mel.get]
external navigator_user_agent : Js.Json.t -> string = "userAgent" [@@mel.get]
external navigator_language : Js.Json.t -> string = "language" [@@mel.get]
let user_agent () = navigator_user_agent navigator_
let language () = navigator_language navigator_

(* cljs (or util/mac? util/win32?) — goog platform detection *)
let desktop_os () =
  let p = String.lowercase_ascii (navigator_platform navigator_) in
  let n = String.length p in
  let rec contains i sub =
    let m = String.length sub in
    i + m <= n && (String.sub p i m = sub || contains (i + 1) sub)
  in
  contains 0 "mac" || contains 0 "win"

(* cljs util/mac? — goog.userAgent MAC *)
let is_mac () =
  let p = String.lowercase_ascii (navigator_platform navigator_) in
  let n = String.length p in
  let rec go i =
    i + 3 <= n && (String.sub p i 3 = "mac" || go (i + 1))
  in
  go 0

external json_parse : string -> Js.Json.t = "parse" [@@mel.scope "JSON"]

(* string field from a JSON payload (dom-event "payload", already an
   option — None reads as the empty object so callers don't need
   Option.value ~default:"{}") *)
let payload_str json key =
  match Option.map json_parse json with
  | Some json -> (
      match Js.Json.decodeString (js_get json key) with
      | Some s -> s
      | None -> "")
  | None -> ""

(* same, keeping the option for callers that need presence *)
let payload_str_opt json key =
  match Option.map json_parse json with
  | Some json -> (
      match Js.Json.decodeObject json with
      | Some d -> Option.bind (Js.Dict.get d key) Js.Json.decodeString
      | None -> None)
  | None -> None

let payload_bool json key =
  match Option.map json_parse json with
  | Some json -> (
      match Js.Json.decodeBoolean (js_get json key) with
      | Some b -> b
      | None -> false)
  | None -> false

let payload_num json key =
  match Option.map json_parse json with
  | Some json -> (
      match Js.Json.decodeNumber (js_get json key) with
      | Some n -> n
      | None -> 0.)
  | None -> 0.

let rtc_test_mode () =
  match query_param "rtc-test" with Some "true" -> true | _ -> false

external navigator_on_line : bool = "navigator.onLine"

(* util/network-online? *)
let online () = navigator_on_line

external random_uuid : unit -> string = "randomUUID"
  [@@mel.scope "crypto"]

(* window.pfs — the LightningFS handle installed by the db-worker client
   (worker_client.ml set_worker_fs). Asset file writes go through it so
   the worker's asset-sync listener can upload them. *)
type pfs

external window_pfs : pfs Js.Nullable.t = "pfs" [@@mel.scope "window"]

let pfs_handle () = Js.Nullable.toOption window_pfs

external pfs_mkdir : pfs -> string -> unit Js.Promise.t = "mkdir"
  [@@mel.send]

external pfs_write_unlocked :
  pfs -> string -> Js.Typed_array.Uint8Array.t -> unit Js.Promise.t =
  "writeFile" [@@mel.send]

external pfs_flush : pfs -> unit Js.Promise.t = "flush" [@@mel.send]

external request_asset_lock :
  string -> (Js.Json.t -> unit Js.Promise.t [@u]) -> unit Js.Promise.t =
  "request" [@@mel.scope "navigator.locks"]

(* Coordinate uploads with the worker's create-only sync downloads. *)
let pfs_write_file pfs path payload =
  request_asset_lock ("logseq-asset:" ^ Filename.basename path)
    (fun [@u] _ ->
       let* () = pfs_write_unlocked pfs path payload in
       (* LightningFS persists file bytes immediately but serializes the
          metadata superblock through a debounce. A visible asset must not
          depend on that later timer, so flush the superblock before this
          write reports success. *)
       pfs_flush pfs)

type subtle

external crypto_subtle : subtle = "subtle" [@@mel.scope "crypto"]

external crypto_digest :
  subtle -> string -> Js.Typed_array.Uint8Array.t
  -> Js.Typed_array.ArrayBuffer.t Js.Promise.t = "digest" [@@mel.send]

(* cljs decode-digest: bytes -> lowercase hex *)
let sha256_hex (u8 : Js.Typed_array.Uint8Array.t) =
  let* buf = crypto_digest crypto_subtle "SHA-256" u8 in
  let a = Js.Typed_array.Uint8Array.fromBuffer buf () in
  let n = Js.Typed_array.Uint8Array.length a in
  let b = Buffer.create (n * 2) in
  for i = 0 to n - 1 do
    Buffer.add_string b
      (Printf.sprintf "%02x"
         (Js.Typed_array.Uint8Array.unsafe_get a i))
  done;
  Js.Promise.resolve (Buffer.contents b)

type pfs_stat = { kind : string [@mel.as "type"] }
external pfs_stat : pfs -> string -> pfs_stat Js.Promise.t = "stat" [@@mel.send]

let rec pfs_ensure_dir pfs path =
  if path = "" || path = "/" || path = "." then Js.Promise.resolve ()
  else
    let check () =
      let* stat = pfs_stat pfs path in
      if stat.kind = "dir" then Js.Promise.resolve ()
      else Js.Promise.reject (Failure (path ^ ": not a directory"))
    in
    check () |> Js.Promise.catch (fun _ ->
        let* () = pfs_ensure_dir pfs (Filename.dirname path) in
        pfs_mkdir pfs path |> Js.Promise.catch (fun _ -> check ()))

(* asset_store.ml browser_path — pfs paths strip one logseq_db_ prefix *)
let strip_db_prefix repo =
  let prefix = "logseq_db_" in
  let n = String.length prefix in
  if String.length repo >= n && String.sub repo 0 n = prefix then
    String.sub repo n (String.length repo - n)
  else repo
