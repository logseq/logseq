open Plugin_protocol

type handle
(* [Waiting] and [Jobs] are immediates in the C poll result and must stay in
   this order. [Jobs] means the engine holds jobs a later turn can run, so the
   owner should pump again as soon as it yields instead of sleeping. *)
type event = Waiting | Jobs | Host_request of int * int * Json.t | Finished of Json.t | Failed of int
external native_create : int array -> handle = "logseq_quickjs_create"
external native_load : handle -> string -> int = "logseq_quickjs_load"
external native_start : handle -> int -> int = "logseq_quickjs_start"
external native_start_event : handle -> int -> Json.t -> int = "logseq_quickjs_start_event"
external native_project : handle -> int -> Json.t -> float -> Json.t option = "logseq_quickjs_project"
external native_has_callback : handle -> int -> bool = "logseq_quickjs_has_callback"
external native_release_callback : handle -> int -> unit = "logseq_quickjs_release_callback"
external native_callback_count : handle -> int = "logseq_quickjs_callback_count"
external native_max_callbacks : unit -> int = "logseq_quickjs_max_callbacks"
external native_max_calls : unit -> int = "logseq_quickjs_max_calls"
external native_max_wire_depth : unit -> int = "logseq_quickjs_max_wire_depth"
external native_add_method : handle -> string -> int array -> unit = "logseq_quickjs_add_method"
external native_poll : handle -> event = "logseq_quickjs_poll"
external native_complete : handle -> int -> bool -> Json.t -> unit = "logseq_quickjs_complete"
external native_cancel_waiter : handle -> int -> unit = "logseq_quickjs_cancel_waiter"
external native_stop : handle -> unit = "logseq_quickjs_stop"
external native_close : handle -> unit = "logseq_quickjs_close"

type call = {
  invocation : Plugin_broker.invocation;
  read_only : bool;
  service_result : Json.t option ref option;
  resolve : (program, error) result -> unit;
  mutable jobs : unit Ui_task.t list;
}
type t = {
  handle : handle;
  broker : Plugin_broker.t;
  session : Plugin_broker.session;
  owner : int;
  mutable closed : bool;
  mutable loaded : bool;
  mutable exports : (string * callback_id) list;
  mutable dispose : int option;
  mutable active : call option;
  (* Owner hook invoked when a host reply settles a pending request: the
     activation cannot advance on its own after that, so the owner must pump
     rather than wait for its backstop turn. *)
  mutable wake : unit -> unit;
}

let max_callback_slots = native_max_callbacks ()
let () =
  if max_callback_slots <> Plugin_protocol.max_callback_slots then
    invalid_arg "QuickJS MAX_CALLBACKS disagrees with Plugin_protocol.max_callback_slots";
  if native_max_calls () <> Plugin_protocol.max_activation_calls then
    invalid_arg "QuickJS MAX_CALLS disagrees with Plugin_protocol.max_activation_calls";
  let max_wire_depth = native_max_wire_depth () in
  if Plugin_protocol.max_depth > max_wire_depth
     || Plugin_protocol.ui_max_depth > max_wire_depth then
    invalid_arg "QuickJS MAX_WIRE_DEPTH is smaller than Plugin_protocol depth limits"

let next_owner = ref 0
let create broker session =
  if !next_owner = max_int then Error Resource_limit
  else
    try
    let handle = native_create
      [| 24 * 1024 * 1024; 512 * 1024; 256 * 1024;
         max_message_bytes; max_string_bytes; max_nodes; max_depth;
         ui_max_message_bytes; ui_max_string_bytes; ui_max_nodes; ui_max_depth;
         max_activation_calls |] in
    List.iter (fun method_ ->
      native_add_method handle
        method_.Plugin_protocol.host_method_name
        [| method_.Plugin_protocol.host_method_operation;
           method_.Plugin_protocol.host_method_arguments;
           method_.Plugin_protocol.host_method_callback_argument;
           (if method_.Plugin_protocol.host_method_entry_only then 1 else 0);
           (match method_.Plugin_protocol.host_method_budget with
            | Rpc_budget -> 0
            | Ui_tree_budget -> 1) |])
      Plugin_protocol.host_methods;
    incr next_owner;
    Ok { handle; broker; session; owner = !next_owner;
         closed = false; loaded = false; exports = []; dispose = None; active = None; wake = (fun () -> ()) }
    with Failure _ -> Error Resource_limit

