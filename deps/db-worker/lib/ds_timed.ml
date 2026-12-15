(* One budget per worker read, shared by nested queries and all entities in
   a pull-many. An explicit shorter :timeout still takes precedence. *)
let run f = Datascript.with_timeout_ms 5_000L f

let q_string ?inputs db query =
  run (fun () -> Datascript.q_string ?inputs db query)

let q_return_map_string ?inputs db query =
  run (fun () -> Datascript.q_return_map_string ?inputs db query)

let q_sources ?inputs db sources query =
  run (fun () -> Datascript.q_sources ?inputs db sources query)

let pull db selector id =
  run (fun () -> Datascript.pull db selector id)

let pull_string db selector id =
  run (fun () -> Datascript.pull_string db selector id)

let pull_many_string db selector ids =
  run (fun () -> Datascript.pull_many_string db selector ids)
