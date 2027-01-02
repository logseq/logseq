(* Native persistence, appearance state, navigation, and scheduling services.
   This library contains no browser runtime emulation. *)

(* Sys.os_type reports Unix on both macOS and Linux. Probe once and
   retain the native system name for services that differ between them. *)
let native_system =
  if Sys.os_type <> "Unix" then Sys.os_type
  else
    let ic = Unix.open_process_args_in "uname" [| "uname"; "-s" |] in
    let name =
      Fun.protect
        ~finally:(fun () ->
          match Unix.close_process_in ic with
          | Unix.WEXITED 0 -> ()
          | _ -> failwith "Could not identify the native operating system")
        (fun () -> In_channel.input_all ic |> String.trim)
    in
    if name = "" then
      failwith "The native operating system name is empty";
    name

let is_mac () = native_system = "Darwin"

external reveal_in_explorer : string -> unit = "logseq_native_reveal_in_explorer"
external process_id : int -> int = "logseq_native_process_id"
external process_exited : int -> bool = "logseq_native_process_exited"

external read_online : unit -> bool option = "logseq_native_network_online"

let last_known_online = Atomic.make true

let sample_online () =
  let state = read_online () in
  Option.iter (Atomic.set last_known_online) state;
  state

let online () =
  match sample_online () with
  | Some online -> online
  | None -> Atomic.get last_known_online

let asset_path path =
  if not (Filename.is_relative path) then path
  else
    let root =
      match Sys.getenv_opt "LOGSEQ_NATIVE_ASSET_DIR" with
      | Some "" -> invalid_arg "LOGSEQ_NATIVE_ASSET_DIR must not be empty"
      | Some path -> path
      | None ->
          Filename.concat (Filename.dirname Sys.executable_name) "../Resources"
    in
    Filename.concat root path

let file_url ~windows ~external_link path =
  let path = if windows then String.map (function '\\' -> '/' | c -> c) path else path in
  let path =
    if not (windows && external_link) then path
    else if String.starts_with ~prefix:"//?/UNC/" path then
      "//" ^ String.sub path 8 (String.length path - 8)
    else if String.starts_with ~prefix:"//?/" path then
      String.sub path 4 (String.length path - 4)
    else path
  in
  let host, path =
    if windows && external_link && String.starts_with ~prefix:"//" path then
      (* Clipboard consumers require a UNC authority. Internal loaders keep
         the server in the path so their local-file round trip is lossless. *)
      match String.index_from_opt path 2 '/' with
      | Some i when i > 2 && i + 1 < String.length path ->
          String.sub path 2 (i - 2), String.sub path i (String.length path - i)
      | _ -> invalid_arg "A Windows share file URL requires a host and share"
    else if windows && not (String.starts_with ~prefix:"/" path) then "", "/" ^ path
    else "", path
  in
  let encoded = Uri.pct_encode ~component:(`Custom (`Path, "/", "")) path in
  Uri.to_string (Uri.make ~scheme:"file" ~host ~path:encoded ())

let resource_url path =
  let resource_path = asset_path path in
  let absolute_path =
    if Filename.is_relative resource_path then Filename.concat (Sys.getcwd ()) resource_path
    else resource_path in
  file_url ~windows:Sys.win32 ~external_link:false absolute_path

let external_file_url ~windows path = file_url ~windows ~external_link:true path

let file_uri_path uri =
  let path = Uri.pct_decode (Uri.path uri) in
  if not Sys.win32 then path
  else
    let path =
      if String.length path > 3 && path.[0] = '/' && path.[2] = ':' && path.[3] = '/'
      then String.sub path 1 (String.length path - 1)
      else path
    in
    String.map (function '/' -> '\\' | c -> c) path

(* Structured host logs have no static payload type. Keep existing plain
   messages byte-for-byte intact and use bounded structural formatting only
   for values that previously disappeared. *)
let log_value value =
  Native_diagnostics.error (Native_log_format.format value)

let console_error = log_value

(* ---------- host request channel ---------- *)

(* Requests the OCaml side needs the native host to perform. Serialized
   to JSON and passed through the platform-request wakeup. *)
let host_request : (string -> unit) ref = ref (fun _ -> ())

let request_host name payload = !host_request (name ^ "\n" ^ payload)

let native_performance_sample : Ui_services.native_performance_sample ref =
  ref { Ui_services.fps = Unavailable; panel_open = false }
let native_performance_listeners = Hashtbl.create 2
let native_performance_listener_id = ref 0

let update_native_performance (sample : Ui_services.native_performance_sample) =
  (match sample.fps with
   | Measured fps when not (Float.is_finite fps) || fps < 0. ->
       invalid_arg "Invalid native presentation rate"
   | _ -> ());
  if sample <> !native_performance_sample then begin
    native_performance_sample := sample;
    Hashtbl.iter (fun _ notify -> notify sample) native_performance_listeners
  end

