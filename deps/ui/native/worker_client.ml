(* Native twin of core/worker_client.ml — daemon path only (no JS
   worker). The Daemon_client bridge carries invokes + pushes; the
   reverse invoke_remote channel is a daemon-side stub today, so only
   the api registry surface is kept. *)

open Promise_ext
let supports_markdown_mirror () = true

(* The worker went away, so the call has no reply and no error text. *)
exception Worker_stopped

let rejection = function
  | End_of_file | Sys_error _ | Unix.Unix_error _ -> Worker_stopped
  | error -> error

type message_handler = string -> Wire.t -> unit

type t =
  { invoke_fn : string -> Wire.t list -> Wire.t Js.Promise.t
  ; mutable on_message : message_handler
  ; dead : string Js.Promise.t
  }

(* renderer-side api registry the worker calls back through
   Comlink.expose ({remoteInvoke}) — kept for when the daemon grows a
   reverse channel *)
let api_handlers : (string, Wire.t list -> Wire.t Js.Promise.t) Hashtbl.t =
  Hashtbl.create 32

let register_api name f = Hashtbl.replace api_handlers name f

let decode_args transit_args =
  match Transit.of_string transit_args with
  | Wire.Array xs | Wire.List xs -> xs
  | w -> [ w ]

let remote_invoke name transit_args =
  match Hashtbl.find_opt api_handlers name with
  | Some f -> (
      try
        let args = decode_args transit_args in
        let* result = f args in
        Js.Promise.resolve (Transit.to_string result)
      with exn -> Js.Promise.reject exn)
  | None -> Js.Promise.reject (Failure ("not found thread-api: " ^ name))

let install_stub_handlers () =
  register_api "thread-api/search-index-build-progress"
    (fun _ -> Js.Promise.resolve Wire.Nil);
  register_api "thread-api/set-ui-state" (fun _ ->
      Js.Promise.resolve Wire.Nil)

(* In-flight dedup for idempotent read invokes: the daemon serializes
   every invoke on a global mutex (cljs single-thread semantics), so
   duplicate boot calls — sync-app-state x3, pull x2, get-block-refs x4,
   display/bidirectional/get-blocks x2 — each queue behind one another.
   Same (method, args) while in-flight shares one promise; writes
   (apply-outliner-ops, transact) are never merged. *)
let inflight_reads : (string, Wire.t Js.Promise.t) Hashtbl.t =
  Hashtbl.create 16

(* Callers pass names with a "thread-api/" routing prefix; classify on
   the method part. *)
let method_name (name : string) : string =
  let prefix = "thread-api/" in
  let pl = String.length prefix in
  if String.length name > pl && String.sub name 0 pl = prefix
  then String.sub name pl (String.length name - pl)
  else name

let dedup_method (name : string) : bool =
  let name = method_name name in
  (String.length name >= 4 && String.sub name 0 4 = "get-")
  || name = "pull" || name = "sync-app-state"
  || name = "search-build-blocks-indice-in-worker"
  || name = "list-db" || name = "list-graphs"

let run_invoke t name args =
  if not (dedup_method name) then t.invoke_fn name args
  else begin
    let key = name ^ "|" ^ Transit.to_string (Wire.Array args) in
    match Hashtbl.find_opt inflight_reads key with
    | Some p -> p
    | None ->
        let p = t.invoke_fn name args in
        Hashtbl.replace inflight_reads key p;
        let release _ = Hashtbl.remove inflight_reads key in
        ignore
          (Js.Promise.then_
             (fun r -> release (); Js.Promise.resolve r)
             p
          |> Js.Promise.catch (fun e ->
                 release ();
                 Js.Promise.reject e));
        p
  end

let pending_calls : (int, string * (unit, exn) result Js.Promise.t) Hashtbl.t =
  Hashtbl.create 16
let next_call = ref 0

