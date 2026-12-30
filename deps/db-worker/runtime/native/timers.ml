type timer = Native_test_hooks.timer_handle

type entry =
  { id : int
  ; mutable due_ms : float
  ; interval_ms : int option
  ; callback : unit -> unit
  ; handle : timer
  }

let monotonic_start = Time.monotonic_now ()
let monotonic_ms_now () = Time.diff_monotonic_ms monotonic_start (Time.monotonic_now ())

let entries_mu = Mutex.create ()
let entries = ref []
let next_entry_id = ref 0
let scheduler_started = ref false

(* A socketpair rather than a pipe: win32unix pipe fds are not sockets,
   while Unix.select can wait on this socket portably. *)
let wake_r, wake_w = Unix.socketpair ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0

let () =
  Unix.set_nonblock wake_r;
  Unix.set_nonblock wake_w

let wake_byte = Bytes.make 1 '\000'

let signal_wakeup () =
  try ignore (Unix.write wake_w wake_byte 0 1) with
  | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> ()

let drain_wakeup () =
  let payload = Bytes.create 256 in
  let rec drain () =
    match Unix.read wake_r payload 0 256 with
    | 256 -> drain ()
    | _ -> ()
    | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> ()
  in
  drain ()

let insert_entry entry entries =
  let rec loop rev_prefix = function
    | [] -> List.rev_append rev_prefix [ entry ]
    | head :: rest as remaining ->
        if entry.due_ms < head.due_ms
           || (entry.due_ms = head.due_ms && entry.id < head.id)
        then List.rev_append rev_prefix (entry :: remaining)
        else loop (head :: rev_prefix) rest
  in
  loop [] entries

let schedule_entry entry =
  Mutex.protect entries_mu (fun () ->
      entries := insert_entry entry !entries);
  signal_wakeup ()

(* Keep sleeping timers on one scheduler thread. Callbacks still run on
   their own short-lived threads, preserving the previous concurrent
   callback behavior without paying one native thread per pending timer. *)
let fire_entry entry =
  if not entry.handle.Native_test_hooks.cancelled then
    try
      ignore
        (Thread.create
           (fun () ->
              if not entry.handle.Native_test_hooks.cancelled then entry.callback ();
              match entry.interval_ms with
              | Some ms when not entry.handle.Native_test_hooks.cancelled ->
                  entry.due_ms <- monotonic_ms_now () +. float_of_int ms;
                  schedule_entry entry
              | _ -> ())
           ())
    with Sys_error _ ->
      (* Thread exhaustion can be transient. Keep the timer pending instead
         of killing the shared scheduler and losing every later timer. *)
      entry.due_ms <- monotonic_ms_now () +. 50.;
      schedule_entry entry

let rec scheduler_loop () =
  drain_wakeup ();
  let due, timeout_s =
    Mutex.protect entries_mu (fun () ->
        let now = monotonic_ms_now () in
        let rec take_due acc = function
          | entry :: rest when entry.due_ms <= now -> take_due (entry :: acc) rest
          | pending -> List.rev acc, pending
        in
        let live_entries =
          List.filter
            (fun entry -> not entry.handle.Native_test_hooks.cancelled)
            !entries
        in
        let due, pending = take_due [] live_entries in
        entries := pending;
        let timeout_s =
          match pending with
          | [] -> -1.
          | entry :: _ -> max 0. ((entry.due_ms -. now) /. 1000.)
        in
        due, timeout_s)
  in
  List.iter fire_entry due;
  (try ignore (Unix.select [ wake_r ] [] [] timeout_s)
   with Unix.Unix_error (Unix.EINTR, _, _) -> ());
  scheduler_loop ()

let ensure_scheduler () =
  Mutex.protect entries_mu (fun () ->
      if not !scheduler_started then
        match Thread.create scheduler_loop () with
        | _ -> scheduler_started := true
        | exception exn ->
            scheduler_started := false;
            raise exn)

let schedule ?interval_ms ms f =
  let handle = { Native_test_hooks.cancelled = false } in
  let entry =
    Mutex.protect entries_mu (fun () ->
        incr next_entry_id;
        { id = !next_entry_id
        ; due_ms = monotonic_ms_now () +. float_of_int ms
        ; interval_ms
        ; callback = f
        ; handle
        })
  in
  schedule_entry entry;
  ensure_scheduler ();
  handle

let real_set_timeout (ms : int) (f : unit -> unit) : timer =
  schedule ms f

let real_set_interval (ms : int) (f : unit -> unit) : timer =
  schedule ~interval_ms:ms ms f

let set_timeout_impl = ref real_set_timeout
let set_interval_impl = ref real_set_interval

let set_timeout ms f = !set_timeout_impl ms f
let set_interval ms f = !set_interval_impl ms f

let clear (t : timer) =
  t.Native_test_hooks.cancelled <- true;
  signal_wakeup ()

let () =
  Native_test_hooks.install_timers_fn := (fun t i ->
      set_timeout_impl := t; set_interval_impl := i);
  Native_test_hooks.restore_timers_fn := (fun () ->
      set_timeout_impl := real_set_timeout;
      set_interval_impl := real_set_interval)