let service_exports t = t.exports
let set_wake t wake = t.wake <- wake

(** Live host callbacks the plugin still holds. Slot bookkeeping is bounded, so
    callers can assert that a surface re-render handed its unused slots back. *)
let callback_count t = native_callback_count t.handle

let is_active t call =
  match t.active with Some active -> active == call | None -> false

let rec finish t call result =
  if is_active t call then begin
    t.active <- None;
    if not t.closed then native_stop t.handle;
    Plugin_broker.cancel t.broker call.invocation;
    List.iter Ui_task.cancel call.jobs;
    call.jobs <- [];
    (* Typed invocation failures are not runtime-fatal: a denied host call,
       stale editing snapshot, malformed program or ordinary JavaScript
       exception is confined to that invocation and the runtime can serve the
       next one. Cancellation and resource exhaustion are different — the
       bridge cannot prove that pending microtasks, retained host objects or
       an interrupted execution are quiescent, so those remain terminal. *)
    (match result with
     | Error (Cancelled | Resource_limit) -> close t
     | Ok _ | Error (Invalid_request | Unsupported | Permission_denied | Stale_context | Runtime_failure) -> ());
    call.resolve result
  end

and close t =
  if not t.closed then begin
    t.closed <- true;
    Option.iter (fun call -> finish t call (Error Cancelled)) t.active;
    Plugin_broker.close_session t.broker t.session;
    (* Shutdown hooks cannot issue host requests. Host cleanup remains
       authoritative even if a hook throws or exceeds its time budget. *)
    Option.iter (fun slot -> ignore (native_project t.handle slot Json.Null 0.005)) t.dispose;
    native_close t.handle
  end

(* The provider is parked at a host boundary. Retire only this epoch,
   rejecting its pending host promises before the next callback starts. *)
let retire_service t invocation =
  match t.active with
  | Some call when call.invocation == invocation && Option.is_some call.service_result ->
      finish t call (Error Stale_context)
  | _ -> ()

let load t ~source =
  if t.closed then Error Cancelled
  else if t.loaded then Error Invalid_request
  else if String.length source > 256 * 1024 then Error Resource_limit
  else if not (valid_utf8 source) then Error Invalid_request
  else
    match native_load t.handle source with
    | 0 -> t.loaded <- true; Ok (callback_id ~owner:t.owner)
    | code -> let error = error_of_code (code - 1) in close t; Error error

let project_with_budget t callback ~seconds input =
  if t.closed || not (owns_callback ~owner:t.owner callback) then None
  else if not (seconds > 0.) then None
  else native_project t.handle (callback_slot callback) input (min seconds 0.005)

let project t callback = project_with_budget t callback ~seconds:0.005

let invoke ?event_args ?service_result ~read_only t invocation callback =
  if t.closed then Ui_task.resolve (Error Cancelled)
  else if not t.loaded || not (owns_callback ~owner:t.owner callback) then
    Ui_task.resolve (Error Invalid_request)
  else match t.active with
  | Some _ -> Ui_task.resolve (Error Invalid_request)
  | None ->
      match Plugin_broker.check t.broker t.session invocation with
      | Error error -> Ui_task.resolve (Error error)
      | Ok () ->
          let current = ref None in
          Ui_task.create ~cancel:(fun () ->
            Option.iter (fun call -> finish t call (Error Cancelled)) !current)
            (fun ~resolve ~reject:_ ->
              let call = { invocation; read_only; service_result; resolve; jobs = [] } in
              current := Some call;
              t.active <- Some call;
              let started =
                match event_args with
                | None -> native_start t.handle (callback_slot callback)
                | Some args -> native_start_event t.handle (callback_slot callback) args
              in
              match started with
              | 0 -> ()
              | code ->
                  finish t call (Error (error_of_code (code - 1))))

let invoke_command t invocation callback = invoke ~read_only:false t invocation callback

let event_callback t slot =
  if t.closed then Error Cancelled
  (* An unknown slot, or one the plugin already handed back after replacing the
     control, is not callable: the host must never reach into a released hole. *)
  else if not (native_has_callback t.handle slot) then Error Invalid_request
  else command_callback_id ~owner:t.owner ~slot

