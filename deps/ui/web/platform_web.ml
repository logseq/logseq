(* Install browser services before constructing the shared application. *)

let resource_url : string -> string =
  [%mel.raw
    "function (path) { var v = window.__LOGSEQ_CACHE_MANIFEST__ && window.__LOGSEQ_CACHE_MANIFEST__.images && window.__LOGSEQ_CACHE_MANIFEST__.images[path]; return '../' + path + (v ? '?v=' + v : '') }"]

external enqueue : (unit -> unit) -> unit = "queueMicrotask" [@@mel.scope "globalThis"]

(* document state (theme dataset/classes, lang) — mirrors the web
   implementations in src/core/web_dom.ml; kept local because this
   library is the platform boundary and must not depend on shared src. *)
let doc_set_data : string -> string -> unit =
  [%mel.raw "function (k, v) { document.documentElement.setAttribute('data-' + k, v) }"]

let doc_add_class : string -> unit =
  [%mel.raw "function (c) { document.documentElement.classList.add(c) }"]

let doc_rm_class : string -> unit =
  [%mel.raw "function (c) { document.documentElement.classList.remove(c) }"]

let body_add_class : string -> unit =
  [%mel.raw "function (c) { document.body.classList.add(c) }"]

let body_rm_class : string -> unit =
  [%mel.raw "function (c) { document.body.classList.remove(c) }"]

let doc_set_lang : string -> unit =
  [%mel.raw "function (l) { document.documentElement.lang = l }"]

let body_rm_data : string -> unit =
  [%mel.raw "function (k) { document.body.removeAttribute('data-' + k) }"]

let reduced_motion : unit -> bool =
  [%mel.raw "function () { return window.matchMedia('(prefers-reduced-motion: reduce)').matches }"]

type media_query
external match_media : string -> media_query = "matchMedia" [@@mel.scope "window"]
external matches : media_query -> bool = "matches" [@@mel.get]
external listen_media : media_query -> string -> (Js.Json.t -> unit) -> unit =
  "addEventListener" [@@mel.send]

let dark_scheme = lazy (match_media "(prefers-color-scheme: dark)")
let prefers_dark () = matches (Lazy.force dark_scheme)
let on_appearance_change apply =
  listen_media (Lazy.force dark_scheme) "change" (fun _ -> apply (prefers_dark ()))

external add_document_listener : string -> (Js.Json.t -> unit) -> unit =
  "addEventListener" [@@mel.scope "document"]

(* theme preference: reads/writes the raw cljs-quoted storage keys,
   callers see only semantic values *)
let theme_mode () =
  let system =
    match Platform.local_storage_get "system-theme?" with
    | Some v -> Platform.storage_unquote v = "true"
    | None -> Platform.desktop_os ()
  in
  if system then "system"
  else
    match Platform.local_storage_get "theme" with
    | Some v -> (match Platform.storage_unquote v with "dark" -> "dark" | _ -> "light")
    | None -> "light"

let theme_set_system_pref v =
  Platform.local_storage_set "system-theme?" (if v then "true" else "false")

let theme_set_pref v =
  Platform.local_storage_set "theme" (Platform.storage_quote v)

let theme_apply_dataset effective = doc_set_data "theme" effective

(* Derived application tokens resolve on body, where accent CSS declares
   its palette. Source-owned globals retain their stylesheet cascade. *)
let body_set_prop : string -> string -> unit =
  [%mel.raw
    "function (k, v) { document.body.style.setProperty(k, v) }"]

let body_remove_prop : string -> unit =
  [%mel.raw
    "function (k) { document.body.style.removeProperty(k) }"]

let applied_palette_overrides : string list ref = ref []

let theme_apply_snapshot (snap : Ui_services.theme_snapshot) =
  List.iter
    (fun (name, value) ->
      if not (Ui_theme.stylesheet_owned_var name) then body_set_prop name value)
    snap.vars;
  (* Validated theme generations may deliberately replace source palette
     variables. Ordinary snapshots never populate this list, so stylesheet
     ownership still applies to the built-in cascade. *)
  let current_names = List.map fst snap.palette_overrides in
  List.iter
    (fun name -> if not (List.mem name current_names) then body_remove_prop name)
    !applied_palette_overrides;
  applied_palette_overrides := current_names;
  List.iter (fun (name, value) -> body_set_prop name value) snap.palette_overrides

let theme_apply_classes effective =
  if effective = "dark" then begin
    doc_add_class "dark";
    body_add_class "dark-theme";
    body_rm_class "light-theme";
    body_rm_class "white-theme"
  end
  else begin
    doc_rm_class "dark";
    body_rm_class "dark-theme";
    body_add_class "white-theme";
    body_add_class "light-theme"
  end

