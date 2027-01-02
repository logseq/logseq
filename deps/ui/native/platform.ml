let publishing () = false
let desktop = true
let read_app_log = Some (function
  | `Native ->
      (match Native_diagnostics.path () with
       | Some path -> Native_log_tail.read path
       | None -> Error ())
  | `Worker repo -> Daemon_client.read_worker_log repo)

let supports_chats () = true

let text_width_hook :
    (font_family:string -> font_size:string -> string list -> float option) ref =
  ref (fun ~font_family:_ ~font_size:_ _ -> None)

let text_width ~font_family ~font_size labels =
  !text_width_hook ~font_family ~font_size labels

(* Uri.of_string moves malformed port suffixes into the path. Check the
   original authority before relying on its normalized host and port. *)
let network_authority =
  Str.regexp {|^[^:]+://\([^/?#]*@\)?\(\[[^]]+\]\|[^][:/?#@ 	]+\)\(:\([0-9]+\)?\)?\([/?#]\|$\)|}

let parses_url value =
  let url = Uri.of_string value in
  match Uri.scheme url with
  | None -> false
  | Some ("http" | "https" | "ftp" | "ws" | "wss") ->
      Str.string_match network_authority value 0
      && (match Str.matched_group 4 value with
          | exception Not_found -> true
          | port -> Option.exists (fun n -> n <= 65535) (int_of_string_opt port))
      && Option.exists (fun host -> host <> "" && not (String.exists (fun c -> c <= ' ') host))
        (Uri.host url)
  | Some "file" ->
      not (String.starts_with ~prefix:"file://" (String.lowercase_ascii value))
      || Str.string_match (Str.regexp {|^[^:]+://\(\[[^]]+\]\|[^][:/?#@ ]*\)\([/?#]\|$\)|}) value 0
  | Some _ -> true

let is_file_url s =
  String.length s >= 5 && String.lowercase_ascii (String.sub s 0 5) = "file:"

let media_url src = src

let global_config_contents () =
  Js.Promise.resolve (Some (Global_files.config ()))

(* Native twin of core/platform.ml — same surface, DOM effects replaced
   by in-memory host state + platform requests to the native host.

   - localStorage  -> persistent JSON file under the app support dir
   - sessionStorage-> process-lifetime map
   - document/body class+data effects -> in-memory sets (the native
     renderer reads theme/lang/font via host_state instead of CSS)
   - hash routing    -> in-memory hash string + listener list (the
     router works unchanged)
   - clipboard/etc.  -> queued host requests (the host replies via pump) *)

open Promise_ext

include Platform_native

let keychain_sequence = ref 0
exception Keychain_access_required
exception Keychain_access_cancelled

type credential_storage_tier =
  | Os_encrypted
  | Basic_text
  | Unsupported

let credential_storage_tier_to_string = function
  | Os_encrypted -> "os-encrypted"
  | Basic_text -> "basic-text"
  | Unsupported -> "unsupported"

let credential_storage_tier_of_string = function
  | "os-encrypted" -> Os_encrypted
  | "basic-text" -> Basic_text
  | "unsupported" -> Unsupported
  | _ -> invalid_arg "Unknown keychain storage tier"

let keychain_pending :
    (string, string * (string option * credential_storage_tier -> unit) * (exn -> unit) * bool) Hashtbl.t =
  Hashtbl.create 4

let secret_operation_with_tier ~operation ~service ~account ?(interactive = true) ?value
    ?(unsupported_as_none = false) ?(allow_basic_fallback = false) () =
  incr keychain_sequence;
  let id = string_of_int !keychain_sequence in
  Js.Promise.make (fun ~resolve ~reject ->
      Hashtbl.add keychain_pending id (operation, resolve, reject, unsupported_as_none);
      let fields =
        [ "request-id", `String id; "operation", `String operation;
          "service", `String service; "account", `String account;
          "interactive", `Bool interactive;
          "allow-basic-fallback", `Bool allow_basic_fallback ]
        @ (match value with Some v -> [ "value", `String v ] | None -> [])
      in
      try request_host "keychain" (Yojson.Safe.to_string (`Assoc fields))
      with error -> Hashtbl.remove keychain_pending id; reject error)

let secret_operation ~operation ~service ~account ?(interactive = true) ?value
    ?(unsupported_as_none = false) ?(allow_basic_fallback = false) () =
  let* value, _tier =
    secret_operation_with_tier ~operation ~service ~account ~interactive ?value
      ~unsupported_as_none ~allow_basic_fallback ()
  in
  Js.Promise.resolve value

let note_keychain_result json =
  let fields = match json with
    | `Assoc fields -> fields
    | _ -> invalid_arg "Invalid keychain result" in
  let string name = match List.assoc_opt name fields with
    | Some (`String value) -> value
    | _ -> invalid_arg "Invalid keychain result field" in
  let id = string "request-id" in
  Host.enqueue (fun () ->
    match Hashtbl.find_opt keychain_pending id with
    | None -> invalid_arg "Unknown keychain request"
    | Some (operation, resolve, reject, unsupported_as_none) ->
        Hashtbl.remove keychain_pending id;
        try
          let tier = credential_storage_tier_of_string (string "storage-tier") in
          match string "status" with
          | "ok" ->
              if tier = Unsupported then invalid_arg "Inconsistent keychain storage tier";
              resolve
                ( (match operation, List.assoc_opt "value" fields with
                   | "get", Some (`String value) -> Some value
                   | ("add" | "set" | "delete"), None -> None
                   | _ -> invalid_arg "Invalid keychain value")
                , tier )
          | "not-found" when operation = "get" || operation = "delete" ->
              if tier = Unsupported then invalid_arg "Inconsistent keychain storage tier";
              resolve (None, tier)
          | "access-required" when operation = "get" ->
              if tier = Unsupported then invalid_arg "Inconsistent keychain storage tier";
              reject Keychain_access_required
          | "access-cancelled" when operation = "get" ->
              if tier = Unsupported then invalid_arg "Inconsistent keychain storage tier";
              reject Keychain_access_cancelled
          | "unsupported" ->
              if tier <> Unsupported then invalid_arg "Inconsistent keychain storage tier";
              if unsupported_as_none && operation = "get" then resolve (None, tier)
              else reject Credential_storage_unsupported
          | "error" ->
              if tier = Unsupported then invalid_arg "Inconsistent keychain storage tier";
              reject (Credential_storage_error "OS keychain operation failed")
          | "invalid-data" ->
              if tier = Unsupported then invalid_arg "Inconsistent keychain storage tier";
              reject (Credential_storage_error "OS keychain data is invalid")
          | _ -> invalid_arg "Unknown keychain result status"
        with error -> reject error)

let cancel_keychain_requests () =
  let pending = Hashtbl.fold (fun _ (_, _, reject, _) acc -> reject :: acc) keychain_pending [] in
  Hashtbl.clear keychain_pending;
  List.iter (fun reject -> reject (Failure "Keychain host disconnected")) pending

(* Electron's distributed resources/package.json names the app Logseq. *)
let keychain_service = "Logseq E2EE"
let auth_account = "logseq-auth"
let auth_service = "Logseq"

let keychain_request action payload =
  let account = match Wire.map_get_string payload "key" with
    | Some "logseq-encrypted-password" as key -> Option.get key
    | _ -> invalid_arg "Invalid E2EE keychain account" in
  let operation, value = match action with
    | "native-get-e2ee-password" -> "get", None
    | "native-delete-e2ee-password" -> "delete", None
    | "native-save-e2ee-password" ->
        "set", Some (match Wire.map_get_string payload "encrypted-text" with
          | Some text -> text
          | None -> invalid_arg "Missing encrypted E2EE password")
    | _ -> invalid_arg "Invalid E2EE keychain operation" in
  let* text =
    secret_operation ~operation ~service:keychain_service ~account ?value
      ~allow_basic_fallback:true () in
  Js.Promise.resolve (Wire.Map
    [ Wire.kw "supported?", Wire.Bool true;
      Wire.kw "encrypted-text", (match text with Some s -> Wire.String s | None -> Wire.Nil) ])

let auth_json tokens = `Assoc (List.map (fun (key, value) -> key, `String value) tokens)

type saved_auth_recovery = Request_access | Migrate_legacy of (string * string) list

let saved_auth_recovery = ref None
let has_saved_auth_recovery () = Option.is_some !saved_auth_recovery

let windows_token_account key = auth_account ^ ":" ^ key

let read_windows_saved_auth ~interactive =
  let read key =
    secret_operation ~operation:"get" ~service:auth_service
      ~account:(windows_token_account key) ~interactive ~unsupported_as_none:true
      ~allow_basic_fallback:true ()
  in
  let* id = read "id-token" in
  let* access = read "access-token" in
  let* refresh = read "refresh-token" in
  match id, access, refresh with
  | None, None, None -> Js.Promise.resolve None
  | Some id, Some access, Some refresh ->
      Js.Promise.resolve (Some (Yojson.Safe.to_string (auth_json
        [ "id-token", id; "access-token", access; "refresh-token", refresh ])))
  | _ -> raise Incompatible_auth_record

let read_saved_auth ~interactive =
  if Sys.win32 then read_windows_saved_auth ~interactive
  else secret_operation ~operation:"get" ~service:auth_service ~account:auth_account ~interactive
    ~unsupported_as_none:true ~allow_basic_fallback:true ()

let auth_storage_failure = function
  | Credential_storage_error _ | Incompatible_auth_record
  | Unix.Unix_error _ | Sys_error _ -> Js.Promise.resolve (Error ())
  | error -> Js.Promise.reject error

let install_saved_auth tokens =
  auth_managed := true;
  auth_tokens := tokens

let restore_auth () =
  (* Isolated native E2E profiles cannot use the OS credential store.
     An explicit fixture variable is the supported test-only provisioning
     path; production startup never sets it. *)
  match Sys.getenv_opt "LOGSEQ_NATIVE_TEST_AUTH_JSON" with
  | Some text ->
      load_state ();
      install_saved_auth (parse_auth_record text);
      Js.Promise.resolve (Ok ())
  | _ ->
  (let* stored = read_saved_auth ~interactive:false in
   load_state ();
   (match stored with
    | Some text -> install_saved_auth (parse_auth_record text)
    | None ->
        match legacy_auth_tokens () with
        | [] -> auth_managed := not (unmigrated_legacy_tokens ())
        | tokens -> saved_auth_recovery := Some (Migrate_legacy tokens));
   Js.Promise.resolve (Ok ()))
  |> Js.Promise.catch (function
    | Keychain_access_required ->
        (* A changed code signature can require fresh permission for an existing item. *)
        saved_auth_recovery := Some Request_access;
        Js.Promise.resolve (Ok ())
    | error -> auth_storage_failure error)

let finish_saved_auth_write tokens =
  auth_managed := true;
  (* Clear embedded plaintext and finalize the profile only after the
     system-store write succeeds. The CLI still owns its own auth file. *)
  if unmigrated_legacy_tokens () || deferred_preferences_exist () || not (state_exists ()) then
    save_state_strict ();
  saved_auth_recovery := None;
  auth_tokens := tokens

let write_saved_auth ?(interactive = true) ?(operation = "set") tokens =
  if Sys.win32 then
    let rec write = function
      | [] -> Js.Promise.resolve None
      | (key, value) :: rest ->
          let* _ = secret_operation ~operation ~service:auth_service
              ~account:(windows_token_account key) ~interactive ~value:value
              ~allow_basic_fallback:true () in
          write rest
    in
    write tokens
  else
    secret_operation ~operation ~service:auth_service ~account:auth_account
      ~interactive ~value:(Yojson.Safe.to_string (auth_json tokens))
      ~allow_basic_fallback:true ()

let restore_saved_auth () =
  let recovery = !saved_auth_recovery in
  (* Consume the attempt before sending any request so reopening Login cannot prompt again. *)
  saved_auth_recovery := None;
  (match recovery with
   | None -> Js.Promise.resolve (Ok false)
   | Some Request_access ->
       let* stored = read_saved_auth ~interactive:true in
       (match stored with
        | None -> Js.Promise.resolve (Ok false)
        | Some text ->
            install_saved_auth (parse_auth_record text);
            Js.Promise.resolve (Ok true))
   | Some (Migrate_legacy tokens) ->
       let* _ = write_saved_auth ~interactive:false ~operation:"add" tokens in
       finish_saved_auth_write tokens;
       Js.Promise.resolve (Ok true))
  |> Js.Promise.catch (function
    | Keychain_access_cancelled -> Js.Promise.resolve (Ok false)
    | error -> auth_storage_failure error)

(* Keep overlapping keychain operations from deleting a newer login. *)
let with_auth_write action write =
  let pending = Daemon_client.auth_write in
  if Option.is_some !pending then Js.Promise.reject (Failure "Authentication change in progress")
  else begin
    pending := Some action;
    Js.Promise.chain (Js.Promise.then_ write (Js.Promise.resolve ()))
      (fun () -> pending := None; Js.Promise.resolve ())
      (fun error -> pending := None; Js.Promise.reject error)
  end

let save_auth_tokens id access refresh =
  with_auth_write `Login (fun () ->
      let tokens = auth_tokens_of_json (auth_json
        [ "id-token", id; "access-token", access; "refresh-token", refresh ]) in
      let* _ = write_saved_auth tokens in
      finish_saved_auth_write tokens;
      Js.Promise.resolve ())

let delete_saved_auth () =
  if Sys.win32 then
    let rec delete = function
      | [] -> Js.Promise.resolve None
      | key :: rest ->
          let* _ = secret_operation ~operation:"delete" ~service:auth_service
              ~account:(windows_token_account key) ~allow_basic_fallback:true () in
          delete rest
    in
    delete auth_token_keys
  else
    secret_operation ~operation:"delete" ~service:auth_service
      ~account:auth_account ~allow_basic_fallback:true ()

let clear_auth_tokens () =
  with_auth_write `Logout (fun () ->
      (* Keep the saved session available for retry if any worker is unreachable. *)
      let* () =
        match Daemon_client.desktop_session () with
        | None -> Js.Promise.resolve ()
        | Some session -> Daemon_client.logout session
      in
      auth_managed := true;
      save_state_strict ();
      let* _ = secret_operation ~operation:"delete" ~service:keychain_service
          ~account:"logseq-encrypted-password" ~allow_basic_fallback:true () in
      let* _ = delete_saved_auth () in
      saved_auth_recovery := None;
      auth_tokens := [];
      Js.Promise.resolve ())

(* Native resources are local UTF-8 files and finish loading before any
   view is constructed. Parsing and locale caching remain shared. *)
let load_dict_file file =
  let path = asset_path (Filename.concat "dicts" file) in
  Js.Promise.resolve (In_channel.with_open_bin path In_channel.input_all)

(* ---------- console / perf ---------- *)

let date_now_ms () = Unix.gettimeofday () *. 1000.

(* editor model unit system: Bytes — native OCaml strings are UTF-8
   bytes; the host translates its UTF-16 layout offsets at the
   logseq_editor boundary *)
let edit_units = `Bytes
let perf_now () = Unix.gettimeofday () *. 1000.

let perf_log =
  lazy (match Sys.getenv_opt "LOGSEQ_PERF" with Some _ -> true | None -> false)

let perf_mark name =
  if Lazy.force perf_log then
    Printf.eprintf "[mark] %s u=%.3f\n%!" name (Unix.gettimeofday ())


let error_message (e : exn) = Some (Printexc.to_string e)
let error_inner (e : exn) = e

(* ---------- event listeners ---------- *)

(* The native host posts synthetic events through on_event below; the
   web build listened on window/document. *)
let window_listeners : (string, (Js.Json.t -> unit) list) Hashtbl.t =
  Hashtbl.create 8

(* document listeners registered with capture=true run before the
   per-element bubble walk — DOM capture-phase parity. The web relies on
   it to let document handlers suppress an element's own listener
   (paste_into_editor stopImmediatePropagation before the conduit's
   paste listener splices raw text). *)
let capture_listeners : (string, (Js.Json.t -> unit) list) Hashtbl.t =
  Hashtbl.create 8

let add_event_listener ?(capture = false) name f =
  let tbl = if capture then capture_listeners else window_listeners in
  let cur = Option.value (Hashtbl.find_opt tbl name) ~default:[] in
  (* DOM listeners run in registration order. Keyboard capture is installed
     before application shortcuts so it can consume a recorded key first. *)
  Hashtbl.replace tbl name (cur @ [f])

let add_document_listener ?(capture = false) name f =
  add_event_listener ~capture name f
let on_document_event name f = add_event_listener name f

(* runs on every event payload before listeners see it — lets the DOM
   shim refresh live element state (value/selection) so listeners that
   read el_value during dispatch never see a stale snapshot regardless
   of registration order *)
let pre_dispatch_hook : (Js.Json.t -> unit) ref = ref (fun _ -> ())

(* runs after the bubble walk and document listeners — the DOM shim
   installs the click default action here (a[href^="#"] navigation) *)
let post_dispatch_hook : (string -> Js.Json.t -> unit) ref =
  ref (fun _ _ -> ())

(* DOM-style event bubbling: the host posts a dom-event only to the
   deepest hit node, so element-level handlers registered on ancestors
   would never run natively. Views register their per-element handlers
   here keyed by extension node id; emit_event walks the hit node and
   its parents (runtime_parents, installed by the embed layer) and
   invokes each registered handler whose `events` list contains the
   event name — mirroring a browser's bubble phase. *)
type dom_handler =
  { dh_events : string
  ; dh_fn : string -> string option -> unit
  }

(* node id -> handlers; a node can carry several (declarative on_dom_event
   plus imperative el_listen registrations share the same bubble walk) *)
let dom_handlers : (int, dom_handler list) Hashtbl.t = Hashtbl.create 256

let register_dom_handler id ~events fn =
  if events <> "" then
    let cur = Option.value (Hashtbl.find_opt dom_handlers id) ~default:[] in
    Hashtbl.replace dom_handlers id
      (cur @ [ { dh_events = events; dh_fn = fn } ])

let unregister_dom_handlers id = Hashtbl.remove dom_handlers id

(* stopPropagation / stopImmediatePropagation: handlers flip this during
   dispatch; the bubble walk and the document-level fan-out check it *)
let propagation_stopped = ref false
let request_stop () = propagation_stopped := true
let default_prevented = ref false
let request_prevent () = default_prevented := true

let dom_parent_of : (int -> int option) ref = ref (fun _ -> None)

(* Reconciled nodes retain host IDs while their live scopes use mount-time IDs. *)
let dom_handler_aliases : (int -> int list) ref = ref (fun _ -> [])

(* runtime-node-id -> element snapshot for the event's "target" prop,
   installed by the embed layer; host payloads only carry nodeId, and
   document listeners resolve ev_target/closest through this *)
let event_target_of : (int -> Js.Json.t option) ref = ref (fun _ -> None)

let center_x : (int -> float) ref = ref (fun _ -> invalid_arg "No layout host")
let text_selection : ([ `Current | `At of float * float | `Copy ] -> string option) ref = ref (fun _ -> None)
let select_all_text : (unit -> unit) ref = ref ignore
let clear_text_selection : (unit -> unit) ref = ref ignore

let dom_target_at : (float -> float -> Js.Json.t option) ref =
  ref (fun _ _ -> None)

(* live scroll offset for a runtime node, installed by the host — element
   snapshots only carry static props, so without this hook scrollTop
   reads on native always fall back to 0 *)
let scroll_top_of : (string -> float option) ref = ref (fun _ -> None)

let event_listed events name =
  List.exists
    (fun e -> e = name)
    (String.split_on_char ' ' events
    |> List.concat_map (String.split_on_char ','))

(* the leftMouseUp monitor emits "click" for every hit (DOM parity —
   taps on views without their own gesture would otherwise never reach
   document click listeners), while elements with their own tap gesture
   also emit one. The monitor defers a runloop tick so the element emit
   wins; drop the duplicate inside a coalescing window far shorter than
   a human double-click. *)
let last_click_ms = ref (-1.)

(* the web drives block drags through dnd-kit sensors; here the gesture
   is driven by editor_keys' mousedown/mousemove/click listeners *)
let native_drag () = true

(* the web reveals the fold caret on row hover (lui-core.css
   [data-has-children] rule); there's no hover here, so collapsable
   blocks keep the caret visible at rest *)
let native_block_controls () = true

(* no stylesheet transforms here — views swap the icon itself *)
let css_transform_icons () = false

(* host -> OCaml event entry; called by the bridge. *)
let emit_event name payload =
  default_prevented := false;
  let now = date_now_ms () in
  if name = "click" && now -. !last_click_ms < 60. then
    ()
  else begin
  if name = "click" then last_click_ms := now;
  propagation_stopped := false;
  (* every listener sees the enriched payload: "target" injected from
     the host's nodeId — capture listeners run before the element bubble
     walk, so they need it just as early *)
  let payload =
    match payload with
    | Js.Json.JObject kvs -> (
        if List.mem_assoc "target" kvs then payload
        else
          match List.assoc_opt "nodeId" kvs with
          | Some v -> (
              match Js.Json.decodeNumber v with
              | Some n -> (
                  match !event_target_of (int_of_float n) with
                  | Some target ->
                      Js.Json.JObject (kvs @ [ ("target", target) ])
                  | None -> payload)
              | None -> payload)
          | None -> payload)
    | _ -> payload
  in
  !pre_dispatch_hook payload;
  let run_listeners tbl =
    match Hashtbl.find_opt tbl name with
    | Some fns ->
        List.iter
          (fun f ->
            if not !propagation_stopped then
              try f payload
              with e ->
                Printf.eprintf "[emit_event] listener threw ev=%s: %s\n%!"
                  name (Printexc.to_string e))
          fns
    | None -> ()
  in
  run_listeners capture_listeners;
  (match payload with
   | Js.Json.JObject kvs -> (
       match List.assoc_opt "nodeId" kvs with
       | Some v -> (
           match Js.Json.decodeNumber v with
           | None -> ()
           | Some n ->
               let payload_str = lazy (Js.Json.stringify payload) in
               let rec bubble id depth =
                 if depth < 64 && not !propagation_stopped then begin
                   List.iter (fun registered ->
                    match Hashtbl.find_opt dom_handlers registered with
                    | Some dhs ->
                        List.iter
                          (fun dh ->
                            if
                              (not !propagation_stopped)
                              && event_listed dh.dh_events name
                            then
                              try dh.dh_fn name (Some (Lazy.force payload_str))
                              with e ->
                                Printf.eprintf
                                  "[emit_event] handler threw id=%d ev=%s: %s\n%!"
                                  id name (Printexc.to_string e))
                          dhs
                    | None -> ()) (id :: !dom_handler_aliases id);
                   (* Viewport notifications describe one measured node, not a
                      DOM gesture. A child row must never mount, unmount, or
                      paginate an enclosing virtual list. *)
                   match name, !dom_parent_of id with
                   | ("lazy-mount" | "lazy-unmount" | "virt-end" | "virt-window"), _ -> ()
                   | _, Some parent -> bubble parent (depth + 1)
                   | _, None -> ()
                 end
               in
               bubble (int_of_float n) 0)
       | None -> ())
   | _ -> ());
  if not !propagation_stopped then run_listeners window_listeners;
  (* DOM default action — runs after listeners had their chance to
     prevent; skipped entirely for coalesced duplicate clicks *)
  (try if not !default_prevented then !post_dispatch_hook name payload
   with e ->
     Printf.eprintf "[emit_event] post hook threw ev=%s: %s\n%!" name
       (Printexc.to_string e));
  (* imperative navigation also reaches Ui_services.nav_on_navigate
     observers — the same second channel the browser's "ls:navigate"
     document listener provides *)
  if name = "ls:navigate" then notify_navigate ()
  end

(* ---------- clipboard ---------- *)

let copy_to_clipboard s = Host.clipboard_write s

(* window.open → the native host shells out to the system browser *)
let open_url (u : string) = Host.open_url u

(* ---------- misc ---------- *)

let decode_uri = Uri.pct_decode
let decode_graph_dir_name = Graph_dir.decode_graph_dir_name

type invalid_graph_name_reason =
  | Name_too_long
  | Db_version_prefix
  | Reserved_name

let validate_graph_name name =
  let encoded = Graph_dir.encode_graph_dir_name name in
  if String.length encoded > 255 then Some Name_too_long
  else if Option.is_none (Daemon_client.listed_graph_name encoded) then
    Some Reserved_name
  else None

let encode_uri_component s = Uri.pct_encode ~component:`Query_value s
let encode_utf8_bytes s = s
let decode_utf8_bytes ?preserve_bom:_ s = s

let is_mac = Platform_native.is_mac
let sample_online = Platform_native.sample_online
let online = Platform_native.online
let document_visible () = true
let dev_build = true

let json_parse s = Js.Json.parseExn s

let json_prop j key =
  match j with
  | Js.Json.JObject kvs -> (
      match List.assoc_opt key kvs with
      | Some v -> v
      | None -> Js.Json.JNull)
  | _ -> Js.Json.JNull

let payload_str json key =
  match Option.map json_parse json with
  | Some json -> (
      match Js.Json.decodeString (json_prop json key) with
      | Some s -> s
      | None -> "")
  | None -> ""


let payload_num json key =
  match Option.map json_parse json with
  | Some json -> (
      match Js.Json.decodeNumber (json_prop json key) with
      | Some n -> n
      | None -> 0.)
  | None -> 0.

let rtc_test_mode () =
  match query_param "rtc-test" with Some "true" -> true | _ -> false

let random_uuid = Host.random_uuid

(* ---------- file access (pfs equivalent: real FS) ---------- *)

(* Assets live under the graph directory on disk — no LightningFS. *)
type pfs = string (* graphs-dir-relative base path *)

let pfs_root = ref ""

(* nothing in-tree assigns a pfs root today — pfs_handle reports None
   until a host does *)
let pfs_handle () = if !pfs_root = "" then None else Some !pfs_root

let pfs_ensure_dir (_pfs : pfs) (path : string) =
  try
    mkdir_p path;
    Js.Promise.resolve ()
  with e -> Js.Promise.reject e

let pfs_write_file (_pfs : pfs) (path : string)
    (u8 : Js.Typed_array.Uint8Array.t) =
  try
    mkdir_p (Filename.dirname path);
    let oc = open_out_bin path in
    output_bytes oc u8;
    close_out oc;
    Js.Promise.resolve ()
  with e -> Js.Promise.reject e

(* ---------- sha256 ---------- *)

let sha256_hex (u8 : Js.Typed_array.Uint8Array.t) =
  Js.Promise.resolve
    (Digestif.SHA256.(to_hex (digest_bytes u8)))

(* ---------- misc web leftovers ---------- *)

(* asset_store.ml browser_path — pfs paths strip one logseq_db_ prefix *)
let strip_db_prefix repo =
  let prefix = "logseq_db_" in
  let n = String.length prefix in
  if String.length repo >= n && String.sub repo 0 n = prefix then
    String.sub repo n (String.length repo - n)
  else repo

(* CustomEvent dispatch on document — cross-area comms; native: call
   the registered listeners directly. *)
(* CustomEvent semantics: listeners read ev.detail.<key> (json_field
   "detail"), so the payload must be wrapped under "detail" the way
   `new CustomEvent(name, {detail})` does it on web. *)
let dispatch name detail =
  emit_event name (Js.Json.JObject [ ("detail", detail) ])


(* native elements are Json snapshots — attrs ride the "attrs" object the
   native host attaches, same decode as Dom_ext.el_attr *)
let get_attribute (el : Js.Json.t) (name : string) : string option =
  match el with
  | Js.Json.JObject kvs -> (
      match List.assoc_opt "attrs" kvs with
      | Some (Js.Json.JObject attrs) ->
          Option.bind (List.assoc_opt name attrs) Js.Json.decodeString
      | _ -> (
          match List.assoc_opt ("attr-" ^ name) kvs with
          | Some v -> Js.Json.decodeString v
          | None -> None))
  | _ -> None

(* recycle-view timestamp — host-side formatting not wired yet *)

(* window reload is a web concept — native restarts through the host *)

(* no browser origin on native — "open in another tab" isn't a native
   concept; share/other-tab URLs degrade to the graph fragment *)
