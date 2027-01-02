(* Host mailbox: cross-thread task delivery onto the app (OCaml UI)
   thread. Native transport threads (HTTP, SSE, daemon spawn) never
   settle promises or touch model state directly — they enqueue a thunk
   here and poke the LUI wakeup; the app's pump drains the queue on the
   main thread. *)

let queue : (unit -> unit) Queue.t = Queue.create ()
let lock = Mutex.create ()
let available = Condition.create ()

let await_task () =
  Mutex.protect lock (fun () ->
    while Queue.is_empty queue do Condition.wait available lock done)

(* set by native_embed to the wakeup closure the host gives us *)
let wakeup_cb : (unit -> unit) ref = ref (fun () -> ())

let set_wakeup f = wakeup_cb := f

let enqueue (fn : unit -> unit) : unit =
  Mutex.lock lock;
  Queue.push fn queue;
  Condition.signal available;
  Mutex.unlock lock;
  !wakeup_cb ()

let drain_up_to limit =
  let rec loop remaining =
    if remaining > 0 then
      match Mutex.protect lock (fun () -> Queue.take_opt queue) with
      | Some fn ->
          (try fn () with e ->
            prerr_endline ("[host] task raised: " ^ Printexc.to_string e));
          loop (remaining - 1)
      | None -> ()
  in
  loop limit

let drain () = drain_up_to max_int

(* Input and frame turns must yield even if a callback requeues itself.
   Include all previously pending tasks and short continuation chains.
   Each enqueue has already requested another wakeup. *)
let drain_turn () =
  let pending = Mutex.protect lock (fun () -> Queue.length queue) in
  let followup_budget = 64 in
  drain_up_to (pending + followup_budget)


(* ---------- timers (setTimeout equivalent) ---------- *)

module Timer_deadlines = Set.Make (struct
  type t = float * int
  let compare (time_a, id_a) (time_b, id_b) =
    let order = Float.compare time_a time_b in
    if order=0 then Int.compare id_a id_b else order
end)

type timer = { deadline : float; callback : unit -> unit }
let timer_next = ref 0
let timers : (int, timer) Hashtbl.t = Hashtbl.create 16
let deadlines = ref Timer_deadlines.empty
let timers_lock = Mutex.create ()
let timers_stopped = Atomic.make false
(* Windows cannot make anonymous pipes nonblocking. *)
let timer_read, timer_write =
  if Sys.win32 then Unix.socketpair ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0
  else Unix.pipe ~cloexec:true ()
let () = Unix.set_nonblock timer_read; Unix.set_nonblock timer_write
let timer_signal = Bytes.make 1 't'
let timer_time () = Int64.to_float (Mtime_clock.elapsed_ns ()) *. 1e-9

let notify_timers () =
  try ignore (Unix.single_write timer_write timer_signal 0 1)
  with Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> ()

(* Queued tasks retain only the handle. Cancellation releases the callback
   immediately, including when its deadline has passed but the UI is busy. *)
let run_timer id () =
  Mutex.lock timers_lock;
  let timer = Hashtbl.find_opt timers id in
  Hashtbl.remove timers id;
  Mutex.unlock timers_lock;
  Option.iter (fun timer -> timer.callback ()) timer

let set_timeout (f : unit -> unit) (ms : int) : int =
  if ms < 0 then invalid_arg "Native timer delay must be nonnegative";
  let deadline = timer_time () +. float_of_int ms /. 1000. in
  let id, queue_now =
    Mutex.protect timers_lock (fun () ->
      incr timer_next;
      let id = !timer_next in
      let running = not (Atomic.get timers_stopped) in
      if running then begin
        Hashtbl.add timers id {deadline; callback=f};
        if ms > 0 then begin
          deadlines := Timer_deadlines.add (deadline,id) !deadlines;
          notify_timers ()
        end
      end;
      id, running && ms = 0)
  in
  if queue_now then enqueue (run_timer id);
  id

let clear_timeout id =
  Mutex.protect timers_lock (fun () ->
    Option.iter (fun timer ->
      Hashtbl.remove timers id;
      deadlines := Timer_deadlines.remove (timer.deadline,id) !deadlines;
      notify_timers ())
      (Hashtbl.find_opt timers id))

(* One sleeping worker serves every delayed timer. Its wake socket interrupts
   the current deadline when a timer is inserted or cancelled. *)
let timer_loop () =
  let signal_buffer = Bytes.create 64 in
  let rec drain_signal () =
    match Unix.read timer_read signal_buffer 0 (Bytes.length signal_buffer) with
    | 0 -> failwith "Native timer wake socket closed"
    | _ -> drain_signal ()
    | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> ()
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> drain_signal () in
  while not (Atomic.get timers_stopped) do
    Mutex.lock timers_lock;
    let now = timer_time () in
    let rec take_due ready =
      match Timer_deadlines.min_elt_opt !deadlines with
      | Some (deadline,id) when deadline <= now ->
        deadlines := Timer_deadlines.remove (deadline,id) !deadlines;
        take_due (id :: ready)
      | next -> List.rev ready, next in
    let ready,next = take_due [] in
    Mutex.unlock timers_lock;
    if ready <> [] then begin
      Mutex.lock lock;
      List.iter (fun id -> Queue.push (run_timer id) queue) ready;
      Condition.signal available;
      Mutex.unlock lock;
      !wakeup_cb ()
    end;
    let timeout = match next with
      | None -> -1.
      | Some (deadline,_) -> max 0. (deadline -. timer_time ()) in
    let readable,_,_ =
      try Unix.select [timer_read] [] [] timeout
      with Unix.Unix_error (Unix.EINTR, _, _) -> [],[],[] in
    if readable <> [] then drain_signal ()
  done