let invoke_event ?service_result t invocation callback args =
  invoke ?service_result ~read_only:false ~event_args:args t invocation callback

let invoke_read_only t invocation callback =
  Ui_task.bind (invoke ~read_only:true t invocation callback)
    (fun result -> Ui_task.resolve (Result.map (fun _ -> ()) result))

(* Special host requests whose callback/resource handling lives in the runtime
   rather than the broker decoder. The numbers come from the shared host method
   table, never from literals here. *)
let register_editor_command_op = host_method_operation "registerEditorCommand"
let provide_op = host_method_operation "provideService"
let service_cancelled_op = host_method_operation "serviceCancelled"
let dispose_op = host_method_operation "onDispose"
let register_workspace_op = host_method_operation "registerWorkspaceProvider"
let register_chrome_op = host_method_operation "registerChrome"
let subscribe_event_op = host_method_operation "subscribeEvent"
let allocate_callback_op = host_method_operation "allocateCallback"
let release_callbacks_op = host_method_operation "releaseCallbacks"

let serve t call request operation payload =
  let valid_slot_number payload_slot =
    Float.is_finite payload_slot && Float.floor payload_slot = payload_slot
    && payload_slot >= 1. && payload_slot <= float_of_int max_callback_slots
  in
  let valid_slot payload_slot =
    valid_slot_number payload_slot && native_has_callback t.handle (int_of_float payload_slot)
  in
  (* Released callback slots are a host resource the plugin owns, not a broker
     request: no capability gate applies, and the runtime must keep its free
     list in step with the JavaScript side. One bounded request carries every
     slot a render dropped, so replacing N controls does not spend N host-call
     budget entries; releasing the same slot twice is a no-op. *)
  (* native_stop rejects this promise on retirement, unblocking the SDK
     even when the method itself awaits a promise that never settles. *)
  if operation = service_cancelled_op && Option.is_some call.service_result then begin
    native_cancel_waiter t.handle request;
    t.wake ()
  end
  else if operation = provide_op || operation = dispose_op then begin
    let result = match payload with
      | Json.Array [| Json.Number slot |] when operation = dispose_op &&
          valid_slot slot && t.dispose = None ->
          t.dispose <- Some (int_of_float slot);
          Ok ()
      | Json.Array [| Json.Array names; Json.Number slot |] when operation = provide_op &&
          valid_slot slot && Array.length names > 0 ->
          let slot = int_of_float slot in
          let rec collect exports = function
            | [] -> t.exports <- exports; Ok ()
            | Json.String name :: rest when valid_service_method name && not (List.mem_assoc name exports) ->
                Result.bind (command_callback_id ~owner:t.owner ~slot) (fun callback ->
                  collect ((name, callback) :: exports) rest)
            | _ -> Error Invalid_request in
          let result =
            if List.length t.exports + Array.length names > 32 then Error Resource_limit
            else collect t.exports (Array.to_list names) in
          if Result.is_error result then native_release_callback t.handle slot;
          result
      | _ -> Error Invalid_request in
    (match result with
     | Ok () -> native_complete t.handle request true Json.Null
     | Error error -> native_complete t.handle request false (Json.String (error_name error)));
    t.wake ()
  end else if operation = release_callbacks_op then begin
    let complete ok payload = native_complete t.handle request ok payload in
    (match payload with
     | Json.Array [|Json.Array slots|] when Array.length slots <= max_callback_slots ->
         let valid = Array.for_all (function
           | Json.Number slot ->
               valid_slot_number slot &&
               t.dispose <> Some (int_of_float slot) &&
               not (List.exists (fun (_, callback) ->
                 callback_slot callback = int_of_float slot) t.exports)
           | _ -> false) slots in
         if valid then begin
           Array.iter (function
             | Json.Number slot -> native_release_callback t.handle (int_of_float slot)
             | _ -> ()) slots;
           complete true Json.Null
         end else complete false (Json.String (error_name Invalid_request))
     | _ -> complete false (Json.String (error_name Invalid_request)));
    t.wake ()
  end else
  let decoded =
    if operation = register_editor_command_op then
      match payload with
      | Json.Array [|descriptor; Json.Number slot|] when valid_slot slot ->
          Result.bind (command_descriptor descriptor) (fun descriptor ->
            Result.map (fun callback -> Register_editor_command (descriptor, callback))
              (command_callback_id ~owner:t.owner ~slot:(int_of_float slot)))
      | _ -> Error Invalid_request
    else if operation = register_workspace_op then
      match payload with
      | Json.Array [|Json.String (("ui.layout" | "layout" | "sidebar" | "workspace.tab" | "flashcards.answer.footer") as name); Json.String key; Json.Number slot|]
        when valid_slot slot ->
          let kind = match name with
            | "ui.layout" -> `Column_layout
            | "layout" -> `Layout
            | "sidebar" -> `Sidebar
            | "workspace.tab" -> `Tab
            | _ -> `Answer_footer in
          Result.map (fun callback -> Register_workspace (kind, key, callback))
            (command_callback_id ~owner:t.owner ~slot:(int_of_float slot))
      | _ -> Error Invalid_request
    else if operation = register_chrome_op then
      match payload with
      | Json.Array [|descriptor; Json.Number slot|] when valid_slot slot ->
          Result.bind (chrome_descriptor descriptor) (fun descriptor ->
            Result.map (fun callback -> Register_chrome (descriptor, callback))
              (command_callback_id ~owner:t.owner ~slot:(int_of_float slot)))
      | _ -> Error Invalid_request
    else if operation = subscribe_event_op then
      match payload with
      | Json.Array [|Json.String name; Json.Number slot|] when valid_slot slot ->
          Result.bind (event_kind_of_string name) (fun kind ->
            Result.map (fun callback -> Subscribe_event (kind, callback))
              (command_callback_id ~owner:t.owner ~slot:(int_of_float slot)))
      | _ -> Error Invalid_request
    else if operation = allocate_callback_op then
      match payload with
      | Json.Array [|Json.Number slot|] when valid_slot slot -> (
          match command_callback_id ~owner:t.owner ~slot:(int_of_float slot) with
          | Ok callback -> Ok (Allocate_callback callback)
          | Error error -> Error error)
      | _ -> Error Invalid_request
    else match decode_request ~operation payload with
      | Ok (Register_surface descriptor) as result ->
          let bound = Option.fold ~none:true ~some:(native_has_callback t.handle) in
          if bound (surface_instance_slot descriptor) && bound (surface_pane_dispatcher descriptor)
          then result else Error Invalid_request
      | Ok (Show_context_menu menu) as result ->
          let bound = Option.fold ~none:true ~some:(native_has_callback t.handle) in
          if native_has_callback t.handle menu.menu_on_select && bound menu.menu_on_dismiss
          then result else Error Invalid_request
      | result -> result
  in
  let task = match decoded with
    | Ok decoded -> Plugin_broker.dispatch t.broker t.session call.invocation decoded
    | Error error -> Ui_task.resolve (Error error) in
  let job = Ui_task.bind task (fun result ->
    if is_active t call then begin
      match Plugin_broker.check t.broker t.session call.invocation with
      | Error error -> finish t call (Error error)
      | Ok () ->
          let success, value = match result with
            | Ok reply -> true, reply_value reply
            | Error error -> false, Json.String (error_name error) in
          native_complete t.handle request success value;
          t.wake ()
    end;
    Ui_task.resolve ()) in
  let job = Ui_task.catch job (fun error ->
    finish t call (Error (match error with Ui_task.Cancelled -> Cancelled | _ -> Runtime_failure));
    Ui_task.resolve ()) in
  call.jobs <- job :: call.jobs

let pump t =
  match t.active with
  | None -> false
  | Some call ->
        match Plugin_broker.check t.broker t.session call.invocation with
        | Error error -> finish t call (Error error); false
        | Ok () ->
            match native_poll t.handle with
            | Waiting -> false
            | Jobs -> true
            | Host_request (request, operation, payload) ->
                serve t call request operation payload; false
            | Finished value ->
                let result = match call.service_result, value with
                | Some output, Json.Object _ ->
                    Result.bind (validate_value value) (fun () ->
                      output := Some value;
                      program [])
                | Some _, _ -> Error Invalid_request
                | None, _ -> Result.bind (decode_program value) (fun program ->
                  if call.read_only && actions program <> [] then Error Permission_denied
                  else Plugin_broker.accept_program t.broker t.session call.invocation program) in
                finish t call result; false
            | Failed code -> finish t call (Error (error_of_code code)); false
