module E = Db_worker_effect

let log_files = Regexp.compile {|^slow-queries-[0-9]{8}\.log$|}

(* Worker_state owns the live connection registry and also calls Ds_timed. *)
type source = Repo of string option | Snapshot of Datascript.db
let sqlite_conn : (string -> Sqlite.db option) ref = ref (fun _ -> None)
let registries = ref []

let register_connections conns = registries := conns :: !registries

(* Older snapshots can still share storage with the live connection. *)
let graph_of_snapshot (db : Datascript.db) =
  List.find_map (fun conns ->
      Hashtbl.to_seq conns
      |> Seq.find_map (fun (repo, conn) ->
          let live = Datascript.db conn in
          let same_storage =
            match Datascript.storage live, Datascript.storage db with
            | Some a, Some b -> a == b
            | _ -> false
          in
          if live.db_uid = db.db_uid || same_storage then Some repo else None))
    !registries

(* Resolve the destination before the graph can be closed or replaced. *)
let directory source =
  let repo = match source with Repo repo -> repo | Snapshot db -> graph_of_snapshot db in
  match Option.bind repo !sqlite_conn with
  | Some conn when not (Sqlite.pooled_runtime ()) &&
                   Filename.basename (Sqlite.filename conn) = "db.sqlite" ->
      Some (Daily_log.directory (Filename.dirname (Sqlite.filename conn)))
  | _ -> None

(* Only the background writer touches this cache. *)
let last_day = Hashtbl.create 7

let append dir now line =
  match dir with
  | Some dir ->
      let day = Daily_log.yyyymmdd now in
      let path = Filename.concat dir ("slow-queries-" ^ day ^ ".log") in
      let open E.Infix in
      File_sys.mkdir_p dir >>= fun () ->
      File_sys.append_text path (line ^ "\n") >>= fun () ->
      if Hashtbl.find_opt last_day dir = Some day then E.pure ()
      else (
        Daily_log.enforce_retention log_files dir >>= fun () ->
        Hashtbl.replace last_day dir day;
        E.pure ())
  | None ->
      Worker_log.warn "slow-query" [ "record", line ];
      E.pure ()

(* Effect callbacks can run inline. Dispatch one writer on a timer after the
   last synchronous read exits, including nested reads and native threads. *)
let active_reads = Atomic.make 0
let pending = Atomic.make []
let writing = Atomic.make false

let rec schedule () =
  if Atomic.get active_reads = 0 && Atomic.get pending <> []
     && Atomic.compare_and_set writing false true then
    try ignore (Timers.set_timeout 0 drain)
    with _ ->
      Atomic.set writing false;
      Worker_log.warn "slow-query-log-failed" []

and drain () =
  let rec write = function
    | [] ->
        Atomic.set writing false;
        schedule ()
    | entry :: rest ->
        let task = try entry () with exn -> E.error exn in
        E.on_any task (fun () -> write rest) (fun _ ->
            Worker_log.warn "slow-query-log-failed" [];
            write rest)
  in
  (* A native read may have started since the timer was scheduled. Only
     take entries that were already queued when we observed zero readers. *)
  let entries = Atomic.get pending in
  if Atomic.get active_reads = 0 && Atomic.compare_and_set pending entries [] then
    write (List.rev entries)
  else write []

let with_read f =
  Atomic.incr active_reads;
  let finish () =
    Atomic.decr active_reads;
    schedule ()
  in
  match f () with
  | value -> finish (); value
  | exception error -> finish (); raise error

(* Never serialize input bindings, rows, or exception text into a shareable log. *)
let write_record dir now operation caller expression elapsed status () =
  let fingerprint =
    match expression with
    | None -> []
    | Some text ->
        [ "fingerprint", Wire.String (Printf.sprintf "%08lx" (Common_uuid.hash_string_java text)) ]
  in
  let line =
    Json.stringify
      (Wire.kw_map
         ([ "timestamp", Wire.String (Time.iso_string_of_epoch_ms now)
          ; "duration_ms", Wire.Float elapsed
          ; "operation", Wire.String operation
          ; "caller", Wire.String caller
          ; "status", Wire.String status ] @ fingerprint))
  in
  append dir now line

let record source operation caller expression elapsed status =
  let entry = write_record (directory source) (Time.now ()) operation caller expression elapsed status in
  let rec enqueue () =
    let entries = Atomic.get pending in
    if not (Atomic.compare_and_set pending entries (entry :: entries)) then enqueue ()
  in
  enqueue ();
  schedule ()

let measure ~source ~operation ~caller ?expression f =
  let start = Time.monotonic_now () in
  let finish status =
    try
      let elapsed = Time.diff_monotonic_ms start (Time.monotonic_now ()) in
      if elapsed > 1000. then record source operation caller expression elapsed status
    with _ -> Worker_log.warn "slow-query-log-failed" []
  in
  match f () with
  | value -> finish "ok"; value
  | exception exn ->
      finish (match exn with Datascript.Query_timeout _ -> "timeout" | _ -> "error");
      raise exn
