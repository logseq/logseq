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

let append source now line =
  let repo = match source with Repo repo -> repo | Snapshot db -> graph_of_snapshot db in
  match Option.bind repo !sqlite_conn with
  | Some conn when not (Sqlite.pooled_runtime ()) &&
                   Filename.basename (Sqlite.filename conn) = "db.sqlite" ->
      let dir = Daily_log.directory (Filename.dirname (Sqlite.filename conn)) in
      let name = "slow-queries-" ^ Daily_log.yyyymmdd now ^ ".log" in
      let path = Filename.concat dir name in
      let open E.Infix in
      File_sys.mkdir_p dir >>= fun () ->
      File_sys.append_text path (line ^ "\n") >>= fun () ->
      Daily_log.enforce_retention log_files dir
  | _ ->
      Worker_log.warn "slow-query" [ "record", line ];
      E.pure ()

(* Never serialize input bindings, rows, or exception text into a shareable log. *)
let record source operation caller expression elapsed status =
  let now = Time.now () in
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
  E.async (fun () ->
      E.catch (append source now line) (fun _ ->
          Worker_log.warn "slow-query-log-failed" [];
          E.pure ()))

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
