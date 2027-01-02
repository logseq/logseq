open Plugin_protocol

(* The approval lives outside both the package and plugin-writable settings.
   A manifest can request fewer targets than the user allowed, never more. *)
let matches template args =
  match template with
  | Json.Array parts ->
      Array.length parts = List.length args && List.for_all2 (fun part value ->
        match part with
        | Json.String "$id" ->
            value <> "" && value.[0] <> '-' && String.length value <= 256 &&
            String.for_all (function
              | 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' | '.' | ':' | '/' | '@' -> true
              | _ -> false) value
        | Json.String "$text" ->
            value <> "" && String.length value <= 8192 &&
            String.for_all (fun c -> Char.code c >= 32 && Char.code c <> 127) value
        | Json.String literal -> literal = value
        | _ -> false)
        (Array.to_list parts) args
  | _ -> false

let approved_policy owner grant =
  try
    let ( let* ) = Option.bind in
    let* text = Global_files.read (Global_files.dot_path "local-services.json") in
    let* policy = Json.get owner (Sdk_json.of_js (Js.Json.parseExn text)) in
    let* hash = grant.source_hash in
    if Json.get "sha256" policy = Some (Json.String hash) then Some policy else None
  with Sys_error _ | Invalid_argument _ | Failure _ | Yojson.Json_error _ -> None

let authorize ?(terminal = false) policy grant target =
  let ( let* ) = Option.bind in
  match target with
  | Socket url when valid_socket_url url && List.mem url grant.sockets ->
      let* entries = Json.get "sockets" policy in
      let* sockets = Json.as_array entries in
      if Array.mem (Json.String url) sockets then Some (Plugin_channel.Websocket url) else None
  | Command (name, args) when valid_command name && List.mem name grant.commands ->
      let* commands = Json.get "commands" policy in
      let* rule = Json.get name commands in
      let* path = Option.bind (Json.get "path" rule) Json.as_string in
      let* templates = Option.bind (Json.get (if terminal then "terminalArgs" else "args") rule) Json.as_array in
      let* stdout_tail = match Json.get "stdoutTailBytes" rule with
        | None -> Some None
        | Some (Json.Number n) when n >= 1. && n <= 24576. && Float.is_integer n -> Some (Some (int_of_float n))
        | _ -> None in
      if Filename.is_relative path || String.contains path '\000' ||
         List.exists (fun value -> String.contains value '\000') args ||
         not (Array.exists (fun template -> matches template args) templates)
      then None else Some (Plugin_channel.Process { path; args; stdout_tail })
  | _ -> None

let open_channel ?(once = false) owner grant target =
  let approved = Option.bind (approved_policy owner grant) (fun policy -> authorize policy grant target) in
  match approved with
  | None -> Error Permission_denied
  | Some target -> Plugin_channel.open_channel ~once owner target

(* A one-shot command resolves in its initiating invocation. Streaming calls
   instead deliver callbacks after that invocation has retired. *)
type capture = { owner : string; event : Json.t -> unit; cancel : unit -> unit }
let captures : (int, capture) Hashtbl.t = Hashtbl.create 8

let exec owner grant name args =
  match open_channel ~once:true owner grant (Command (name, args)) with
  | Error error -> Ui_task.resolve (Error error)
  | Ok (id, start) ->
      let timer = ref None in
      let release () =
        Hashtbl.remove captures id;
        Option.iter Host.clear_timeout !timer;
        timer := None;
        ignore (Plugin_channel.close owner id)
      in
      Ui_task.create ~cancel:release (fun ~resolve ~reject:_ ->
        let stdout = Buffer.create 256 and stderr = Buffer.create 128 in
        let finish result = release (); resolve result in
        let event payload =
          match Json.get "type" payload, Json.get "data" payload, Json.get "code" payload with
          | Some (Json.String "open"), _, _ -> ()
          | Some (Json.String (("stdout" | "stderr") as kind)), Some (Json.String data), _ ->
              let output = if kind = "stdout" then stdout else stderr in
              if Buffer.length output + String.length data > 24576 then finish (Error Resource_limit)
              else Buffer.add_string output data
          | Some (Json.String "exit"), _, Some (Json.Number code) ->
              finish (Ok (Json.Object ["code", Json.Number code;
                "stdout", Json.String (Buffer.contents stdout); "stderr", Json.String (Buffer.contents stderr)]))
          | _ -> finish (Error Runtime_failure)
        in
        Hashtbl.add captures id { owner; event; cancel = (fun () -> finish (Error Cancelled)) };
        timer := Some (Host.set_timeout (fun () -> finish (Error Runtime_failure)) 8000);
        start ())

let write owner id ~binary data =
  if Hashtbl.mem captures id then Error Invalid_request
  else if not binary then Plugin_channel.write owner id ~binary data
  else match Base64.decode data with
    | Ok decoded -> Plugin_channel.write owner id ~binary decoded
    | Error _ -> Error Invalid_request

(* Negative handles keep ticks separate from transport IDs. A single
   outstanding timer per subscription prevents catch-up bursts. *)
let timers = Hashtbl.create 8
let next_timer = ref 0

