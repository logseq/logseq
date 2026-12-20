(* The mounted-singleton idiom shared by the *_state modules: one
   Signal.state cell created lazily (at mount or first use), a fail-fast
   getter, and the ready/state/value/signal/set accessors.
   Modules `include State_cell.Make(...)` and keep only their custom
   ensure/set on top. *)

module type ARG = sig
  type t
  val name : string
end

module Make (A : ARG) = struct
  let st : A.t Signal.state option ref = ref None

  (* the cell belongs to the mounting application's scheduler — a cell
     whose owning scope has been disposed is dead weight from a previous
     application (test harnesses run many apps in one process) and must
     not be reused: combining its signals with the new application's
     inputs raises cross-scheduler errors. Production has a single app
     whose scope never dies, so the check never fires there *)
  let alive_scope = ref None

  let stale () =
    match !alive_scope with
    | Some scope -> Signal.scope_is_disposed scope
    | None -> false

  let mount (ctx : Lui_ui.ui_context) (init : A.t) =
    if stale () || not (Option.is_some !st) then begin
      st := Some (Signal.state ctx.ui_scheduler init);
      alive_scope := Some ctx.ui_scope
    end

  (* create-on-first-use variant for cells without a mount point *)
  let get_or_init scheduler init =
    match !st with
    | Some s -> s
    | None ->
        let s = Signal.state scheduler init in
        st := Some s;
        s

  (* a cell whose owning application was disposed reports not-ready so
     ensure-style callers re-mount into the live application; the raw
     accessors below still resolve the stale cell so teardown code
     running during disposal does not trip the fail-fast getter *)
  let ready () = Option.is_some !st && not (stale ())

  let state () =
    match !st with
    | Some s -> s
    | None -> failwith (A.name ^ " state not mounted")

  (* pending-aware read: Signal.set/update stage into [pending] and only
     publish to [current] at stabilize — a reader inside the same flush
     (e.g. an apply_input re-entered by a focus event during
     apply_focus) would otherwise see a stale model and could publish
     it back wholesale, clobbering the staged write *)
  let value () =
    let s = state () in
    match (Signal.state_pending s) with
    | Some v -> v
    | None -> Signal.get_state s

  let signal () = Signal.value ((state ()))

  let set f =
    Signal.update (state ()) f;
    Ui_services.request_flush ()
end

(* bare option-ref cell with a fail-fast getter — installed handles and
   ops tables that never become a Signal *)
module Cell (A : ARG) = struct
  let r : A.t option ref = ref None
  let install v = r := Some v
  let current () = !r

  let get () =
    match !r with Some v -> v | None -> failwith (A.name ^ " not installed")
end

(* run-once guards — document listeners, observers, hook installs that
   must not double-register on remount *)
module Once : sig
  type t
  val make : unit -> t
  val run : t -> (unit -> unit) -> unit
  val memo : (unit -> unit) -> unit -> unit
end = struct
  type t = bool ref
  let make () = ref false

  let run r f =
    if not !r then begin
      r := true;
      f ()
    end

  let memo f =
    let r = make () in
    fun () -> run r f
end
