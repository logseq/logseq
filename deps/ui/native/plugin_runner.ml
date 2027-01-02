open Plugin_protocol

type network_trace = {
  mutable trace_response : bool;
  mutable trace_status : int;
  mutable trace_chunks : int;
  mutable trace_bytes : int;
  mutable trace_done : bool;
  mutable trace_error : bool;
}

type queued_event = {
  slot : int;
  args : Json.t;
  writes : Plugin_broker.write_services option;
  services : Plugin_broker.services;
  reads : Plugin_broker.read_services;
  resolve : (program, error) result -> unit;
}

type t = {
  id : string;
  mutable last_error : Plugin_protocol.error option;
  runtime : Quickjs_runtime.t;
  broker : Plugin_broker.t;
  session : Plugin_broker.session;
  mutable remove_providers : (unit -> unit) list;
  mutable timer : int option;
  mutable busy : bool;
  mutable closed : bool;
  network_traces : (int, network_trace) Hashtbl.t;
  queued_events : queued_event ref Queue.t;
  mutable tail : queued_event ref option;
}

(* every live runner, keyed by plugin id — read-only and command plugins
   alike, so host event fan-out reaches subscriptions regardless of how
   the plugin was loaded *)
let instances : (string, t) Hashtbl.t = Hashtbl.create 8

let iter_instances f = Hashtbl.iter f instances

(* deliberate unloads forget the instance entirely; crash-close keeps it
   so the manager can surface the error *)
let forget_instance runner =
  match Hashtbl.find_opt instances runner.id with
  | Some live when live == runner -> Hashtbl.remove instances runner.id
  | _ -> ()

(* events arriving while the runtime is busy queue instead of dropping:
   a plugin writing its own settings must still receive its
   settings-changed edge once the in-flight invocation completes *)
let flush_queued_ref : (t -> unit) ref = ref (fun _ -> ())

(* host wiring point: the manager refreshes when a runtime closes so
   crash states appear without reopening the dialog *)
let close_hook_ref : (t -> unit) ref = ref (fun _ -> ())

let stop_timer runner =
  Option.iter Host.clear_timeout runner.timer;
  runner.timer <- None

(* a failing invocation closes the runtime — keep the error so the
   manager UI and logs can say why instead of the plugin vanishing *)
let crash runner error =
  if not runner.closed then begin
    runner.last_error <- Some error;
    Printf.eprintf "[plugin:%s] runtime closed: %s\n%!" runner.id (error_name error)
  end

let enqueue runner entry =
  Queue.add entry runner.queued_events;
  runner.tail <- Some entry

let dequeue runner =
  let entry = Queue.take runner.queued_events in
  if Queue.is_empty runner.queued_events then runner.tail <- None;
  entry

let cancel_queued runner =
  while not (Queue.is_empty runner.queued_events) do
    let event = !(dequeue runner) in
    event.resolve (Error Cancelled)
  done

let close runner =
  (Ui_services.get ()).assert_owner ();
  if not runner.closed then begin
    runner.closed <- true;
    cancel_queued runner;
    List.iter (fun remove -> remove ()) runner.remove_providers;
    runner.remove_providers <- [];
    !close_hook_ref runner;
    stop_timer runner;
    (* the instance stays in the registry after close: the manager shows
       crashed plugins with their error instead of them vanishing, and a
       reload replaces the entry anyway *)
    Quickjs_runtime.close runner.runtime
  end

let current runner = not runner.closed && Plugin_broker.session_current runner.broker runner.session
let invoking runner = current runner && runner.busy
let commands runner = Plugin_broker.commands runner.broker runner.session
let sync_panes runner = Plugin_broker.sync_panes runner.broker runner.session
let surfaces runner = Plugin_broker.surfaces runner.broker runner.session
let chrome runner = Plugin_broker.chrome runner.broker runner.session
let settings_snapshot runner = Plugin_broker.settings_snapshot runner.broker runner.session
let write_setting runner key value = Plugin_broker.write_setting_host runner.broker runner.session key value
let last_error runner = runner.last_error
let callback_count runner = Quickjs_runtime.callback_count runner.runtime

(* Failed activations are reported by the package. Only crashes after
   successful activation need a stopped runner for manager diagnostics. *)
let discard runner =
  close runner;
  forget_instance runner

let owned runner task =
  Ui_task.create ~cancel:(fun () -> discard runner; Ui_task.cancel task)
    (fun ~resolve ~reject ->
      ignore (Ui_task.catch
        (Ui_task.bind task (fun result -> resolve result; Ui_task.resolve ()))
        (fun error -> discard runner; reject error; Ui_task.resolve ())))