let native_performance : Ui_services.native_performance =
  { current = (fun () -> !native_performance_sample)
  ; subscribe = (fun notify ->
      incr native_performance_listener_id;
      let id = !native_performance_listener_id in
      Hashtbl.add native_performance_listeners id notify;
      fun () -> Hashtbl.remove native_performance_listeners id)
  ; toggle_panel = (fun () -> request_host "native-performance-toggle" "{}")
  }

(* ---------- persisted ui state (localStorage equivalent) ---------- *)

let app_support_dir =
  let path =
    match Sys.getenv_opt "LOGSEQ_UI_STATE_DIR" with
    | Some path when path <> "" -> path
    | Some _ -> invalid_arg "LOGSEQ_UI_STATE_DIR must not be empty"
    | None when native_system = "Linux" ->
        let state_home =
          match Sys.getenv_opt "XDG_STATE_HOME" with
          | Some path when path <> "" && not (Filename.is_relative path) ->
              path
          | Some _ | None ->
              (* XDG ignores empty or relative base directories. *)
              Filename.concat (Unix.getenv "HOME") ".local/state"
        in
        Filename.concat state_home "logseq"
    | None when Sys.win32 -> Filename.concat (Unix.getenv "LOCALAPPDATA") "Logseq"
    | None ->
        Filename.concat
          (Filename.concat (Unix.getenv "HOME") "Library")
          "Application Support/logseq"
  in
  fun () -> path

let state_file () =
  Filename.concat (app_support_dir ()) "ui-state.json"

let deferred_preferences_file () =
  Filename.concat (app_support_dir ()) "ui-preferences.json"

let ls : (string, string) Hashtbl.t = Hashtbl.create 64
let ls_loaded = ref false

let auth_token_keys = [ "id-token"; "access-token"; "refresh-token" ]
let auth_tokens : (string * string) list ref = ref []
let auth_managed = ref false
let is_auth_token key = List.mem key auth_token_keys

let file_exists path =
  match Unix.stat path with
  | _ -> true
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> false

let state_exists () = file_exists (state_file ())
let deferred_preferences_exist () = file_exists (deferred_preferences_file ())

exception Incompatible_auth_record
exception Credential_storage_error of string
exception Credential_storage_unsupported

let auth_tokens_of_json = function
  | `Assoc fields ->
      List.map (fun key ->
        match List.assoc_opt key fields with
        | Some (`String value) when value <> "" -> key, value
        | None | Some `Null | Some (`String "") -> raise Incompatible_auth_record
        | _ -> raise (Credential_storage_error "Invalid authentication token field")) auth_token_keys
  | _ -> raise (Credential_storage_error "Invalid authentication record")

let parse_auth_record text =
  try auth_tokens_of_json (Yojson.Safe.from_string text)
  with Yojson.Json_error _ ->
    raise (Credential_storage_error "Invalid authentication record encoding")

let read_legacy_auth_file path =
  match Unix.openfile path [ Unix.O_RDONLY ] 0 with
  | descriptor ->
      let channel = Unix.in_channel_of_descr descriptor in
      Fun.protect ~finally:(fun () -> close_in_noerr channel) (fun () ->
        let json = try Yojson.Safe.from_channel channel
          with Yojson.Json_error _ ->
            raise (Credential_storage_error "Invalid legacy authentication record encoding") in
        try auth_tokens_of_json json with Incompatible_auth_record -> [])
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> []

let legacy_auth_tokens () =
  let native_fields = List.filter_map (fun key ->
    Option.map (fun value -> key, `String value) (Hashtbl.find_opt ls key)) auth_token_keys in
  if native_fields <> [] then
    (try auth_tokens_of_json (`Assoc native_fields) with Incompatible_auth_record -> [])
  else if state_exists () then []
  else
    read_legacy_auth_file
      (Filename.concat
         (Filename.concat (Unix.getenv (if Sys.win32 then "USERPROFILE" else "HOME")) "logseq")
         "auth.json")

let rec mkdir_p path =
  if path <> "" && path <> "/" && not (Sys.file_exists path) then begin
    mkdir_p (Filename.dirname path);
    try Unix.mkdir path 0o755 with _ -> ()
  end

let read_state_file path ~accept =
  match Unix.openfile path [ Unix.O_RDONLY ] 0 with
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> false
  | descriptor ->
    let channel = Unix.in_channel_of_descr descriptor in
    let json = Fun.protect ~finally:(fun () -> close_in_noerr channel)
      (fun () -> try Yojson.Safe.from_channel channel
        with Yojson.Json_error _ -> failwith "Invalid native UI state encoding") in
    (match json with
    | `Assoc kvs ->
        List.iter (fun (key, value) -> if accept key then
          match value with
          | `String text -> Hashtbl.replace ls key text
          | _ when is_auth_token key -> failwith "Invalid native authentication token"
          | _ -> ()) kvs
    | _ -> failwith "Invalid native UI state");
    true

let reload_state_unlocked () =
  Hashtbl.clear ls;
  let deferred =
    read_state_file (deferred_preferences_file ()) ~accept:(fun key -> not (is_auth_token key)) in
  ignore (read_state_file (state_file ()) ~accept:(fun key -> not deferred || is_auth_token key));
  ls_loaded := true

