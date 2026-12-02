(* In-process bridge endpoints for native_embed.ml's two outbound C
   calls. `wakeup` fires from OCaml worker threads (Host.enqueue)
   whenever the app mailbox needs a pump; `platform_request` carries
   "name\npayload" envelopes the host services (clipboard, open-url,
   dom-ops, theme, icons). Both queue here and are drained by the main
   SDL loop on the entry thread — entries in native_embed serialize on
   its entry_lock, so crossing back from a worker mid-dispatch would
   deadlock if handled synchronously. *)

(* Mailbox work and the SDL wake notification are separate bits of
   state. The host consumes the notification before it drains the
   mailbox; collapsing those states can lose a wake for work that arrives
   in between. *)
let pending_wakeup = Atomic.make false
let pending_wake_event = Atomic.make false
let wakeup_event_code = 0x4c53574b
external notify_event_loop : unit -> bool = "logseq_native_notify_event_loop"

let note_wakeup_event_consumed () =
  Atomic.set pending_wake_event false

let wakeup () =
  Atomic.set pending_wakeup true;
  let fresh = not (Atomic.exchange pending_wake_event true) in
  if fresh then
    match notify_event_loop () with
    | true -> ()
    | false -> Atomic.set pending_wake_event false
    | exception error ->
        Atomic.set pending_wake_event false;
        raise error

let requests : string Queue.t = Queue.create ()
let requests_lock = Mutex.create ()

let take_requests () =
  Mutex.lock requests_lock;
  let out = Queue.fold (fun acc s -> s :: acc) [] requests |> List.rev in
  Queue.clear requests;
  Mutex.unlock requests_lock;
  out

let take_matching_requests pred =
  Mutex.lock requests_lock;
  match
    let kept = Queue.create () in
    let out =
      Queue.fold
        (fun acc s ->
           if pred s then s :: acc
           else begin
             Queue.add s kept;
             acc
           end)
        [] requests
      |> List.rev
    in
    Queue.clear requests;
    Queue.iter (fun s -> Queue.add s requests) kept;
    out
  with
  | out ->
    Mutex.unlock requests_lock;
    out
  | exception exn ->
    Mutex.unlock requests_lock;
    raise exn

let () =
  Callback.register "ocaml_host_wakeup" wakeup;
  Callback.register "ocaml_host_platform_request" (fun (s : string) ->
      Mutex.lock requests_lock;
      Queue.add s requests;
      Mutex.unlock requests_lock;
      wakeup ())