(* Plugin tracing runs on the UI thread and fires for every plugin event,
   including every network chunk, so it stays opt-in. *)
let debug_enabled () =
  match Sys.getenv_opt "LOGSEQ_PLUGIN_DEBUG" with
  | Some ("1" | "true" | "yes") -> true
  | _ -> false

(* Backstop turn for a runtime that is waiting on the host. A settled reply
   wakes the runner directly; this only covers a wake that never arrives, so it
   trades latency for idle cost and stays coarse. *)
let pump_backstop_ms = 25

(* A runnable follow-up or a settled host reply must return to the native
   mailbox instead of enqueueing inside the current drain: a zero-delay timer
   is consumed by the same [Host.drain], and the native pump cannot publish a
   frame until that drain empties. A positive delay goes through the timer
   thread and comes back as a fresh wakeup, so each slice yields a turn. *)
let pump_slice_ms = 1

let json_number_field name = function
  | Json.Object fields -> (
      match List.assoc_opt name fields with
      | Some (Json.Number value) -> value
      | _ -> nan)
  | _ -> nan

let json_string_field name = function
  | Json.Object fields -> (
      match List.assoc_opt name fields with
      | Some (Json.String value) -> value
      | _ -> "")
  | _ -> ""

let trace_network_event runner args =
  if debug_enabled () then
    match json_string_field "type" args, json_number_field "streamId" args with
    | "", _ -> ()
    | kind, stream_id when Float.is_finite stream_id ->
        let stream_id = int_of_float stream_id in
        let trace =
          match Hashtbl.find_opt runner.network_traces stream_id with
          | Some trace -> trace
          | None ->
              let trace = { trace_response = false; trace_status = 0; trace_chunks = 0;
                            trace_bytes = 0; trace_done = false; trace_error = false } in
              Hashtbl.replace runner.network_traces stream_id trace;
              trace
        in
        (match kind with
         | "response" ->
             trace.trace_response <- true;
             trace.trace_status <- int_of_float (json_number_field "status" args)
         | "chunk" ->
             trace.trace_chunks <- trace.trace_chunks + 1;
             trace.trace_bytes <- trace.trace_bytes + String.length (json_string_field "chunk" args)
         | "done" -> trace.trace_done <- true
         | "error" -> trace.trace_error <- true
         | _ -> ());
        Printf.eprintf
          "[plugin:%s] network stream %d event=%s status=%d response=%b chunks=%d bytes=%d done=%b error=%b\n%!"
          runner.id stream_id kind trace.trace_status trace.trace_response trace.trace_chunks
          trace.trace_bytes trace.trace_done trace.trace_error
    | _, _ -> ()

