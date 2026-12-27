(* Keep the master kvs layout. Local content can also be a Zstd frame.
   The separate addresses column stays JSON so GC can traverse it directly.

   cljs-written branches store children only in the `addresses`
   column; OCaml stores them in content too. Restore merges the
   column so both write formats read correctly. *)
open Datascript

let kvs_table_sql =
  "create table if not exists kvs (addr INTEGER primary key, content TEXT, addresses JSON)"

let create_kvs_table db =
  Sqlite.exec db ~sql:kvs_table_sql ~bind:[||];
  Sync_journal_store.create_table db

type node_cache_entry = {
  mutable cached_payload : storage_payload;
  mutable cached_bytes : int;
  mutable cached_tick : int;
}

let row_addr row =
  match row.(0) with
  | Sqlite.Integer n -> Int64.to_string n
  | _ -> invalid_arg "kvs addr is not an integer"

let row_text row i =
  match row.(i) with
  | Sqlite.Text s -> Some s
  | Sqlite.Blob s -> Some (Sqlite.blob_to_string s)
  | _ -> None

(* Mark the format in the same transaction as the rewrites. A failed
   migration leaves the old rows intact. Only client graphs are upgraded. *)
let migrate db =
  let rec rewrite after changed =
    let rows =
      Sqlite.query db
        ~sql:"select addr, content from kvs where addr > ? and typeof(content)='text' \
              order by addr limit 300"
        ~bind:[| after |]
      |> Array.of_list
    in
    if Array.length rows = 0 then changed
    else begin
      let packed = Sqlite.pack_content (Array.map (fun row -> Sqlite.unpack_content row.(1)) rows) in
      let wrote = ref changed in
      Array.iteri (fun i -> function
        | Sqlite.Blob _ as frame ->
            Sqlite.exec db ~sql:"update kvs set content=? where addr=?"
              ~bind:[| frame; rows.(i).(0) |];
            wrote := true
        | _ -> ()) packed;
      rewrite rows.(Array.length rows - 1).(0) !wrote
    end
  in
  Sqlite.exec db ~sql:"create table if not exists kvs_storage \
                       (version integer primary key, vacuum_pending integer not null)" ~bind:[||];
  let vacuum_pending =
    match Sqlite.query db ~sql:"select vacuum_pending from kvs_storage where version=1" ~bind:[||] with
    | [[| Sqlite.Integer n |]] -> n <> 0L
    | [] ->
        Sqlite.transaction db (fun () ->
            let changed = rewrite (Sqlite.Integer (-1L)) false in
            Sqlite.exec db ~sql:"insert into kvs_storage values (1, ?)"
              ~bind:[| Sqlite.Integer (if changed then 1L else 0L) |];
            changed)
    | _ -> failwith "Invalid graph storage version"
  in
  (* VACUUM needs extra disk space. Keep the converted graph usable and
     retry reclamation on the next open if that space is unavailable. *)
  if vacuum_pending then
    try
      Sqlite.checkpoint db;
      Sqlite.exec db ~sql:"vacuum" ~bind:[||];
      Sqlite.exec db ~sql:"update kvs_storage set vacuum_pending=0 where version=1" ~bind:[||];
      Sqlite.checkpoint db
    with Sqlite.Sqlite_error message ->
      Worker_log.warn "graph-storage/vacuum-deferred" [ "error", message ]