let load_state () =
  if not !ls_loaded then reload_state_unlocked ()

let state_lock_file () = state_file () ^ ".lock"

let with_file_lock path f =
  let directory = Filename.dirname path in
  mkdir_p directory;
  let descriptor =
    Unix.openfile path [ Unix.O_RDWR; Unix.O_CREAT ] 0o600
  in
  Unix.set_close_on_exec descriptor;
  let locked = ref false in
  Fun.protect
    ~finally:(fun () ->
      if !locked then
        (try Unix.lockf descriptor Unix.F_ULOCK 0
         with Unix.Unix_error _ -> ());
      (try Unix.close descriptor with Unix.Unix_error _ -> ()))
    (fun () ->
      Unix.lockf descriptor Unix.F_LOCK 0;
      locked := true;
      f ())

let write_atomic_file path temp_prefix contents =
  let directory = Filename.dirname path in
  mkdir_p directory;
  let temporary, channel = Filename.open_temp_file ~mode:[ Open_binary ]
    ~perms:0o600 ~temp_dir:directory temp_prefix ".tmp" in
  Fun.protect ~finally:(fun () ->
    close_out_noerr channel;
    if Sys.file_exists temporary then Sys.remove temporary) (fun () ->
    output_string channel contents;
    flush channel;
    Unix.fsync (Unix.descr_of_out_channel channel);
    close_out channel;
    Unix.rename temporary path)

(* Multiple native window processes share ui-state.json. Serialize the
   read-modify-write cycle across processes; otherwise a window writing
   one preference can overwrite another window's concurrently saved key. *)
let with_state_lock f = with_file_lock (state_lock_file ()) f

let write_state_unlocked path =
  let json = `Assoc (Hashtbl.fold (fun key value acc ->
    if is_auth_token key then acc else (key, `String value) :: acc) ls []) in
  write_atomic_file path "ui-state-" (Yojson.Safe.to_string json)

(* Authentication migration callers use this when they have not changed
   an ordinary preference. Reloading first keeps keys written by another
   window; local_storage_set/remove below perform their own locked
   read-modify-write and therefore must not call this reload-only save. *)
let save_state_strict () =
  if not !auth_managed then invalid_arg "Authentication storage has not been resolved";
  with_state_lock (fun () ->
      reload_state_unlocked ();
      (* The deferred file is already a complete, credential-free preference
         snapshot. Promote it atomically over the legacy file. *)
      if deferred_preferences_exist () then
        Unix.rename (deferred_preferences_file ()) (state_file ())
      else write_state_unlocked (state_file ());
      List.iter (Hashtbl.remove ls) auth_token_keys)

let save_state () =
  if !auth_managed then (try save_state_strict () with _ -> ())

(* cljs storage.cljs reads with reader/read-string and writes pr-str,
   so cljs-stored strings appear double-quoted. Strip/add that quoting
   at the storage boundary. *)
let storage_unquote s =
  let len = String.length s in
  if len >= 2 && String.get s 0 = '"' && String.get s (len - 1) = '"' then
    String.sub s 1 (len - 2)
  else s

let storage_quote v = "\"" ^ v ^ "\""

let set_document_title (title : string) : unit =
  Host.dom_op "set-document-title"
    (Yojson.Safe.to_string (`Assoc [ ("title", `String title) ]))

let pending_preferences = Hashtbl.create 4
let preference_timer = ref None

let local_storage_get k =
  load_state ();
  if is_auth_token k then List.assoc_opt k !auth_tokens
  else match Hashtbl.find_opt pending_preferences k with
    | Some _ as pending -> pending
    | None -> Hashtbl.find_opt ls k

let unmigrated_legacy_tokens () =
  List.exists (Hashtbl.mem ls) auth_token_keys

(* Headless hosts have no display clock. The window installs its live preference. *)
let reduced_motion = ref (fun () -> true)
let preferences_changed = ref (fun () -> ())

let update_preferences update =
  let result = with_state_lock (fun () ->
    let previous = Hashtbl.copy ls and loaded = !ls_loaded in
    try
      reload_state_unlocked ();
      Hashtbl.iter (Hashtbl.replace ls) pending_preferences;
      let result = update () in
      (* Keep embedded legacy credentials untouched. Before credential
         storage is resolved on a fresh profile, creating ui-state.json
         would also hide an eligible CLI sign-in on the next launch. *)
      let path =
        if unmigrated_legacy_tokens () || deferred_preferences_exist ()
           || (not !auth_managed && not (state_exists ())) then
          deferred_preferences_file ()
        else state_file () in
      write_state_unlocked path;
      result
    with (Sys_error _ | Unix.Unix_error _) as error ->
      Hashtbl.clear ls;
      Hashtbl.iter (Hashtbl.replace ls) previous;
      ls_loaded := loaded;
      raise error) in
  Hashtbl.clear pending_preferences;
  Option.iter Host.clear_timeout !preference_timer;
  preference_timer := None;
  !preferences_changed ();
  result

