(* Unix-socket test transport. The host loop owns all requests and replies. *)

external control_gesture : int -> float -> float -> bool * bool
  = "logseq_native_test_control_gesture"

type drop_content = Image | Text_drop of string | Url_drop of string | External_text of string

external webview_drop : int -> float -> float -> drop_content -> bool
  = "logseq_native_test_webview_drop"

type selector = Id of int | Kind of string | Identifier of string
              | Label of string | Text of string | Parent_block_uuid of string
              | Cmdk_item_key of string

type command =
  | Tree of selector list * bool * int option * bool
  | State of bool * int option
  | Click of selector list * int * string list
  | Type of string
  | Preedit of string * int
  | Input_area
  | Webview_drop of int * int * drop_content
  | Keypress of string * string list
  | Navigate of string
  | Scroll of float * float * float * float * int
  | Drag of { x1 : float; y1 : float; x2 : float; y2 : float;
              steps : int; hold_ms : int; escape : bool }
  | Drop_files of string list
  | Rtc of bool
  | Export_pdf of string list * string option
  | Invoke of string * Wire.t list * float * bool * bool
  | Wait of int option * string option * float

exception Request_error of string * string

let fail code message = raise (Request_error (code, message))
let invalid message = fail "invalid_request" message

let fields = function `Assoc fields -> fields | _ -> invalid "Expected an object"

let string = function
  | `String s when String.is_valid_utf_8 s && not (String.contains s '\000') -> s
  | _ -> invalid "Expected a NUL-free UTF-8 string"