let store ~compressed db addr_payloads =
  (* cljs upsert-addr-content! wraps the batch in a single sqlite
     transaction — one fsync for all rows. Multi-row inserts keep the
     prepare/step count low; a per-row exec pays a fresh statement each
     time and a full store (~50+ rows at tail compaction) stalls the
     commit by hundreds of ms. Chunks stay under the sqlite variable
     limit (999) — 300 rows * 3 columns. *)
  let insert_chunk payload_chunk =
    let texts = Array.of_list (List.map (fun (_, p) -> Storage_codec.encode p) payload_chunk) in
    let contents =
      if compressed then Sqlite.pack_content texts else Array.map (fun s -> Sqlite.Text s) texts
    in
    let rows =
      List.mapi
        (fun i (addr, payload) ->
           let addresses =
             match payload with
             | Storage_node (Persistent_sorted_set.Branch (_, children)) ->
                 Sqlite.Text (Storage_codec.encode_addresses (Array.to_list children))
             | _ -> Sqlite.Null
           in
           [| Sqlite.Integer (Int64.of_string addr); contents.(i); addresses |])
        payload_chunk
    in
    let sql =
      "insert into kvs (addr, content, addresses) values "
      ^ String.concat "," (List.map (fun _ -> "(?, ?, ?)") rows)
      ^ " on conflict(addr) do update set content=excluded.content, addresses=excluded.addresses \
          where kvs.content is not excluded.content or kvs.addresses is not excluded.addresses"
    in
    Sqlite.exec db ~sql ~bind:(Array.concat rows)
  in
  let rec write_payloads = function
    | [] -> ()
    | xs ->
        let rec take n xs acc =
          match n, xs with
          | 0, _ | _, [] -> (List.rev acc, xs)
          | n, x :: rest -> take (n - 1) rest (x :: acc)
        in
        let chunk, rest = take 300 xs [] in
        insert_chunk chunk;
        write_payloads rest
  in
  match addr_payloads with
  | [] -> ()
  | _ -> Sync_journal_store.write_graph_rows db (fun () -> write_payloads addr_payloads)

let restore_sized db addr =
  let rows =
    Sqlite.query db
      ~sql:"select content, addresses from kvs where addr = ?"
      ~bind:[| Sqlite.Integer (Int64.of_string addr) |]
  in
  match rows with
  | [] -> None
  | row :: _ ->
      (match row.(0) with
       | Sqlite.Null -> None
       | value ->
           let content = Sqlite.unpack_content value in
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
           let payload =
             match payload with
             | Storage_root root ->
                 Storage_root { root with storage_ref_type = Persistent_sorted_set.Weak }
             | payload -> payload
           in
           let address_units =
             match row_text row 1 with
             | Some json -> Unicode.js_length json
             | None -> 0
           in
           (* A UTF-8 code point uses at most three bytes per UTF-16 unit
              (astral pairs use only two per unit). Use that upper bound so
              the cache stays within its byte budget on both native UTF-8
              strings and browser/Node UTF-16 strings, and include the
              separate child-address column in the stored payload weight. *)
           Some (payload, 3 * (Unicode.js_length content + address_units)))

