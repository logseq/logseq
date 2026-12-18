(* kvs-format storage, byte-compatible with
   frontend.worker.db-core/new-sqlite-storage:

     kvs (addr INTEGER primary key, content TEXT, addresses JSON)

   content   = transit-encoded storage payload
   addresses = JSON array of child node addrs (branch payloads only)

   cljs-written branches store children only in the `addresses`
   column; OCaml stores them in content too. Restore merges the
   column so both write formats read correctly. *)
open Datascript

let kvs_table_sql =
  "create table if not exists kvs (addr INTEGER primary key, content TEXT, addresses JSON)"

let create_kvs_table db =
  Sqlite.exec db ~sql:kvs_table_sql ~bind:[||];
  Sync_journal_store.create_table db

let row_addr row =
  match row.(0) with
  | Sqlite.Integer n -> Int64.to_string n
  | _ -> invalid_arg "kvs addr is not an integer"

let row_text row i =
  match row.(i) with
  | Sqlite.Text s -> Some s
  | Sqlite.Blob s -> Some s
  | _ -> None

let store db addr_payloads =
  (* cljs upsert-addr-content! wraps the batch in a single sqlite
     transaction — one fsync for all rows. Multi-row inserts keep the
     prepare/step count low; a per-row exec pays a fresh statement each
     time and a full store (~50+ rows at tail compaction) stalls the
     commit by hundreds of ms. Chunks stay under the sqlite variable
     limit (999) — 300 rows * 3 columns. *)
  let rows =
    List.map
      (fun (addr, payload) ->
         let content = Storage_codec.encode payload in
         let addresses =
           match payload with
           | Storage_node (Persistent_sorted_set.Branch (_, children)) ->
               Sqlite.Text (Storage_codec.encode_addresses (Array.to_list children))
           | _ -> Sqlite.Null
         in
         [| Sqlite.Integer (Int64.of_string addr); Sqlite.Text content; addresses |])
      addr_payloads
  in
  let insert_chunk chunk =
    let sql =
      "insert or replace into kvs (addr, content, addresses) values "
      ^ String.concat "," (List.map (fun _ -> "(?, ?, ?)") chunk)
    in
    Sqlite.exec db ~sql ~bind:(Array.concat chunk)
  in
  let rec chunk_rows acc xs =
    match xs with
    | [] -> List.rev acc
    | _ ->
        let rec take n xs acc =
          match n, xs with
          | 0, _ | _, [] -> (List.rev acc, xs)
          | n, x :: rest -> take (n - 1) rest (x :: acc)
        in
        let c, rest = take 300 xs [] in
        chunk_rows (c :: acc) rest
  in
  match chunk_rows [] rows with
  | [] -> ()
  | chunk_list ->
      Sync_journal_store.write_graph_rows db (fun () -> List.iter insert_chunk chunk_list)

let restore db addr =
  let rows =
    Sqlite.query db
      ~sql:"select content, addresses from kvs where addr = ?"
      ~bind:[| Sqlite.Integer (Int64.of_string addr) |]
  in
  match rows with
  | [] -> None
  | row :: _ ->
      (match row_text row 0 with
       | None -> None
       | Some content ->
           let payload = Storage_codec.decode content in
           (* cljs-written branch nodes have no :children in content;
              merge the addresses column. *)
           let payload =
             match payload with
             | Storage_node (Persistent_sorted_set.Leaf keys) ->
                 (match row_text row 1 with
                  | Some json ->
                      (match Storage_codec.decode_addresses json with
                       | [] -> payload
                       | children ->
                           Storage_node (Persistent_sorted_set.Branch (keys, Array.of_list children)))
                  | None -> payload)
             | other -> other
           in
           (* Reference strength is a worker memory policy, not graph data.
              Older snapshots may have persisted a strong cache setting. *)
           Some
             (match payload with
              | Storage_root root ->
                  Storage_root { root with storage_ref_type = Persistent_sorted_set.Weak }
              | payload -> payload))

let list_addresses db =
  let rows = Sqlite.query db ~sql:"select addr from kvs" ~bind:[||] in
  List.map row_addr rows

let delete db addrs =
  List.iter
    (fun addr ->
       Sqlite.exec db ~sql:"delete from kvs where addr = ?"
         ~bind:[| Sqlite.Integer (Int64.of_string addr) |])
    addrs

