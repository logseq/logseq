(* Only long-lived graph handles disable SQLite's automatic checkpoints. *)
type t =
  { db : Sqlite.db
  ; with_graph_access : (unit -> unit) -> unit
  ; mutable pending : Timers.timer option
  ; mutable generation : int
  }

let active : t list ref = ref []

let enable db ~with_graph_access =
  active := { db; with_graph_access; pending = None; generation = 0 } :: !active

let find db = List.find_opt (fun t -> t.db == db) !active

let cancel t =
  t.generation <- t.generation + 1;
  Option.iter Timers.clear t.pending;
  t.pending <- None

let disable db =
  Option.iter cancel (find db);
  active := List.filter (fun t -> t.db != db) !active

let schedule t =
  cancel t;
  let generation = t.generation in
  let checkpoint () =
    (* A native timer may already be waiting for graph access when a
       newer commit or close cancels it. Check ownership under the lock. *)
    if t.generation = generation then begin
      t.pending <- None;
      try Sqlite.checkpoint t.db
      with e ->
        Worker_log.warn "db-worker/wal-checkpoint-failed"
          [ "error", Printexc.to_string e ]
    end
  in
  t.pending <- Some (Timers.set_timeout 2000 (fun () -> t.with_graph_access checkpoint))