let timer_worker = Thread.create (fun () ->
  try timer_loop () with error ->
    prerr_endline ("Native timer scheduler failed: " ^ Printexc.to_string error);
    exit 2) ()

let stop_timers () =
  let was_running =
    Mutex.protect timers_lock (fun () ->
      if Atomic.exchange timers_stopped true then false
      else begin
        Hashtbl.clear timers;
        deadlines := Timer_deadlines.empty;
        notify_timers ();
        true
      end)
  in
  if was_running then begin
    Thread.join timer_worker;
    Unix.close timer_read;
    Unix.close timer_write
  end

(* ---------- uuid ---------- *)

(* The default Random state is per domain. Keep a private seeded stream for
   UUIDs so callers in different domains cannot use the default sequence. *)
let uuid_state = Random.State.make_self_init ()
let uuid_lock = Mutex.create ()

let random_uuid () =
  let b =
    Mutex.protect uuid_lock (fun () ->
        Bytes.init 16 (fun _ -> Char.chr (Random.State.int uuid_state 256)))
  in
  Bytes.set b 6 (Char.chr ((Char.code (Bytes.get b 6) land 0x0f) lor 0x40));
  Bytes.set b 8 (Char.chr ((Char.code (Bytes.get b 8) land 0x3f) lor 0x80));
  Printf.sprintf
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x"
    (Char.code (Bytes.get b 0)) (Char.code (Bytes.get b 1))
    (Char.code (Bytes.get b 2)) (Char.code (Bytes.get b 3))
    (Char.code (Bytes.get b 4)) (Char.code (Bytes.get b 5))
    (Char.code (Bytes.get b 6)) (Char.code (Bytes.get b 7))
    (Char.code (Bytes.get b 8)) (Char.code (Bytes.get b 9))
    (Char.code (Bytes.get b 10)) (Char.code (Bytes.get b 11))
    (Char.code (Bytes.get b 12)) (Char.code (Bytes.get b 13))
    (Char.code (Bytes.get b 14)) (Char.code (Bytes.get b 15))

(* ---------- host window/appearance state ---------- *)

let width_ref = ref 1440.
let height_ref = ref 900.

let set_window_size w h =
  width_ref := w;
  height_ref := h

let inner_width () = !width_ref
let inner_height () = !height_ref

let titlebar_left = ref 0
let titlebar_listeners : (int, int -> unit) Hashtbl.t = Hashtbl.create 2
let titlebar_listener_id = ref 0

let set_titlebar_left left =
  let left = int_of_float (Float.ceil left) in
  if left <> !titlebar_left then begin
    titlebar_left := left;
    Hashtbl.iter (fun _ notify -> notify left) titlebar_listeners
  end

let titlebar_left_signal ~scheduler ~scope =
  let state = Signal.state scheduler !titlebar_left in
  incr titlebar_listener_id;
  let id = !titlebar_listener_id in
  Hashtbl.add titlebar_listeners id (Signal.set state);
  Signal.on_dispose scope (fun () -> Hashtbl.remove titlebar_listeners id);
  Signal.own_signal scope (Signal.value state)

let titlebar_top = ref 0
let titlebar_top_listeners : (int, int -> unit) Hashtbl.t = Hashtbl.create 2
let titlebar_top_listener_id = ref 0

let set_titlebar_top top =
  let top = max 0 (int_of_float (Float.ceil top)) in
  if top <> !titlebar_top then begin
    titlebar_top := top;
    Hashtbl.iter (fun _ notify -> notify top) titlebar_top_listeners
  end

let titlebar_top_signal ~scheduler ~scope =
  let state = Signal.state scheduler !titlebar_top in
  incr titlebar_top_listener_id;
  let id = !titlebar_top_listener_id in
  Hashtbl.add titlebar_top_listeners id (Signal.set state);
  Signal.on_dispose scope (fun () -> Hashtbl.remove titlebar_top_listeners id);
  Signal.own_signal scope (Signal.value state)

(* set by the native host: perform a dom-op / open-url / clipboard *)
let disconnected _ _ = invalid_arg "Native host is disconnected"
let host_op : (string -> string -> unit) ref = ref disconnected

let set_host_op f = host_op := f
let request_window_close () = !host_op "window-close" ""
let open_url (u : string) = !host_op "open-url" u
let clipboard_write (s : string) = !host_op "clipboard" s
let clipboard_write_request payload = !host_op "clipboard-write" payload
let clipboard_read () = !host_op "clipboard-read" ""
let dom_op (name : string) (payload : string) = !host_op "dom-op" (name ^ "\n" ^ payload)

(* appearance: Swift pushes it via platform_event "appearance" *)
let dark_ref = ref false

let set_dark d = dark_ref := d
let prefers_dark () = !dark_ref