(* A hashchange can be a history traversal, not just a new link. Return
   to the outgoing entry without replacing the Back destination. *)
let entry_key : unit -> string =
  [%mel.raw "function () { return window.navigation?.currentEntry?.key || '' }"]

let restore_entry : string -> string -> unit =
  [%mel.raw {|function (key, hash) {
    if (key && navigation.entries().some(entry => entry.key === key && new URL(entry.url).hash === hash)) {
      navigation.traverseTo(key);
    } else {
      location.hash = hash;
    }
  }|}]

let on_navigate f =
  Platform.on_hash_change f;
  (* imperative navigation re-dispatched even when the hash repeats *)
  add_document_listener "ls:navigate" (fun _ -> f ())

let on_change = Platform.on_hash_change

let preferred_lang () =
  match Platform.local_storage_get "preferred-language" with
  | Some v -> Platform.storage_unquote v
  | None -> "en"

let set_lang_pref code =
  Platform.local_storage_set "preferred-language" (Platform.storage_quote code)

(* JS Date wall-clock — local_fields/of_fields mirror the host's Date
   getters/constructor (month is 1-12 at this boundary, JS-side 0-11) *)
let local_fields ms : Ui_services.date_fields =
  let d = Js.Date.fromFloat ms in
  { year = int_of_float (Js.Date.getFullYear d)
  ; month = int_of_float (Js.Date.getMonth d) + 1
  ; day = int_of_float (Js.Date.getDate d)
  ; wday = int_of_float (Js.Date.getDay d)
  ; hours = int_of_float (Js.Date.getHours d)
  ; minutes = int_of_float (Js.Date.getMinutes d)
  ; seconds = int_of_float (Js.Date.getSeconds d)
  ; ms = int_of_float (Js.Date.getMilliseconds d)
  }

let of_fields (f : Ui_services.date_fields) =
  (* setMilliseconds returns the adjusted epoch ms; Date.make has no
     milliseconds parameter in the binding *)
  Js.Date.setMilliseconds ~milliseconds:(float_of_int f.ms)
    (Js.Date.make ~year:(float_of_int f.year)
       ~month:(float_of_int (f.month - 1)) ~date:(float_of_int f.day)
       ~hours:(float_of_int f.hours) ~minutes:(float_of_int f.minutes)
       ~seconds:(float_of_int f.seconds) ())

let date_parse s =
  let ms = Js.Date.getTime (Js.Date.fromString s) in
  if Float.is_nan ms then None else Some ms

(* window.__tablerChildren — resources/js/icon-data.js keeps the icon
   children table out of main.js; the closures read the live global so
   test fixtures that set it after install still resolve *)
external children_table_u : Js.Json.t Js.Dict.t Js.Undefined.t
  = "__tablerChildren"
  [@@mel.scope "window"]

external global : < logseq_revision : string Js.Undefined.t > Js.t
  = "globalThis"