let restore db addr = Option.map fst (restore_sized db addr)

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
let storage ?(compressed = true) db =
  (* Keep the batch separate from the committed read-through cache.
     Reversed entries preserve write order without repeated list append. *)
  let pending = ref [] in
  let pending_cache : (string, storage_payload) Hashtbl.t = Hashtbl.create 1024 in
  let failed = ref false in
  let committing = ref false in
  let check_not_failed () =
    if !failed then
      failwith "Graph storage persistence failed; close and reopen the graph"
  in
  let check_available () =
    check_not_failed ();
    if !committing then
      failwith "Graph storage commit in progress"
  in
  (* PSS's weak cache drops nodes as soon as a cursor releases them, so
     routine bounded seeks otherwise pay SQLite plus Transit decoding again
     for the same hot index nodes. Keep a small byte-bounded strong cache of
     immutable node payloads here. Append-only storage makes entries stable;
     deletes and same-address writes invalidate explicitly. Encoded bytes are
     a conservative proxy for the decoded payload size, and eviction removes
     a batch so the ordering scan is amortized. *)
  let node_cache_max_bytes = 16 * 1024 * 1024 in
  let node_cache_target_bytes = (node_cache_max_bytes / 4) * 3 in
  let node_cache = Hashtbl.create 256 in
  let node_cache_bytes = ref 0 in
  let node_cache_tick = ref 0 in
  let remove_cached_node addr =
    match Hashtbl.find_opt node_cache addr with
    | Some entry ->
        node_cache_bytes := !node_cache_bytes - entry.cached_bytes;
        Hashtbl.remove node_cache addr
    | None -> ()
  in
  let trim_node_cache () =
    if !node_cache_bytes > node_cache_max_bytes then begin
      let entries =
        Hashtbl.fold
          (fun addr entry acc -> (entry.cached_tick, addr, entry.cached_bytes) :: acc)
          node_cache []
        |> List.sort compare
      in
      let rec evict = function
        | [] -> ()
        | (_, addr, payload_bytes) :: rest ->
            if !node_cache_bytes > node_cache_target_bytes then begin
              if Hashtbl.mem node_cache addr then begin
                node_cache_bytes := !node_cache_bytes - payload_bytes;
                Hashtbl.remove node_cache addr
              end;
              evict rest
            end
      in
      evict entries
    end
  in
  let cache_node addr payload payload_bytes =
    match payload with
    | Storage_node _ when payload_bytes <= node_cache_max_bytes ->
        incr node_cache_tick;
        (match Hashtbl.find_opt node_cache addr with
         | Some entry ->
             node_cache_bytes := !node_cache_bytes - entry.cached_bytes + payload_bytes;
             entry.cached_payload <- payload;
             entry.cached_bytes <- payload_bytes;
             entry.cached_tick <- !node_cache_tick
         | None ->
             node_cache_bytes := !node_cache_bytes + payload_bytes;
             Hashtbl.add node_cache addr
               { cached_payload = payload; cached_bytes = payload_bytes; cached_tick = !node_cache_tick });
        trim_node_cache ()
    | _ -> ()
  in
  (* The current root contains schema and index addresses, not index nodes.
     Worker_state reads it on every connection lookup to check the fence. *)
  let root_cache = ref None in
  let checkpoint = Wal_checkpoint.find db in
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
        Hashtbl.clear node_cache;
        node_cache_bytes := 0;
        root_cache := None;
        Option.iter Wal_checkpoint.cancel checkpoint;
        raise e
  in
  let flush () =
    check_available ();
    if !pending <> [] then begin
      let entries = List.rev !pending in
      persist (fun () ->
          store ~compressed db entries;
          if List.exists (fun (addr, _) -> addr = "0") entries then
            root_cache := None;
          pending := [];
          Hashtbl.clear pending_cache);
      Option.iter Wal_checkpoint.schedule checkpoint
    end
  in
  {
    storage_store =
      (fun addr_payloads ->
        check_available ();
        List.iter
          (fun (addr, p) ->
            remove_cached_node addr;
            Hashtbl.replace pending_cache addr p)
          addr_payloads;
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
        (* Root and tail are mutable slots, so reading them while their
           transaction is open can observe a version that later rolls back.
           Index-node writes are append-only: a new version receives a fresh
           address, so an old snapshot cannot name a node written by the
           in-flight commit, and a committed node cannot change under it.
           Keep those immutable reads available so background readers such as
           search rebuilds can traverse older snapshots concurrently. *)
        if addr = Storage.root_address || addr = Storage.tail_address then
          check_available ()
        else check_not_failed ();
        match Hashtbl.find_opt pending_cache addr with
        | Some payload -> Some payload
        | None ->
            if addr <> "0" then
              match Hashtbl.find_opt node_cache addr with
              | Some entry ->
                  incr node_cache_tick;
                  entry.cached_tick <- !node_cache_tick;
                  Some entry.cached_payload
              | None ->
                  (match restore_sized db addr with
                   | Some (payload, payload_bytes) ->
                       cache_node addr payload payload_bytes;
                       Some payload
                   | None -> None)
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
            List.iter remove_cached_node addrs;
            if List.mem "0" addrs then root_cache := None));
  }
