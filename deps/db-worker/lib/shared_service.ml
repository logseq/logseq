(* frontend.worker.shared-service — master-client election over
   navigator.locks + BroadcastChannel. Idea and code ported from
   Matt-TOTW/sharedService (see cljs source for links).

   On node/native the service short-circuits to master; the lock and
   BroadcastChannel paths are browser-worker only. *)

module E = Db_worker_effect

(* The cljs target is a JS object of fns; only "remoteInvoke" is ever
   invoked through the proxy/handler. In OCaml it is a dispatcher fn:
   method-name -> args -> result effect. *)
type target = string -> Wire.t list -> Wire.t E.t

type in_flight =
  { method_name : string
  ; args : Wire.t list
  ; resolve_fn : Wire.t -> unit
  ; reject_fn : Wire.t -> unit
  }

type service =
  { proxy : Wire.t list -> Wire.t E.t
  ; status_ready : unit E.t
  ; client_id : string
  }

(* ---- the cljs *-atom state ---- *)

let master_client = ref false

let is_master_client () = !master_client

module String_set = Set.Make (String)

(* A queued Web Lock survives graph switches. Reuse it on a return visit,
   but only wake the current service when the lock is granted. *)
let pending_master_watches = ref String_set.empty
let active_election : (string * (unit -> unit)) option ref = ref None
let common_channel : Broadcast_channel.t option ref = ref None
let client_channel : Broadcast_channel.t option ref = ref None
let master_slave_channels : (string * Broadcast_channel.t) list ref = ref []
let common_channel_listener : Broadcast_channel.listener option ref =
  ref None
let client_channel_listener : Broadcast_channel.listener option ref =
  ref None
let current_request_id = ref 0
(* cljs sorted-map by request-id; ids increase monotonically so a list
   append keeps the same order. *)
let requests_in_flight : (int * in_flight) list ref = ref []
let client_id : string option ref = ref None
let master_client_lock : unit E.resolver option ref = ref None

let node_runtime () = Runtime_env.kind () <> Runtime_env.Browser_worker

let next_request_id () =
  incr current_request_id;
  !current_request_id

let release_master_client_lock () =
  match !master_client_lock with
  | Some r ->
      E.wakeup r ();
      master_client_lock := None
  | None -> ()

let common_channel_name service_name =
  "shared-service-common-channel-" ^ service_name

let get_broadcast_channel_name client_id service_name =
  client_id ^ "-" ^ service_name

let random_id () = Uuid_gen.uuid ()

(* cljs do-not-wait — fire and forget. *)
let do_not_wait (t : unit E.t) : unit = ignore t

(* cljs wire helpers: bean/->clj objects arrive as Wire.Map with
   String keys. *)
let wire_string (k : string) (data : Wire.t) : string option =
  match Wire.get k data with
  | Some (Wire.String s) -> Some s
  | _ -> None

let error_to_wire (e : exn) : Wire.t =
  match e with
  | Dispatcher.Exn_info (message, kvs) ->
      (* cljs bean/->clj on an ExceptionInfo keeps message + data *)
      Wire.Map
        [ Wire.String "message", Wire.String message
        ; Wire.String "data", Wire.Map kvs ]
  | Outliner_validate.Notification w ->
      Wire.Map
        [ Wire.String "message", Wire.String (Printexc.to_string e)
        ; Wire.String "data", w ]
  | _ ->
      Wire.Map
        [ Wire.String "message", Wire.String (Printexc.to_string e) ]

(* ---- client-id ---- *)

let get_client_id () : string E.t =
  let id = random_id () in
  E.bind
    (Navigator_locks.request ~name:id ~mode:"exclusive" (fun _lock ->
         E.map
           (fun (qr : Navigator_locks.query_result) ->
              match
                List.find_opt
                  (fun (li : Navigator_locks.lock_info) -> li.name = id)
                  qr.held
              with
              | Some li -> li.client_id
              | None -> assert false)
           (Navigator_locks.query ())))
    (fun cid ->
       assert (cid <> "");
       do_not_wait
         (Navigator_locks.request ~name:cid ~mode:"exclusive" (fun _ ->
              (* never release it *)
              fst (E.wait ())));
       Worker_log.debug "shared-service/client-id" [ "client-id", cid ];
       E.pure cid)