let nonnegative = function
  | `Int i when i >= 0 -> i
  | _ -> invalid "Expected a nonnegative integer"

(* Structured wire values for test-only worker invokes. Plain JSON values
   map to their obvious wire scalar/array; single-key objects select the
   lossless wire variant needed by outliner ops. *)
let rec wire_of_json = function
  | `Null -> Wire.Nil
  | `Bool b -> Wire.Bool b
  | `Int i -> Wire.Int i
  | `Float f -> Wire.Float f
  | `String s -> Wire.String s
  | `List xs -> Wire.Array (List.map wire_of_json xs)
  | `Assoc [ ("kw", `String s) ] -> Wire.Keyword s
  | `Assoc [ ("uuid", `String s) ] -> Wire.Uuid s
  | `Assoc [ ("symbol", `String s) ] -> Wire.Symbol s
  | `Assoc [ ("uri", `String s) ] -> Wire.Uri s
  | `Assoc [ ("int64", `String s) ] -> Wire.Int64 (Int64.of_string s)
  | `Assoc [ ("date-ms", value) ] ->
      Wire.Date_ms (match wire_of_json value with
        | Wire.Int i -> Int64.of_int i
        | Wire.Int64 i -> i
        | _ -> invalid "Expected an integer date-ms value")
  | `Assoc [ ("list", `List xs) ] -> Wire.List (List.map wire_of_json xs)
  | `Assoc [ ("set", `List xs) ] -> Wire.Set (List.map wire_of_json xs)
  | `Assoc [ ("map", `List pairs) ] ->
      Wire.Map
        (List.map
           (function
             | `List [ key; value ] -> (wire_of_json key, wire_of_json value)
             | _ -> invalid "Expected wire map entries as [key,value]")
           pairs)
  | `Assoc fields ->
      Wire.Map
        (List.map (fun (key, value) -> (Wire.String key, wire_of_json value)) fields)
  | `Intlit s | `Intlit64 s -> Wire.Int64 (Int64.of_string s)
  | `Tuple _ | `Variant _ -> invalid "Unsupported JSON wire value"

let rec json_of_wire = function
  | Wire.Nil -> `Null
  | Wire.Bool b -> `Bool b
  | Wire.String s -> `String s
  | Wire.Int i -> `Int i
  | Wire.Int64 i -> `Assoc [ "int64", `String (Int64.to_string i) ]
  | Wire.Float f -> `Float f
  | Wire.Binary payload -> `Assoc [ "binary-b64", `String (Platform_native.base64_encode payload) ]
  | Wire.Keyword s -> `Assoc [ "kw", `String s ]
  | Wire.Symbol s -> `Assoc [ "symbol", `String s ]
  | Wire.Big_decimal s -> `Assoc [ "big-decimal", `String s ]
  | Wire.Big_int s -> `Assoc [ "big-int", `String s ]
  | Wire.Date_ms i -> `Assoc [ "date-ms", `Assoc [ "int64", `String (Int64.to_string i) ] ]
  | Wire.Uuid s -> `Assoc [ "uuid", `String s ]
  | Wire.Uri s -> `Assoc [ "uri", `String s ]
  | Wire.Array xs -> `List (List.map json_of_wire xs)
  | Wire.List xs -> `Assoc [ "list", `List (List.map json_of_wire xs) ]
  | Wire.Set xs -> `Assoc [ "set", `List (List.map json_of_wire xs) ]
  | Wire.Map kvs ->
      `Assoc
        [ ( "map"
          , `List
              (List.map
                 (fun (key, value) -> `List [ json_of_wire key; json_of_wire value ])
                 kvs) )
        ]
  | Wire.Tagged (tag, value) ->
      `Assoc [ "tagged", `List [ `String tag; json_of_wire value ] ]

let selectors json =
  List.map (fun (name, value) -> match name with
    | "id" -> Id (nonnegative value)
    | "kind" -> Kind (string value)
    | "identifier" -> Identifier (string value)
    | "label" -> Label (string value)
    | "text" -> Text (string value)
    | "parentBlockUuid" -> Parent_block_uuid (string value)
    | "cmdkItemKey" -> Cmdk_item_key (string value)
    | _ -> invalid ("Unknown selector: " ^ name)) (fields json)

let parse line =
  let json = try Yojson.Safe.from_string line
    with Yojson.Json_error _ -> invalid "Malformed JSON" in
  let field name = List.assoc_opt name (fields json) in
  let required name = match field name with
    | Some value -> value
    | None -> invalid ("Missing field: " ^ name) in
  let modifiers () = match field "modifiers" with
    | None -> []
    | Some (`List values) -> List.map string values
    | Some _ -> invalid "Expected an array of modifiers" in
  if field "v" <> Some (`Int 1) then fail "unsupported_version" "Expected v = 1";
  match string (required "op") with
  | "tree" ->
      let target = Option.fold ~none:[] ~some:selectors (field "target") in
      let visible = match field "visible" with
        | None | Some (`Bool false) -> false
        | Some (`Bool true) -> true
        | Some _ -> invalid "Expected a boolean visible field" in
      let max_string_bytes = match field "maxStringBytes" with
        | None -> None
        | Some value -> Some (nonnegative value) in
      let include_data_attrs = match field "includeDataAttrs" with
        | None | Some (`Bool true) -> true
        | Some (`Bool false) -> false
        | Some _ -> invalid "Expected a boolean includeDataAttrs field" in
      Tree (target, visible, max_string_bytes, include_data_attrs)
  | "state" ->
      let include_blocks = match field "includeBlocks" with
        | None | Some (`Bool true) -> true
        | Some (`Bool false) -> false
        | Some _ -> invalid "Expected a boolean includeBlocks field" in
      let max_string_bytes = match field "maxStringBytes" with
        | None -> None
        | Some value -> Some (nonnegative value) in
      State (include_blocks, max_string_bytes)
  | "click" | "activate" ->
      let target = selectors (required "target") in
      if target = [] then invalid "A click requires a selector";
      let button = match field "button" with
        | None -> 1
        | Some (`Int i) when i >= 1 && i <= 3 -> i
        | Some _ -> invalid "Expected a mouse button number of 1 through 3" in
      Click (target, button, modifiers ())
  | "type" -> Type (string (required "text"))
  | "preedit" -> Preedit (string (required "text"), nonnegative (required "cursor"))
  | "inputArea" -> Input_area
  | "webviewDrop" ->
      let content = match field "text", field "url", field "externalText" with
        | Some text, None, None -> Text_drop (string text)
        | None, Some url, None -> Url_drop (string url)
        | None, None, Some text -> External_text (string text)
        | None, None, None -> Image
        | _ -> invalid "A drop requires a single payload" in
      Webview_drop (nonnegative (required "x"), nonnegative (required "y"), content)
  | "key" ->
      Keypress (string (required "key"), modifiers ())
  | "navigate" -> Navigate (string (required "path"))
  | "scroll" ->
      let num name = match required name with
        | `Int i -> float_of_int i | `Float f -> f
        | _ -> invalid ("Expected a numeric " ^ name) in
      let optional_num name = match field name with
        | None -> 0.
        | Some (`Int i) -> float_of_int i
        | Some (`Float f) -> f
        | Some _ -> invalid ("Expected a numeric " ^ name) in
      let count = match field "count" with
        | None -> 1 | Some (`Int i) when i >= 1 -> i
        | Some _ -> invalid "Expected a positive integer count" in
      Scroll (num "x", num "y", optional_num "dx", num "dy", count)
  | "drag" ->
      let num name = match required name with
        | `Int i -> float_of_int i | `Float f -> f
        | _ -> invalid ("Expected a numeric " ^ name) in
      let count name default = match field name with
        | None -> default | Some (`Int i) when i >= 1 -> i
        | Some _ -> invalid ("Expected a positive integer " ^ name) in
      let escape = match field "escape" with
        | None -> false | Some (`Bool value) -> value
        | Some _ -> invalid "Expected a boolean escape field" in
      Drag { x1 = num "x1"; y1 = num "y1"; x2 = num "x2"; y2 = num "y2";
             steps = count "steps" 24; hold_ms = count "holdMs" 400; escape }
  | "drop-files" ->
      (match required "paths" with
       | `List (_ :: _ as paths) -> Drop_files (List.map string paths)
       | _ -> invalid "Expected a nonempty array of paths")
  | "rtc" -> Rtc (match required "running" with `Bool b -> b | _ -> invalid "Expected a boolean running")
  | "export-pdf" ->
      let block_uuids = match field "blockUuids" with
        | None -> []
        | Some (`List values) -> List.map string values
        | Some _ -> invalid "Expected an array of blockUuids" in
      let page_uuid = match field "pageUuid" with
        | None -> None
        | Some value -> Some (string value) in
      Export_pdf (block_uuids, page_uuid)
  | "invoke" ->
      let args = match field "args" with
        | None -> []
        | Some (`List values) -> List.map wire_of_json values
        | Some _ -> invalid "Expected an array of invoke args" in
      let timeout_ms = match field "timeoutMs" with
        | None -> 10000
        | Some value -> nonnegative value in
      if timeout_ms < 1 || timeout_ms > 120000 then invalid "timeoutMs must be 1 through 120000";
      let optional_bool name default =
        match field name with
        | None -> default
        | Some (`Bool value) -> value
        | Some _ -> invalid ("Expected a boolean " ^ name ^ " field")
      in
      Invoke
        ( string (required "name"), args, float timeout_ms /. 1000.
        , optional_bool "includeWire" true
        , optional_bool "includeTransit" true )
  | "wait" ->
      let timeout = Option.fold ~none:5000 ~some:nonnegative (field "timeoutMs") in
      if timeout < 1 || timeout > 10000 then invalid "timeoutMs must be 1 through 10000";
      Wait (Option.map nonnegative (field "afterFrame"),
            Option.map string (field "cmdkQuery"), float timeout /. 1000.)
  | op -> invalid ("Unknown operation: " ^ op)

type stage =
  | Reading of Buffer.t
  | Queued of command * float * float
  | Running of command * float
  | Writing of string * int

type connection = { fd : Unix.file_descr; mutable stage : stage; mutable deadline : float }
type t =
  { dir : string
  ; listener : Unix.file_descr
  ; mutable clients : connection list
  ; input : bytes }

let start ~supported =
  match Sys.getenv_opt "LOGSEQ_NATIVE_TEST_DIR" with
  | None -> None
  | Some dir ->
      if not supported then failwith "Native test control is available on Linux and macOS";
      let check_private path =
        if Filename.is_relative path || Unix.realpath path <> path then
          failwith ("Expected a canonical absolute test directory: " ^ path);
        let stat = Unix.lstat path in
        if stat.st_kind <> Unix.S_DIR || stat.st_uid <> Unix.getuid ()
           || stat.st_perm land 0o777 <> 0o700 then
          failwith ("Expected an owned mode-0700 test directory: " ^ path) in
      check_private dir;
      if Sys.getenv_opt "HOME" <> Some dir then
        failwith ("HOME must point to " ^ dir ^ " in test mode");
      List.iter (fun (variable, leaf) ->
        let path = Filename.concat dir leaf in
        if Sys.getenv_opt variable <> Some path then
          failwith (variable ^ " must point to " ^ path ^ " in test mode");
        check_private path)
        ["LOGSEQ_ROOT_DIR", "root"; "LOGSEQ_GRAPHS_DIR", "graphs";
         "LOGSEQ_UI_STATE_DIR", "state"];
      (* Two renderers can share the isolated graph without sharing a listener. *)
      let socket_name =
        if Sys.getenv_opt "LOGSEQ_NATIVE_TEST_PEER" = Some "1" then "peer.sock"
        else "control.sock" in
      let path = Filename.concat dir socket_name in
      let listener = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
      (try Unix.bind listener (Unix.ADDR_UNIX path)
       with exn -> Unix.close listener; raise exn);
      let cleanup () = Unix.close listener; Unix.unlink path in
      (try
         Unix.chmod path 0o600;
         Unix.set_nonblock listener;
         Unix.listen listener 8
       with exn -> cleanup (); raise exn);
      (* Disconnected clients can race writes. This applies only to test runs. *)
      Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
      at_exit cleanup;
      (* Descendant windows keep the isolated profile and leave the
         control socket with the explicitly enabled host. *)
      Unix.unsetenv "LOGSEQ_NATIVE_TEST_DIR";
      Some { dir; listener; clients = []; input = Bytes.create 4096 }

let close server client =
  server.clients <- List.filter (fun candidate -> candidate != client) server.clients;
  Unix.close client.fd

let write_idle_timeout = 10.

let reply ?(size_hint = 4096) client now fields =
  let buffer = Buffer.create size_hint in
  Yojson.Safe.to_buffer buffer (`Assoc (("v", `Int 1) :: fields));
  Buffer.add_char buffer '\n';
  client.stage <- Writing (Buffer.contents buffer, 0);
  client.deadline <- now +. write_idle_timeout

let error client now code message =
  reply client now [
    "ok", `Bool false;
    "error", `Assoc ["code", `String code; "message", `String message]]

let would_block = function Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR -> true | _ -> false

(* The host has one pending invocation and one pointer. A click would
   release an active drag before its final step. *)
let commands_conflict active cmd =
  match active, cmd with
  | Invoke _, Invoke _ | Drag _, (Drag _ | Click _) | Rtc _, Rtc _ -> true
  | _ -> false

let exclusive_conflict server cmd =
  List.exists
    (fun client ->
       match client.stage with
       | Running (active, _) -> commands_conflict active cmd
       | _ -> false)
    server.clients

let max_clients = 8

let accept_clients server now =
  let rec loop () =
    if List.length server.clients >= max_clients then ()
    else
      try
        let fd, _ = Unix.accept ~cloexec:true server.listener in
        Unix.set_nonblock fd;
        server.clients <- server.clients @ [ { fd; stage = Reading (Buffer.create 256); deadline = now +. 2. } ];
        loop ()
      with Unix.Unix_error (code, _, _) when would_block code || code = Unix.ECONNABORTED -> ()
  in
  loop ()

let tick server ~now ~run ~expire =
  accept_clients server now;
  List.iter (fun client ->
    let rec advance () =
      match client.stage with
      | Reading buffer ->
          if now >= client.deadline then close server client
          else begin
            let count = Unix.read client.fd server.input 0 (Bytes.length server.input) in
            if count = 0 then close server client
            else begin
              let rec find_end i =
                if i = count || Bytes.get server.input i = '\n' then i else find_end (i + 1) in
              let line_end = find_end 0 in
              if Buffer.length buffer + line_end > 65_536 then
                invalid "Request exceeds 65536 bytes";
              Buffer.add_subbytes buffer server.input 0 line_end;
              if line_end < count then begin
                if line_end <> count - 1 then invalid "Send one request per connection";
                let cmd = parse (Buffer.contents buffer) in
                let timeout = match cmd with
                  | Wait (_, _, timeout) -> timeout
                  | Invoke (_, _, timeout, _, _) -> timeout
                  | Rtc _ -> write_idle_timeout
                  | Drag { steps; hold_ms; _ } ->
                      (* press hold + one move per frame at the fastest paint
                         cadence, plus slack for a busy host *)
                      float_of_int hold_ms /. 1000. +. (float_of_int steps /. 30.) +. 2.
                  | _ -> 0. in
                client.stage <-
                  (if exclusive_conflict server cmd then
                     Queued (cmd, timeout, now +. write_idle_timeout)
                   else Running (cmd, now +. timeout));
                advance ()
              end
            end
          end
      | Queued (cmd, timeout, queue_deadline) ->
          if now >= queue_deadline then begin
            error client now "timeout" "Timed out waiting for a conflicting control operation";
            advance ()
          end else if not (exclusive_conflict server cmd) then begin
            client.stage <- Running (cmd, now +. timeout);
            advance ()
          end
      | Running (cmd, deadline) ->
          (match run cmd with
           | Some result ->
             let size_hint = match cmd with
               | Tree _ -> 65536
               | State (include_blocks, _) -> if include_blocks then 65536 else 4096
               | _ -> 4096
             in
             reply ~size_hint client now ["ok", `Bool true; "result", result]; advance ()
           | None when now >= deadline ->
               let message = match cmd with
                 | Wait (_, Some _, _) -> "Command palette results did not settle for the requested query"
                 | Rtc true -> "RTC start did not complete"
                 | Rtc false -> "RTC stop did not complete"
                 | _ -> "Host did not become idle" in
               expire cmd;
               error client now "timeout" message; advance ()
           | None -> ())
      | Writing (data, offset) ->
          if now >= client.deadline then close server client
          else begin
            let sent = Unix.single_write_substring client.fd data offset (String.length data - offset) in
            (* Large invoke replies can exceed the socket buffer many times
               over. Refresh the idle deadline only after bytes make progress;
               an EAGAIN write must not keep a stuck reader alive forever. *)
            if sent > 0 then client.deadline <- now +. write_idle_timeout;
            if offset + sent = String.length data then begin
              (* A worker spawned during accept can inherit the socket before
                 close-on-exec is set. Signal EOF while it still holds its copy. *)
              (try Unix.shutdown client.fd Unix.SHUTDOWN_SEND with
               | Unix.Unix_error (Unix.ENOTCONN, _, _) -> ());
              close server client
            end
            else client.stage <- Writing (data, offset + sent)
          end in
    try
      (try advance () with Request_error (code, message) -> error client now code message)
    with
    | Unix.Unix_error (code, _, _) when would_block code -> ()
    | Unix.Unix_error ((Unix.EPIPE | Unix.ECONNRESET), _, _) -> close server client)
    server.clients

let json_option encode = function None -> `Null | Some value -> encode value
let json_int value = `Int value
let json_string value = `String value

(* The wrapper has the same key. Only the pressable row is a click target. *)
let cmdk_item_key store id =
  if Lui_query.data_attr store id "data-cmdk-item" = Some "true"
  then Lui_query.data_attr store id "data-item-key"
  else None

let string_prop_equals store id name value =
  Lui_store.string_prop store id name = Some value

let rec matches_loop store id = function
  | [] -> true
  | Id value :: rest -> id = value && matches_loop store id rest
  | Kind value :: rest -> Lui_store.kind store id = value && matches_loop store id rest
  | Identifier value :: rest ->
    string_prop_equals store id "accessibility-identifier" value && matches_loop store id rest
  | Label value :: rest ->
    string_prop_equals store id "accessibility-label" value && matches_loop store id rest
  | Text value :: rest ->
    string_prop_equals store id "text" value && matches_loop store id rest
  | Parent_block_uuid value :: rest ->
    Lui_query.data_attr store id "data-parentblockid" = Some value && matches_loop store id rest
  | Cmdk_item_key value :: rest ->
    cmdk_item_key store id = Some value && matches_loop store id rest

let matches store target id =
  target = [] || matches_loop store id target

let utf8_prefix max_bytes value =
  if String.length value <= max_bytes then value
  else begin
    let stop = ref max_bytes in
    while !stop > 0 && (Char.code value.[!stop] land 0xc0) = 0x80 do
      decr stop
    done;
    String.sub value 0 !stop
  end

let bounded_string_prop store id max_string_bytes name =
  json_option json_string
    (Option.map
       (fun value ->
          match max_string_bytes with
          | None -> value
          | Some limit -> utf8_prefix limit value)
       (Lui_store.string_prop store id name))

let tree store ~scale ~backing_scale ~visible_rect ~focused ~frame target visible max_string_bytes include_data_attrs =
  let nodes = ref [] in
  Lui_store.iter_preorder store (fun id ->
    if matches store target id then begin
      let rect = visible_rect id in
      if not visible || Option.is_some rect then begin
        let parent_block_uuid = Lui_query.data_attr store id "data-parentblockid" in
        let cmdk_key =
          if Lui_query.data_attr store id "data-cmdk-item" = Some "true"
          then Lui_query.data_attr store id "data-item-key"
          else None
        in
        nodes := `Assoc [
          "id", `Int id;
          "parent", json_option json_int (Lui_store.parent store id);
          "kind", `String (Lui_store.kind store id);
          "identifier", bounded_string_prop store id max_string_bytes "accessibility-identifier";
          "label", bounded_string_prop store id max_string_bytes "accessibility-label";
          "text", bounded_string_prop store id max_string_bytes "text";
          "transition", bounded_string_prop store id max_string_bytes "transition";
          "parentBlockUuid", json_option json_string parent_block_uuid;
          "cmdkItemKey", json_option json_string cmdk_key;
          "key", bounded_string_prop store id max_string_bytes "key";
          "dataAttrs", (if include_data_attrs then bounded_string_prop store id max_string_bytes "data-attrs" else `Null);
          "focused", `Bool (focused = id);
          "rect", json_option (fun (r : Lui_scene.rect) ->
            `Assoc ["x", `Float r.x; "y", `Float r.y; "width", `Float r.w; "height", `Float r.h])
            rect ] :: !nodes
      end
    end);
  `Assoc ["frame", `Int frame; "scale", `Float scale; "backingScale", `Float backing_scale;
          "nodes", `List (List.rev !nodes)]

let rec block (item : Model.block) : Yojson.Safe.t =
  `Assoc [
    "uuid", json_option json_string item.block_uuid;
    "title", `String item.block_title;
    "children", `List (List.map block item.block_children)]

let page ~include_blocks (page : Model.page) =
  `Assoc
    ([ "uuid", json_option json_string page.page_uuid
     ; "title", `String page.page_title ]
     @ if include_blocks then [ "blocks", `List (List.map block page.page_blocks) ] else [])

let state (model : Model.t) ~include_blocks ~max_string_bytes ~route ~frame ~selected_text
    ~settings_window =
  let bounded value =
    match max_string_bytes with
    | None -> value
    | Some limit -> utf8_prefix limit value
  in
  let editing = json_option (fun (e : Editor_state.editing) ->
    let text = bounded e.buffer in
    `Assoc [
      "uuid", `String e.uuid; "scope", `String e.scope;
      "text", `String text; "textBytes", `Int (String.length e.buffer);
      "textTruncated", `Bool (text <> e.buffer);
      "pendingAutosave", `Bool (Option.is_some (Outliner_ops.pending_autosave_revision e.uuid));
      "caret", `Int e.model.caret;
      "anchor", json_option json_int e.model.anchor]) (Editor_state.editing ()) in
  let phase = match model.phase with Booting -> "booting" | Ready -> "ready" | Failed _ -> "failed" in
  let journals_status = match model.Model.journals_status with
    | Model.Journal_pending -> "pending"
    | Model.Journal_loaded -> "loaded"
    | Model.Journal_failed -> "failed" in
  let rtc = json_option (fun (r : Model.rtc) -> `Assoc [
    "localTx", json_option json_int r.rtc_local_tx;
    "remoteTx", json_option json_int r.rtc_remote_tx;
    "pendingLocal", `Int r.rtc_pending_local;
    "pendingServer", `Int r.rtc_pending_server;
    "pendingAsset", `Int r.rtc_pending_asset]) model.rtc in
  `Assoc [
    "frame", `Int frame; "phase", `String phase;
    "repo", json_option json_string model.repo; "route", `String route;
    "routeAnchor", json_option json_string (Ui_services.nav_hash_query_param "anchor");
    "settingsWindow", settings_window;
    "rtc", rtc;
    "page", json_option (page ~include_blocks) model.route_page;
    "journals", `List (List.map (page ~include_blocks) model.journals);
    "journalsStatus", `String journals_status;
    "leftSidebarOpen", `Bool (Model.sidebar_visible model);
    "selectedText", json_option (fun value -> `String (bounded value)) selected_text;
    "selectedTextBytes", json_option (fun value -> `Int (String.length value)) selected_text;
    "selectedTextTruncated", json_option (fun value -> `Bool (bounded value <> value)) selected_text;
    "selected", `List (List.map json_string (Editor_state.String_set.elements (Editor_state.selected ())));
    "editing", editing]