let flush_preferences () =
  Option.iter Host.clear_timeout !preference_timer;
  preference_timer := None;
  if Hashtbl.length pending_preferences > 0 then update_preferences (fun () -> ())

let local_storage_set k v =
  if is_auth_token k then invalid_arg "Authentication requires OS keychain storage";
  if v <> "" && (String.starts_with ~prefix:"pdf-last-visit-scale/" k ||
                 (String.starts_with ~prefix:"comments-" k && String.ends_with ~suffix:"-draft" k))
  then begin
    Hashtbl.replace pending_preferences k v;
    if !preference_timer = None then
      preference_timer := Some (Host.set_timeout flush_preferences 300)
  end else update_preferences (fun () -> Hashtbl.replace ls k v)

let local_storage_remove k =
  if is_auth_token k then invalid_arg "Authentication requires OS keychain removal";
  update_preferences (fun () -> Hashtbl.remove ls k)

let content_zoom_key = "desktop-content-zoom"

let content_zoom () =
  match Option.bind (local_storage_get content_zoom_key) float_of_string_opt with
  | Some value when value >= 0.5 && value <= 3. -> value
  | _ -> 1.

let save_content_zoom value =
  if value = 1. then local_storage_remove content_zoom_key
  else local_storage_set content_zoom_key (Printf.sprintf "%.17g" value)

let session : (string, string) Hashtbl.t = Hashtbl.create 16

let session_storage_get k = Hashtbl.find_opt session k
let session_storage_set k v = Hashtbl.replace session k v

(* ---------- perf marks ---------- *)

let perf_log =
  lazy (match Sys.getenv_opt "LOGSEQ_PERF" with Some _ -> true | None -> false)

let perf_mark name =
  if Lazy.force perf_log then
    Printf.eprintf "[mark] %s u=%.3f\n%!" name (Unix.gettimeofday ())

(* ---------- clipboard ---------- *)

let clipboard_write_id = ref 0
let clipboard_writes : (string, unit Ui_task.t * (unit -> unit) * (exn -> unit)) Hashtbl.t =
  Hashtbl.create 8

let clipboard_write_payload fields =
  if !clipboard_write_id = max_int then invalid_arg "Clipboard request identity exhausted";
  incr clipboard_write_id;
  let id = string_of_int !clipboard_write_id in
  let complete = ref None in
  let task = Ui_task.create ~cancel:(fun () -> Hashtbl.remove clipboard_writes id)
    (fun ~resolve ~reject -> complete := Some (resolve,reject)) in
  let resolve,reject = Option.get !complete in
  Hashtbl.add clipboard_writes id (task,resolve,reject);
  (try Host.clipboard_write_request (Yojson.Safe.to_string
    (`Assoc (["request-id",`String id] @ fields)))
   with error -> Ui_task.cancel task; raise error);
  task

let clipboard_write_text text =
  clipboard_write_payload ["text",`String text]

let clipboard_write_rich_text ~text ~html =
  clipboard_write_payload ["text",`String text; "html",`String html]

let base64_encode input =
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" in
  let output = Buffer.create (((String.length input + 2) / 3) * 4) in
  let byte index = if index < String.length input then Char.code input.[index] else 0 in
  let rec loop index =
    if index < String.length input then (
      let b0 = byte index and b1 = byte (index + 1) and b2 = byte (index + 2) in
      let remain = String.length input - index in
      Buffer.add_char output alphabet.[b0 lsr 2];
      Buffer.add_char output alphabet.[((b0 land 3) lsl 4) lor (b1 lsr 4)];
      Buffer.add_char output (if remain > 1 then alphabet.[((b1 land 15) lsl 2) lor (b2 lsr 6)] else '=');
      Buffer.add_char output (if remain > 2 then alphabet.[b2 land 63] else '=');
      loop (index + 3))
  in
  loop 0;
  Buffer.contents output

let clipboard_write_image_png png =
  clipboard_write_payload
    [ "image-png", `String (base64_encode (Bytes.to_string png)) ]

let clipboard_write_block_data ~cut (data : Ui_services.block_clipboard) =
  let requirements = if cut then ["require-rich",`Bool true] else [] in
  clipboard_write_payload
    ([ "text",`String data.text
     ; "html",`String data.html
     ; "logseq",`String data.logseq ]
     @ requirements)

