type 'a state = Pending | Resolved of 'a | Rejected of exn

type 'a t = {
  mutable state : 'a state;
  mutable callbacks : ('a state -> unit) Rrbvec.t;
}

type 'a resolver = 'a t

let pure value = { state = Resolved value; callbacks = Rrbvec.empty }
let error exn = { state = Rejected exn; callbacks = Rrbvec.empty }

let is_pending task =
  match task.state with Pending -> true | Resolved _ | Rejected _ -> false

let wait () =
  let task = { state = Pending; callbacks = Rrbvec.empty } in
  (task, task)

let notify task state =
  if is_pending task then (
    task.state <- state;
    let callbacks = Rrbvec.rev task.callbacks in
    task.callbacks <- Rrbvec.empty;
    Rrbvec.iter (fun callback -> callback state) callbacks)

let wakeup resolver value = notify resolver (Resolved value)
let reject resolver exn = notify resolver (Rejected exn)

let on_state task callback =
  match task.state with
  | Pending -> task.callbacks <- Rrbvec.push_front task.callbacks callback
  | state -> callback state

let bind task f =
  let result, resolver = wait () in
  on_state task (function
    | Pending -> ()
    | Resolved value -> (
        try
          let next = f value in
          on_state next (function
            | Pending -> ()
            | Resolved value -> wakeup resolver value
            | Rejected exn -> reject resolver exn)
        with exn -> reject resolver exn)
    | Rejected exn -> reject resolver exn);
  result

module Infix = struct
  let ( >>= ) = bind
end

let map f task = bind task (fun value -> pure (f value))

(* A synchronous bind per item grows the JS stack. Drain ready values
   tail-recursively and resume the same result when a pending item settles. *)
let map_s f values =
  let result, resolver = wait () in
  let rec loop acc remaining =
    match Rrbvec.pop_front remaining with
    | None -> wakeup resolver acc
    | Some (value, rest) ->
        let task = try f value with exn -> error exn in
        match task.state with
        | Resolved next -> loop (Rrbvec.push_back acc next) rest
        | Rejected exn -> reject resolver exn
        | Pending ->
            on_state task (function
              | Resolved next -> loop (Rrbvec.push_back acc next) rest
              | Rejected exn -> reject resolver exn
              | Pending -> assert false)
  in
  loop Rrbvec.empty values;
  result

let both left right =
  bind left (fun left_value ->
      map (fun right_value -> (left_value, right_value)) right)

let all tasks =
  let result, resolver = wait () in
  let pending = ref (Rrbvec.length tasks) in
  let values = Array.make (Rrbvec.length tasks) None in
  let finish_if_ready () =
    if !pending = 0 && is_pending result then
      wakeup resolver (values |> Array.map Option.get |> Rrbvec.of_array)
  in
  Rrbvec.iteri
    (fun index task ->
      on_state task (function
        | Pending -> ()
        | Resolved value ->
            values.(index) <- Some value;
            decr pending;
            finish_if_ready ()
        | Rejected exn -> if is_pending result then reject resolver exn))
    tasks;
  finish_if_ready ();
  result

let catch value handler =
  let result, resolver = wait () in
  on_state value (function
    | Pending -> ()
    | Resolved value -> wakeup resolver value
    | Rejected exn -> (
        try
          let next = handler exn in
          on_state next (function
            | Pending -> ()
            | Resolved value -> wakeup resolver value
            | Rejected exn -> reject resolver exn)
        with exn -> reject resolver exn));
  result

let finally value f =
  let result, resolver = wait () in
  let finish state =
    let cleanup = try f () with exn -> error exn in
    on_state cleanup (function
      | Pending -> ()
      | Resolved () -> (
          match state with
          | Pending -> ()
          | Resolved value -> wakeup resolver value
          | Rejected exn -> reject resolver exn)
      | Rejected exn -> reject resolver exn)
  in
  on_state value finish;
  result

let async f = ignore (catch (f ()) (fun _ -> pure ()) : unit t)

let on_any task on_ok on_error =
  on_state task (function
    | Pending -> ()
    | Resolved value -> on_ok value
    | Rejected exn -> on_error exn)

let sleep span =
  let task, resolver = wait () in
  ignore
    (Js.Global.setTimeout ~f:(fun () -> wakeup resolver ()) (int_of_float span)
      : Js.Global.timeoutId);
  task