let perform ?event_args ?service_result runner ~read_only invocation callback =
  runner.busy <- true;
  let started_at = Unix.gettimeofday () in
  Option.iter (trace_network_event runner) event_args;
  if debug_enabled () then
    Printf.eprintf "[plugin:%s] invoke start (queued=%d)\n%!" runner.id
      (Queue.length runner.queued_events);
  let activation =
    if read_only then Ui_task.bind
      (Quickjs_runtime.invoke_read_only runner.runtime invocation callback)
      (fun result -> Ui_task.resolve (Result.bind result (fun () -> program [])))
    else match event_args with
    | Some args -> Quickjs_runtime.invoke_event ?service_result runner.runtime invocation callback args
    | None -> Quickjs_runtime.invoke_command runner.runtime invocation callback in
  let pending = ref true in
  Ui_task.create ~cancel:(fun () -> close runner)
    (fun ~resolve ~reject:_ ->
      let observer = Ui_task.bind activation (fun result ->
        pending := false;
        runner.busy <- false;
        if debug_enabled () then
          Printf.eprintf "[plugin:%s] invoke end (%s wall=%.3fs)\n%!" runner.id
            (match result with Ok _ -> "ok" | Error error -> error_name error)
            (Unix.gettimeofday () -. started_at);
        stop_timer runner;
        (* deferred: invoking the next queued event synchronously here
           would start a new pump cycle while the runtime is still
           unwinding this one *)
        ignore (Host.set_timeout (fun () -> !flush_queued_ref runner) 0);
        (* Terminal invocation classes are closed by Quickjs_runtime itself;
           keep the runner/manager lifecycle in step. Typed nonterminal
           errors only propagate to this invocation's caller. *)
        (match result with
         | Error ((Cancelled | Resource_limit) as error) -> crash runner error; close runner
         | Ok _ | Error (Invalid_request | Unsupported | Permission_denied | Stale_context | Runtime_failure) -> ());
        resolve result;
        Ui_task.resolve ()) in
      ignore (Ui_task.catch observer (fun error ->
        pending := false;
        runner.busy <- false;
        close runner;
        resolve (Error (match error with Ui_task.Cancelled -> Cancelled | _ -> Runtime_failure));
        Ui_task.resolve ()));
      let rec pump () =
        runner.timer <- None;
        if not runner.closed && !pending then begin
          let again = Quickjs_runtime.pump runner.runtime in
          (* A wake scheduled during this turn already owns the next one. *)
          if not runner.closed && !pending && runner.timer = None then
            runner.timer <-
              Some (Host.set_timeout pump (if again then pump_slice_ms else pump_backstop_ms))
        end in
      (* The runtime only advances while the host drives it, and a settled host
         reply is the one event it cannot observe itself. Pump on the reply
         instead of waking every millisecond: an invocation parked on slow
         worker work or a long network stream would otherwise spin the UI thread
         at 1kHz for its whole lifetime. *)
      Quickjs_runtime.set_wake runner.runtime (fun () ->
        if not runner.closed && !pending then begin
          stop_timer runner;
          runner.timer <- Some (Host.set_timeout pump pump_slice_ms)
        end);
      pump ())

let install_services runner id grants =
  let exports = Quickjs_runtime.service_exports runner.runtime in
  let grant = List.find_map (function Local_services value -> Some value | _ -> None) grants in
  let allowed name =
    String.starts_with ~prefix:(runner.id ^ "/") name &&
    not (List.mem runner.id ["chats"; "layout"; "sidebar"; "flashcards"; "browser"; "terminal"]) &&
    Option.exists (fun grant -> Plugin_local.export_allowed runner.id grant name) grant in
  let handle name callback input =
    if not (current runner) then Ui_task.resolve (Error Cancelled)
    else if not (allowed name) then Ui_task.resolve (Error Permission_denied)
    else if runner.busy || not (Queue.is_empty runner.queued_events) then
      Ui_task.resolve (Error Resource_limit)
    else
      let services, reads, writes = Plugin_read_services.capture_editor ~id in
      let invocation = Plugin_broker.begin_invocation ~reads ~writes runner.broker runner.session services in
      let output = ref None in
      let args = Json.Array [|Json.String name; input|] in
      let task = perform ~event_args:args ~service_result:output runner ~read_only:false invocation callback in
      Ui_task.create ~cancel:(fun () -> Quickjs_runtime.retire_service runner.runtime invocation) (fun ~resolve ~reject:_ ->
        ignore (Ui_task.bind task (fun result ->
          resolve (Result.bind result (fun _ ->
            if not (current runner) then Error Cancelled
            else if not (allowed name) then Error Permission_denied
            else Option.to_result ~none:Runtime_failure !output));
          Ui_task.resolve ()))) in
  if not (List.for_all (fun (name, _) -> allowed name) exports) then Error Permission_denied
  else if not (List.for_all (fun (name, _) -> Plugin_local.service_available name) exports) then
    Error Invalid_request
  else Ok (List.map (fun (name, callback) ->
    Plugin_local.register_service name (handle name callback)) exports)

let start ~commands ~renderers ~id ~grants ~source =
  (Ui_services.get ()).assert_owner ();
  let broker = Plugin_broker.create () in
  let session = Plugin_broker.open_session ~renderers broker id grants in
  match Quickjs_runtime.create broker session with
  | Error error -> Plugin_broker.close_session broker session; Ui_task.resolve (Error error)
  | Ok runtime ->
      let id_string = Plugin_protocol.plugin_id_value id in
      let runner =
        { id = id_string; last_error = None; runtime; broker; session; remove_providers = []; timer = None; busy = false; closed = false;
          network_traces = Hashtbl.create 8; queued_events = Queue.create (); tail = None }
      in
      (match Hashtbl.find_opt instances id_string with
       | Some stale when not (current stale) -> Hashtbl.remove instances id_string
       | _ -> ());
      Hashtbl.replace instances id_string runner;
      match Quickjs_runtime.load runtime ~source with
      | Error error -> discard runner; Ui_task.resolve (Error error)
      | Ok callback ->
          let services, reads, writes = Plugin_read_services.capture_editor ~id in
          let invocation = Plugin_broker.begin_invocation ~reads ~writes broker session services in
          owned runner (Ui_task.bind (perform runner ~read_only:true invocation callback) (fun result ->
            let result = Result.bind result (fun _ ->
              if commands then Plugin_broker.activate_commands broker session else Ok ()) in
            let result = Result.bind result (fun () -> install_services runner id grants) in
            (match result with
             | Error error -> crash runner error; discard runner
             | Ok services ->
                 let providers = Plugin_broker.providers broker session
                   |> List.map (fun (kind, (key, callback)) ->
                     match kind with
                     | `Column_layout -> Plugin_layout.install callback
                         ~project:(Quickjs_runtime.project_with_budget runtime callback)
                     | (`Sidebar | `Layout | `Tab | `Answer_footer) as slot ->
                         Workspace_providers.install slot (id_string ^ "/" ^ key)
                           (Quickjs_runtime.project runtime callback)) in
                 runner.remove_providers <- List.fold_left (fun removers (descriptor, _) ->
                   if surface_kind descriptor <> Sidebar_surface then removers
                   else
                     let key = id_string ^ "/" ^ surface_key descriptor in
                     Workspace_providers.Sidebar.install key `Surface :: removers)
                   (services @ providers) (surfaces runner));
            Ui_task.resolve (Result.map (fun _ -> runner) result)))

let start_read ~id ~grants ~source =
  if List.mem Editor_command grants || List.mem Graph_write grants then Ui_task.resolve (Error Permission_denied)
  else start ~commands:false ~renderers:[] ~id ~grants ~source

let start_commands ~renderers ~id ~grants ~source =
  if not (List.mem Editor_command grants) then Ui_task.resolve (Error Permission_denied)
  else start ~commands:true ~renderers ~id ~grants ~source

let invoke ?writes runner ~key services reads =
  (Ui_services.get ()).assert_owner ();
  if not (current runner) then Ui_task.resolve (Error Cancelled)
  else if runner.busy then Ui_task.resolve (Error Invalid_request)
  else match Plugin_broker.command_callback runner.broker runner.session ~key with
    | Error error -> Ui_task.resolve (Error error)
    | Ok callback ->
        let invocation = Plugin_broker.begin_invocation ~reads ?writes runner.broker runner.session services in
        perform runner ~read_only:false invocation callback

let invoke_chrome ?writes ?event_args runner ~key services reads =
  (Ui_services.get ()).assert_owner ();
  if not (current runner) then Ui_task.resolve (Error Cancelled)
  else if runner.busy then Ui_task.resolve (Error Invalid_request)
  else match Plugin_broker.chrome_callback runner.broker runner.session ~key with
    | Error error -> Ui_task.resolve (Error error)
    | Ok callback ->
        let invocation = Plugin_broker.begin_invocation ~reads ?writes runner.broker runner.session services in
        perform ?event_args runner ~read_only:false invocation callback

let invoke_event_now ?writes runner ~slot ~args services reads =
  match Quickjs_runtime.event_callback runner.runtime slot with
  | Error error -> Ui_task.resolve (Error error)
  | Ok callback ->
      let invocation = Plugin_broker.begin_invocation ~reads ?writes runner.broker runner.session services in
      perform ~event_args:args runner ~read_only:false invocation callback

(* A V2 factory shares its callback slot across openings and fields.
   Only consecutive edits to the very same field supersede each other. *)
let text_state_target = function
  | Json.Object [ "value", Json.String _ ] -> Some `Direct
  | Json.Object [ "key", Json.String key; "action", Json.Number action;
                  "args", Json.Object [ "value", Json.String _ ] ] ->
      Some (`Pane (key, action))
  | _ -> None