let note_clipboard_write json =
  let invalid () = invalid_arg "Invalid native clipboard write result" in
  let id,result = match json with
    | `Assoc fields ->
        let keys = List.map fst fields |> List.sort String.compare in
        let id = match List.assoc_opt "request-id" fields with
          | Some (`String id) ->
              (match int_of_string_opt id with
               | Some value when value > 0 && string_of_int value = id
                                 && value <= !clipboard_write_id -> id
               | _ -> invalid ())
          | _ -> invalid () in
        let result = match keys,List.assoc_opt "ok" fields with
          | ["ok";"request-id"],Some (`Bool true) -> Ok ()
          | ["error";"ok";"request-id"],Some (`Bool false) ->
              (match List.assoc_opt "error" fields with
               | Some (`String message) when message <> "" ->
                   Error (Failure ("Clipboard write " ^ id ^ ": " ^ message))
               | _ -> invalid ())
          | _ -> invalid () in
        id,result
    | _ -> invalid () in
  Host.enqueue (fun () ->
    match Hashtbl.find_opt clipboard_writes id with
    | None -> ()
    | Some (_,resolve,reject) ->
        Hashtbl.remove clipboard_writes id;
        match result with Ok () -> resolve () | Error error -> reject error)

let cancel_clipboard_writes () =
  let tasks = Hashtbl.fold (fun _ (task,_,_) tasks -> task::tasks) clipboard_writes [] in
  Hashtbl.clear clipboard_writes;
  List.iter Ui_task.cancel tasks

(* "clipboard-read" requests are answered by a same-named platform
   event; one resolver per outstanding read, FIFO *)
type clipboard_read_result = { text : string; logseq : string option }

let clipboard_read_resolvers : ((clipboard_read_result, exn) result -> unit) Queue.t = Queue.create ()

let clipboard_read_text () : string Ui_task.t =
  Ui_task.create (fun ~resolve ~reject ->
      Queue.add (function Ok result -> resolve result.text | Error error -> reject error)
        clipboard_read_resolvers;
      Host.clipboard_read ())

let clipboard_read_blocks () : string option Ui_task.t =
  Ui_task.create (fun ~resolve ~reject ->
      Queue.add (function Ok result -> resolve result.logseq | Error error -> reject error)
        clipboard_read_resolvers;
      Host.clipboard_read ())

let note_clipboard_result result =
  Host.enqueue (fun () ->
    match Queue.take_opt clipboard_read_resolvers with
    | Some settle -> settle result
    | None -> ())

(* ---------- host-side document state ---------- *)

(* Classes/data the web build puts on <html>/<body>; the native
   renderer subscribes to these via the ui-state extension event. *)
let root_classes : (string, unit) Hashtbl.t = Hashtbl.create 8
let body_classes : (string, unit) Hashtbl.t = Hashtbl.create 8
let doc_data : (string, string) Hashtbl.t = Hashtbl.create 8
let lang = ref "en"
let theme_snapshots : (string, Ui_services.theme_snapshot) Hashtbl.t = Hashtbl.create 2

let push_theme_snapshot (snap : Ui_services.theme_snapshot) =
  let accent = Option.value (Hashtbl.find_opt doc_data "color") ~default:"logseq" in
  let palette = Ui_theme.css_palette (Ui_theme.mode_of_string snap.mode) ~accent in
  let vars = Ui_theme_vars.resolve_layers ~root:palette.root ~body:palette.body
    ~application:palette.application ~overrides:(snap.vars @ snap.palette_overrides) in
  let vars = Hashtbl.fold (fun name value vars -> (name, `String value) :: vars)
    vars [] |> List.sort (fun (a, _) (b, _) -> String.compare a b) in
  request_host "theme-snapshot"
    (Yojson.Safe.to_string (`Assoc
      [ "mode", `String snap.mode; "vars", `Assoc vars ]))

let push_ui_state () =
  let classes h =
    Hashtbl.fold (fun k _ acc -> k :: acc) h [] |> String.concat " "
  in
  request_host "ui-state"
    (Yojson.Safe.to_string
       (`Assoc
         [ "lang", `String !lang
         ; "root-classes", `String (classes root_classes)
         ; "body-classes", `String (classes body_classes)
         ; "code-uses-radix", `Bool (Option.is_some (local_storage_get "radix-color"))
         ; ( "data"
           , `Assoc (Hashtbl.fold (fun k v acc -> (k, `String v) :: acc) doc_data [])
           ) ]))

let document_set_lang s =
  lang := s;
  push_ui_state ()

let document_set_data name value =
  Hashtbl.replace doc_data name value;
  if name = "color" then Hashtbl.iter (fun _ -> push_theme_snapshot) theme_snapshots;
  push_ui_state ()

let body_set_data name value = document_set_data name value

let body_rm_data name =
  Hashtbl.remove doc_data name;
  if name = "color" then Hashtbl.iter (fun _ -> push_theme_snapshot) theme_snapshots;
  push_ui_state ()

let root_add_class c =
  Hashtbl.replace root_classes c ();
  push_ui_state ()

let root_rm_class c =
  Hashtbl.remove root_classes c;
  push_ui_state ()

let body_add_class c =
  Hashtbl.replace body_classes c ();
  push_ui_state ()

let body_rm_class c =
  Hashtbl.remove body_classes c;
  push_ui_state ()

(* ---------- url / hash routing ---------- *)

let initial_hash () =
  let rec find index =
    if index + 1 >= Array.length Sys.argv then None
    else if Sys.argv.(index) = "--initial-hash" then
      let hash = Sys.argv.(index + 1) in
      if String.starts_with ~prefix:"#/" hash then Some hash else None
    else find (index + 1)
  in
  find 1