(* Browser promise -> portable task (same bridge as cmdk_host). *)
let task_of (p : 'a Js.Promise.t) : 'a Ui_task.t =
  Ui_task.create (fun ~resolve ~reject ->
      ignore
        (Js.Promise.catch
           (fun e ->
             reject
               (Failure
                  (Option.value (Js.Json.stringifyAny e)
                     ~default:"clipboard request failed"));
             Js.Promise.resolve ())
           (Js.Promise.then_ (fun v -> resolve v; Js.Promise.resolve ()) p)))

let promise_of task =
  Js.Promise.make (fun ~resolve ~reject ->
      ignore (Ui_task.catch (Ui_task.bind task (fun value ->
          resolve value [@u]; Ui_task.resolve ())) (fun error ->
          reject error [@u]; Ui_task.resolve ())))

let install ~request_flush ~dom ~timers ~files =
  if Platform.local_storage_obj = None then
    invalid_arg "Browser local storage is unavailable";
  (* Only return to a location observed within this app. Browser history
     can include another site when the graph opened on a deep link. *)
  let current = ref (Platform.location_hash ()) and previous = ref None in
  let key = ref (entry_key ()) and outgoing = ref "" in
  let remember hash =
    if hash <> !current then begin
      outgoing := !key;
      key := entry_key ();
      previous := Some !current;
      current := hash
    end in
  Ui_services.install
    { storage =
        { get = Platform.local_storage_get
        ; set = Platform.local_storage_set
        ; remove = Platform.local_storage_remove
        }
    ; request_flush
    ; native_performance = None
    ; assert_owner = (fun () -> ())
    ; theme =
        { mode = theme_mode
        ; system_default = Platform.desktop_os
        ; prefers_dark
        ; set_system_pref = theme_set_system_pref
        ; set_theme_pref = theme_set_pref
        ; apply_dataset = theme_apply_dataset
        ; apply_classes = theme_apply_classes
        ; apply_snapshot = theme_apply_snapshot
        }
    ; nav =
        { hash = Platform.location_hash
        ; set_hash = (fun hash -> Platform.set_location_hash hash; remember (Platform.location_hash ()))
        ; replace_hash = (fun hash -> current := hash; Platform.replace_url_fragment hash)
        ; cancel_navigation = (fun hash -> restore_entry !outgoing hash)
        ; pop_hash = (fun () -> let hash = !previous in previous := None; hash)
        ; back = Platform.history_back
        ; forward = Platform.history_forward
        ; on_change
        ; subscribe_change = (fun callback ->
            let listener _ = callback () in
            Platform.add_window_listener "hashchange" listener;
            fun () -> Platform.remove_window_listener "hashchange" listener)
        ; on_navigate = (fun f -> on_navigate (fun () -> remember (Platform.location_hash ()); f ()))
        ; search = Platform.location_search
        ; query_param = Platform.query_param
        ; hash_query_param = Platform.hash_query_param
        ; decode_uri = Platform.decode_uri
        ; reload = Platform.location_reload
        ; origin = (fun () -> Platform.location_origin)
        ; pathname = (fun () -> Platform.location_pathname)
        }
    ; doc =
        { set_lang = doc_set_lang
        ; preferred_lang
        ; set_lang_pref
        ; set_data = doc_set_data
        ; rm_data = body_rm_data
        ; set_title = Platform.set_document_title
        ; reload = Platform.location_reload
        ; restart = Platform.location_reload
        }
    ; time =
        { now = Js.Date.now
        ; local_fields
        ; of_fields
        ; parse = date_parse
        ; fmt_date = Platform.fmt_time
        }
    ; log = { error = Platform.console_error; info = Platform.console_log
            ; error_message = Platform.console_error }
    ; perf = { mark = Platform.perf_mark }
    ; uri = { encode_component = Platform.encode_uri_component }
    ; clipboard =
        { supports_html = Platform.has_clipboard_item ()
        ; copy = Platform.copy_to_clipboard
        ; write_text = (fun s -> task_of (Platform.clipboard_write_text s))
        ; write_blocks = (fun ~cut data ->
            task_of (Platform.clipboard_write_blocks ~cut (promise_of data)))
        ; read_blocks = (if Platform.supports_logseq_clipboard () then
            Some (fun () -> task_of (Platform.clipboard_read_blocks ()))
          else None)
        ; read_text = (fun () -> task_of (Platform.clipboard_read_text ()))
        }
    ; session =
        { get = Platform.session_storage_get
        ; set = Platform.session_storage_set
        }
    ; env =
        { publishing = Platform.publishing
        ; dev_build = (fun () -> Platform.dev_build)
        ; rtc_test_mode = Platform.rtc_test_mode
        ; online = Platform.online
        ; is_mac = Platform.is_mac
        ; user_agent = Platform.user_agent
        ; language = Platform.language
        ; native_drag = Platform.native_drag
        ; native_block_controls = Platform.native_block_controls
        ; css_transform_icons = Platform.css_transform_icons
        ; edit_units = (fun () -> Platform.edit_units)
        ; random_uuid = Platform.random_uuid
        ; open_url = Platform.open_url
        ; resource_url = resource_url
        ; paints_caret = (fun () -> false)
        ; component_menus = (fun () -> false)
        ; reduced_motion
        ; css_animations = (fun () -> true)
        }
    ; dom
    ; timers
    ; files
    };
  (match Js.Undefined.toOption global##logseq_revision with
   | Some r when String.trim r <> "" -> Version.set_revision r
   | _ -> ());
  Icon_tabler_data.install
    { get =
        (fun name ->
          match Js.Undefined.toOption children_table_u with
          | Some dict -> Option.map
              (fun value -> Icon_tabler_data.decode_children (Sdk_json.of_js value))
              (Js.Dict.get dict name)
          | None -> None)
    ; keys =
        (fun () ->
          match Js.Undefined.toOption children_table_u with
          | Some dict -> Js.Dict.keys dict
          | None -> [||])
    };
  Ui_task.install
    { enqueue
    ; assert_owner = (fun () -> ())
    }