let ensure_client_id () : string E.t =
  match !client_id with
  | Some id -> E.pure id
  | None -> E.map (fun id -> client_id := Some id; id) (get_client_id ())

(* ---- channels ---- *)

let ensure_common_channel (service_name : string) : Broadcast_channel.t =
  match !common_channel with
  | Some ch -> ch
  | None ->
      let ch = Broadcast_channel.create (common_channel_name service_name) in
      common_channel := Some ch;
      ch

let is_current_common_channel (channel : Broadcast_channel.t) : bool =
  match !common_channel with
  | Some current -> current == channel
  | None -> false

let ensure_client_channel (slave_client_id : string) (service_name : string)
    : Broadcast_channel.t =
  match !client_channel with
  | Some ch -> ch
  | None ->
      let ch =
        Broadcast_channel.create
          (get_broadcast_channel_name slave_client_id service_name)
      in
      client_channel := Some ch;
      ch

let listen_common_channel (ch : Broadcast_channel.t)
    (listener_fn : Wire.t -> unit) : unit =
  (match !common_channel_listener with
   | Some old -> Broadcast_channel.remove_message_listener ch old
   | None -> ());
  common_channel_listener :=
    Some (Broadcast_channel.add_message_listener ch listener_fn)

let listen_client_channel (ch : Broadcast_channel.t)
    (listener_fn : Wire.t -> unit) : unit =
  (match !client_channel_listener with
   | Some old -> Broadcast_channel.remove_message_listener ch old
   | None -> ());
  client_channel_listener :=
    Some (Broadcast_channel.add_message_listener ch listener_fn)

(* cljs <apply-target-f! — gobj/get + apply; our target fn raises on
   unknown methods instead of asserting Some. *)
let apply_target_f (target : target) (method_name : string)
    (args : Wire.t list) : Wire.t E.t =
  (* bind invokes the thunk synchronously and converts eager throws to errors. *)
  E.bind (E.pure ()) (fun () -> target method_name args)

let settle_status_ready (status_ready : unit E.resolver) initialize : unit E.t =
  let task = E.bind (E.pure ()) initialize in
  E.on_any task (E.wakeup status_ready) (E.reject status_ready);
  task

(* ---- election ---- *)

let watch_master_lock service_name =
  if not (String_set.mem service_name !pending_master_watches) then begin
    pending_master_watches := String_set.add service_name !pending_master_watches;
    let remove () =
      pending_master_watches := String_set.remove service_name !pending_master_watches
    in
    E.async (fun () ->
        E.catch
          (Navigator_locks.request ~name:service_name ~mode:"exclusive" (fun _ ->
               remove ();
               (match !active_election with
                | Some (name, recheck) when name = service_name -> recheck ()
                | _ -> ());
               E.pure ()))
          (fun exn -> remove (); E.error exn))
  end

let check_master_or_slave_client ~service_name ~common ~on_become_master
    ~on_master_failed ~on_become_slave () =
  E.async (fun () ->
      Navigator_locks.request ~name:service_name ~mode:"exclusive"
        ~if_available:true (fun lock ->
          if not (is_current_common_channel common) || Option.is_some !master_client_lock
          then E.pure ()
          else
            match lock with
            | Some _ ->
                master_client := true;
                let held, resolver = E.wait () in
                master_client_lock := Some resolver;
                E.bind
                  (E.catch (on_become_master ()) (fun exn ->
                       E.bind (on_master_failed exn) (fun () -> E.error exn)))
                  (fun () -> held)
            | None ->
                master_client := false;
                (* A winner can exit before announcing itself. Every lost
                   election needs a watch, even for an existing slave. *)
                watch_master_lock service_name;
                if Option.is_some !client_channel then E.pure ()
                else on_become_slave ()))

let close_master_slave_channels () =
  List.iter
    (fun (_, ch) -> Broadcast_channel.close ch)
    !master_slave_channels;
  master_slave_channels := []

let clear_old_service () =
  release_master_client_lock ();
  master_client := false;
  close_master_slave_channels ();
  List.iter
    (fun ch -> Broadcast_channel.close ch)
    (List.filter_map Fun.id [ !common_channel; !client_channel ]);
  common_channel := None;
  client_channel := None;
  common_channel_listener := None;
  client_channel_listener := None;
  requests_in_flight := [];
  Broadcast.set_extra_poster None;
  active_election := None

