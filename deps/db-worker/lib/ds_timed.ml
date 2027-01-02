(* Observe all DataScript calls, including internal reads. Only Read_query
   sets a deadline. *)
let measure db = Slow_query.measure ~source:(Slow_query.Snapshot db)

let q_string_calls = Atomic.make 0

let q_string ~caller ?inputs db query =
  Atomic.incr q_string_calls;
  measure db ~operation:"q" ~caller ~expression:query (fun () ->
      Datascript.q_string ?inputs db query)

let q_return_map_string ~caller ?inputs db query =
  measure db ~operation:"q" ~caller ~expression:query (fun () ->
      Datascript.q_return_map_string ?inputs db query)

let q_sources ~caller ~expression ?inputs db sources query =
  measure db ~operation:"q" ~caller ~expression (fun () ->
      Datascript.q_sources ?inputs db sources query)

let pull ~caller db selector id =
  measure db ~operation:"pull" ~caller (fun () ->
      Datascript.pull db selector id)

let pull_string ~caller db selector id =
  measure db ~operation:"pull" ~caller ~expression:selector (fun () ->
      Datascript.pull_string db selector id)

let pull_many_string ~caller db selector ids =
  measure db ~operation:"pull-many" ~caller ~expression:selector (fun () ->
      Datascript.pull_many_string db selector ids)