let interval emit owner ms =
  let count = Hashtbl.fold (fun _ (plugin, _) n -> if plugin = owner then n + 1 else n) timers 0 in
  if ms < 500 || ms > 60000 then Error Invalid_request
  else if count >= 4 || Hashtbl.length timers >= 32 then Error Resource_limit
  else begin
    decr next_timer;
    let id = !next_timer and handle = ref None in
    let rec schedule () =
      if Hashtbl.mem timers id then handle := Some (Host.set_timeout tick ms)
    and tick () =
      if Hashtbl.mem timers id then begin
        emit owner (Json.Object ["channelId", Json.Number (float_of_int id); "type", Json.String "tick"]) schedule
      end
    in
    Hashtbl.add timers id (owner, handle);
    Ok (id, schedule)
  end

let close owner id =
  match Hashtbl.find_opt timers id with
  | Some (plugin, handle) when plugin = owner ->
      Hashtbl.remove timers id;
      Option.iter Host.clear_timeout !handle;
      true
  | _ -> id > 0 && not (Hashtbl.mem captures id) && Plugin_channel.close owner id

let cancel_plugin owner =
  Hashtbl.to_seq_keys timers |> List.of_seq |> List.iter (fun id -> ignore (close owner id));
  Hashtbl.to_seq_values captures |> List.of_seq
  |> List.iter (fun request -> if request.owner = owner then request.cancel ());
  Plugin_channel.cancel_plugin owner

let terminal_provider = ref (fun _ (_ : string array) -> Error Unsupported)

let terminal_open owner grant name args =
  let approved = Option.bind (approved_policy owner grant) (fun policy ->
    authorize ~terminal:true policy grant (Command (name, args))) in
  match approved with
  | Some (Plugin_channel.Process { path; args; _ }) ->
      (* On Unix, forkpty can return a handle before the child calls exec. *)
      (try
         Unix.access path [Unix.X_OK];
         if (Unix.stat path).st_kind <> Unix.S_REG then Error Runtime_failure
         else !terminal_provider owner (Array.of_list (path :: args))
       with Unix.Unix_error _ -> Error Runtime_failure)
  | _ -> Error Permission_denied

let services = Hashtbl.create 4

let cancel_service_calls () =
  let pending = Hashtbl.fold (fun _ (_, pending) acc ->
    match !pending with Some cancel -> cancel :: acc | None -> acc) services [] in
  List.iter (fun cancel -> cancel ()) pending

let service_available name = not (Hashtbl.mem services name)

let export_allowed owner grant name =
  List.mem name grant.exports &&
  match Option.bind (approved_policy owner grant) (Json.get "exports") with
  | Some (Json.Array allowed) -> Array.mem (Json.String name) allowed
  | _ -> false

let register_service name handler =
  if not (valid_service_method name) || Hashtbl.mem services name then invalid_arg name;
  let pending = ref None in
  let dispatch ~timeout_ms authorized input =
    match !pending with
    | Some _ -> Ui_task.resolve (Error Resource_limit)
    | None ->
        let task = handler input in
        let timer = ref None in
        let live = ref true in
        let release () =
          if !live then begin
            live := false;
            Option.iter Host.clear_timeout !timer;
            pending := None;
            Ui_task.cancel task
          end in
        Ui_task.create ~cancel:release (fun ~resolve ~reject:_ ->
          let finish result =
            if !live then begin
              release ();
              resolve (if authorized () then result else Error Permission_denied)
            end in
          pending := Some (fun () -> finish (Error Cancelled));
          timer := Some (Host.set_timeout (fun () -> finish (Error Runtime_failure)) timeout_ms);
          let observer = Ui_task.bind task (fun result ->
            finish result;
            Ui_task.resolve ()) in
          ignore (Ui_task.catch observer (fun _ ->
            finish (Error Runtime_failure);
            Ui_task.resolve ()))) in
  let entry = dispatch, pending in
  Hashtbl.add services name entry;
  fun () ->
    if Option.exists ((==) entry) (Hashtbl.find_opt services name) then begin
      Hashtbl.remove services name;
      Option.iter (fun cancel -> cancel ()) !pending
    end

let service_call ~timeout_ms owner grant name input =
  let authorized () =
    match Option.bind (approved_policy owner grant) (Json.get "imports") with
    | Some (Json.Array allowed) -> Array.mem (Json.String name) allowed
    | _ -> false in
  if not (authorized ()) then Ui_task.resolve (Error Permission_denied)
  else if timeout_ms <= 0 then Ui_task.resolve (Error Runtime_failure)
  else match Hashtbl.find_opt services name with
    | Some (dispatch, _) -> dispatch ~timeout_ms authorized input
    | None -> Ui_task.resolve (Error Unsupported)

let install ~emit =
  Plugin_channel.emit_event := (fun owner payload consumed ->
    match Json.get "channelId" payload with
    | Some (Json.Number id) ->
        (match Hashtbl.find_opt captures (int_of_float id) with
         | Some request when request.owner = owner -> request.event payload; consumed ()
         | Some _ -> consumed ()
         | None -> emit owner payload consumed)
    | _ -> invalid_arg "Missing channel ID");
  Plugin_broker.channel_services_hook := Some {
    channel_open = (fun owner grant -> function
      | Interval ms ->
          if Option.is_some (approved_policy owner grant) then interval emit owner ms
          else Error Permission_denied
      | target -> open_channel owner grant target);
    terminal_open;
    service_call;
    channel_exec = exec;
    channel_write = write;
    channel_close = close;
  }