(* ---- request/response ---- *)

let on_response_handler (data : Wire.t) : unit =
  match wire_string "type" data with
  | Some "response" ->
      (match Option.bind (Wire.get "id" data) Wire.as_int with
       | Some id ->
           (match List.assoc_opt id !requests_in_flight with
            | Some entry ->
                requests_in_flight :=
                  List.remove_assoc id !requests_in_flight;
                (match Wire.get "error" data with
                 | Some err when err <> Wire.Nil ->
                     Worker_log.error "shared-service/error-process-request"
                       [ "error", Ds_wire.edn_of_transit err ];
                     entry.reject_fn err
                 | _ ->
                     entry.resolve_fn
                       (Option.value ~default:Wire.Nil
                          (Wire.get "result" data)))
            | None -> ())
       | _ -> ())
  | _ -> ()

let create_on_request_handler (client_channel : Broadcast_channel.t)
    (target : target) : Wire.t -> unit =
  fun data ->
    match wire_string "type" data, Option.bind (Wire.get "id" data) Wire.as_int with
    | Some "request", Some id ->
        let method_name =
          match Wire.get "method" data with
          | Some (Wire.String m) -> m
          | _ -> ""
        in
        let args =
          match Wire.get "args" data with
          | Some (Wire.Array a) -> a
          | _ -> []
        in
        E.async (fun () ->
            E.bind
              (E.catch
                 (E.map (fun res -> res, Wire.Nil)
                    (apply_target_f target method_name args))
                 (fun e -> E.pure (Wire.Nil, error_to_wire e)))
              (fun (result, error) ->
                 Broadcast_channel.post_message client_channel
                   (Wire.Map
                      [ Wire.String "id", Wire.Int id
                      ; Wire.String "type", Wire.String "response"
                      ; Wire.String "result", result
                      ; Wire.String "error", error
                      ; ( Wire.String "method-key"
                        , match args with a :: _ -> a | [] -> Wire.Nil ) ]);
                 E.pure ()))
    | _ -> ()

let re_requests_in_flight_on_slave (client_channel : Broadcast_channel.t)
    : unit =
  if !requests_in_flight <> [] then begin
    Worker_log.debug "shared-service/re-requests-in-flight"
      [ "count", string_of_int (List.length !requests_in_flight) ];
    List.iter
      (fun (id, e) ->
         Broadcast_channel.post_message client_channel
           (Wire.Map
              [ Wire.String "id", Wire.Int id
              ; Wire.String "type", Wire.String "request"
              ; Wire.String "method", Wire.String e.method_name
              ; Wire.String "args", Wire.Array e.args ]))
      !requests_in_flight
  end

let re_requests_in_flight_on_master (target : target) : unit =
  if !requests_in_flight <> [] then begin
    Worker_log.debug "shared-service/re-requests-in-flight"
      [ "count", string_of_int (List.length !requests_in_flight) ];
    List.iter
      (fun (id, e) ->
         E.async (fun () ->
             E.finally
               (E.catch
                  (E.map e.resolve_fn
                     (apply_target_f target e.method_name e.args))
                  (fun exn ->
                     Worker_log.error "shared-service/error-processing-request"
                       [ "error", Printexc.to_string exn ];
                     e.reject_fn (error_to_wire exn);
                     E.pure ()))
               (fun () ->
                  requests_in_flight := List.remove_assoc id !requests_in_flight;
                  E.pure ())))
      !requests_in_flight
  end