(* cljs store-impl! buffers all dirty index nodes into a single -store
   call per commit (*store-buffer*). datascript-ocaml instead reaches
   storage_store once per dirty node, so each payload pays its own sqlite
   transaction (~1-3ms each; ~75 calls ≈ 150ms on a tail-compaction
   commit — enough to lose keystrokes in flight). Every datascript-ocaml
   write sequence ends with a Storage_root (full store) or Storage_tail
   (tail append) payload, so we buffer entries until one arrives and
   flush them as a single transaction. Reads during a buffered batch see
   pending payloads first. *)
let wal_checkpoint_idle_ms = 2000

let storage db =
  (* Keep the batch separate from the committed read-through cache.
     Reversed entries preserve write order without repeated list append. *)
  let pending = ref [] in
  let pending_cache : (string, storage_payload) Hashtbl.t = Hashtbl.create 1024 in
  let failed = ref false in
  let committing = ref false in
  let check_available () =
    if !failed then
      failwith "Graph storage persistence failed; close and reopen the graph"
    else if !committing then
      failwith "Graph storage commit in progress"
  in
  (* PSS owns the weak index-node cache. A second strong payload cache here
     would keep scanned nodes and obsolete transaction values alive even
     after PSS releases them. Only uncommitted writes need strong retention. *)
  (* The current root contains schema and index addresses, not index nodes.
     Worker_state reads it on every connection lookup to check the fence. *)
  let root_cache = ref None in
  (* cljs schedule-wal-checkpoint!: debounced 2s idle WAL checkpoint.
     Without it the WAL grows across every commit until close-db, and
     commit writes slow progressively over a long session. *)
  let checkpoint_timer : Timers.timer option ref = ref None in
  let schedule_checkpoint () =
    (match !checkpoint_timer with
     | Some t -> Timers.clear t
     | None -> ());
    checkpoint_timer :=
      Some
        (Timers.set_timeout wal_checkpoint_idle_ms (fun () ->
             checkpoint_timer := None;
             (try Sqlite.checkpoint db
              with e ->
                Worker_log.warn "db-worker/wal-checkpoint-failed"
                  [ "error", Printexc.to_string e ])))
  in
  (* DataScript installs conn.db and its tail before calling storage.
     On failure those values cannot safely be reused, especially when a
     COMMIT error leaves its outcome unknown. Fence this storage until the
     caller closes the SQL handle and restores a new conn from disk. *)
  let persist f =
    check_available ();
    committing := true;
    match f () with
    | () -> committing := false
    | exception e ->
        failed := true;
        committing := false;
        pending := [];
        Hashtbl.clear pending_cache;
        root_cache := None;
        (match !checkpoint_timer with
         | Some t -> Timers.clear t; checkpoint_timer := None
         | None -> ());
        raise e
  in
  let flush () =
    check_available ();
    if !pending <> [] then begin
      let entries = List.rev !pending in
      persist (fun () ->
          store db entries;
          if List.exists (fun (addr, _) -> addr = "0") entries then
            root_cache := None;
          pending := [];
          Hashtbl.clear pending_cache);
      schedule_checkpoint ()
    end
  in
  {
    storage_store =
      (fun addr_payloads ->
        check_available ();
        List.iter (fun (addr, p) -> Hashtbl.replace pending_cache addr p) addr_payloads;
        pending := List.rev_append addr_payloads !pending;
        if
          List.exists
            (fun (_, payload) ->
              match payload with
              | Storage_root _ | Storage_tail _ -> true
              | Storage_node _ -> false)
            addr_payloads
        then flush ());
    storage_restore =
      (fun addr ->
        check_available ();
        match Hashtbl.find_opt pending_cache addr with
        | Some payload -> Some payload
        | None ->
            if addr <> "0" then restore db addr
            else match !root_cache with
              | Some _ as root -> root
              | None ->
                  let root = restore db addr in
                  root_cache := root;
                  root);
    storage_list_addresses =
      (fun () ->
        flush ();
        list_addresses db);
    storage_delete =
      (fun addrs ->
        flush ();
        persist (fun () ->
            delete db addrs;
            if List.mem "0" addrs then root_cache := None));
  }