(* Network chunks are a byte-stream segmentation, not discrete semantic
   events. When transport outruns the serialized runtime, adjacent queued
   chunks for the same stream callback can be concatenated without changing
   ordering or content; this keeps large progressive responses from turning
   into one plugin invocation per socket read. *)
let network_chunk_parts args =
  match Json.get "type" args, Json.get "streamId" args, Json.get "chunk" args with
  | Some (Json.String "chunk"), Some (Json.Number stream_id), Some (Json.String chunk) ->
      Some (stream_id, chunk)
  | _ -> None

let network_stream_id args =
  match Json.get "streamId" args with
  | Some (Json.Number stream_id) when Float.is_finite stream_id -> Some (int_of_float stream_id)
  | _ -> None

(* Cancellation is terminal for the stream's undelivered notifications as
   well as its transport. Network events are coarse host callbacks by the
   time they reach this queue; leaving already-queued chunks behind would
   still make a cancelled large response occupy the serialized runtime for
   dozens of empty invocations. Resolve their waiters as successful no-ops:
   the events themselves were never delivered. *)
let drop_network_stream runner stream_id =
  let depth = Queue.length runner.queued_events in
  for _ = 1 to depth do
    let entry = dequeue runner in
    if network_stream_id !entry.args = Some stream_id then !entry.resolve (program [])
    else enqueue runner entry
  done;
  let dropped = depth - Queue.length runner.queued_events in
  if dropped > 0 && debug_enabled () then
    Printf.eprintf "[plugin:%s] network stream %d purged %d queued events\n%!"
      runner.id stream_id dropped