let on_become_slave ~slave_client_id ~service_name ~common_channel
    ~broadcast_data_types ~replay_pending ~(status_ready : unit E.resolver) () : unit E.t =
  settle_status_ready status_ready (fun () ->
    let client_channel = ensure_client_channel slave_client_id service_name in
    let registered, finish_registration = E.wait () in
    let register () =
      Broadcast_channel.post_message common_channel
        (Wire.Map
           [ Wire.String "type", Wire.String "slave-register"
           ; Wire.String "slave-client-id", Wire.String slave_client_id ])
    in
    listen_client_channel client_channel on_response_handler;
    listen_common_channel common_channel (fun data ->
        let ty = wire_string "type" data in
        match ty with
        | Some t when List.mem t broadcast_data_types ->
            (* cljs (.postMessage js/self data) — forward the broadcast
               transit-payload straight to this client's UI thread only;
               Broadcast.to_clients would re-relay it onto the common
               channel via extra_poster, looping between slaves *)
            (match Wire.get "data" data with
             | Some (Wire.String payload) -> Comlink.post_message payload
             | _ -> ())
        | Some "master-changed" ->
            replay_pending := true;
            register ()
        | Some "slave-registered"
          when wire_string "slave-client-id" data = Some slave_client_id ->
            if !replay_pending then begin
              replay_pending := false;
              re_requests_in_flight_on_slave client_channel
            end;
            if E.is_pending registered then E.wakeup finish_registration ()
        | Some "slave-registered" -> ()
        | Some "slave-register" ->
            Worker_log.debug "shared-service/ignored-event"
              [ "event", Ds_wire.edn_of_transit data ]
        | _ ->
            Worker_log.error "shared-service/unknown-event"
              [ "event", Ds_wire.edn_of_transit data ]);
    register ();
    registered)

let on_become_master ~master_client_id ~service_name ~common_channel
    ~target ~on_become_master_handler ~(status_ready : unit E.resolver) ()
    : unit E.t =
  settle_status_ready status_ready (fun () ->
    Worker_log.debug "shared-service/become-master"
      [ "master-client-id", master_client_id; "service", service_name ];
    listen_common_channel common_channel (fun data ->
        match wire_string "type" data, wire_string "slave-client-id" data with
        | Some "slave-register", Some sid ->
            (* Failover can post duplicate registrations. They are
               idempotent, but must not create duplicate request listeners. *)
            let acknowledge () =
              Broadcast_channel.post_message common_channel
                (Wire.Map
                   [ Wire.String "type", Wire.String "slave-registered"
                   ; Wire.String "slave-client-id", Wire.String sid
                   ; Wire.String "master-client-id", Wire.String master_client_id
                   ; Wire.String "serviceName", Wire.String service_name ])
            in
            (match List.assoc_opt sid !master_slave_channels with
             | Some _ -> acknowledge ()
             | None ->
                 let ch =
                   Broadcast_channel.create
                     (get_broadcast_channel_name sid service_name)
                 in
                 master_slave_channels := (sid, ch) :: !master_slave_channels;
                 do_not_wait
                   (Navigator_locks.request ~name:sid ~mode:"exclusive" (fun _ ->
                        Worker_log.debug "shared-service/slave-has-gone"
                          [ "slave-client-id", sid ];
                        Broadcast_channel.close ch;
                        master_slave_channels :=
                          List.remove_assoc sid !master_slave_channels;
                        E.pure ()));
                 listen_client_channel ch (create_on_request_handler ch target);
                 acknowledge ())
        | _ -> ());
    Broadcast_channel.post_message common_channel
      (Wire.Map
         [ Wire.String "type", Wire.String "master-changed"
         ; Wire.String "master-client-id", Wire.String master_client_id
         ; Wire.String "serviceName", Wire.String service_name ]);
    E.bind (on_become_master_handler service_name)
      (fun () ->
         if is_current_common_channel common_channel then
           re_requests_in_flight_on_master target;
         E.pure ()))

(* cljs <create-service — broadcast-data-types: wire "type" strings
   whose broadcasts are forwarded straight to this client's UI thread
   (postMessage js/self). *)