(* Unknown methods may write user data. Only ignore failed reads on close. *)
let confirmed_read_method name =
  let name = method_name name in
  if String.starts_with ~prefix:"get-" name || String.starts_with ~prefix:"query-" name
  then true
  else
    match name with
    | "api-get-page-data" | "api-list-pages" | "api-list-properties"
    | "api-list-tags" | "datoms" | "entity" | "favorited-page?"
    | "list-db" | "list-graphs" | "page-exists?" | "pull" | "pull-many"
    | "q" | "resolve-query-inputs" | "search-blocks" | "search-navigation"
    | "task-spent-time" | "db-sync-list-remote-graphs" | "parse-content-ast" -> true
    | _ -> false

let invoke t name args =
  let id = !next_call in
  incr next_call;
  let p = run_invoke t name args in
  let settled =
    Js.Promise.then_ (fun _ -> Js.Promise.resolve (Ok ())) p
    |> Js.Promise.catch (fun error -> Js.Promise.resolve (Error error))
  in
  Hashtbl.add pending_calls id (name, settled);
  ignore
    (Js.Promise.then_
       (fun _ -> Hashtbl.remove pending_calls id; Js.Promise.resolve ()) p
     |> Js.Promise.catch (fun _ ->
          Hashtbl.remove pending_calls id;
          Js.Promise.resolve ()));
  p

let rec await_idle () =
  let pending = Hashtbl.fold (fun id item ps -> (id, item) :: ps) pending_calls [] in
  match pending with
  | [] -> Js.Promise.resolve ()
  | _ ->
      let pending_array = Array.of_list pending in
      let* results =
        Js.Promise.all
          (Array.map (fun (_, (_, settled)) -> settled) pending_array)
      in
      (* Native promise continuations run synchronously. Remove the settled
         snapshot before recursing; otherwise this continuation can resample
         the same entries ahead of their ordinary cleanup and recurse forever. *)
      Array.iter (fun (id, _) -> Hashtbl.remove pending_calls id) pending_array;
      let close_failure = ref None in
      Array.iteri
        (fun i result ->
          let _, (name, _) = pending_array.(i) in
          match result, !close_failure with
          | Error error, None when not (confirmed_read_method name) ->
              close_failure := Some error
          | _ -> ())
        results;
      (match !close_failure with
       | Some error -> Js.Promise.reject error
       | None -> await_idle ())

let invoke1 t name a = invoke t name [ a ]
let invoke2 t name a b = invoke t name [ a; b ]

let recover_validation_error recover promise =
  Js.Promise.catch (function
    | Daemon_client.Validation_error _ -> recover ()
    | error -> Js.Promise.reject error) promise

(* Daemon validation failures are already surfaced through the daemon's
   notification channel. Fire-and-forget property writes consume that
   expected rejection while preserving every unrelated failure. *)
let recover_notification_rejection promise =
  Js.Promise.catch (function
    | Daemon_client.Validation_error _ -> Js.Promise.resolve ()
    | error -> Js.Promise.reject error) promise

(* wired by the app layer at boot *)
let notify_worker_failure = ref (fun () -> ())

let create () =
  install_stub_handlers ();
  let tr = Daemon_client.create_transport () in
  let t =
    { invoke_fn = (fun name args -> Daemon_client.invoke tr name args)
    ; on_message = (fun _ _ -> ())
    ; dead = tr.Daemon_client.dead
    }
  in
  tr.Daemon_client.sink <-
    (fun kind payload -> t.on_message kind payload);
  t

let json_field (name : string) (data : Js.Json.t) : Js.Json.t option =
  match data with
  | Js.Json.JObject kvs -> List.assoc_opt name kvs
  | _ -> None

let json_string (data : Js.Json.t) : string option =
  Js.Json.decodeString data

(* globals live in an opaque table the native host can read for
   debugging; values are not real JS objects natively *)
let set_global (_name : string) (_v : 'a) : unit = ()