let network_chunk_with args chunk =
  match args with
  | Json.Object fields ->
      Json.Object
        (List.map
           (fun (key, value) ->
             if key = "chunk" then key, Json.String chunk else key, value)
           fields)
  | _ -> args

(* Only merge adjacent events. A submit between two edits must see the
   first draft, and stream chunks must keep their transport order. *)
let merge_tail prior event =
  if prior.slot <> event.slot then None
  else match text_state_target event.args with
  | Some target when text_state_target prior.args = Some target -> Some event
  | _ ->
      match network_chunk_parts prior.args, network_chunk_parts event.args with
      | Some (id, a), Some (next_id, b)
        when id = next_id && String.length a + String.length b <= max_network_stream_chunk_bytes ->
          Some { prior with args = network_chunk_with prior.args (a ^ b); resolve = event.resolve }
      | _ -> None

let invoke_event ?writes runner ~slot ~args services reads =
  (Ui_services.get ()).assert_owner ();
  if not (current runner) then Ui_task.resolve (Error Cancelled)
  else if not runner.busy && Queue.is_empty runner.queued_events then
    invoke_event_now ?writes runner ~slot ~args services reads
  else
    Ui_task.create (fun ~resolve ~reject:_ ->
      let event = { slot; args; writes; services; reads; resolve } in
      match runner.tail with
      | None -> enqueue runner (ref event)
      | Some tail ->
          let prior = !tail in
          match merge_tail prior event with
          | Some merged -> tail := merged; prior.resolve (program [])
          | None -> enqueue runner (ref event))

let has_subscription runner kind =
  List.exists (fun (subscribed, _) -> subscribed = kind)
    (Plugin_broker.events runner.broker runner.session)

let fire_event ?consumed ?writes runner kind ~args services reads =
  (* Hold producer credit until all subscribed callbacks have completed,
     including invocations waiting behind other host work. *)
  let pending = ref [] in
  (* Transaction and settings events preserve FIFO order. Advisory edges
     use the newest read context and retain any pending projection reset. *)
  List.iter (fun (subscribed, callback) ->
    if subscribed = kind then begin
      let slot = Plugin_protocol.callback_slot callback in
      let refresh = kind = Event_graph_changed || kind = Event_workspace_changed
                    || kind = Event_query_changed in
      let replaced = ref false in
      if refresh then
        Queue.iter (fun entry ->
          let prior = !entry in
          if prior.slot = slot then begin
            replaced := true;
            let args = if kind = Event_query_changed && Json.get "reset" prior.args = Some (Json.Bool true)
              then prior.args else args in
            entry := { prior with args; writes; services; reads }
          end) runner.queued_events;
      if not !replaced then begin
        let task = invoke_event ?writes runner ~slot ~args services reads in
        if Option.is_some consumed then pending := task :: !pending
      end
    end)
    (Plugin_broker.events runner.broker runner.session);
  Option.iter (fun ack ->
    let finish _ = ack (); Ui_task.resolve () in
    ignore (Ui_task.catch (Ui_task.bind (Ui_task.all (Array.of_list !pending)) finish) finish))
    consumed

(* one at a time: each invocation re-arms busy, and its completion
   flushes the next *)
let () =
  flush_queued_ref := fun runner ->
    (* several flush timers can be pending at once (completion plus the
       pre-perform error reflush); without the busy guard a second flush
       would overlap the invocation the first one started and QuickJS
       rejects the reentry, killing the plugin. A skipped flush is never
       stranded: the in-flight invocation's completion schedules the
       next one *)
    if not (current runner) then cancel_queued runner
    else if not runner.busy && not (Queue.is_empty runner.queued_events) then
      let {slot; args; writes; services; reads; resolve} = !(dequeue runner) in
      (* direct path: the queue check in invoke_event would append
         the entry straight back whenever anything else is queued,
         rotating the queue forever without executing anything *)
      ignore (Ui_task.bind (invoke_event_now ?writes runner ~slot ~args services reads)
        (fun result ->
          resolve result;
          (* an invocation rejected before performing (stale slot)
             never re-arms busy and never triggers the completion
             flush — keep the queue draining here *)
          if not runner.busy then
            ignore (Host.set_timeout (fun () -> !flush_queued_ref runner) 0);
          Ui_task.resolve ()))