let create_service ~service_name ~target ~on_become_master_handler
    ~broadcast_data_types ?(import = false) () : service E.t =
  clear_old_service ();
  if node_runtime () then begin
    master_client := true;
    client_id := Some "node";
    let ready, ready_r = E.wait () in
    ignore
      (settle_status_ready ready_r (fun () ->
           on_become_master_handler service_name));
    E.pure
      { proxy = (fun args -> apply_target_f target "remoteInvoke" args)
      ; status_ready = ready
      ; client_id = "node"
      }
  end
  else begin
    if import then master_client := true;
    let ready, ready_r = E.wait () in
    let common = ensure_common_channel service_name in
    let replay_pending = ref false in
    (* The initial slave readiness stays resolved during promotion. Local
       and forwarded requests must wait for this master's database. Each
       promotion gets a fresh gate: a failed attempt must not poison a later
       successful promotion. *)
    let initial_master_ready, _ = E.wait () in
    let master_ready = ref initial_master_ready in
    (* A failed promotion must not disable the tab, but persistent database
       open failures should not spin the election lock. *)
    let master_failure_count = ref 0 in
    let serve method_name args =
      E.bind !master_ready (fun () -> target method_name args)
    in
    let initialize name =
      let current_master_ready, master_ready_r = E.wait () in
      master_ready := current_master_ready;
      let initialization =
        settle_status_ready master_ready_r (fun () -> on_become_master_handler name)
      in
      E.on_any initialization
        (fun () -> master_failure_count := 0)
        (fun _ -> ());
      initialization
    in
    (* cljs broadcast-to-clients! also relays every broadcast onto the
       common channel so slave clients' UI threads see them. *)
    Broadcast.set_extra_poster
      (Some
         (fun ~kind ~transit_payload ->
            (match !common_channel with
             | Some ch ->
                 Broadcast_channel.post_message ch
                   (Wire.Map
                      [ Wire.String "type", Wire.String kind
                      ; Wire.String "data", Wire.String transit_payload ])
             | None -> ())));
    E.bind (ensure_client_id ()) (fun cid ->
        let become_slave () =
          on_become_slave ~slave_client_id:cid ~service_name
            ~common_channel:common ~broadcast_data_types ~replay_pending
            ~status_ready:ready_r ()
        in
        let master_failed exn =
          if not (is_current_common_channel common) then E.pure ()
          else begin
            Worker_log.error "shared-service/master-initialization-failed"
              [ "error", Printexc.to_string exn ];
            release_master_client_lock ();
            master_client := false;
            close_master_slave_channels ();
            replay_pending := true;
            incr master_failure_count;
            watch_master_lock service_name;
            let recovery = become_slave () in
            E.on_any recovery (fun () -> ()) (fun recovery_exn ->
                Worker_log.error "shared-service/recover-master-failure"
                  [ "error", Printexc.to_string recovery_exn ]);
            E.pure ()
          end
        in
        let check_master_slave () =
          check_master_or_slave_client ~service_name ~common
            ~on_become_master:(fun () ->
              on_become_master ~master_client_id:cid ~service_name
                ~common_channel:common ~target:serve ~on_become_master_handler:initialize
                ~status_ready:ready_r ())
            ~on_master_failed:master_failed
            ~on_become_slave:become_slave
            ()
        in
        Worker_log.info "shared-service/create-client"
          [ "service", service_name; "client-id", cid
          ; "import?", string_of_bool import ];
        let recheck () =
          let delay =
            if !master_failure_count = 0 then 100.
            else min 5000. (1000. *. Float.of_int !master_failure_count)
          in
          E.async (fun () ->
              E.map
                (fun () -> if is_current_common_channel common then check_master_slave ())
                (E.sleep delay))
        in
        if is_current_common_channel common then begin
          active_election := Some (service_name, recheck);
          check_master_slave ()
        end;
        let proxy (args : Wire.t list) : Wire.t E.t =
          (* cljs js/Proxy get-trap on "remoteInvoke" *)
          if !master_client then apply_target_f serve "remoteInvoke" args
          else begin
            let request_id = next_request_id () in
            let ch = ensure_client_channel cid service_name in
            let t, r = E.wait () in
            requests_in_flight :=
              !requests_in_flight
              @ [ ( request_id
                  , { method_name = "remoteInvoke"
                    ; args
                    ; resolve_fn = (fun v -> E.wakeup r v)
                    ; reject_fn =
                        (fun err ->
                           E.reject r
                             (Failure (Ds_wire.edn_of_transit err)))
                    } ) ];
            if not !replay_pending then
              Broadcast_channel.post_message ch
                (Wire.Map
                   [ Wire.String "id", Wire.Int request_id
                   ; Wire.String "type", Wire.String "request"
                   ; Wire.String "method", Wire.String "remoteInvoke"
                   ; Wire.String "args", Wire.Array args ]);
            t
          end
        in
        E.pure
          { proxy; status_ready = ready; client_id = cid })
  end

(* cljs broadcast-to-clients! — Broadcast.to_clients covers the
   self.postMessage / node event-fn halves and the extra_poster relay
   registered by create_service covers the common-channel broadcast
   (browser slave forwarding). *)
let broadcast_to_clients ~(kind : string) ~(transit_payload : string) : unit =
  Broadcast.to_clients ~kind ~transit_payload