let hash_ref = ref (Option.value (initial_hash ()) ~default:"")

(* in-memory navigation history — the native app has no browser
   history, so back/forward is a pair of hash stacks. [set_location_hash]
   pushes the previous hash; back/forward swap stacks and re-notify. *)
let encode_history entries =
  String.concat ""
    (List.map (fun entry -> string_of_int (String.length entry) ^ ":" ^ entry) entries)

let decode_history encoded =
  let rec loop index acc =
    if index = String.length encoded then Some (List.rev acc)
    else
      match String.index_from_opt encoded index ':' with
      | None -> None
      | Some colon -> (
          match int_of_string_opt (String.sub encoded index (colon - index)) with
          | Some length
            when length >= 0 && colon + 1 + length <= String.length encoded ->
              loop (colon + 1 + length)
                (String.sub encoded (colon + 1) length :: acc)
          | _ -> None)
  in
  loop 0 []

let decode_history_exn encoded =
  match decode_history encoded with
  | Some entries -> entries
  | None -> invalid_arg "Invalid native navigation history"

let history_env_file name =
  match Sys.getenv_opt name with
  | Some path ->
      (* Renderer reload state is one-shot launch state. Consume it so a
         later New Window process does not inherit this window's history. *)
      Unix.putenv name "";
      if path = "" then None
      else begin
        let ic = open_in_bin path in
        let encoded =
          Fun.protect
            ~finally:(fun () -> close_in_noerr ic)
            (fun () -> In_channel.input_all ic)
        in
        Sys.remove path;
        Some encoded
      end
  | None -> None

let initial_back_stack, initial_fwd_stack =
  match history_env_file "LOGSEQ_NAV_STATE" with
  | None -> [], []
  | Some encoded -> (
      match decode_history_exn encoded with
      | [ back; forward ] -> decode_history_exn back, decode_history_exn forward
      | _ -> invalid_arg "Invalid native navigation history")

let back_stack : string list ref = ref initial_back_stack

let fwd_stack : string list ref = ref initial_fwd_stack

let history_snapshot () =
  encode_history [ encode_history !back_stack; encode_history !fwd_stack ]

let hash_change_fns : (unit -> unit) list ref = ref []

let notify_hash () = List.iter (fun f -> f ()) !hash_change_fns

let location_hash () = !hash_ref

let set_location_hash s =
  if s <> !hash_ref then begin
    (* the pre-route empty hash is not a destination — never push it *)
    if !hash_ref <> "" then back_stack := !hash_ref :: !back_stack;
    fwd_stack := [];
    hash_ref := s;
    notify_hash ()
  end

let can_history_back () = !back_stack <> []

let can_history_forward () = !fwd_stack <> []

let search_ref = ref ""
let location_search () = !search_ref

(* hosts pass the launched URL's query through here; tests use it to
   reach flags like rtc-test mode *)
let set_location_search s = search_ref := s

let on_hash_change f = hash_change_fns := f :: !hash_change_fns

(* URLSearchParams = k=v&.. query, percent-decoded *)
let new_url_search_params (s : string) : (string * string) list =
  let s =
    if String.length s > 0 && s.[0] = '?' then
      String.sub s 1 (String.length s - 1)
    else s
  in
  String.split_on_char '&' s
  |> List.filter_map (fun kv ->
         match String.index_opt kv '=' with
         | Some i ->
             let k = String.sub kv 0 i in
             let v = String.sub kv (i + 1) (String.length kv - i - 1) in
             Some (k, Uri.pct_decode v)
         | None -> Some (kv, ""))

let search_params_get (params : (string * string) list) name =
  match List.assoc_opt name params with
  | Some v -> Some v
  | None -> None

let query_param name =
  if !search_ref = "" then None
  else search_params_get (new_url_search_params !search_ref) name

let hash_query_param name =
  if !hash_ref = "" then None
  else
    match String.index_opt !hash_ref '?' with
    | Some i ->
        search_params_get
          (new_url_search_params
             (String.sub !hash_ref (i + 1)
                (String.length !hash_ref - i - 1)))
          name
    | None -> None

let replace_url_fragment hash = hash_ref := hash

let pop_hash () =
  match !back_stack with
  | [] -> None
  | h :: t -> back_stack := t; Some h

let history_back () =
  match pop_hash () with
  | None -> ()
  | Some h ->
      fwd_stack := !hash_ref :: !fwd_stack;
      hash_ref := h;
      notify_hash ()

let history_forward () =
  match !fwd_stack with
  | [] -> ()
  | h :: t ->
      back_stack := !hash_ref :: !back_stack;
      fwd_stack := t;
      hash_ref := h;
      notify_hash ()

(* ---------- semantic theme/nav/doc service impls ---------- *)

(* imperative "ls:navigate" navigation: dispatched through the event
   emulation (native/platform.ml emit_event) and mirrored here so service
   observers see the same two channels the browser exposes. *)
let navigate_fns : (unit -> unit) list ref = ref []
let notify_navigate () = List.iter (fun f -> f ()) !navigate_fns

let on_navigate f =
  hash_change_fns := f :: !hash_change_fns;
  navigate_fns := f :: !navigate_fns

let theme_mode () =
  let system =
    match local_storage_get "system-theme?" with
    | Some v -> storage_unquote v = "true"
    | None -> true (* native host is a desktop app — follows system *)
  in
  if system then "system"
  else
    match local_storage_get "theme" with
    | Some v -> (match storage_unquote v with "dark" -> "dark" | _ -> "light")
    | None -> "light"

let theme_set_system_pref v =
  local_storage_set "system-theme?" (if v then "true" else "false")

let theme_set_pref v = local_storage_set "theme" (storage_quote v)

let theme_apply_dataset effective = document_set_data "theme" effective

(* Theme snapshot delivery — serialized through the same host-request
   channel as ui-state/app-icons; FIFO ordering means the host installs
   the application tokens before the ui-state mode flip that follows
   apply_dataset/apply_classes. *)
let theme_apply_snapshot (snap : Ui_services.theme_snapshot) =
  let snap = Omarchy_theme.select ~system:(theme_mode () = "system")
      ~custom:(Option.is_some (Ui_theme.active_theme_id ())) snap in
  Hashtbl.replace theme_snapshots snap.mode snap;
  push_theme_snapshot snap

let theme_apply_classes effective =
  if effective = "dark" then begin
    root_add_class "dark";
    body_add_class "dark-theme";
    body_rm_class "light-theme";
    body_rm_class "white-theme"
  end
  else begin
    root_rm_class "dark";
    body_rm_class "dark-theme";
    body_add_class "white-theme";
    body_add_class "light-theme"
  end

let preferred_lang () =
  match local_storage_get "preferred-language" with
  | Some v -> storage_unquote v
  | None -> "en"

let set_lang_pref code =
  local_storage_set "preferred-language" (storage_quote code)

let document_refresh : (unit -> unit) option ref = ref None
let document_restart : (unit -> unit) option ref = ref None

let doc_reload () =
  match !document_refresh with
  | Some refresh -> refresh ()
  | None -> failwith "Native document is not mounted"

let doc_restart () =
  match !document_restart with
  | Some restart -> restart ()
  | None -> doc_reload ()

(* wall-clock via Unix — mktime normalizes overflow the way the JS Date
   constructor does (month 13 -> January, day 0 -> previous month) *)
let local_fields ms : Ui_services.date_fields =
  let tm = Unix.localtime (ms /. 1000.) in
  { year = tm.Unix.tm_year + 1900
  ; month = tm.Unix.tm_mon + 1
  ; day = tm.Unix.tm_mday
  ; wday = tm.Unix.tm_wday
  ; hours = tm.Unix.tm_hour
  ; minutes = tm.Unix.tm_min
  ; seconds = tm.Unix.tm_sec
  ; ms = int_of_float (Float.rem ms 1000.)
  }

let of_fields (f : Ui_services.date_fields) =
  let tm =
    { Unix.tm_sec = f.seconds
    ; tm_min = f.minutes
    ; tm_hour = f.hours
    ; tm_mday = f.day
    ; tm_mon = f.month - 1
    ; tm_year = f.year - 1900
    ; tm_wday = 0
    ; tm_yday = 0
    ; tm_isdst = false
    }
  in
  (fst (Unix.mktime tm) *. 1000.) +. float_of_int f.ms

(* the web accepts RFC 3339 and its own Date.parse shapes; here the
   same contract covers RFC 3339, bare YYYY-MM-DD (UTC midnight, as JS
   does), and the "Sep 30, 2026" journal-title shape *)
let month_of_abbr =
  [ "Jan"; "Feb"; "Mar"; "Apr"; "May"; "Jun"; "Jul"; "Aug"; "Sep"
  ; "Oct"; "Nov"; "Dec" ]

let date_parse s =
  match Ptime.of_rfc3339 s with
  | Ok (pt, _, _) -> Some (Ptime.to_float_s pt *. 1000.)
  | Error _ -> (
      let ymd m d y =
        match Ptime.of_date_time ((y, m, d), ((0, 0, 0), 0)) with
        | Some pt -> Some (Ptime.to_float_s pt *. 1000.)
        | None -> None
      in
      (* YYYY-MM-DD *)
      match String.split_on_char '-' s with
      | [ ys; ms'; ds' ] -> (
          match
            ( int_of_string_opt ys
            , int_of_string_opt ms'
            , int_of_string_opt ds' )
          with
          | Some y, Some m, Some d when m >= 1 && m <= 12 && d >= 1 && d <= 31 ->
              ymd m d y
          | _ -> None)
      | _ -> (
          (* "Sep 30, 2026" / "Sep 30th, 2026" *)
          match String.index_opt s ' ' with
          | Some sp when sp = 3 -> (
              match String.index_opt s ',' with
              | Some comma when comma > sp + 1 -> (
                  let mon = String.sub s 0 sp in
                  let rest = String.sub s (sp + 1) (comma - sp - 1) in
                  let digits =
                    String.sub rest 0
                      (String.length rest
                       - (if String.length rest > 2
                             && Char.code rest.[String.length rest - 1] > 57
                          then 2
                          else 0))
                  in
                  match
                    ( List.find_index
                        (fun m -> m = mon)
                        month_of_abbr
                    , int_of_string_opt digits
                    , int_of_string_opt
                        (String.sub s (comma + 2)
                           (String.length s - comma - 2)) )
                  with
                  | Some mi, Some d, Some y -> ymd (mi + 1) d y
                  | _ -> None)
              | _ -> None)
          | _ -> None))

let fmt_date ms =
  let f = local_fields ms in
  Printf.sprintf "%s %d, %d"
    (List.nth month_of_abbr (f.month - 1))
    f.day f.year

let install_ui_services ~paints_caret ~assert_owner ~request_flush ~dom ~timers ~files =
  Ui_services.install
    { storage =
        { get = local_storage_get
        ; set = local_storage_set
        ; remove = local_storage_remove
        }
    ; request_flush
    ; native_performance = Some native_performance
    ; assert_owner
    ; theme =
        { mode = theme_mode
        ; system_default = (fun () -> true)
        ; prefers_dark = Host.prefers_dark
        ; set_system_pref = theme_set_system_pref
        ; set_theme_pref = theme_set_pref
        ; apply_dataset = theme_apply_dataset
        ; apply_classes = theme_apply_classes
        ; apply_snapshot = theme_apply_snapshot
        }
    ; nav =
        { hash = location_hash
        ; set_hash = set_location_hash
        ; replace_hash = replace_url_fragment
        ; cancel_navigation = (fun hash ->
            match !fwd_stack, !back_stack with
            | next :: _, _ when next = hash -> history_forward ()
            | _, prev :: _ when prev = hash -> history_back ()
            | _ -> set_location_hash hash)
        ; pop_hash
        ; back = history_back
        ; forward = history_forward
        ; on_change = on_hash_change
        ; subscribe_change = (fun callback ->
            on_hash_change callback;
            fun () -> hash_change_fns := List.filter (fun f -> f != callback) !hash_change_fns)
        ; on_navigate
        ; search = location_search
        ; query_param
        ; hash_query_param
        ; decode_uri = Uri.pct_decode
        ; reload = doc_reload
        (* the native app has no public origin — share URLs degrade to
           the graph fragment *)
        ; origin = (fun () -> "")
        ; pathname = (fun () -> "")
        }
    ; doc =
        { set_lang = document_set_lang
        ; preferred_lang
        ; set_lang_pref
        ; set_data = document_set_data
        ; rm_data = body_rm_data
        ; set_title = set_document_title
        ; reload = doc_reload
        ; restart = doc_restart
        }
    ; time =
        { now = (fun () -> Unix.gettimeofday () *. 1000.)
        ; local_fields
        ; of_fields
        ; parse = date_parse
        ; fmt_date
        }
    ; log = { error = log_value
            ; info = (fun value -> prerr_endline (Native_log_format.format value))
            ; error_message = Native_diagnostics.error }
    ; perf = { mark = perf_mark }
    ; uri =
        { encode_component =
            (fun s -> Uri.pct_encode ~component:`Query_value s)
        }
    ; clipboard =
        { supports_html = false
        ; copy = Host.clipboard_write
        ; write_text = clipboard_write_text
        ; write_blocks = (fun ~cut data ->
            Ui_task.bind data (clipboard_write_block_data ~cut))
        ; read_blocks = Some clipboard_read_blocks
        ; read_text = clipboard_read_text
        }
    ; session =
        { get = session_storage_get
        ; set = session_storage_set
        }
    ; env =
        { publishing = (fun () -> false)
        ; dev_build = (fun () -> true)
        ; rtc_test_mode =
            (fun () ->
              match query_param "rtc-test" with
              | Some "true" -> true
              | _ -> false)
        ; online
        ; is_mac
        ; user_agent = (fun () -> "Logseq Native/" ^ Sys.ocaml_version ^ " (" ^ native_system ^ ")")
        ; language = preferred_lang
        ; native_drag = (fun () -> true)
        ; native_block_controls = (fun () -> true)
        ; css_transform_icons = (fun () -> false)
        ; edit_units = (fun () -> `Bytes)
        ; random_uuid = Host.random_uuid
        ; open_url = Host.open_url
        ; resource_url
        ; paints_caret = (fun () -> paints_caret)
        ; component_menus = (fun () -> is_mac () && Sys.getenv_opt "LOGSEQ_NATIVE_MENUS" = Some "1")
        ; reduced_motion = (fun () -> !reduced_motion ())
        ; css_animations = (fun () -> false)
        }
    ; dom
    ; timers
    ; files
    };
  Ui_task.install { enqueue = Host.enqueue; assert_owner };
  (* Platform-owned icon data and launcher build revision. *)
  Icon_data.install ();
  (match Sys.getenv_opt "LOGSEQ_REVISION" with
   | Some r -> Version.set_revision r
   | None -> ())
