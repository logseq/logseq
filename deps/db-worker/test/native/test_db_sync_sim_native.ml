(* cljs test file translated 1:1:
   src/test/frontend/worker/db_sync_sim_test.cljs — 21 deftests → group
   "db-sync-sim".

   Determinism notes (cljs -> OCaml mapping):
   - make-rng / rng-uuid are bit-identical to the cljs LCG:
     next = (1664525 * s + 1013904223) mod 2^32, default seed 1337,
     overridable via DB_SYNC_SIM_SEED (cljs js/process.env).
   - cljs :pages/:blocks are hash sets — iteration order is hash-trie order
     that OCaml cannot reproduce; here they are insertion-ordered lists
     (same set semantics: conj dedups, disj removes). The rng draw stream
     is identical, but rand-nth! over a differently-ordered collection can
     pick different elements, so a fixed seed produces a deterministic —
     but not cljs-bit-identical — op stream. Same caveat for d/q result
     ordering in user-classes.
   - cljs (reset! db-conn/conns ...) has no worker-side counterpart; the
     worker reads Worker_state.datascript_conns, which with-test-repos
     already swaps.
   - cljs new-client-ops-db (better-sqlite3 :memory:) -> temp-file sqlite +
     ensure_schema (:memory: collides in the filename-keyed schema_ready
     cache across fixtures).
   - cljs ns references: db-sync/enqueue-local-tx! ->
     Sync_apply.enqueue_local_tx; db-sync/update-local-sync-checksum! ->
     Sync_client.update_local_sync_checksum;
     db-sync/*repo->latest-remote-tx* -> Sync_apply.repo_latest_remote_tx;
     #'sync-apply/{prepare-upload-tx-entries,pending-txs,
     mark-pending-txs-false!,apply-remote-txs!} -> Sync_apply.*;
     worker-page/{create!,delete!} -> Outliner_page.{create_bang,
     delete_conn}; outliner-core/* -> Outliner_core.*_conn;
     undo-redo/* -> Undo_redo.*; ldb/* -> Db_transact.transact / Ldb.*;
     state/get-state -> Worker_state.state_get.

   The cljs (d/listen! ... (enqueue-local-tx! ...)) wiring of
   with-test-repos is reproduced verbatim, including the tx-meta munging
   (:client-id from app state, :local-tx? default true). *)

open Datascript
open Test_shared

let () =
  Sync_replay.init ();
  Sync_client.init ()

let kw (s : string) : Wire.t = Wire.Keyword s

let repo_a = "db-sync-sim-repo-a"
let repo_b = "db-sync-sim-repo-b"
let repo_c = "db-sync-sim-repo-c"
let base_page_title = "Home"
let default_seed = 1337

(* ---------- cljs new-client-ops-db ---------- *)

(* the pending queue lives in this sqlite file; a real client restart
   closes and reopens it — returning the path lets the chaos driver do
   exactly that *)
let new_client_ops_db_with_path () : string * Sqlite.db =
  let path = Filename.temp_file "client-ops-" ".sqlite" in
  let db = Sqlite.open_db ~path in
  Sync_client_op.ensure_schema db;
  (path, db)

let new_client_ops_db () : Sqlite.db =
  snd (new_client_ops_db_with_path ())

(* ---------- rng (cljs make-rng / env-seed — bit-identical) ---------- *)

(* cljs js/parseInt is lenient about trailing junk; int_of_string_opt is
   strict — acceptable divergence for an env override knob. *)
let env_seed () : int option =
  match Sys.getenv_opt "DB_SYNC_SIM_SEED" with
  | Some raw -> int_of_string_opt raw
  | None -> None

let make_rng (seed : int) : unit -> float =
  let state = ref seed in
  fun () ->
    let next = (1664525 * !state + 1013904223) mod 4294967296 in
    state := next;
    float_of_int next /. 4294967296.0

let rand_int_bang (rng : unit -> float) (n : int) : int =
  int_of_float (Float.floor (rng () *. float_of_int n))

let rand_nth_bang (rng : unit -> float) (coll : 'a list) : 'a option =
  match coll with
  | [] -> None
  | _ -> Some (List.nth coll (rand_int_bang rng (List.length coll)))

let rng_uuid (rng : unit -> float) : string =
  let payload = Array.init 16 (fun _ -> rand_int_bang rng 256) in
  payload.(6) <- 0x40 lor (payload.(6) land 0x0f);
  payload.(8) <- 0x80 lor (payload.(8) land 0x3f);
  let h i = Printf.sprintf "%02x" payload.(i) in
  String.concat ""
    [ h 0; h 1; h 2; h 3; "-"; h 4; h 5; "-"; h 6; h 7; "-"; h 8; h 9
    ; "-"; h 10; h 11; h 12; h 13; h 14; h 15 ]

(* ---------- history log / repro reporting ---------- *)

(* cljs history entries are maps; we keep (string * Wire.t) assoc lists. *)
type history = (string * Wire.t) list list ref

let record_meta_bang (history : history) (meta : (string * Wire.t) list) =
  history := !history @ [ ("type", kw "meta") :: meta ]

(* cljs (prn :db-sync-sim-repro {...}) — the dump exists for repro; we keep
   it compact (seed + history size + extra) to avoid megabyte logs. *)
let report_history_bang (seed : int) (history : history)
    (extra : (string * Wire.t) list option) : unit =
  Printf.eprintf "[db-sync-sim-repro] seed=%d history=%d%s\n%!" seed
    (List.length !history)
    (match extra with
     | Some kvs ->
         " extra=" ^ Ds_wire.edn_of_transit (Wire.Map (List.map (fun (k, v) -> (kw k, v)) kvs))
     | None -> "");
  (* the full op stream is the minimization input — dump it on failure *)
  if extra <> None then
    List.iteri
      (fun i entry ->
        Printf.eprintf "[db-sync-sim-history] %d %s\n%!" i
          (Ds_wire.edn_of_transit
             (Wire.Map (List.map (fun (k, v) -> (kw k, v)) entry))))
      !history

(* cljs install-invalid-tx-repro! — payload kept as a Wire map so the
   cljs map-equality assertion is a structural compare. *)
type invalid_tx_repro = { repro : Wire.t option ref; restore : unit -> unit }

let install_invalid_tx_repro_bang (seed : int) (history : history) :
    invalid_tx_repro =
  let prev = !Db_tx.transact_invalid_callback in
  let repro = ref None in
  let handler (tx_report : tx_report) (errors : string list) : unit =
    let payload =
      Wire.Map
        [ kw "type", kw "invalid-tx"
        ; ( kw "tx-meta"
          , Ds_wire.transit_of_tx_meta tx_report.tx_meta )
        ; ( kw "tx-data"
          , Wire.List
              (List.map Ds_wire.transit_of_datom tx_report.tx_data) )
        ; ( kw "errors"
          , Wire.List (List.map (fun s -> Wire.String s) errors) ) ]
    in
    repro := Some payload;
    report_history_bang seed history
      (Some
         [ "type", kw "invalid-tx"
         ; "errors", Wire.List (List.map (fun s -> Wire.String s) errors) ])
  in
  Db_tx.transact_invalid_callback := Some handler;
  { repro; restore = (fun () -> Db_tx.transact_invalid_callback := prev) }

(* ---------- dbs / conns ---------- *)

(* cljs db-test/create-conn — full seeded graph. Seeding takes ~25s so the
   seeded db snapshot is built once and every conn clones it (structural
   sharing — transacts never mutate the snapshot). Same pattern as
   test_undo_redo_native. *)
let seeded_db : db option ref = ref None

let create_conn () : conn =
  let db =
    match !seeded_db with
    | Some d -> d
    | None ->
        let c = Sqlite_export.create_conn () in
        let d = db_of c in
        seeded_db := Some d;
        d
  in
  conn_from_db db

(* cljs create-remote-conn — a client graph that syncs, marked as upload
   and download mark it. The stored checksum is kept only on such a
   graph. *)
let create_remote_conn ?db () : conn =
  let conn = match db with None -> create_conn () | Some db -> conn_from_db db in
  ignore
    (Db_transact.transact conn
       [ Wire.Map
           [ Wire.Keyword "db/ident", Wire.Keyword "logseq.kv/graph-remote?"
           ; Wire.Keyword "kv/value", Wire.Bool true ] ]
       []);
  conn

(* cljs with-test-repos *)
type repo_conns = { conn : conn; ops_conn : Sqlite.db option }

(* the enqueue listener — shared by with_test_repos and chaos restarts:
   a restarted client's new display conn needs it or local ops never
   reach the client_ops queue *)
let enqueue_listener repo (r : tx_report) : unit =
  let client_id =
    match Worker_state.state_get "client-id" with
    | Some w -> Ds_wire.value_of_transit w
    | None -> Nil
  in
  let tx_meta =
    ("client-id", client_id) :: List.remove_assoc "client-id" r.tx_meta
  in
  let tx_meta =
    match List.assoc_opt "local-tx?" tx_meta with
    | None -> ("local-tx?", Bool true) :: tx_meta
    | Some _ -> tx_meta
  in
  (* The simulated editor issues user commands. Never opt in replayed
     transactions or explicitly untracked background writes. *)
  let tx_meta = if List.mem_assoc "gen-undo-ops?" tx_meta then tx_meta
    else ("gen-undo-ops?", Bool true) :: tx_meta in
  (* mirrors handle_local_tx_impl: replay txs from rebuild_display must
     not re-enter the queue *)
  if not !Sync_state.pending_replay then
    Sync_apply.enqueue_local_tx repo { r with tx_meta }

let with_test_repos (repos : (string * repo_conns) list) (f : unit -> 'a) :
    'a =
  (* cljs crypt.cljs is loaded for sync-apply; wire the Sync_deps hooks *)
  Sync_crypt.init ();
  let prev_datascript =
    List.map (fun (repo, _) -> repo, Worker_state.datascript_conn repo) repos
  in
  let prev_ops = Hashtbl.copy Sync_state.client_ops_conns in
  let prev_update_checksum = !Db_listener.update_checksum in
  (* production wires this in Sync_client.init; bind it the same way
     for this standalone run *)
  Db_listener.update_checksum := Sync_client.update_local_sync_checksum;
  let listeners = ref [] in
  List.iter
    (fun (repo, { conn; _ }) -> Worker_state.set_datascript_conn repo conn)
    repos;
  (* pending-model split (production split_off_server_if_remote): on a
     remote-marked graph the test's conn stays the display projection —
     local ops and asserts keep hitting datascript_conn — while a
     detached copy becomes the server conn that only remote applies and
     acked uploads mutate *)
  List.iter
    (fun (repo, { conn; _ }) ->
      if
        Ldb.get_key_value (db_of conn) "logseq.kv/graph-remote?"
        = Some (Bool true)
      then begin
        let srv = conn_from_db (db_of conn) in
        Sync_state.set_server_conn repo srv;
        Db_listener.listen_db_checksum repo srv;
        Conn.update_db conn (fun d -> { d with storage_ref = None })
      end)
    repos;
  Hashtbl.reset Sync_state.client_ops_conns;
  List.iter
    (fun (repo, { ops_conn; _ }) ->
      match ops_conn with
      | Some db -> Hashtbl.replace Sync_state.client_ops_conns repo db
      | None -> ())
    repos;
  List.iter (fun (repo, _) -> Undo_redo.clear_history repo) repos;
  List.iter
    (fun (repo, { conn; ops_conn }) ->
      match ops_conn with
      | Some _ ->
          let key = Printf.sprintf "db-sync-sim/%s" repo in
          ignore (Datascript.listen conn key (enqueue_listener repo));
          listeners := (conn, key) :: !listeners
      | None -> ())
    repos;
  Fun.protect
    ~finally:(fun () ->
      List.iter (fun (conn, key) -> Datascript.unlisten conn key) !listeners;
      List.iter
        (fun (repo, _) ->
          match Hashtbl.find_opt Sync_state.client_ops_conns repo with
          | Some db -> (try Sqlite.close db with _ -> ())
          | None -> ())
        repos;
      List.iter
        (fun (repo, _) -> Worker_state.drop_datascript_conn repo)
        repos;
      List.iter
        (fun (repo, _) -> Sync_state.drop_server_conn repo)
        repos;
      Db_listener.update_checksum := prev_update_checksum;
      List.iter
        (fun (repo, prev) ->
          match prev with
          | Some conn -> Worker_state.set_datascript_conn repo conn
          | None -> ())
        prev_datascript;
      Hashtbl.reset Sync_state.client_ops_conns;
      Hashtbl.iter
        (Hashtbl.replace Sync_state.client_ops_conns)
        prev_ops;
      List.iter (fun (repo, _) -> Undo_redo.clear_history repo) repos;
      Hashtbl.reset Undo_redo.undo_ops;
      Hashtbl.reset Undo_redo.redo_ops)
    f

(* cljs make-client *)
let make_client repo : Sync_state.client = Sync_state.new_client repo

(* ---------- small entity/wire helpers ---------- *)

let db_of_conn = db_of

(* the stored checksum tracks the server conn only; seeds must be computed
   from it (the display conn can carry unconfirmed local state) *)
let srv_db_or_display repo conn =
  match Sync_state.server_conn repo with
  | Some sc -> db_of_conn sc
  | None -> db_of_conn conn

let ent_at_uuid db u = entity_at_uuid db u

let ent_uuid (e : entity) : string option =
  match Ldb.value e "block/uuid" with Some (Uuid u) -> Some u | _ -> None

let ent_uuid_exn (e : entity) : string =
  match ent_uuid e with Some u -> u | None -> ""

let ent_title_value (e : entity) : string option = Ldb.string_value e "block/title"

let is_page = Ldb.is_page

let page_bang_opt (e : entity option) : bool =
  match e with Some e -> is_page e | None -> false

let str_blank s = String.trim s = ""

let wire_nth (w : Wire.t) (i : int) : Wire.t option =
  match w with
  | Wire.Array xs | Wire.List xs ->
      (try Some (List.nth xs i) with _ -> None)
  | _ -> None

let tx_items_of (w : Wire.t) : Wire.t list =
  match w with Wire.Array xs | Wire.List xs -> xs | _ -> []

let wire_map pairs = Wire.Map (List.map (fun (k, v) -> (kw k, v)) pairs)

let edn_value (s : string) : value =
  Edn_util.value_of_edn (Edn_parser.of_edn_string s)

let edn_wire (s : string) : Wire.t = Ds_wire.transit_of_value (edn_value s)

let qstr s = Printf.sprintf "\"%s\"" s

let uuid_lit u = Printf.sprintf "#uuid %s" (qstr u)

(* await a synchronous Db_worker_effect (native impl is synchronous) *)
let await_unit (t : unit Db_worker_effect.t) : unit =
  let result = ref None in
  Db_worker_effect.on_any t
    (fun v -> result := Some (Ok v))
    (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok ()) -> ()
  | Some (Error e) -> raise e
  | None -> failwith "db-sync-sim: effect did not settle"

(* ---------- cljs page/block op helpers ---------- *)

(* cljs worker-page/create! *)
let page_create conn (title : string) ?uuid ?class_ ?journal () =
  ignore
    (Outliner_page.create_bang conn title
       ~opts:(fun () ->
         Outliner_page.create (db_of_conn conn) title ?uuid ?class_
           ?journal ())
       ())

(* cljs ensure-base-page! *)
let ensure_base_page_bang conn (base_uuid : string) : unit =
  match ent_at_uuid (db_of_conn conn) base_uuid with
  | None -> page_create conn base_page_title ~uuid:base_uuid ()
  | Some _ -> ()

(* cljs create-page! *)
let create_page_bang conn (title : string) (uuid : string) : unit =
  page_create conn title ~uuid ()

(* cljs delete-page! *)
let delete_page_bang conn (uuid : string) : unit =
  ignore (Outliner_page.delete_conn conn uuid (Wire.Map []))

(* cljs create-block! *)
let create_block_bang conn (parent : entity) (title : string) (uuid : string)
    : unit =
  ignore
    (Outliner_core.insert_blocks_conn conn
       [ [ ("block/title", String title); ("block/uuid", Uuid uuid) ] ]
       (Block_map.of_entity parent)
       { Outliner_core.default_insert_opts with keep_uuid = true }
       [])

(* cljs update-title! *)
let update_title_bang conn (uuid : string) (new_title : string) : unit =
  ignore
    (Outliner_core.save_block_conn conn
       [ ("block/uuid", Uuid uuid); ("block/title", String new_title) ]
       Outliner_core.default_save_opts [])

(* cljs move-block! — re-resolves both entities by uuid *)
let move_block_bang conn (block_uuid : string) (parent_uuid : string) : unit =
  let db = db_of_conn conn in
  match ent_at_uuid db block_uuid, ent_at_uuid db parent_uuid with
  | Some block, Some parent ->
      Outliner_core.move_blocks_conn conn [ block ] parent
        Outliner_core.default_insert_opts []
  | _ -> ()

(* cljs delete-block! *)
let delete_block_bang conn (uuid : string) : unit =
  match ent_at_uuid (db_of_conn conn) uuid with
  | Some block ->
      ignore
        (Outliner_core.delete_blocks_conn conn
           [ Block_map.of_entity block ] [])
  | None -> ()

(* ---------- cljs normalize-op-block-ids / apply-ops! ---------- *)
(* Verbatim port of the same helpers in test_undo_redo_native.ml (each
   native test executable is self-contained — no shared helper edits). *)

let block_id_to_uuid db (w : Wire.t) : Wire.t =
  match w with
  | Wire.Uuid _ -> w
  | Wire.Array [ Wire.Keyword "block/uuid"; (Wire.Uuid _ as u) ]
  | Wire.List [ Wire.Keyword "block/uuid"; (Wire.Uuid _ as u) ] -> u
  | Wire.Int id ->
      (match Datascript.entity db (Entity_id id) with
       | Some e ->
           (match Ldb.value e "block/uuid" with
            | Some (Uuid u) -> Wire.Uuid u
            | _ -> w)
       | None -> w)
  | _ -> w

let property_id_to_ident db (w : Wire.t) : Wire.t =
  match w with
  | Wire.Keyword _ -> w
  | Wire.Int id ->
      (match Datascript.entity db (Entity_id id) with
       | Some e ->
           (match Ldb.value e "db/ident" with
            | Some (Keyword k) -> Wire.Keyword k
            | _ -> w)
       | None -> w)
  | _ -> w

let coll_ids db (w : Wire.t) : Wire.t =
  match w with
  | Wire.Array xs | Wire.List xs ->
      Wire.Array (List.map (block_id_to_uuid db) xs)
  | _ -> w

let normalize_op_entry db (entry : Wire.t) : Wire.t =
  match Outliner_op.op_of_entry entry with
  | None -> entry
  | Some (op, args) ->
      let id = block_id_to_uuid db in
      let pid = property_id_to_ident db in
      let cids = coll_ids db in
      let args' =
        match op, args with
        | "save-block", [ block; opts ] ->
            let block' =
              match block with
              | Wire.Map kvs ->
                  let db_id = wire_get "db/id" kvs in
                  let uuid_v = wire_get "block/uuid" kvs in
                  (match db_id, uuid_v with
                   | Some (Wire.Uuid u), _ ->
                       let kvs' =
                         List.filter
                           (fun (k, _) -> k <> Wire.Keyword "db/id")
                           kvs
                       in
                       (match uuid_v with
                        | Some _ -> Wire.Map kvs'
                        | None ->
                            Wire.Map
                              (kvs'
                              @ [ (Wire.Keyword "block/uuid", Wire.Uuid u) ]))
                   | Some ((Wire.Int _ | Wire.Int64 _) as idv), None ->
                       Wire.Map
                         (kvs @ [ (Wire.Keyword "block/uuid", id idv) ])
                   | _ -> block)
              | _ -> block
            in
            [ block'; opts ]
        | "insert-blocks", [ a; b; c ] -> [ a; id b; c ]
        | "apply-template", [ a; b; c ] -> [ id a; id b; c ]
        | "delete-blocks", [ a; b ] -> [ cids a; b ]
        | "move-blocks", [ a; b; c ] -> [ cids a; id b; c ]
        | "move-blocks-up-down", [ a; b ] -> [ cids a; b ]
        | "indent-outdent-blocks", [ a; b; c ] -> [ cids a; b; c ]
        | "set-block-property", [ a; b; c ] -> [ id a; pid b; c ]
        | "remove-block-property", [ a; b ] -> [ id a; pid b ]
        | "delete-property-value", [ a; b; c ] -> [ id a; pid b; c ]
        | "create-property-text-block", [ a; b; c; d ] ->
            [ (match a with Wire.Nil -> a | _ -> id a); pid b; c; d ]
        | "batch-set-property", [ a; b; c; d ] -> [ cids a; pid b; c; d ]
        | "batch-remove-property", [ a; b ] -> [ cids a; pid b ]
        | "batch-delete-property-value", [ a; b; c ] -> [ cids a; pid b; c ]
        | "class-add-property", [ a; b ] -> [ id a; pid b ]
        | "class-remove-property", [ a; b ] -> [ id a; pid b ]
        | "upsert-property", [ a; b; c ] ->
            [ (match a with Wire.Nil -> a | _ -> pid a); b; c ]
        | "upsert-closed-value", [ a; b ] -> [ pid a; b ]
        | "delete-closed-value", [ a; b ] -> [ pid a; id b ]
        | "add-existing-values-to-closed-values", [ a; b ] -> [ pid a; b ]
        | _ -> args
      in
      Wire.Array [ Wire.Keyword op; Wire.Array args' ]

let normalize_ops db (ops : Wire.t) : Wire.t =
  match ops with
  | Wire.Array xs | Wire.List xs ->
      Wire.Array (List.map (normalize_op_entry db) xs)
  | _ -> ops

(* cljs apply-ops! *)
let apply_ops_bang conn (ops : Wire.t) (opts : Wire.t) : Wire.t =
  Outliner_op.apply_ops conn (normalize_ops (db_of_conn conn) ops) opts

(* cljs existing-entities / existing-blocks *)
let existing_entities db (uuids : string list) : entity list =
  List.filter_map (fun u -> ent_at_uuid db u) uuids

let existing_blocks db (uuids : string list) : entity list =
  List.filter (fun e -> not (is_page e)) (existing_entities db uuids)

(* ---------- fake sync server ---------- *)

(* cljs datascript destructures only [op e a v] from a raw datom form
   (the trailing tx element is ignored and a string e acts as a tempid
   resolved via :block/uuid unique upsert); drop the trailing element so
   the OCaml tx-op parser takes the same path *)
(* List.take is OCaml >= 5.3; this tree still builds on 5.1 *)
let rec list_take n l =
  if n <= 0 then []
  else match l with [] -> [] | x :: tl -> x :: list_take (n - 1) tl

let strip_datom_tx (item : Wire.t) : Wire.t =
  match item with
  | (Wire.Array (op :: rest) | Wire.List (op :: rest)) -> (
      match op with
      | Wire.Keyword "db/add" | Wire.Keyword "db/retract"
        when List.length rest > 3 -> (
          match item with
          | Wire.Array _ -> Wire.Array (op :: list_take 3 rest)
          | _ -> Wire.List (op :: list_take 3 rest))
      | _ -> item)
  | _ -> item

type server_tx =
  { srv_t : int
  ; srv_tx : Wire.t list
  ; srv_tx_id : Wire.t option
  ; srv_outliner_op : Wire.t option }

type server =
  { mutable srv_counter : int
  ; mutable srv_txs : server_tx list
  ; srv_conn : conn }

let make_server () : server =
  { srv_counter = 0; srv_txs = []; srv_conn = create_conn () }

let server_pull (server : server) (since : int) : Wire.t list list =
  List.filter_map
    (fun stx ->
       if stx.srv_t > since then
         Some (List.map strip_datom_tx stx.srv_tx)
       else None)
    server.srv_txs

let server_pull_entries (server : server) (since : int) : Wire.t list =
  List.filter_map
    (fun stx ->
       if stx.srv_t <= since then None
       else Some (Wire.Map
           ([ kw "t", Wire.Int stx.srv_t
            ; kw "tx-data", Wire.List (List.map strip_datom_tx stx.srv_tx) ]
            @ (match stx.srv_tx_id with Some id -> [ kw "tx-id", id ] | None -> [])
            @ (match stx.srv_outliner_op with Some op -> [ kw "outliner-op", op ] | None -> []))))
    server.srv_txs

(* cljs server-upload! — returns {:accepted? :t} *)
let server_upload_bang (server : server) (t_before : int)
    (tx_entries : Wire.t list) : bool * int =
  let accepted = ref false in
  if server.srv_counter = t_before then begin
    accepted := true;
    List.iter
      (fun tx_entry ->
        let tx_data =
          match Wire.get "tx-data" tx_entry with
          | Some w -> tx_items_of w
          | None -> []
        in
        let op =
          match Wire.get "outliner-op" tx_entry with
          | Some (Wire.Keyword s) -> s
          | _ -> ""
        in
        let delete_op = op = "delete-blocks" || op = "delete-page" in
        let tx_data =
          List.map strip_datom_tx tx_data
          |> List.map Ds_wire.value_of_transit
          |> Db_sync_tx_sanitize.sanitize_tx (Conn.db server.srv_conn)
               ~drop_missing_retract_ops:(delete_op || op = "fix")
               ~drop_ops_targeting_retracted_entities:delete_op
               ~retract_touched_descendants:delete_op
          |> List.map Ds_wire.transit_of_value
        in
        let report =
          try
            Db_transact.transact server.srv_conn tx_data
              [ ("op", Keyword "apply-client-tx") ]
          with e ->
            let missing_entity_id =
              match e with
              | Dispatcher.Exn_info (_, kvs) ->
                  List.find_map
                    (fun (k, v) ->
                      match k with
                      | Wire.Keyword "entity-id" | Wire.String "entity-id" ->
                          Some v
                      | _ -> None)
                    kvs
              | _ -> None
            in
            let touches mid item =
              wire_nth item 1 = Some mid || wire_nth item 3 = Some mid
            in
            let same_entity_txs =
              match missing_entity_id with
              | Some mid ->
                  List.mapi
                    (fun idx entry ->
                      let entry_tx =
                        match Wire.get "tx-data" entry with
                        | Some w -> tx_items_of w
                        | None -> []
                      in
                      if List.exists (touches mid) entry_tx then
                        Some
                          (Wire.Map
                             [ kw "idx", Wire.Int idx
                             ; ( kw "tx-id"
                               , Option.value (Wire.get "tx-id" entry)
                                   ~default:Wire.Nil )
                             ; ( kw "outliner-op"
                               , Option.value (Wire.get "outliner-op" entry)
                                   ~default:Wire.Nil )
                             ; ( kw "tx-data"
                               , Option.value (Wire.get "tx-data" entry)
                                   ~default:(Wire.Array []) ) ])
                      else None)
                    tx_entries
                  |> List.filter_map Fun.id
              | None -> []
            in
            raise
              (Dispatcher.Exn_info
                 ( "server upload transact failed"
                 , [ kw "type", kw "db-sync-sim/server-upload-transact-failed"
                   ; kw "t-before", Wire.Int t_before
                   ; kw "server-t", Wire.Int server.srv_counter
                   ; ( kw "missing-entity-id"
                     , Option.value missing_entity_id ~default:Wire.Nil )
                   ; kw "matching-entries", Wire.List same_entity_txs
                   ; kw "tx-entry", tx_entry
                   ; kw "tx-data", Wire.List tx_data ] ))
        in
        let normalized =
          (* cljs normalizes the tx-report's datoms, not the input *)
          match report with
          | Some r ->
              Sync_apply.normalize_tx_data r.db_after r.db_before r.tx_data
          | None -> []
        in
        let next_t = server.srv_counter + 1 in
        server.srv_counter <- next_t;
        server.srv_txs <- server.srv_txs @
          [ { srv_t = next_t; srv_tx = normalized
            ; srv_tx_id = Wire.get "tx-id" tx_entry
            ; srv_outliner_op = Wire.get "outliner-op" tx_entry } ])
      tx_entries
  end;
  (!accepted, server.srv_counter)

(* cljs build-upload-plan *)
let build_upload_plan ~(repo : string) ~(server : server) (conn : conn)
    (pending : Sync_client_op.pending_tx_row list)
    : Wire.t list * Wire.t list =
  let tx_entries, _drop_tx_ids, drop_txs =
    Sync_apply.prepare_upload_tx_entries ~repo
      ~server_db:(Conn.db server.srv_conn) (Some conn) pending
  in
  (tx_entries, drop_txs)

(* split drop_txs into (failed, benign) tx-id lists by reason *)
let partition_drops (drop_txs : Wire.t list) : string list * string list =
  List.fold_left
    (fun (failed, benign) d ->
       let id =
         match Wire.get "tx-id" d with
         | Some (Wire.String s) -> Some s
         | _ -> None
       in
       match (Wire.get "reason" d, id) with
       | Some (Wire.Keyword "missing-block-entity"), Some s ->
           (s :: failed, benign)
       | _, Some s -> (failed, s :: benign)
       | _ -> (failed, benign))
    ([], []) drop_txs

(* cljs sync-client! *)
type sim_client =
  { repo : string
  ; conn : conn
  ; client : Sync_state.client
  ; online : bool
  ; gen_uuid : (unit -> string) option }

let find_sub (s : string) (sub : string) : int option =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then None
    else if String.sub s i m = sub then Some i
    else go (i + 1)
  in
  go 0

let extract_uuid_from_error (msg : string) : string =
  match find_sub msg "#uuid \"" with
  | Some i ->
      let rest = String.sub msg (i + 7) (String.length msg - i - 7) in
      (match find_sub rest "\"" with
       | Some j -> String.sub rest 0 j
       | None -> msg)
  | None -> msg

let wire_mentions_uuid u (w : Wire.t) : bool =
  match find_sub (Ds_wire.edn_of_transit w) u with
  | Some _ -> true
  | None -> false

(* after a verbatim apply failure, dump every window item that mentions
   the missing uuid — which row created, referenced, or retracted it *)
let report_uuid_in_window u (own_txs : Wire.t list list) : unit =
  List.iteri
    (fun i tx_data ->
      List.iter
        (fun item ->
          if wire_mentions_uuid u item then
            Printf.eprintf "[uuid-trace] %s idx=%d %s\n%!" u i
              (Ds_wire.edn_of_transit item))
        tx_data)
    own_txs

let sync_client_bang ?(upload = server_upload_bang) (server : server)
    (c : sim_client) : bool =
  if not c.online then false
  else
    let progress = ref false in
    let repo = c.repo in
    let local_tx = Option.value (Sync_client_op.get_local_tx repo) ~default:0 in
    let server_t = server.srv_counter in
    (if local_tx < server_t then begin
       let remote_txs = server_pull_entries server local_tx in
       await_unit (Sync_replay.apply_remote_txs repo c.client remote_txs);
       Sync_client_op.update_local_tx repo server_t;
       progress := true
     end);
    let pending = Sync_apply.pending_tx_rows repo () in
    let local_tx' = Option.value (Sync_client_op.get_local_tx repo) ~default:0 in
    let server_t' = server.srv_counter in
    (if pending <> [] && local_tx' = server_t' then begin
       let tx_entries, drop_txs =
         build_upload_plan ~repo ~server c.conn pending
       in
       (if drop_txs <> [] then begin
          let failed_ids, benign_ids = partition_drops drop_txs in
          ignore (Sync_apply.mark_failed_txs repo failed_ids);
          ignore (Sync_apply.mark_pending_txs_false repo benign_ids);
          progress := true
        end);
       (if tx_entries <> [] then begin
          let accepted, t = upload server local_tx' tx_entries in
          let tx_ids =
            List.filter_map
              (fun e ->
                match Wire.get "tx-id" e with
                | Some (Wire.String s) -> Some s
                | _ -> None)
              tx_entries
          in
          (if accepted then begin
             (* journal truth (mirrors tx-batch-ok): un-pend the acked
                ids, then apply the own window's journaled rows — the
                only confirm — before advancing local_tx *)
             ignore
               (Sync_apply.mark_pending_txs_false ~rebuild:false repo
                  tx_ids);
             (if tx_ids <> [] then begin
                (* an unsplit conn (non-remote graph) already carries the
                   uploaded ops — the journal echo exists only to land
                   them on a detached server conn *)
                (match Sync_state.server_conn repo with
                 | None -> ()
                 | Some _ ->
                     let own_rows = server_pull_entries server local_tx' in
                     (try await_unit (Sync_replay.apply_remote_txs repo c.client own_rows)
                      with Invalid_argument msg ->
                        report_uuid_in_window (extract_uuid_from_error msg)
                          (server_pull server local_tx');
                        raise (Invalid_argument msg)));
                Sync_client_op.update_local_tx repo t;
                progress := true
              end)
           end)
        end)
     end);
    !progress

(* cljs active-block-uuids *)
module UuidSet = Set.Make (String)

let active_block_uuids (db : db) : UuidSet.t =
  Datascript.datoms db Avet ~a:"block/uuid" ()
  |> List.of_seq
  |> List.filter_map (fun (d : datom) ->
         match Datascript.entity db (Entity_id d.e) with
         | Some ent ->
             if
               (not (Ldb.built_in ent))
               && Ldb.value ent "logseq.property/deleted-at" = None
               && (is_page ent
                   || Ldb.ref_ent ent "block/page" <> None)
             then (
               match d.v with Uuid u -> Some u | _ -> None)
             else None
         | None -> None)
  |> List.fold_left (fun s u -> UuidSet.add u s) UuidSet.empty

let set_diff a b = UuidSet.diff a b
let take n l = List.filteri (fun i _ -> i < n) l

(* forward decl equivalents — block-attr-map/checksum-entity-map are defined
   before sync-loop (cljs declares them). *)

type block_attrs =
  { a_page : bool
  ; a_title : string option
  ; a_order : string option
  ; a_parent : string option
  ; a_page_uuid : string option
  ; a_deleted_at : value option }

module UuidMap = Map.Make (String)

(* cljs block-attr-map *)
let block_attr_map (db : db) : block_attrs UuidMap.t =
  let eids =
    result_eids
      (Datascript.q_string db "[:find [?e ...] :where [?e :block/uuid]]")
  in
  List.fold_left
    (fun m eid ->
      match Datascript.entity db (Entity_id eid) with
      | Some ent ->
          let parent = Ldb.ref_ent ent "block/parent" in
          let page = Ldb.ref_ent ent "block/page" in
          if
            (not (Ldb.built_in ent))
            && Ldb.value ent "logseq.property/deleted-at" = None
            && (is_page ent || page <> None
                (* property/class/closed-value entities carry no
                   block/page — they're part of the user schema and
                   must converge like content *)
                || Ldb.ident_of ent <> None
                || Ldb.value ent "logseq.property/type" <> None
                || Ldb.value ent "db/valueType" <> None)
          then (
            match ent_uuid ent with
            | Some u ->
                UuidMap.add u
                  { a_page = is_page ent
                  ; a_title = Ldb.string_value ent "block/title"
                  ; a_order = Ldb.string_value ent "block/order"
                  ; a_parent =
                      (match parent with
                       | Some p -> ent_uuid p
                       | None -> None)
                  ; a_page_uuid =
                      (match page with Some p -> ent_uuid p | None -> None)
                  ; a_deleted_at =
                      Ldb.value ent "logseq.property/deleted-at" }
                  m
            | None -> m)
          else m
      | None -> m)
    UuidMap.empty eids

(* cljs checksum-entity-map *)
type checksum_attrs =
  { c_title : string option
  ; c_name : string option
  ; c_parent : string option
  ; c_page : string option }

let checksum_entity_map (db : db) : checksum_attrs UuidMap.t =
  let eids =
    result_eids
      (Datascript.q_string db "[:find [?e ...] :where [?e :block/uuid]]")
  in
  List.fold_left
    (fun m eid ->
      match Datascript.entity db (Entity_id eid) with
      | Some ent ->
          let parent = Ldb.ref_ent ent "block/parent" in
          let page = Ldb.ref_ent ent "block/page" in
          (match ent_uuid ent with
           | Some u ->
               UuidMap.add u
                 { c_title = Ldb.string_value ent "block/title"
                 ; c_name = Ldb.string_value ent "block/name"
                 ; c_parent =
                     (match parent with
                      | Some p -> ent_uuid p
                      | None -> None)
                 ; c_page =
                     (match page with Some p -> ent_uuid p | None -> None) }
                 m
           | None -> m)
      | None -> m)
    UuidMap.empty eids

(* cljs data/diff over uuid-keyed maps — (missing extra) entry lists. *)
let map_diff (base : 'a UuidMap.t) (other : 'a UuidMap.t) :
    (string * 'a) list * (string * 'a) list =
  let missing =
    UuidMap.fold
      (fun k v acc ->
        match UuidMap.find_opt k other with
        | Some v' when v' = v -> acc
        | _ -> (k, v) :: acc)
      base []
  in
  let extra =
    UuidMap.fold
      (fun k v acc ->
        match UuidMap.find_opt k base with
        | Some v' when v' = v -> acc
        | _ -> (k, v) :: acc)
      other []
  in
  (List.rev missing, List.rev extra)

let wire_of_uuid_attrs (pairs : (string * 'a) list) : Wire.t =
  Wire.List
    (List.map (fun (u, _) -> Wire.Uuid u) pairs)

(* cljs sync-loop! *)
let sync_loop_bang (server : server) (clients : sim_client list) : unit =
  let rec loop i =
    if i < 32 then begin
      let progress = ref false in
      List.iter
        (fun c -> if sync_client_bang server c then progress := true)
        clients;
      if !progress then loop (i + 1)
    end
  in
  loop 0;
  let conns =
    List.filter_map (fun c -> if c.online then Some c.conn else None) clients
  in
  (if conns <> [] then begin
     let online_clients = List.filter (fun c -> c.online) clients in
     let client_block_uuids =
       List.map
         (fun c ->
           let uuids = active_block_uuids (db_of_conn c.conn) in
           (c.repo, uuids, UuidSet.cardinal uuids))
         online_clients
     in
     let server_uuids = active_block_uuids (db_of_conn server.srv_conn) in
     let server_checksum =
       Db_sync_checksum.recompute_checksum (db_of_conn server.srv_conn)
     in
     let client_sync_states =
       List.map
         (fun c ->
           Wire.Map
             [ kw "repo", Wire.String c.repo
             ; ( kw "pending-count"
               , Wire.Int (List.length (Sync_apply.pending_txs c.repo ())) )
             ; ( kw "local-tx"
               , (match Sync_client_op.get_local_tx c.repo with
                  | Some t -> Wire.Int t
                  | None -> Wire.Nil) )
             ; kw "server-t", Wire.Int server.srv_counter ])
         online_clients
     in
     let checksum_states =
       List.map
         (fun c ->
           ( c.repo
           , Db_sync_checksum.recompute_checksum (db_of_conn c.conn) ))
         online_clients
     in
     let base_uuids =
       match client_block_uuids with
       | (_, u, _) :: _ -> u
       | [] -> UuidSet.empty
     in
     let block_counts =
       List.map (fun (_, _, n) -> n) client_block_uuids
     in
     let block_uuid_diffs =
       List.map
         (fun (repo, uuids, _) ->
           let missing = UuidSet.diff base_uuids uuids in
           let extra = UuidSet.diff uuids base_uuids in
           Wire.Map
             [ kw "repo", Wire.String repo
             ; kw "missing-count", Wire.Int (UuidSet.cardinal missing)
             ; kw "extra-count", Wire.Int (UuidSet.cardinal extra)
             ; ( kw "missing-sample"
               , Wire.List
                   (List.map
                      (fun u -> Wire.Uuid u)
                      (take 5 (UuidSet.elements missing))) )
             ; ( kw "extra-sample"
               , Wire.List
                   (List.map
                      (fun u -> Wire.Uuid u)
                      (take 5 (UuidSet.elements extra))) ) ])
         client_block_uuids
     in
     (if List.length (List.sort_uniq compare block_counts) <> 1 then begin
        Printf.eprintf "[count-diff] %s\n%!"
          (Transit_codec.to_string (Wire.List block_uuid_diffs));
        List.iter
          (fun (repo, uuids, _) ->
             let extras = UuidSet.diff uuids base_uuids in
             let missing = UuidSet.diff base_uuids uuids in
             let dump_uuid u where =
               let db =
                 match where with
                 | `display -> (
                     match
                       List.find_opt (fun c -> c.repo = repo) online_clients
                     with
                     | Some c -> db_of_conn c.conn
                     | None -> db_of_conn server.srv_conn)
                 | `server_conn -> (
                     match Sync_state.server_conn repo with
                     | Some c -> db_of_conn c
                     | None -> db_of_conn server.srv_conn)
               in
               match
                 Datascript.entity db (Lookup_ref ("block/uuid", Uuid u))
               with
               | None ->
                   Printf.eprintf "  uuid %s absent on %s\n%!" u
                     (match where with `display -> "display" | `server_conn -> "server")
               | Some ent ->
                   let page =
                     match Ldb.ref_ent ent "block/page" with
                     | Some p -> (
                         match Datascript.entity_attr p "block/uuid" with
                         | Some (One_value (Uuid pu)) -> pu
                         | _ -> "?")
                     | None -> "NONE"
                   in
                   let deleted =
                     match Ldb.value ent "logseq.property/deleted-at" with
                     | Some _ -> "DELETED"
                     | None -> "live"
                   in
                   let parent =
                     match Ldb.ref_ent ent "block/parent" with
                     | Some p -> (
                         match Datascript.entity_attr p "block/uuid" with
                         | Some (One_value (Uuid pu)) -> pu
                         | _ -> "?")
                     | None -> "none"
                   in
                   Printf.eprintf
                     "  uuid %s %s %s page=%s parent=%s title=%s on %s\n%!" u
                     (if Ldb.built_in ent then "builtin" else "user")
                     deleted page parent
                     (match Ldb.string_value ent "block/title" with
                      | Some s -> String.sub s 0 (min 20 (String.length s))
                      | None -> "NONE")
                     (match where with `display -> "display" | `server_conn -> "server")
             in
             Printf.eprintf " %s extras=%d missing=%d\n%!" repo
               (UuidSet.cardinal extras) (UuidSet.cardinal missing);
             UuidSet.iter (fun u -> dump_uuid u `display; dump_uuid u `server_conn) extras;
             UuidSet.iter (fun u -> dump_uuid u `display; dump_uuid u `server_conn) missing;
             List.iter
               (fun u ->
                  let hits =
                    List.concat_map
                      (fun (stx : server_tx) ->
                         List.filter_map
                           (fun item ->
                              let s = Transit_codec.to_string item in
                              if Ns_util.str_contains s u then
                                Some (Printf.sprintf "t%d:%s" stx.srv_t s)
                              else None)
                           stx.srv_tx)
                      server.srv_txs
                  in
                  let n = List.length hits in
                  let shown =
                    if n <= 10 then hits
                    else take 4 hits @ [ "..." ]
                         @ List.filteri (fun i _ -> i >= n - 4) hits
                  in
                  Printf.eprintf "[journal] %s writes(%d): %s\n%!" u
                    n (String.concat " | " shown))
               (UuidSet.elements (UuidSet.union extras missing)))
          client_block_uuids;
        let sdb = db_of_conn server.srv_conn in
        List.iter
          (fun u ->
             let in_avet =
               Datascript.datoms sdb Avet ~a:"block/uuid" ()
               |> List.of_seq
               |> List.exists (fun (d : datom) ->
                      match d.v with Uuid uu -> uu = u | _ -> false)
             and in_eavt =
               Datascript.datoms sdb Eavt ~a:"block/uuid" ()
               |> List.of_seq
               |> List.exists (fun (d : datom) ->
                      match d.v with Uuid uu -> uu = u | _ -> false)
             and n_avet =
               List.length
                 (List.of_seq
                    (Datascript.datoms sdb Avet ~a:"block/uuid" ()))
             and n_eavt =
               List.length
                 (List.of_seq
                    (Datascript.datoms sdb Eavt ~a:"block/uuid" ()))
             in
             Printf.eprintf "[server-idx] %s avet=%b eavt=%b (avet=%d eavt=%d)\n%!"
               u in_avet in_eavt n_avet n_eavt;
             Printf.eprintf "[server-ent] %s -> %s\n%!" u
               (match
                  Outliner_op.entity_of_uuid (Conn.db server.srv_conn) u
                with
                | Some e ->
                    let uuid_v =
                      match Datascript.entity_attr e "block/uuid" with
                      | Some (One_value (Uuid _)) -> "Uuid"
                      | Some (One_value (String _)) -> "String"
                      | Some (One_value (Ref _)) -> "Ref"
                      | Some _ -> "other"
                      | None -> "NONE"
                    in
                    Printf.sprintf
                      "id=%d title=%s builtin=%b deleted=%s page=%s parent=%s uuid_v=%s"
                      e.id
                      (match Ldb.string_value e "block/title" with
                       | Some s -> s
                       | None -> "NONE")
                      (Ldb.built_in e)
                      (match Ldb.value e "logseq.property/deleted-at" with
                       | Some _ -> "DELETED"
                       | None -> "live")
                      (match Ldb.ref_ent e "block/page" with
                       | Some p -> (
                           match Datascript.entity_attr p "block/uuid" with
                           | Some (One_value (Uuid pu)) -> pu
                           | _ -> "?")
                       | None -> "NONE")
                      (match Ldb.ref_ent e "block/parent" with
                       | Some p -> (
                           match Datascript.entity_attr p "block/uuid" with
                           | Some (One_value (Uuid pu)) -> pu
                           | _ -> "?")
                       | None -> "NONE")
                      uuid_v
                | None -> "ABSENT"))
          (UuidSet.elements
             (UuidSet.union
                (UuidSet.diff server_uuids base_uuids)
                (UuidSet.diff base_uuids server_uuids)));
        Printf.eprintf "[count-diff-server] server=%d missing=%s extra=%s\n%!"
          (UuidSet.cardinal server_uuids)
          (Transit_codec.to_string
             (Wire.List
                (List.map
                   (fun u -> Wire.Uuid u)
                   (take 10
                      (UuidSet.elements
                         (UuidSet.diff base_uuids server_uuids))))))
          (Transit_codec.to_string
             (Wire.List
                (List.map
                   (fun u -> Wire.Uuid u)
                   (take 10
                      (UuidSet.elements
                         (UuidSet.diff server_uuids base_uuids))))));
        raise
          (Dispatcher.Exn_info
             ( "blocks count not equal after sync"
             , [ ( kw "block-counts"
                 , Wire.List (List.map (fun n -> Wire.Int n) block_counts) )
               ; ( kw "clients"
                 , Wire.List
                     (List.map
                        (fun (repo, _, n) ->
                          Wire.Map
                            [ kw "repo", Wire.String repo
                            ; kw "datoms-count", Wire.Int n ])
                        client_block_uuids) )
               ; ( kw "checksums"
                 , Wire.List
                     (List.map
                        (fun (repo, sum) ->
                          Wire.Map
                            [ kw "repo", Wire.String repo
                            ; kw "checksum", Wire.String sum ])
                        checksum_states) )
               ; kw "sync-states", Wire.List client_sync_states
               ; ( kw "server"
                 , Wire.Map
                     [ kw "datoms-count", Wire.Int (UuidSet.cardinal server_uuids)
                     ; kw "checksum", Wire.String server_checksum
                     ; ( kw "missing-from-a"
                       , Wire.List
                           (List.map
                              (fun u -> Wire.Uuid u)
                              (take 5
                                 (UuidSet.elements
                                    (UuidSet.diff base_uuids server_uuids)))) )
                     ; ( kw "extra-vs-a"
                       , Wire.List
                           (List.map
                              (fun u -> Wire.Uuid u)
                              (take 5
                                 (UuidSet.elements
                                    (UuidSet.diff server_uuids base_uuids)))) ) ] )
               ; kw "block-uuid-diffs", Wire.List block_uuid_diffs ] ))
       end);
     (if
        List.length
          (List.sort_uniq compare
             (server_checksum :: List.map snd checksum_states))
        <> 1
      then
        let client_attrs =
          List.map
            (fun c -> (c.repo, block_attr_map (db_of_conn c.conn)))
            online_clients
        in
        let base_attrs =
          match client_attrs with (_, a) :: _ -> a | [] -> UuidMap.empty
        in
        let server_attrs = block_attr_map (db_of_conn server.srv_conn) in
        let attr_diffs =
          List.map
            (fun (repo, attrs) ->
              let missing, extra = map_diff base_attrs attrs in
              Wire.Map
                [ kw "repo", Wire.String repo
                ; kw "missing-sample", wire_of_uuid_attrs (take 5 missing)
                ; kw "extra-sample", wire_of_uuid_attrs (take 5 extra) ])
            client_attrs
        in
        let server_missing, server_extra = map_diff base_attrs server_attrs in
        let client_checksum_maps =
          List.map
            (fun c -> (c.repo, checksum_entity_map (db_of_conn c.conn)))
            online_clients
        in
        let base_checksum_attrs =
          match client_checksum_maps with
          | (_, a) :: _ -> a
          | [] -> UuidMap.empty
        in
        let server_checksum_attrs =
          checksum_entity_map (db_of_conn server.srv_conn)
        in
        let checksum_attr_diffs =
          List.map
            (fun (repo, attrs) ->
              let missing, extra = map_diff base_checksum_attrs attrs in
              Wire.Map
                [ kw "repo", Wire.String repo
                ; kw "missing-sample", wire_of_uuid_attrs (take 5 missing)
                ; kw "extra-sample", wire_of_uuid_attrs (take 5 extra) ])
            client_checksum_maps
        in
        let server_checksum_missing, server_checksum_extra =
          map_diff base_checksum_attrs server_checksum_attrs
        in
        let payload =
          [ ( kw "checksums"
                 , Wire.List
                     (List.map
                        (fun (repo, sum) ->
                          Wire.Map
                            [ kw "repo", Wire.String repo
                            ; kw "checksum", Wire.String sum ])
                        checksum_states) )
               ; kw "sync-states", Wire.List client_sync_states
               ; kw "attr-diffs", Wire.List attr_diffs
               ; kw "checksum-attr-diffs", Wire.List checksum_attr_diffs
               ; ( kw "server"
                 , Wire.Map
                     [ kw "checksum", Wire.String server_checksum
                     ; kw "missing-sample", wire_of_uuid_attrs (take 5 server_missing)
                     ; kw "extra-sample", wire_of_uuid_attrs (take 5 server_extra)
                     ; ( kw "checksum-missing-sample"
                       , wire_of_uuid_attrs (take 5 server_checksum_missing) )
                     ; ( kw "checksum-extra-sample"
                       , wire_of_uuid_attrs (take 5 server_checksum_extra) ) ] )
               ]
        in
        (let diverged_uuids =
               List.concat_map
                 (fun (repo, attrs) ->
                    let missing, extra =
                      map_diff base_checksum_attrs attrs
                    in
                    List.map fst (take 5 (missing @ extra)))
                 client_checksum_maps
             in
             (* for each diverged uuid, dump its journal writes so the
                last-write winner is visible per replica *)
             List.iter
               (fun u ->
                  let hits =
                    List.concat_map
                      (fun (stx : server_tx) ->
                         List.filter_map
                           (fun item ->
                              let s = Transit_codec.to_string item in
                              if Ns_util.str_contains s u
                              then Some (Printf.sprintf "t%d:%s" stx.srv_t s)
                              else None)
                           stx.srv_tx)
                      server.srv_txs
                  in
                  let n = List.length hits in
                  let shown =
                    if n <= 12 then hits
                    else take 6 hits @ [ "..." ]
                         @ List.filteri (fun i _ -> i >= n - 6) hits
                  in
                  Printf.eprintf "[journal] %s writes(%d): %s\n%!" u
                    n (String.concat " | " shown))
               diverged_uuids);
        raise
          (Dispatcher.Exn_info ("checksums not equal after sync", payload))
        )
   end)

(* cljs sync-until-idle! *)
let sync_until_idle_bang ?upload (server : server) (clients : sim_client list)
    (max_rounds : int) : int =
  let rec loop i =
    if i < max_rounds then begin
      let progress = ref false in
      List.iter
        (fun c -> if sync_client_bang ?upload server c then progress := true)
        clients;
      if !progress then loop (i + 1) else i
    end else i
  in
  loop 0

(* ---------- cljs db-issues ---------- *)

type issue = { issue_type : string; issue_uuid : string }

let db_issues (db : db) : issue list =
  let blocks =
    List.filter_map
      (fun eid -> Datascript.entity db (Entity_id eid))
      (result_eids
         (Datascript.q_string db
            "[:find [?e ...] :where [?e :block/uuid] [?e :block/page]]"))
  in
  let uuid e = ent_uuid e in
  let missing_parents =
    List.filter_map
      (fun e ->
        match Ldb.ref_ent e "block/parent" with
        | None ->
            Some { issue_type = "missing-parent"; issue_uuid = uuid_of e }
        | Some _ -> None)
      blocks
  in
  let missing_pages =
    List.filter_map
      (fun e ->
        match Ldb.ref_ent e "block/page" with
        | None ->
            Some { issue_type = "missing-page"; issue_uuid = uuid_of e }
        | Some _ -> None)
      blocks
  in
  let page_mismatches =
    List.filter_map
      (fun e ->
        let parent = Ldb.ref_ent e "block/parent" in
        let page = Ldb.ref_ent e "block/page" in
        let expected =
          match parent with
          | Some p -> Some (if is_page p then p else (match Ldb.ref_ent p "block/page" with Some x -> x | None -> p))
          | None -> None
        in
        match parent, page, expected with
        | Some _, Some pg, Some exp ->
            if ent_uuid exp <> ent_uuid pg then
              Some { issue_type = "page-mismatch"; issue_uuid = uuid_of e }
            else None
        | _ -> None)
      blocks
  in
  let cycles =
    List.filter_map
      (fun e ->
        let start = uuid e in
        let rec walk current seen steps =
          if steps >= 200 then true
          else
            match Ldb.ref_ent current "block/parent" with
            | None -> false
            | Some next_ent -> (
                match uuid next_ent with
                | Some next_uuid when List.mem next_uuid seen -> true
                | Some next_uuid ->
                    walk next_ent (next_uuid :: seen) (steps + 1)
                | None -> false)
        in
        let is_cycle =
          match start with
          | Some s -> walk e [ s ] 0
          | None -> walk e [] 0
        in
        if is_cycle then
          Some { issue_type = "cycle"; issue_uuid = uuid_of e }
        else None)
      blocks
  in
  missing_parents @ missing_pages @ page_mismatches @ cycles

(* ---------- cljs sim default property / classes ---------- *)

let sim_default_property_title = "Sim Default Property"

let sim_default_property_schema : Wire.t =
  edn_wire
    "{:logseq.property/type :default :db/cardinality :db.cardinality/one}"

let find_property_by_title (db : db) (title : string) : entity option =
  match
    result_eids
      (Datascript.q_string db
         "[:find [?e ...] :in $ ?title :where [?e :block/title ?title] \
          [?e :block/tags :logseq.class/Property]]"
         ~inputs:[ Arg_scalar (Result_value (String title)) ])
  with
  | eid :: _ -> Datascript.entity db (Entity_id eid)
  | [] -> None

let ensure_property_bang conn (title : string) (schema : Wire.t) : entity option =
  match find_property_by_title (db_of_conn conn) title with
  | Some e -> Some e
  | None ->
      ignore
        (apply_ops_bang conn
           (edn_wire
              (Printf.sprintf
                 "[[:upsert-property [nil %s {:property-name %s}]]]"
                 (Ds_wire.edn_of_transit schema) (qstr title)))
           (Wire.Map []));
      find_property_by_title (db_of_conn conn) title

let user_classes (db : db) : entity list =
  List.filter_map
    (fun eid -> Datascript.entity db (Entity_id eid))
    (result_eids
       (Datascript.q_string db
          "[:find [?e ...] :where [?e :block/tags :logseq.class/Tag] \
           [?e :block/uuid]]"))
  |> List.filter (fun e -> not (Ldb.built_in e))

let ensure_class_bang (rng : unit -> float) conn : entity option =
  match rand_nth_bang rng (user_classes (db_of_conn conn)) with
  | Some e -> Some e
  | None ->
      let title = Printf.sprintf "Class-%d" (rand_int_bang rng 1000000) in
      let class_uuid = rng_uuid rng in
      page_create conn title ~uuid:class_uuid ~class_:true ();
      ent_at_uuid (db_of_conn conn) class_uuid

(* ---------- sim state ---------- *)

(* cljs {:pages #{} :blocks #{}} — insertion-ordered lists (see header). *)
type sim_state = { mutable pages : string list; mutable blocks : string list }

let new_state base_uuid : sim_state = { pages = [ base_uuid ]; blocks = [] }

let set_add l u = if List.mem u l then l else l @ [ u ]
let set_remove l u = List.filter (fun x -> x <> u) l

(* ---------- typed property pool ----------

   The chaos driver upserts these specs by title on every client, so
   the same db/ident lands everywhere — covering number, checkbox,
   date (journal ref), node (entity ref), url, and card-many
   add/replace on top of the original default-text property. *)
type sim_property_spec =
  { sp_title : string
  ; sp_schema : Wire.t
  ; sp_type : string (* default | number | checkbox | url | date | node *)
  ; sp_many : bool }

let sim_property_specs : sim_property_spec list =
  [ { sp_title = sim_default_property_title
    ; sp_schema = sim_default_property_schema
    ; sp_type = "default"
    ; sp_many = false }
  ; { sp_title = "Sim Number"
    ; sp_schema =
        edn_wire
          "{:logseq.property/type :number :db/cardinality \
           :db.cardinality/one}"
    ; sp_type = "number"
    ; sp_many = false }
  ; { sp_title = "Sim Checkbox"
    ; sp_schema =
        edn_wire
          "{:logseq.property/type :checkbox :db/cardinality \
           :db.cardinality/one}"
    ; sp_type = "checkbox"
    ; sp_many = false }
  ; { sp_title = "Sim Url"
    ; sp_schema =
        edn_wire
          "{:logseq.property/type :url :db/cardinality \
           :db.cardinality/one}"
    ; sp_type = "url"
    ; sp_many = false }
  ; { sp_title = "Sim Date"
    ; sp_schema =
        edn_wire
          "{:logseq.property/type :date :db/cardinality \
           :db.cardinality/one}"
    ; sp_type = "date"
    ; sp_many = false }
  ; { sp_title = "Sim Node"
    ; sp_schema =
        edn_wire
          "{:logseq.property/type :node :db/cardinality \
           :db.cardinality/one}"
    ; sp_type = "node"
    ; sp_many = false }
  ; { sp_title = "Sim Many Text"
    ; sp_schema =
        edn_wire
          "{:logseq.property/type :default :db/cardinality \
           :db.cardinality/many}"
    ; sp_type = "default"
    ; sp_many = true }
  ; { sp_title = "Sim Many Node"
    ; sp_schema =
        edn_wire
          "{:logseq.property/type :node :db/cardinality \
           :db.cardinality/many}"
    ; sp_type = "node"
    ; sp_many = true } ]

let sim_pick_property_bang (rng : unit -> float) conn
    : (sim_property_spec * entity) option =
  match rand_nth_bang rng sim_property_specs with
  | Some spec -> (
      match ensure_property_bang conn spec.sp_title spec.sp_schema with
      | Some property -> Some (spec, property)
      | None -> None)
  | None -> None

(* journal pages get deterministic uuids (gen_journal_page_uuid day),
   so every client that creates the same day converges on one entity —
   and the date property type accepts journal-page eids as values *)
let sim_journal_page_bang (rng : unit -> float) conn : entity option =
  let day = 20260100 + 1 + rand_int_bang rng 28 in
  match Ldb.get_journal_page_by_day (db_of_conn conn) day with
  | (Some _ as e) -> e
  | None ->
      page_create conn
        (Outliner_page.journal_title_of_int day
           Outliner_page.default_journal_title_formatter)
        ~journal:true ();
      Ldb.get_journal_page_by_day (db_of_conn conn) day

(* a wire value acceptable to set-block-property/batch-set-property
   for the given spec; Wire.Nil on failure (the op then records
   nothing) *)
let sim_spec_value (rng : unit -> float) conn (state : sim_state)
    (spec : sim_property_spec) : Wire.t =
  let db = db_of_conn conn in
  match spec.sp_type with
  | "checkbox" -> Wire.Bool (rand_int_bang rng 2 = 0)
  | "number" -> Wire.String (string_of_int (rand_int_bang rng 100000))
  | "url" ->
      Wire.String
        (Printf.sprintf "https://example.com/%d" (rand_int_bang rng 1000000))
  | "date" -> (
      match sim_journal_page_bang rng conn with
      | Some j -> Wire.Int j.id
      | None -> Wire.Nil)
  | "node" -> (
      let targets =
        existing_entities db state.pages @ existing_blocks db state.blocks
      in
      match rand_nth_bang rng targets with
      | Some t -> Wire.Int t.id
      | None -> Wire.Nil)
  | _ ->
      Wire.String
        (Printf.sprintf "prop-value-%d" (rand_int_bang rng 1000000))

(* card-many: a scalar adds one element, a sequential value replaces
   the whole set — alternate so both code paths run *)
let sim_spec_wire_value (rng : unit -> float) conn (state : sim_state)
    (spec : sim_property_spec) : Wire.t =
  if spec.sp_many && rand_int_bang rng 3 = 0 then
    Wire.List
      [ sim_spec_value rng conn state spec
      ; sim_spec_value rng conn state spec ]
  else sim_spec_value rng conn state spec

(* block titles that sometimes carry [[page refs]], [[journal refs]]
   or #tags — exercises title-driven ref/tag sync *)
let sim_random_title (rng : unit -> float) conn (state : sim_state)
    (block : entity) : string =
  let db = db_of_conn conn in
  let base = Printf.sprintf "title-%d" block.id in
  match rand_int_bang rng 10 with
  | 0 | 1 -> (
      match rand_nth_bang rng (existing_entities db state.pages) with
      | Some page -> (
          match ent_title_value page with
          | Some t -> Printf.sprintf "%s [[%s]]" base t
          | None -> base)
      | None -> base)
  | 2 -> (
      match rand_nth_bang rng (user_classes db) with
      | Some tag -> (
          match ent_title_value tag with
          | Some t -> Printf.sprintf "%s #%s" base t
          | None -> base)
      | None -> base)
  | 3 ->
      let day = 20260100 + 1 + rand_int_bang rng 28 in
      Printf.sprintf "%s [[%s]]" base
        (Outliner_page.journal_title_of_int day
           Outliner_page.default_journal_title_formatter)
  | _ -> base

(* ---------- sim ops ---------- *)

(* cljs op-* fns; results are cljs-map-like assoc lists with "op" key. *)
type op_result = (string * Wire.t) list

let op_create_page rng conn state gen_uuid : op_result option =
  let uuid =
    match gen_uuid with Some f -> f () | None -> Uuid_gen.uuid ()
  in
  let title = Printf.sprintf "Page-%d" (rand_int_bang rng 1000000) in
  create_page_bang conn title uuid;
  state.pages <- set_add state.pages uuid;
  Some [ "op", kw "create-page"; "uuid", Wire.Uuid uuid; "title", Wire.String title ]

let op_delete_page rng conn (base_uuid : string option) state : op_result option =
  let db = db_of_conn conn in
  let pages =
    List.filter
      (fun e ->
        match base_uuid with
        | Some bu -> ent_uuid e <> Some bu
        | None -> true)
      (existing_entities db state.pages)
  in
  match rand_nth_bang rng pages with
  | Some page -> (
      match ent_uuid page with
      | Some u ->
          delete_page_bang conn u;
          state.pages <- set_remove state.pages u;
          Some [ "op", kw "delete-page"; "uuid", Wire.Uuid u ]
      | None -> None)
  | None -> None

let op_create_block rng conn state (base_uuid : string option) gen_uuid : op_result option =
  let db = db_of_conn conn in
  let pages =
    existing_entities db state.pages
    @ (match base_uuid with
       | Some bu ->
           List.filter_map
             (fun uuid -> if uuid = bu then ent_at_uuid db uuid else None)
             [ bu ]
       | None -> [])
  in
  let blocks = existing_blocks db state.blocks in
  let parents = pages @ blocks in
  match rand_nth_bang rng parents with
  | Some parent -> (
      match ent_uuid parent with
      | Some parent_uuid when is_page parent || Ldb.ref_ent parent "block/page" <> None -> (
          match ent_at_uuid db parent_uuid with
          | Some parent' ->
              let uuid =
                match gen_uuid with
                | Some f -> f ()
                | None -> Uuid_gen.uuid ()
              in
              create_block_bang conn parent' "" uuid;
              state.blocks <- set_add state.blocks uuid;
              Some
                [ "op", kw "create-block"
                ; "uuid", Wire.Uuid uuid
                ; "parent", Wire.Uuid parent_uuid ]
          | None -> None)
      | _ -> None)
  | None -> None

let ensure_random_block rng conn state (base_uuid : string option) gen_uuid : entity option =
  match rand_nth_bang rng (existing_blocks (db_of_conn conn) state.blocks) with
  | Some e -> Some e
  | None -> (
      match op_create_block rng conn state base_uuid gen_uuid with
      | Some result -> (
          match List.assoc_opt "uuid" result with
          | Some (Wire.Uuid u) -> ent_at_uuid (db_of_conn conn) u
          | _ -> None)
      | None -> None)

let op_update_title rng conn state (_base_uuid : string option) : op_result option =
  let db = db_of_conn conn in
  let ents = existing_entities db state.blocks in
  match rand_nth_bang rng ents with
  | Some ent -> (
      match ent_at_uuid db (ent_uuid_exn ent) with
      | Some block when not (is_page block) ->
          let uuid = ent_uuid_exn block in
          let new_title = sim_random_title rng conn state block in
          update_title_bang conn uuid new_title;
          Some
            [ "op", kw "update-title"
            ; "uuid", Wire.Uuid uuid
            ; "title", Wire.String new_title ]
      | _ -> None)
  | None -> None

let op_save_block rng conn state (base_uuid : string option) : op_result option =
  match op_update_title rng conn state base_uuid with
  | Some result ->
      Some (("op", kw "save-block") :: List.remove_assoc "op" result)
  | None -> None

(* ---------- extended user-op coverage ----------

   tag add/remove, collapse toggle, journal-page creation, and typed
   property values — all go through the same apply-ops! path as real
   user ops so the pending queue sees the verbatim txs users produce. *)

let op_tag_add rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match ensure_random_block rng conn state base_uuid gen_uuid with
  | Some block -> (
      match ensure_class_bang rng conn with
      | Some tag -> (
          try
            ignore
              (apply_ops_bang conn
                 (edn_wire
                    (Printf.sprintf
                       "[[:batch-set-property [[%d] :block/tags %d {}]]]"
                       block.id tag.id))
                 (Wire.Map []));
            Some
              [ "op", kw "tag-add"
              ; "uuid", Wire.Uuid (ent_uuid_exn block)
              ; "tag", Wire.Uuid (ent_uuid_exn tag) ]
          with _ -> None)
      | None -> None)
  | None -> None

let op_tag_remove rng conn state (_base_uuid : string option) : op_result option =
  let db = db_of_conn conn in
  let tagged =
    List.filter
      (fun b -> Ldb.ref_ents b "block/tags" <> [])
      (existing_blocks db state.blocks)
  in
  match rand_nth_bang rng tagged with
  | Some block -> (
      match rand_nth_bang rng (Ldb.ref_ents block "block/tags") with
      | Some tag -> (
          try
            ignore
              (apply_ops_bang conn
                 (edn_wire
                    (Printf.sprintf
                       "[[:batch-delete-property-value [[%d] :block/tags %d]]]"
                       block.id tag.id))
                 (Wire.Map []));
            Some
              [ "op", kw "tag-remove"
              ; "uuid", Wire.Uuid (ent_uuid_exn block)
              ; "tag", Wire.Uuid (ent_uuid_exn tag) ]
          with _ -> None)
      | None -> None)
  | None -> None

let op_collapse_expand rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match ensure_random_block rng conn state base_uuid gen_uuid with
  | Some block -> (
      match ent_uuid block with
      | Some u ->
          let expand = rand_int_bang rng 4 = 0 in
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:collapse-expand-blocks [[{:block/uuid %s \
                         :block/collapsed? %s}]] nil]]"
                        (uuid_lit u)
                        (if expand then "false" else "true")))
                  (Wire.Map []));
             Some
               [ "op", kw "collapse-expand-blocks"
               ; "uuid", Wire.Uuid u
               ; "expanded?", Wire.Bool expand ]
           with _ -> None)
      | None -> None)
  | None -> None

let op_create_journal_page rng conn _state : op_result option =
  match sim_journal_page_bang rng conn with
  | Some page ->
      Some
        [ "op", kw "create-journal-page"
        ; "uuid", Wire.Uuid (ent_uuid_exn page) ]
  | None -> None

(* delete one element of a card-many property on a block that actually
   holds it — the cljs delete-property-value path on a many set *)
let op_delete_many_property_value rng conn state : op_result option =
  match
    rand_nth_bang rng
      (List.filter (fun s -> s.sp_many) sim_property_specs)
  with
  | Some spec -> (
      match ensure_property_bang conn spec.sp_title spec.sp_schema with
      | Some property -> (
          match Ldb.ident_of property with
          | Some ident ->
              let holders =
                List.filter
                  (fun b -> Ldb.values b ident <> [])
                  (existing_blocks (db_of_conn conn) state.blocks)
              in
              (match rand_nth_bang rng holders with
               | Some block -> (
                   match rand_nth_bang rng (Ldb.values block ident) with
                   | Some v ->
                       let value_wire =
                         match v with
                         | Ref id -> Wire.Int id
                         | _ -> Ds_wire.transit_of_value v
                       in
                       (try
                          ignore
                            (apply_ops_bang conn
                               (edn_wire
                                  (Printf.sprintf
                                     "[[:delete-property-value [%d %s %s]]]"
                                     block.id ident
                                     (Ds_wire.edn_of_transit value_wire)))
                               (Wire.Map []));
                          Some
                            [ "op", kw "delete-property-value"
                            ; "uuid", Wire.Uuid (ent_uuid_exn block)
                            ; "property", kw ident
                            ; "value", value_wire ]
                        with _ -> None)
                   | None -> None)
               | None -> None)
          | None -> None)
      | None -> None)
  | None -> None

let op_insert_blocks rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match op_create_block rng conn state base_uuid gen_uuid with
  | Some result ->
      Some (("op", kw "insert-blocks") :: List.remove_assoc "op" result)
  | None -> None

let op_move_block rng conn state (base_uuid : string option) : op_result option =
  let db = db_of_conn conn in
  let block = rand_nth_bang rng (existing_blocks db state.blocks) in
  let parents =
    existing_entities db state.pages
    @ existing_blocks db state.blocks
    @ (match base_uuid with
       | Some bu ->
           List.filter_map
             (fun uuid -> if uuid = bu then ent_at_uuid db uuid else None)
             [ bu ]
       | None -> [])
  in
  let parent = rand_nth_bang rng parents in
  match block, parent with
  | Some b, Some p -> (
      match ent_uuid b, ent_uuid p with
      | Some bu, Some pu when bu <> pu ->
          move_block_bang conn bu pu;
          Some
            [ "op", kw "move-block"
            ; "uuid", Wire.Uuid bu
            ; "parent", Wire.Uuid pu ]
      | _ -> None)
  | _ -> None

let op_move_blocks rng conn state (base_uuid : string option) : op_result option =
  match op_move_block rng conn state base_uuid with
  | Some result ->
      Some (("op", kw "move-blocks") :: List.remove_assoc "op" result)
  | None -> None

let op_move_blocks_up_down rng conn state : op_result option =
  let db = db_of_conn conn in
  let block = rand_nth_bang rng (existing_blocks db state.blocks) in
  let up = rand_int_bang rng 2 = 0 in
  match block with
  | Some b -> (
      try
        Outliner_core.move_blocks_up_down_conn conn [ b ] up;
        Some
          [ "op", kw "move-blocks-up-down"
          ; "uuid", Wire.Uuid (ent_uuid_exn b)
          ; "up?", Wire.Bool up ]
      with _ -> None)
  | None -> None

let op_indent_outdent_blocks rng conn state : op_result option =
  let db = db_of_conn conn in
  let blocks = existing_blocks db state.blocks in
  let indent = rand_int_bang rng 2 = 0 in
  let candidates =
    if indent then
      (* Indent requires a left sibling. *)
      List.filter
        (fun b -> Option.is_some (Ldb.get_left_sibling b))
        blocks
    else
      (* Avoid picking top-level page children for outdent. *)
      List.filter
        (fun b ->
          match Ldb.ref_ent b "block/parent" with
          | Some parent ->
              Option.is_some (Ldb.ref_ent parent "block/parent")
          | None -> false)
        blocks
  in
  match rand_nth_bang rng candidates with
  | Some b -> (
      try
        Outliner_core.indent_outdent_blocks_conn conn [ b ] indent [];
        Some
          [ "op", kw "indent-outdent-blocks"
          ; "uuid", Wire.Uuid (ent_uuid_exn b)
          ; "indent?", Wire.Bool indent ]
      with _ -> None)
  | None -> None

let op_delete_block rng conn state : op_result option =
  let db = db_of_conn conn in
  match rand_nth_bang rng (existing_blocks db state.blocks) with
  | Some block -> (
      match ent_uuid block with
      | Some u ->
          if Option.is_some (ent_at_uuid (db_of_conn conn) u) then begin
            delete_block_bang conn u;
            state.blocks <- set_remove state.blocks u;
            Some [ "op", kw "delete-block"; "uuid", Wire.Uuid u ]
          end else None
      | None -> None)
  | None -> None

let op_delete_blocks rng conn state : op_result option =
  match op_delete_block rng conn state with
  | Some result ->
      Some (("op", kw "delete-blocks") :: List.remove_assoc "op" result)
  | None -> None

let op_rename_page rng conn state (base_uuid : string option) : op_result option =
  let db = db_of_conn conn in
  let pages =
    List.filter
      (fun e ->
        match base_uuid with
        | Some bu -> ent_uuid e <> Some bu
        | None -> true)
      (existing_entities db state.pages)
  in
  match rand_nth_bang rng pages with
  | Some page -> (
      match ent_uuid page with
      | Some page_uuid ->
          let new_title =
            Printf.sprintf "Renamed-%d" (rand_int_bang rng 1000000)
          in
          (try
             ignore
               (Outliner_core.save_block_conn conn
                  [ ("block/uuid", Uuid page_uuid)
                  ; ("block/title", String new_title) ]
                  Outliner_core.default_save_opts []);
             Some
               [ "op", kw "rename-page"
               ; "uuid", Wire.Uuid page_uuid
               ; "title", Wire.String new_title ]
           with _ -> None)
      | None -> None)
  | None -> None

let op_toggle_reaction rng conn state : op_result option =
  let db = db_of_conn conn in
  match rand_nth_bang rng (existing_blocks db state.blocks) with
  | Some block -> (
      match ent_uuid block with
      | Some block_uuid ->
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:toggle-reaction [%s \"+1\" nil]]]"
                        (uuid_lit block_uuid)))
                  (Wire.Map []));
             Some
               [ "op", kw "toggle-reaction"
               ; "uuid", Wire.Uuid block_uuid
               ; "emoji", Wire.String "+1" ]
           with _ -> None)
      | None -> None)
  | None -> None

let op_transact rng conn state : op_result option =
  let db = db_of_conn conn in
  match rand_nth_bang rng (existing_blocks db state.blocks) with
  | Some block -> (
      match ent_uuid block with
      | Some uuid ->
          let new_title =
            Printf.sprintf "tx-title-%d" (rand_int_bang rng 1000000)
          in
          ignore
            (Db_transact.transact conn
               [ Wire.List
                   [ kw "db/add"
                   ; Wire.List [ kw "block/uuid"; Wire.Uuid uuid ]
                   ; kw "block/title"
                   ; Wire.String new_title ] ]
               []);
          Some
            [ "op", kw "transact"
            ; "uuid", Wire.Uuid uuid
            ; "title", Wire.String new_title ]
      | None -> None)
  | None -> None

let op_upsert_property rng conn : op_result option =
  let title, schema =
    match rand_nth_bang rng sim_property_specs with
    | Some spec -> (spec.sp_title, spec.sp_schema)
    | None -> (sim_default_property_title, sim_default_property_schema)
  in
  let existing = find_property_by_title (db_of_conn conn) title in
  ignore
    (apply_ops_bang conn
       (edn_wire
          (Printf.sprintf "[[:upsert-property [%s %s {:property-name %s}]]]"
             (match existing with
              | Some e ->
                  (match Ldb.ident_of e with
                   | Some ident -> ":" ^ ident
                   | None -> "nil")
              | None -> "nil")
             (Ds_wire.edn_of_transit schema)
             (qstr title)))
       (Wire.Map []));
  match find_property_by_title (db_of_conn conn) title with
  | Some property ->
      Some
        [ "op", kw "upsert-property"
        ; ( "property"
          , (match Ldb.ident_of property with
             | Some ident -> kw ident
             | None -> Wire.Nil) ) ]
  | None -> None

(* cljs pick-settable-property-input *)
let pick_settable_property_input rng conn (property : entity)
    (value_prefix : string) : Wire.t * Wire.t =
  let property =
    match Ldb.ent_of_id (db_of_conn conn) property.id with
    | Some p -> p
    | None -> property
  in
  let closed_values =
    Ldb.ref_ents property "block/_closed-value-property"
  in
  match closed_values with
  | _ :: _ ->
      let v = Option.get (rand_nth_bang rng closed_values) in
      (Wire.Int v.id, Wire.Map [ (kw "entity-id?", Wire.Bool true) ])
  | [] ->
      ( Wire.String
          (Printf.sprintf "%s-%d" value_prefix (rand_int_bang rng 1000000))
      , Wire.Map [] )

let op_set_block_property rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match ensure_random_block rng conn state base_uuid gen_uuid with
  | Some block -> (
      match sim_pick_property_bang rng conn with
      | Some (spec, property) ->
          let value, _options =
            if spec.sp_type = "default" then
              pick_settable_property_input rng conn property "prop-value"
            else
              (sim_spec_wire_value rng conn state spec, Wire.Map [])
          in
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:set-block-property [%d %s %s]]]"
                        block.id
                        (match Ldb.ident_of property with
                         | Some i -> ":" ^ i
                         | None -> "nil")
                        (Ds_wire.edn_of_transit value)))
                  (Wire.Map []));
             Some
               [ "op", kw "set-block-property"
               ; "uuid", Wire.Uuid (ent_uuid_exn block)
               ; ( "property"
                 , (match Ldb.ident_of property with
                    | Some i -> kw i
                    | None -> Wire.Nil) )
               ; "value", value ]
           with _ -> None)
      | None -> None)
  | None -> None

let op_remove_block_property rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match ensure_random_block rng conn state base_uuid gen_uuid with
  | Some block -> (
      match sim_pick_property_bang rng conn with
      | Some (spec, property) ->
          let value, _options =
            if spec.sp_type = "default" then
              pick_settable_property_input rng conn property "remove-prop"
            else
              (sim_spec_wire_value rng conn state spec, Wire.Map [])
          in
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:set-block-property [%d %s %s]]]"
                        block.id
                        (match Ldb.ident_of property with
                         | Some i -> ":" ^ i
                         | None -> "nil")
                        (Ds_wire.edn_of_transit value)))
                  (Wire.Map []));
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:remove-block-property [%d %s]]]"
                        block.id
                        (match Ldb.ident_of property with
                         | Some i -> ":" ^ i
                         | None -> "nil")))
                  (Wire.Map []));
             Some
               [ "op", kw "remove-block-property"
               ; "uuid", Wire.Uuid (ent_uuid_exn block)
               ; ( "property"
                 , (match Ldb.ident_of property with
                    | Some i -> kw i
                    | None -> Wire.Nil) ) ]
           with _ -> None)
      | None -> None)
  | None -> None

(* cljs create-property-text-block-with-uuid! *)
let create_property_text_block_with_uuid conn (property_id : int)
    (value : string) (value_uuid : string) : string option =
  ignore
    (apply_ops_bang conn
       (edn_wire
          (Printf.sprintf
             "[[:create-property-text-block [nil %d %s {:new-block-id %s}]]]"
             property_id (qstr value) (uuid_lit value_uuid)))
       (Wire.Map []));
  match ent_at_uuid (db_of_conn conn) value_uuid with
  | Some _ -> Some value_uuid
  | None -> None

let op_create_property_text_block rng conn : op_result option =
  match
    ensure_property_bang conn sim_default_property_title
      sim_default_property_schema
  with
  | Some property ->
      let value =
        Printf.sprintf "value-block-%d" (rand_int_bang rng 1000000)
      in
      (try
         let value_uuid =
           create_property_text_block_with_uuid conn property.id value
             (rng_uuid rng)
         in
         Some
           [ "op", kw "create-property-text-block"
           ; ( "property"
             , (match Ldb.ident_of property with
                | Some i -> kw i
                | None -> Wire.Nil) )
           ; ( "value-uuid"
             , (match value_uuid with
                | Some u -> Wire.Uuid u
                | None -> Wire.Nil) ) ]
       with _ -> None)
  | None -> None

let op_batch_set_property rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match sim_pick_property_bang rng conn with
  | Some (spec, property) -> (
      let blocks =
        List.init 2 (fun _ ->
            ensure_random_block rng conn state base_uuid gen_uuid)
        |> List.filter_map Fun.id
      in
      let blocks =
        List.fold_left
          (fun acc b -> if List.exists (fun x -> x.id = b.id) acc then acc else acc @ [ b ])
          [] blocks
      in
      match blocks with
      | [] -> None
      | _ ->
          let block_ids = List.map (fun b -> b.id) blocks in
          let value, options =
            if spec.sp_type = "default" then
              pick_settable_property_input rng conn property "batch-prop"
            else
              (sim_spec_wire_value rng conn state spec, Wire.Map [])
          in
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:batch-set-property [[%s] %s %s %s]]]"
                        (String.concat " "
                           (List.map string_of_int block_ids))
                        (match Ldb.ident_of property with
                         | Some i -> ":" ^ i
                         | None -> "nil")
                        (Ds_wire.edn_of_transit value)
                        (Ds_wire.edn_of_transit options)))
                  (Wire.Map []));
             Some
               [ "op", kw "batch-set-property"
               ; ( "blocks"
                 , Wire.List
                     (List.map
                        (fun b -> Wire.Uuid (ent_uuid_exn b))
                        blocks) )
               ; ( "property"
                 , (match Ldb.ident_of property with
                    | Some i -> kw i
                    | None -> Wire.Nil) ) ]
           with _ -> None))
  | None -> None

let op_batch_remove_property rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match sim_pick_property_bang rng conn with
  | Some (spec, property) -> (
      match
        Option.bind base_uuid (fun bu -> ent_at_uuid (db_of_conn conn) bu)
      with
      | Some base_page ->
          let new_block () =
            let uuid =
              match gen_uuid with
              | Some f -> f ()
              | None -> Uuid_gen.uuid ()
            in
            let title =
              Printf.sprintf "batch-remove-%d" (rand_int_bang rng 1000000)
            in
            create_block_bang conn base_page title uuid;
            state.blocks <- set_add state.blocks uuid;
            ent_at_uuid (db_of_conn conn) uuid
          in
          let blocks =
            List.init 2 (fun _ -> new_block ()) |> List.filter_map Fun.id
          in
          (match blocks with
           | [] -> None
           | _ ->
               let block_ids = List.map (fun b -> b.id) blocks in
               let value, options =
                 if spec.sp_type = "default" then
                   pick_settable_property_input rng conn property "to-remove"
                 else
                   (sim_spec_wire_value rng conn state spec, Wire.Map [])
               in
               (try
                  ignore
                    (apply_ops_bang conn
                       (edn_wire
                          (Printf.sprintf
                             "[[:batch-set-property [[%s] %s %s %s]]]"
                             (String.concat " "
                                (List.map string_of_int block_ids))
                             (match Ldb.ident_of property with
                              | Some i -> ":" ^ i
                              | None -> "nil")
                             (Ds_wire.edn_of_transit value)
                             (Ds_wire.edn_of_transit options)))
                       (Wire.Map []));
                  ignore
                    (apply_ops_bang conn
                       (edn_wire
                          (Printf.sprintf
                             "[[:batch-remove-property [[%s] %s]]]"
                             (String.concat " "
                                (List.map string_of_int block_ids))
                             (match Ldb.ident_of property with
                              | Some i -> ":" ^ i
                              | None -> "nil")))
                       (Wire.Map []));
                  Some
                    [ "op", kw "batch-remove-property"
                    ; ( "blocks"
                      , Wire.List
                          (List.map
                             (fun b -> Wire.Uuid (ent_uuid_exn b))
                             blocks) )
                    ; ( "property"
                      , (match Ldb.ident_of property with
                         | Some i -> kw i
                         | None -> Wire.Nil) ) ]
                with _ -> None))
      | None -> None)
  | None -> None

let op_class_add_property rng conn : op_result option =
  match ensure_class_bang rng conn with
  | Some class_ -> (
      match
        ensure_property_bang conn sim_default_property_title
          sim_default_property_schema
      with
      | Some property ->
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf "[[:class-add-property [%d %s]]]"
                        class_.id
                        (match Ldb.ident_of property with
                         | Some i -> ":" ^ i
                         | None -> "nil")))
                  (Wire.Map []));
             Some
               [ "op", kw "class-add-property"
               ; "class", Wire.Uuid (ent_uuid_exn class_)
               ; ( "property"
                 , (match Ldb.ident_of property with
                    | Some i -> kw i
                    | None -> Wire.Nil) ) ]
           with _ -> None)
      | None -> None)
  | None -> None

let op_class_remove_property rng conn : op_result option =
  match ensure_class_bang rng conn with
  | Some class_ -> (
      match
        ensure_property_bang conn sim_default_property_title
          sim_default_property_schema
      with
      | Some property ->
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf "[[:class-add-property [%d %s]]]"
                        class_.id
                        (match Ldb.ident_of property with
                         | Some i -> ":" ^ i
                         | None -> "nil")))
                  (Wire.Map []));
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf "[[:class-remove-property [%d %s]]]"
                        class_.id
                        (match Ldb.ident_of property with
                         | Some i -> ":" ^ i
                         | None -> "nil")))
                  (Wire.Map []));
             Some
               [ "op", kw "class-remove-property"
               ; "class", Wire.Uuid (ent_uuid_exn class_)
               ; ( "property"
                 , (match Ldb.ident_of property with
                    | Some i -> kw i
                    | None -> Wire.Nil) ) ]
           with _ -> None)
      | None -> None)
  | None -> None

let op_upsert_closed_value rng conn : op_result option =
  match
    ensure_property_bang conn sim_default_property_title
      sim_default_property_schema
  with
  | Some property ->
      let value = Printf.sprintf "choice-%d" (rand_int_bang rng 1000000) in
      (try
         ignore
           (apply_ops_bang conn
              (edn_wire
                 (Printf.sprintf
                    "[[:upsert-closed-value [%d {:value %s}]]]"
                    property.id (qstr value)))
              (Wire.Map []));
         Some
           [ "op", kw "upsert-closed-value"
           ; ( "property"
             , (match Ldb.ident_of property with
                | Some i -> kw i
                | None -> Wire.Nil) )
           ; "value", Wire.String value ]
       with _ -> None)
  | None -> None

let op_delete_closed_value rng conn : op_result option =
  match
    ensure_property_bang conn sim_default_property_title
      sim_default_property_schema
  with
  | Some property ->
      let value =
        Printf.sprintf "delete-choice-%d" (rand_int_bang rng 1000000)
      in
      (try
         ignore
           (apply_ops_bang conn
              (edn_wire
                 (Printf.sprintf
                    "[[:upsert-closed-value [%d {:value %s}]]]"
                    property.id (qstr value)))
              (Wire.Map []));
         match
           Ldb.ref_ents property "block/_closed-value-property"
         with
         | value_block :: _ ->
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:delete-closed-value [%d %d]]]"
                        property.id value_block.id))
                  (Wire.Map []));
             Some
               [ "op", kw "delete-closed-value"
               ; ( "property"
                 , (match Ldb.ident_of property with
                    | Some i -> kw i
                    | None -> Wire.Nil) )
               ; "value-id", Wire.Int value_block.id ]
         | [] -> None
       with _ -> None)
  | None -> None

let op_add_existing_values_to_closed_values rng conn : op_result option =
  match
    ensure_property_bang conn sim_default_property_title
      sim_default_property_schema
  with
  | Some property ->
      (try
         let value_a =
           Printf.sprintf "existing-a-%d" (rand_int_bang rng 1000000)
         in
         let value_b =
           Printf.sprintf "existing-b-%d" (rand_int_bang rng 1000000)
         in
         let uuid_a =
           create_property_text_block_with_uuid conn property.id value_a
             (rng_uuid rng)
         in
         let uuid_b =
           create_property_text_block_with_uuid conn property.id value_b
             (rng_uuid rng)
         in
         let uuids = List.filter_map Fun.id [ uuid_a; uuid_b ] in
         match uuids with
         | [] -> None
         | _ ->
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:add-existing-values-to-closed-values [%d [%s]]]]"
                        property.id
                        (String.concat " " (List.map uuid_lit uuids))))
                  (Wire.Map []));
             Some
               [ "op", kw "add-existing-values-to-closed-values"
               ; ( "property"
                 , (match Ldb.ident_of property with
                    | Some i -> kw i
                    | None -> Wire.Nil) )
               ; ( "uuids"
                 , Wire.List (List.map (fun u -> Wire.Uuid u) uuids) ) ]
       with _ -> None)
  | None -> None

let op_delete_property_value rng conn state (base_uuid : string option) gen_uuid : op_result option =
  (* half the time delete one element of a card-many user property;
     otherwise set+delete a block/tags class the way the cljs test did *)
  if rand_int_bang rng 2 = 0 then
    op_delete_many_property_value rng conn state
  else
  match ensure_class_bang rng conn with
  | Some class_ -> (
      match ensure_random_block rng conn state base_uuid gen_uuid with
      | Some block ->
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:set-block-property [%d :block/tags %d]]]"
                        block.id class_.id))
                  (Wire.Map []));
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:delete-property-value [%d :block/tags %d]]]"
                        block.id class_.id))
                  (Wire.Map []));
             Some
               [ "op", kw "delete-property-value"
               ; "uuid", Wire.Uuid (ent_uuid_exn block)
               ; "class", Wire.Uuid (ent_uuid_exn class_) ]
           with _ -> None)
      | None -> None)
  | None -> None

let op_batch_delete_property_value rng conn state (base_uuid : string option) gen_uuid : op_result option =
  match ensure_class_bang rng conn with
  | Some class_ -> (
      let blocks =
        List.init 2 (fun _ ->
            ensure_random_block rng conn state base_uuid gen_uuid)
        |> List.filter_map Fun.id
      in
      let blocks =
        List.fold_left
          (fun acc b -> if List.exists (fun x -> x.id = b.id) acc then acc else acc @ [ b ])
          [] blocks
      in
      match blocks with
      | [] -> None
      | _ ->
          let block_ids = List.map (fun b -> b.id) blocks in
          (try
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:batch-set-property [[%s] :block/tags %d {}]]]"
                        (String.concat " "
                           (List.map string_of_int block_ids))
                        class_.id))
                  (Wire.Map []));
             ignore
               (apply_ops_bang conn
                  (edn_wire
                     (Printf.sprintf
                        "[[:batch-delete-property-value [[%s] :block/tags %d]]]"
                        (String.concat " "
                           (List.map string_of_int block_ids))
                        class_.id))
                  (Wire.Map []));
             Some
               [ "op", kw "batch-delete-property-value"
               ; ( "blocks"
                 , Wire.List
                     (List.map
                        (fun b -> Wire.Uuid (ent_uuid_exn b))
                        blocks) )
               ; "class", Wire.Uuid (ent_uuid_exn class_) ]
           with _ -> None))
  | None -> None

(* cljs block-and-descendant-uuids *)
let block_and_descendant_uuids (db : db) (block : entity) : UuidSet.t =
  Ldb.get_block_full_children_ids db block.id
  |> fun ids ->
    List.filter_map
      (fun id ->
        match Datascript.entity db (Entity_id id) with
        | Some e -> ent_uuid e
        | None -> None)
      (block.id :: ids)
  |> List.fold_left (fun s u -> UuidSet.add u s) UuidSet.empty

(* cljs block-tree-preorder *)
let block_tree_preorder (root : entity) : entity list =
  let rec walk (node : entity) : entity list =
    node
    :: List.concat_map walk
         (Ldb.sort_by_order (Ldb.ref_ents node "block/_parent"))
  in
  walk root

(* cljs subvec *)
let sub_list l i j =
  List.filteri (fun idx _ -> idx >= i && idx < j) l

(* cljs random-copied-block-tree *)
let random_copied_block_tree (rng : unit -> float) (source : entity) :
    Wire.t list =
  let nodes = block_tree_preorder source in
  let max_size = max 1 (min 12 (List.length nodes)) in
  let size = 1 + rand_int_bang rng max_size in
  let nodes' = sub_list nodes 0 size in
  let uuid_map = Hashtbl.create 16 in
  List.iter
    (fun node ->
      match ent_uuid node with
      | Some u -> Hashtbl.replace uuid_map u (rng_uuid rng)
      | None -> ())
    nodes';
  List.map
    (fun node ->
      let old_uuid = ent_uuid node in
      let new_uuid =
        match old_uuid with
        | Some u -> (try Hashtbl.find uuid_map u with Not_found -> u)
        | None -> ""
      in
      let parent_uuid =
        match Ldb.ref_ent node "block/parent" with
        | Some p -> ent_uuid p
        | None -> None
      in
      let base_pairs =
        [ ("block/uuid", Wire.Uuid new_uuid)
        ; ("block/title", Wire.String (Option.value (ent_title_value node) ~default:"")) ]
      in
      let pairs =
        match parent_uuid with
        | Some pu when Hashtbl.mem uuid_map pu ->
            base_pairs
            @ [ ( "block/parent"
                , Wire.List
                    [ kw "block/uuid"; Wire.Uuid (Hashtbl.find uuid_map pu) ] ) ]
        | _ -> base_pairs
      in
      Wire.Map (List.map (fun (k, v) -> (kw k, v)) pairs))
    nodes'

(* cljs op-copy-paste-block-tree-into-empty-target! *)
let op_copy_paste_block_tree_into_empty_target rng conn state _base_uuid :
    op_result option =
  let db = db_of_conn conn in
  let sources =
    List.filter
      (fun block ->
        Ldb.sort_by_order (Ldb.ref_ents block "block/_parent") <> [])
      (existing_blocks db state.blocks)
  in
  match rand_nth_bang rng sources with
  | Some source -> (
      let source_uuid = ent_uuid source in
      let source_page_uuid =
        match Ldb.ref_ent source "block/page" with
        | Some p -> ent_uuid p
        | None -> None
      in
      let source_descendants = block_and_descendant_uuids db source in
      let targets =
        existing_blocks db state.blocks
        |> List.filter (fun target ->
               match ent_uuid target with
               | Some u -> not (UuidSet.mem u source_descendants)
               | None -> false)
        |> List.filter (fun target ->
               let page_uuid =
                 match Ldb.ref_ent target "block/page" with
                 | Some p -> ent_uuid p
                 | None -> None
               in
               source_page_uuid = page_uuid
               && str_blank (Option.value (ent_title_value target) ~default:"")
               && Ldb.ref_ents target "block/_parent" = [])
      in
      match rand_nth_bang rng targets with
      | Some target -> (
          let target_uuid = ent_uuid target in
          let copied_tree = random_copied_block_tree rng source in
          match copied_tree with
          | [] -> None
          | _ ->
              ignore
                (apply_ops_bang conn
                   (Wire.Array
                      [ Wire.Array
                          [ kw "insert-blocks"
                          ; Wire.Array
                              [ Wire.List copied_tree
                              ; Wire.Int target.id
                              ; Wire.Map
                                  [ kw "sibling?", Wire.Bool true
                                  ; kw "outliner-op", kw "paste"
                                  ; kw "replace-empty-target?", Wire.Bool true ] ] ] ])
                   (Wire.Map []));
              Some
                [ "op", kw "copy-paste-block-tree-into-empty-target"
                ; ( "uuid"
                  , (match source_uuid with
                     | Some u -> Wire.Uuid u
                     | None -> Wire.Nil) )
                ; ( "target"
                  , (match target_uuid with
                     | Some u -> Wire.Uuid u
                     | None -> Wire.Nil) )
                ; "copied-size", Wire.Int (List.length copied_tree) ])
      | None -> None)
  | None -> None

(* cljs op-cut-paste-block-with-child! *)
let op_cut_paste_block_with_child rng conn state _base_uuid : op_result option =
  let db = db_of_conn conn in
  let sources =
    List.filter
      (fun block ->
        Ldb.sort_by_order (Ldb.ref_ents block "block/_parent") <> [])
      (existing_blocks db state.blocks)
  in
  match rand_nth_bang rng sources with
  | Some source -> (
      let source_uuid = ent_uuid source in
      let source_page_uuid =
        match Ldb.ref_ent source "block/page" with
        | Some p -> ent_uuid p
        | None -> None
      in
      let source_descendants = block_and_descendant_uuids db source in
      let targets =
        existing_blocks db state.blocks
        |> List.filter (fun target ->
               match ent_uuid target with
               | Some u -> not (UuidSet.mem u source_descendants)
               | None -> false)
        |> List.filter (fun target ->
               let page_uuid =
                 match Ldb.ref_ent target "block/page" with
                 | Some p -> ent_uuid p
                 | None -> None
               in
               source_page_uuid = page_uuid
               && str_blank (Option.value (ent_title_value target) ~default:"")
               && Ldb.ref_ents target "block/_parent" = [])
      in
      match rand_nth_bang rng targets with
      | Some target ->
          let target_uuid = ent_uuid target in
          let direct_children =
            Ldb.sort_by_order (Ldb.ref_ents source "block/_parent")
          in
          (match direct_children with
           | [] -> None
           | _ ->
               ignore
                 (apply_ops_bang conn
                    (Wire.Array
                       [ Wire.Array
                           [ kw "move-blocks"
                           ; Wire.Array
                               [ Wire.List [ Wire.Int source.id ]
                               ; Wire.Int target.id
                               ; Wire.Map [ kw "sibling?", Wire.Bool true ] ] ]
                       ; Wire.Array
                           [ kw "delete-blocks"
                           ; Wire.Array
                               [ Wire.List [ Wire.Int target.id ]
                               ; Wire.Map [] ] ] ])
                    (Wire.Map []));
               Some
                 [ "op", kw "cut-paste-block-with-child"
                 ; ( "uuid"
                   , (match source_uuid with
                      | Some u -> Wire.Uuid u
                      | None -> Wire.Nil) )
                 ; ( "target"
                   , (match target_uuid with
                      | Some u -> Wire.Uuid u
                      | None -> Wire.Nil) )
                 ; ( "children"
                   , Wire.List
                       (List.map
                          (fun c ->
                            match ent_uuid c with
                            | Some u -> Wire.Uuid u
                            | None -> Wire.Nil)
                          direct_children) ) ])
      | None -> None)
  | None -> None

(* Exercise the same transaction boundaries as Editor_actions. Sending the
   move and delete separately cannot expose stale subtree expansion. *)
let op_editor action rng conn state gen_uuid : op_result option =
  let title e = Option.value (ent_title_value e) ~default:"" in
  let eligible block =
    match action, Ldb.get_children block with
    | "editor-paste", _ -> not (str_blank (title block))
    | "editor-split", [] -> String.contains (title block) '-'
    | "editor-split", _ -> false
    | "editor-promote", first :: _ ->
        str_blank (title block) && Ldb.get_children first = []
    | _, [] -> false
    | _ ->
        (match Ldb.get_left_sibling block with
         | Some prev ->
             Ldb.get_children prev = [] && not (str_blank (title prev))
             && not (str_blank (title block))
         | None -> false)
  in
  let candidates = existing_blocks (db_of_conn conn) state.blocks |> List.filter eligible in
  match rand_nth_bang rng candidates with
  | None -> None
  | Some block ->
      let id = ent_uuid_exn block in
      let children = List.map ent_uuid_exn (Ldb.get_children block) in
      let op name args = Wire.Array [ kw name; Wire.Array args ] in
      let ids uuids = Wire.Array (List.map (fun u -> Wire.Uuid u) uuids) in
      let data u text = wire_map [ "block/uuid", Wire.Uuid u; "block/title", Wire.String text ] in
      let save u text = op "save-block" [ data u text; Wire.Map [] ] in
      let move us target sibling =
        op "move-blocks" [ ids us; Wire.Uuid target; wire_map [ "sibling?", Wire.Bool sibling ] ]
      in
      let delete = op "delete-blocks" [ ids [ id ]; Wire.Map [] ] in
      let apply tag ops =
        ignore (apply_ops_bang conn (Wire.Array ops) (wire_map [ "outliner-op", kw tag ]))
      in
      (match action, children with
       | "editor-paste", _ ->
           let fresh = Option.value gen_uuid ~default:Uuid_gen.uuid in
           let parent = fresh () in
           let child = fresh () in
           let nested = wire_map
             [ "block/uuid", Wire.Uuid child; "block/title", Wire.String "nested"
             ; "block/parent", Wire.Array [ kw "block/uuid"; Wire.Uuid parent ] ] in
           apply "paste"
             [ op "insert-blocks"
                 [ Wire.Array [ data parent "pasted"; nested ]; Wire.Uuid id
                 ; wire_map [ "sibling?", Wire.Bool true; "keep-uuid?", Wire.Bool true
                            ; "outliner-op", kw "paste" ] ] ];
           state.blocks <- set_add (set_add state.blocks parent) child
       | "editor-split", [] ->
           let fresh = (Option.value gen_uuid ~default:Uuid_gen.uuid) () in
           let text = title block in
           (* The delimiter is ASCII, so the cut is a UTF-8 boundary. *)
           let cut = String.index text '-' + 1 in
           let suffix = String.sub text cut (String.length text - cut) in
           apply "insert-blocks"
             [ save id (String.sub text 0 cut)
             ; op "insert-blocks"
                 [ Wire.Array [ data fresh suffix ]; Wire.Uuid id
                 ; wire_map [ "sibling?", Wire.Bool true; "keep-uuid?", Wire.Bool true ] ] ];
           state.blocks <- set_add state.blocks fresh
       | "editor-promote", first :: rest ->
           let moves = if rest = [] then [] else [ move rest first false ] in
           apply "delete-blocks" (moves @ [ move [ first ] id true; delete ])
       | ("editor-backspace" | "editor-forward-delete"), _ ->
           let prev = Option.get (Ldb.get_left_sibling block) in
           let target = ent_uuid_exn prev in
           let write = save target (title prev ^ title block) in
           let shift = move children target false in
           apply "delete-blocks"
             (if action = "editor-backspace" then [ shift; delete; write ]
              else [ write; shift; delete ])
       | _ -> invalid_arg action);
      if action <> "editor-split" && action <> "editor-paste" then
        state.blocks <- set_remove state.blocks id;
      Some [ "op", kw action; "uuid", Wire.Uuid id; "children", ids children ]

let op_undo _rng (repo : string option) : op_result option =
  match repo with
  | Some repo ->
      let result = Undo_redo.undo repo in
      if result <> Undo_redo.empty_stack_result ~undo:true then
        Some [ "op", kw "undo" ]
      else None
  | None -> None

let op_redo _rng (repo : string option) : op_result option =
  match repo with
  | Some repo ->
      let result = Undo_redo.redo repo in
      if result <> Undo_redo.empty_stack_result ~undo:false then
        Some [ "op", kw "redo" ]
      else None
  | None -> None


(* uuids of entities currently in the recycle bin (deleted-at set) *)
let recycled_uuids (db : db) : string list =
  List.of_seq
    (Datascript.datoms db Datascript.Avet ~a:"logseq.property/deleted-at" ())
  |> List.filter_map (fun (d : Datascript.datom) ->
       match Ldb.ent_of_id db d.e with
       | Some ent -> ent_uuid ent
       | None -> None)
  |> List.sort_uniq compare

let op_restore_recycled rng conn _state : op_result option =
  let db = db_of_conn conn in
  match rand_nth_bang rng (recycled_uuids db) with
  | Some u -> (
      try
        ignore
          (apply_ops_bang conn
             (edn_wire
                (Printf.sprintf "[[:restore-recycled [%s]]]" (uuid_lit u)))
             (Wire.Map []));
        Some [ "op", kw "restore-recycled"; "uuid", Wire.Uuid u ]
      with _ -> None)
  | None -> None

let op_recycle_delete_permanently rng conn state : op_result option =
  let db = db_of_conn conn in
  match rand_nth_bang rng (recycled_uuids db) with
  | Some u -> (
      try
        ignore
          (apply_ops_bang conn
             (edn_wire
                (Printf.sprintf "[[:recycle-delete-permanently [%s]]]"
                   (uuid_lit u)))
             (Wire.Map []));
        state.pages <- set_remove state.pages u;
        state.blocks <- set_remove state.blocks u;
        Some [ "op", kw "recycle-delete-permanently"; "uuid", Wire.Uuid u ]
      with _ -> None)
  | None -> None

let op_apply_template rng conn state (base_uuid : string option) gen_uuid
    : op_result option =
  let tpl_uuid =
    match gen_uuid with Some f -> f () | None -> Uuid_gen.uuid ()
  in
  let child_uuid =
    match gen_uuid with Some f -> f () | None -> Uuid_gen.uuid ()
  in
  match ensure_random_block rng conn state base_uuid gen_uuid with
  | Some target -> (
      match ent_uuid target with
      | Some target_u -> (
          let parent_u =
            match rand_nth_bang rng state.pages with
            | Some p -> p
            | None -> target_u
          in
          try
            ignore
              (apply_ops_bang conn
                 (edn_wire
                    (Printf.sprintf
                       "[[:insert-blocks [[{:block/uuid %s :block/title                         \"tpl-%s\" :block/tags #{:logseq.class/Template}}                         {:block/uuid %s :block/title \"tc\" :block/parent                         [:block/uuid %s]}] %s {:sibling? false                         :keep-uuid? true}]]]"
                       (uuid_lit tpl_uuid)
                       (String.sub tpl_uuid 0 8)
                       (uuid_lit child_uuid)
                       (uuid_lit tpl_uuid)
                       (uuid_lit parent_u)))
                 (Wire.Map []));
            let sibling = rand_int_bang rng 2 = 0 in
            ignore
              (apply_ops_bang conn
                 (edn_wire
                    (Printf.sprintf "[[:apply-template [%s %s {:sibling? %s}]]]"
                       (uuid_lit tpl_uuid)
                       (uuid_lit target_u)
                       (if sibling then "true" else "false")))
                 (Wire.Map []));
            state.blocks <- set_add state.blocks tpl_uuid;
            state.blocks <- set_add state.blocks child_uuid;
            Some
              [ "op", kw "apply-template"
              ; "template", Wire.Uuid tpl_uuid
              ; "target", Wire.Uuid target_u ]
          with _ -> None)
      | None -> None)
  | None -> None

let op_collapse_expand_block_property rng conn state
    (base_uuid : string option) gen_uuid : op_result option =
  let db = db_of_conn conn in
  let props =
    List.filter_map
      (fun spec -> find_property_by_title db spec.sp_title)
      sim_property_specs
  in
  match ensure_random_block rng conn state base_uuid gen_uuid with
  | Some block -> (
      match rand_nth_bang rng props, ent_uuid block with
      | Some property, Some u -> (
          match Ldb.ident_of property with
          | Some ident ->
              let collapsed = rand_int_bang rng 2 = 0 in
              (try
                 ignore
                   (apply_ops_bang conn
                      (edn_wire
                         (Printf.sprintf
                            "[[:collapse-expand-block-property [%s :%s %s]]]"
                            (uuid_lit u) ident
                            (if collapsed then "true" else "false")))
                      (Wire.Map []));
                 Some
                   [ "op", kw "collapse-expand-block-property"
                   ; "uuid", Wire.Uuid u
                   ; "property", kw ident ]
               with _ -> None)
          | None -> None)
      | _ -> None)
  | None -> None

let op_batch_import_edn rng conn state gen_uuid : op_result option =
  Endpoint_export.init ();
  let page_u =
    match gen_uuid with Some f -> f () | None -> Uuid_gen.uuid ()
  in
  let block_u =
    match gen_uuid with Some f -> f () | None -> Uuid_gen.uuid ()
  in
  let title = Printf.sprintf "import-%d" (rand_int_bang rng 1000000) in
  (match
     apply_ops_bang conn
       (edn_wire
          (Printf.sprintf
             "[[:batch-import-edn [{:pages-and-blocks [{:page {:block/uuid               %s :block/title \"%s\" :build/keep-uuid? true} :blocks               [{:block/uuid %s :block/title \"ib\" :block/parent               {:block/uuid %s} :block/page {:block/uuid %s}}]}]} nil]]]"
             (uuid_lit page_u) title (uuid_lit block_u) (uuid_lit page_u)
             (uuid_lit page_u)))
       (Wire.Map [])
   with
   | Wire.Map kvs
     when List.exists
            (fun (k, _) -> match k with Wire.Keyword "error" -> true | _ -> false)
            kvs ->
       ()
   | _ ->
       state.pages <- set_add state.pages page_u;
       state.blocks <- set_add state.blocks block_u);
  Some [ "op", kw "batch-import-edn"; "title", Wire.String title ]

(* ---------- cljs op-table / weighted pick ---------- *)

type op_entry = { op_name : string; op_weight : int }

(* cljs op-table — same names, same order, same default weights *)
let op_table : op_entry list =
  [ { op_name = "create-page"; op_weight = 6 }
  ; { op_name = "rename-page"; op_weight = 2 }
  ; { op_name = "delete-page"; op_weight = 10 }
  ; { op_name = "save-block"; op_weight = 4 }
  ; { op_name = "upsert-property"; op_weight = 2 }
  ; { op_name = "set-block-property"; op_weight = 3 }
  ; { op_name = "remove-block-property"; op_weight = 2 }
  ; { op_name = "delete-property-value"; op_weight = 1 }
  ; { op_name = "create-property-text-block"; op_weight = 2 }
  ; { op_name = "batch-set-property"; op_weight = 2 }
  ; { op_name = "batch-remove-property"; op_weight = 2 }
  ; { op_name = "batch-delete-property-value"; op_weight = 1 }
  ; { op_name = "class-add-property"; op_weight = 1 }
  ; { op_name = "class-remove-property"; op_weight = 1 }
  ; { op_name = "upsert-closed-value"; op_weight = 1 }
  ; { op_name = "delete-closed-value"; op_weight = 1 }
  ; { op_name = "add-existing-values-to-closed-values"; op_weight = 1 }
  ; { op_name = "insert-blocks"; op_weight = 10 }
  ; { op_name = "delete-blocks"; op_weight = 4 }
  ; { op_name = "move-blocks"; op_weight = 6 }
  ; { op_name = "move-blocks-up-down"; op_weight = 3 }
  ; { op_name = "indent-outdent-blocks"; op_weight = 3 }
  ; { op_name = "toggle-reaction"; op_weight = 2 }
  ; { op_name = "transact"; op_weight = 3 }
  ; { op_name = "undo"; op_weight = 10 }
  ; { op_name = "redo"; op_weight = 10 }
  ; { op_name = "create-block"; op_weight = 10 }
  ; { op_name = "move-block"; op_weight = 6 }
  ; { op_name = "copy-paste-block-tree-into-empty-target"; op_weight = 4 }
  ; { op_name = "cut-paste-block-with-child"; op_weight = 4 }
  ; { op_name = "editor-backspace"; op_weight = 1 }
  ; { op_name = "editor-forward-delete"; op_weight = 1 }
  ; { op_name = "editor-promote"; op_weight = 1 }
  ; { op_name = "editor-split"; op_weight = 1 }
  ; { op_name = "editor-paste"; op_weight = 1 }
  ; { op_name = "delete-block"; op_weight = 4 }
  ; { op_name = "update-title"; op_weight = 8 }
  ; { op_name = "tag-add"; op_weight = 3 }
  ; { op_name = "tag-remove"; op_weight = 2 }
  ; { op_name = "collapse-expand-blocks"; op_weight = 2 }
  ; { op_name = "create-journal-page"; op_weight = 2 }
  ; { op_name = "apply-template"; op_weight = 2 }
  ; { op_name = "collapse-expand-block-property"; op_weight = 2 }
  ; { op_name = "batch-import-edn"; op_weight = 1 }
  ; { op_name = "restore-recycled"; op_weight = 3 }
  ; { op_name = "recycle-delete-permanently"; op_weight = 1 } ]

let required_core_outliner_op_names =
  [ "save-block"
  ; "insert-blocks"
  ; "delete-blocks"
  ; "move-blocks"
  ; "move-blocks-up-down"
  ; "indent-outdent-blocks"
  ; "upsert-property"
  ; "set-block-property"
  ; "remove-block-property"
  ; "delete-property-value"
  ; "create-property-text-block"
  ; "batch-set-property"
  ; "batch-remove-property"
  ; "batch-delete-property-value"
  ; "class-add-property"
  ; "class-remove-property"
  ; "upsert-closed-value"
  ; "delete-closed-value"
  ; "add-existing-values-to-closed-values"
  ; "create-page"
  ; "rename-page"
  ; "delete-page"
  ; "toggle-reaction"
  ; "transact" ]

let local_undo_redo_run_count = 1000
let local_undo_redo_full_cycle_runs = 5

let local_undo_redo_coverage_ops =
  List.sort_uniq compare (required_core_outliner_op_names @ [ "undo"; "redo" ])

let local_undo_redo_op_weights =
  [ ("create-page", 6)
  ; ("rename-page", 2)
  ; ("delete-page", 10)
  ; ("save-block", 4)
  ; ("upsert-property", 2)
  ; ("set-block-property", 3)
  ; ("remove-block-property", 2)
  ; ("delete-property-value", 1)
  ; ("create-property-text-block", 2)
  ; ("batch-set-property", 2)
  ; ("batch-remove-property", 2)
  ; ("batch-delete-property-value", 1)
  ; ("class-add-property", 1)
  ; ("class-remove-property", 1)
  ; ("upsert-closed-value", 1)
  ; ("delete-closed-value", 1)
  ; ("add-existing-values-to-closed-values", 1)
  ; ("insert-blocks", 10)
  ; ("delete-blocks", 4)
  ; ("move-blocks", 6)
  ; ("move-blocks-up-down", 3)
  ; ("indent-outdent-blocks", 10)
  ; ("toggle-reaction", 2)
  ; ("transact", 3)
  ; ("undo", 10)
  ; ("redo", 10) ]

let local_undo_redo_cycle_op_weights =
  [ ("create-block", 14)
  ; ("delete-block", 10)
  ; ("move-block", 8)
  ; ("indent-outdent-blocks", 3)
  ; ("move-blocks-up-down", 3)
  ; ("update-title", 8)
  ; ("undo", 12)
  ; ("redo", 12) ]

(* cljs build-weighted-op-table *)
let build_weighted_op_table (required_ops : string list)
    (op_weights : (string * int) list) (label : string) : op_entry list =
  let registered = List.map (fun e -> e.op_name) op_table in
  let configured = List.map fst op_weights in
  let missing_op_defs =
    List.filter (fun r -> not (List.mem r registered)) required_ops
  in
  let missing_weights =
    List.filter (fun r -> not (List.mem r configured)) required_ops
  in
  let extra_weights =
    List.filter (fun c -> not (List.mem c required_ops)) configured
  in
  let invalid_weights =
    List.filter_map
      (fun (name, weight) -> if weight <= 0 then Some name else None)
      op_weights
    |> List.sort_uniq compare
  in
  (if missing_op_defs <> [] then
     failwith
       (Printf.sprintf
          "missing sim op definitions for weighted %s op table" label));
  (if missing_weights <> [] then
     failwith
       (Printf.sprintf "missing weighted %s op weights" label));
  (if extra_weights <> [] then
     failwith
       (Printf.sprintf "unexpected weighted %s op weights" label));
  (if invalid_weights <> [] then
     failwith
       (Printf.sprintf "invalid weighted %s op weights" label));
  List.filter_map
    (fun item ->
      if List.mem item.op_name required_ops then
        Some
          { item with
            op_weight = List.assoc item.op_name op_weights }
      else None)
    op_table

(* cljs op-count *)
let op_count (history : history) (op : string) : int =
  List.length
    (List.filter
       (fun entry ->
         match List.assoc_opt "op" entry with
         | Some (Wire.Keyword s) -> s = op
         | _ -> false)
       !history)

(* cljs pick-op-opts {:disable-ops :enable-ops} + op-table-override *)
type pick_op_opts =
  { enable_ops : string list option
  ; disable_ops : string list option }

type run_ops_opts =
  { pick_op_opts : pick_op_opts
  ; op_table_override : op_entry list option
  ; context : Wire.t option }

let default_run_ops_opts =
  { pick_op_opts = { enable_ops = None; disable_ops = None }
  ; op_table_override = None
  ; context = None }

(* cljs pick-op *)
let pick_op (rng : unit -> float) (opts : pick_op_opts)
    (table : op_entry list option) : string =
  let selected =
    match table with Some t -> t | None -> op_table
  in
  let filtered =
    match opts.enable_ops with
    | Some ops ->
        List.filter (fun item -> List.mem item.op_name ops) selected
    | None -> selected
  in
  let filtered =
    match opts.disable_ops with
    | Some ops ->
        List.filter (fun item -> not (List.mem item.op_name ops)) filtered
    | None -> filtered
  in
  (match filtered with
   | [] ->
       raise
         (Dispatcher.Exn_info
            ( "No available sim ops after filtering"
            , [ ( kw "enable-ops"
                , (match opts.enable_ops with
                   | Some ops ->
                       Wire.List (List.map kw ops)
                   | None -> Wire.Nil) )
              ; ( kw "disable-ops"
                , (match opts.disable_ops with
                   | Some ops ->
                       Wire.List (List.map kw ops)
                   | None -> Wire.Nil) ) ] ))
   | _ -> ());
  let total =
    List.fold_left (fun acc item -> acc + item.op_weight) 0 filtered
  in
  let target = rand_int_bang rng total in
  let rec loop remaining items =
    match items with
    | [] -> (match filtered with first :: _ -> first.op_name | [] -> "")
    | item :: rest ->
        if remaining < item.op_weight then item.op_name
        else loop (remaining - item.op_weight) rest
  in
  loop target filtered

(* cljs run-ops! ctx {:keys [repo conn base-uuid state gen-uuid]} *)
type run_ctx =
  { repo : string option
  ; conn : conn
  ; base_uuid : string option
  ; state : sim_state
  ; gen_uuid : (unit -> string) option }

let run_ops_bang (rng : unit -> float) (ctx : run_ctx) (steps : int)
    (history : history) (opts : run_ops_opts) : unit =
  for step = 0 to steps - 1 do
    let name =
      pick_op rng opts.pick_op_opts opts.op_table_override
    in
    (* cljs (case name (f rng conn state ...)) — per-op arg shapes *)
    let result =
      match name with
      | "create-page" -> op_create_page rng ctx.conn ctx.state ctx.gen_uuid
      | "rename-page" -> op_rename_page rng ctx.conn ctx.state ctx.base_uuid
      | "delete-page" -> op_delete_page rng ctx.conn ctx.base_uuid ctx.state
      | "save-block" -> op_save_block rng ctx.conn ctx.state ctx.base_uuid
      | "upsert-property" -> op_upsert_property rng ctx.conn
      | "set-block-property" ->
          op_set_block_property rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "remove-block-property" ->
          op_remove_block_property rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "delete-property-value" ->
          op_delete_property_value rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "create-property-text-block" -> op_create_property_text_block rng ctx.conn
      | "batch-set-property" ->
          op_batch_set_property rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "batch-remove-property" ->
          op_batch_remove_property rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "batch-delete-property-value" ->
          op_batch_delete_property_value rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "class-add-property" -> op_class_add_property rng ctx.conn
      | "class-remove-property" -> op_class_remove_property rng ctx.conn
      | "upsert-closed-value" -> op_upsert_closed_value rng ctx.conn
      | "delete-closed-value" -> op_delete_closed_value rng ctx.conn
      | "add-existing-values-to-closed-values" ->
          op_add_existing_values_to_closed_values rng ctx.conn
      | "insert-blocks" ->
          op_insert_blocks rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "delete-blocks" -> op_delete_blocks rng ctx.conn ctx.state
      | "move-blocks" -> op_move_blocks rng ctx.conn ctx.state ctx.base_uuid
      | "move-blocks-up-down" -> op_move_blocks_up_down rng ctx.conn ctx.state
      | "indent-outdent-blocks" -> op_indent_outdent_blocks rng ctx.conn ctx.state
      | "toggle-reaction" -> op_toggle_reaction rng ctx.conn ctx.state
      | "transact" -> op_transact rng ctx.conn ctx.state
      | "undo" -> op_undo rng ctx.repo
      | "redo" -> op_redo rng ctx.repo
      | "create-block" ->
          op_create_block rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "update-title" -> op_update_title rng ctx.conn ctx.state ctx.base_uuid
      | "move-block" -> op_move_block rng ctx.conn ctx.state ctx.base_uuid
      | "copy-paste-block-tree-into-empty-target" ->
          op_copy_paste_block_tree_into_empty_target rng ctx.conn ctx.state ctx.base_uuid
      | "cut-paste-block-with-child" ->
          op_cut_paste_block_with_child rng ctx.conn ctx.state ctx.base_uuid
      | "editor-backspace" | "editor-forward-delete" | "editor-promote" | "editor-split" | "editor-paste" ->
          op_editor name rng ctx.conn ctx.state ctx.gen_uuid
      | "delete-block" -> op_delete_block rng ctx.conn ctx.state
      | "tag-add" ->
          op_tag_add rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "tag-remove" -> op_tag_remove rng ctx.conn ctx.state ctx.base_uuid
      | "collapse-expand-blocks" ->
          op_collapse_expand rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "create-journal-page" -> op_create_journal_page rng ctx.conn ctx.state
      | "apply-template" ->
          op_apply_template rng ctx.conn ctx.state ctx.base_uuid ctx.gen_uuid
      | "collapse-expand-block-property" ->
          op_collapse_expand_block_property rng ctx.conn ctx.state
            ctx.base_uuid ctx.gen_uuid
      | "batch-import-edn" -> op_batch_import_edn rng ctx.conn ctx.state ctx.gen_uuid
      | "restore-recycled" -> op_restore_recycled rng ctx.conn ctx.state
      | "recycle-delete-permanently" ->
          op_recycle_delete_permanently rng ctx.conn ctx.state
      | _ -> None
    in
    match result with
    | Some result ->
        let entry =
          ("type", kw "op") :: ("step", Wire.Int step) :: result
        in
        let entry =
          match ctx.repo with
          | Some r -> ("repo", Wire.String r) :: entry
          | None -> entry
        in
        let entry =
          match opts.context with
          | Some c -> ("context", c) :: entry
          | None -> entry
        in
        history := !history @ [ entry ]
    | None -> ()
  done

(* cljs prime-op-context! *)
let rec prime_op_context_bang (rng : unit -> float) (ctx : run_ctx)
    (history : history) (op : string) ?(op_table_override : op_entry list option)
    () : unit =
  let setup_run setup_op ~times =
    for _ = 1 to times do
      run_ops_bang rng ctx 1 history
        { pick_op_opts =
            { enable_ops = Some [ setup_op ]; disable_ops = None }
        ; op_table_override =
            (match op_table_override with
             | Some t -> Some t
             | None -> None)
        ; context =
            Some
              (wire_map
                 [ "phase", kw "prime"
                 ; "target", kw op
                 ; "setup-op", kw setup_op ]) }
    done
  in
  match op with
  | "delete-page" | "rename-page" -> setup_run "create-page" ~times:1
  | "save-block" | "delete-blocks" | "move-blocks" | "toggle-reaction"
  | "transact" ->
      setup_run "insert-blocks" ~times:2
  | "move-blocks-up-down" | "indent-outdent-blocks" ->
      setup_run "insert-blocks" ~times:4
  | "set-block-property" | "remove-block-property" | "delete-property-value"
  | "create-property-text-block" | "batch-set-property"
  | "batch-remove-property" | "batch-delete-property-value" ->
      setup_run "insert-blocks" ~times:2;
      setup_run "upsert-property" ~times:1
  | "class-add-property" | "class-remove-property" ->
      setup_run "insert-blocks" ~times:1;
      setup_run "upsert-property" ~times:1
  | "upsert-closed-value" | "delete-closed-value" ->
      setup_run "upsert-property" ~times:1
  | "add-existing-values-to-closed-values" ->
      setup_run "upsert-property" ~times:1;
      setup_run "create-property-text-block" ~times:2
  | "undo" -> setup_run "insert-blocks" ~times:2
  | "redo" ->
      setup_run "insert-blocks" ~times:2;
      setup_run "undo" ~times:1
  | "tag-add" | "collapse-expand-blocks" ->
      setup_run "insert-blocks" ~times:2
  | "tag-remove" ->
      setup_run "insert-blocks" ~times:2;
      setup_run "tag-add" ~times:1
  | _ -> ()

(* cljs ensure-op-recorded! *)
let ensure_op_recorded_bang (rng : unit -> float) (ctx : run_ctx)
    (history : history) (op : string) (max_attempts : int)
    ?(op_table_override : op_entry list option) () : bool =
  let rec loop attempt =
    let before = op_count history op in
    prime_op_context_bang rng ctx history op ?op_table_override ();
    run_ops_bang rng ctx 1 history
      { pick_op_opts =
          { enable_ops = Some [ op ]; disable_ops = None }
      ; op_table_override
      ; context =
          Some
            (wire_map
               [ "phase", kw "ensure-op"
               ; "target", kw op
               ; "attempt", Wire.Int attempt ]) };
    let after = op_count history op in
    if after > before then true
    else if attempt < max_attempts then loop (attempt + 1)
    else false
  in
  loop 0

(* ---------- test helpers ---------- *)

let op_runs = 200

(* cljs undo-all! / redo-all! *)
let undo_all (repo : string) (max_steps : int) : int =
  let rec loop count =
    if count >= max_steps then
      raise
        (Dispatcher.Exn_info
           ( "undo-all exceeded max steps"
           , [ kw "repo", Wire.String repo
             ; kw "max-steps", Wire.Int max_steps ] ));
    if Undo_redo.undo repo = Undo_redo.empty_stack_result ~undo:true then
      count
    else loop (count + 1)
  in
  loop 0

let redo_all (repo : string) (max_steps : int) : int =
  let rec loop count =
    if count >= max_steps then
      raise
        (Dispatcher.Exn_info
           ( "redo-all exceeded max steps"
           , [ kw "repo", Wire.String repo
             ; kw "max-steps", Wire.Int max_steps ] ));
    if Undo_redo.redo repo = Undo_redo.empty_stack_result ~undo:false then
      count
    else loop (count + 1)
  in
  loop 0

(* cljs run-random-ops! *)
let run_random_ops_bang (rng : unit -> float) (server : server)
    (clients : sim_client list) (repo_state : (string * sim_state) list)
    (base_uuid : string) (history : history) (opts : run_ops_opts)
    (steps : int) : unit =
  for _ = 1 to steps do
    match rand_nth_bang rng clients with
    | Some client ->
        let state = List.assoc client.repo repo_state in
        run_ops_bang rng
          { repo = Some client.repo
          ; conn = client.conn
          ; base_uuid = Some base_uuid
          ; state
          ; gen_uuid = client.gen_uuid }
          1 history opts;
        sync_loop_bang server clients
    | None -> ()
  done

(* cljs run-local-ops! *)
let run_local_ops_bang (rng : unit -> float) (conn : conn)
    (base_uuid : string) (state : sim_state)
    (gen_uuid : (unit -> string) option) (steps : int) (history : history)
    (opts : run_ops_opts) : unit =
  for _ = 1 to steps do
    run_ops_bang rng
      { repo = None
      ; conn
      ; base_uuid = Some base_uuid
      ; state
      ; gen_uuid }
      1 history opts
  done

(* cljs assert-synced-attrs! [seed history attrs-a attrs-b attrs-c] *)
let assert_synced_attrs_bang (seed : int) (history : history)
    (attrs_a : block_attrs UuidMap.t) (attrs_b : block_attrs UuidMap.t)
    (attrs_c : block_attrs UuidMap.t) : unit =
  let eq = UuidMap.equal (fun a b -> a = b) in
  if not (eq attrs_a attrs_b) || not (eq attrs_a attrs_c) then
    report_history_bang seed history
      (Some [ "type", kw "attrs-mismatch" ]);
  check "attrs-a = attrs-b" (eq attrs_a attrs_b);
  check "attrs-a = attrs-c" (eq attrs_a attrs_c)

(* cljs assert-no-invalid-tx! *)
let assert_no_invalid_tx_bang (seed : int) (history : history)
    (repro : Wire.t option ref) : unit =
  match !repro with
  | Some payload ->
      report_history_bang seed history
        (Some
           [ "type", kw "invalid-tx"
           ; ( "tx-meta"
             , Option.value (Wire.get "tx-meta" payload) ~default:Wire.Nil )
           ; ( "errors"
             , Option.value (Wire.get "errors" payload) ~default:Wire.Nil ) ]);
      check "no invalid tx payload" false
  | None -> check "no invalid tx payload" true

(* cljs assert-checksum-cache-aligned! [seed _history server repo+conn] *)
let assert_checksum_cache_aligned_bang (seed : int) (server : server)
    (repo_conns : (string * conn) list) : unit =
  let states =
    List.map
      (fun (repo, conn) ->
        ( repo
        , Db_sync_checksum.recompute_checksum (srv_db_or_display repo conn)
        , Sync_client_op.get_local_checksum repo ))
      repo_conns
  in
  let full_checksums = List.map (fun (_, f, _) -> f) states in
  let server_checksum =
    Db_sync_checksum.recompute_checksum (db_of_conn server.srv_conn)
  in
  (if
     not
       (List.length (List.sort_uniq compare full_checksums) = 1
        && List.for_all
             (fun (_, f, c) -> c = Some f)
             states
        && (match full_checksums with
            | first :: _ -> first = server_checksum
            | [] -> false))
   then
     Printf.eprintf
       "[db-sync-sim-checksum-cache-mismatch] seed=%d server=%s\n%!"
       seed server_checksum);
  check "full checksums converge"
    (List.length (List.sort_uniq compare full_checksums) = 1);
  List.iter
    (fun (repo, full, cached) ->
      check
        (Printf.sprintf "cached checksum == full checksum (%s)" repo)
        (cached = Some full))
    states;
  (match full_checksums with
   | first :: _ ->
       check "server checksum == client full checksum"
         (first = server_checksum)
   | [] -> ())

(* ---------- full uuid-keyed projection ----------

   block_attr_map only covers parent/order/title/page; convergence for
   the 3-client stress also needs properties, tags, refs, collapsed —
   everything. So this map captures every datom attr of every
   user-visible entity (same built_in/deleted/page filter as
   block_attr_map), with ref values normalized through the target's
   block/uuid so raw eid allocation differences don't count as
   divergence. Timestamps stay: they travel in the verbatim tx, so the
   merged value must converge too. *)

let norm_datom_value (db : db) (v : value) : string =
  match v with
  | Ref id -> (
      match Datascript.entity db (Entity_id id) with
      | Some e -> (
          match ent_uuid e with
          | Some u -> "R:" ^ u
          | None -> "R:e" ^ string_of_int id)
      | None -> "R:gone" ^ string_of_int id)
  | Float number
    when Float.is_integer number && Float.abs number < 9_007_199_254_740_992. ->
      (* DataScript and JavaScript compare these values as the same number. *)
      "V:" ^ Int64.to_string (Int64.of_float number)
  | _ -> "V:" ^ Ds_wire.edn_of_transit (Ds_wire.transit_of_value v)

let full_attr_map (db : db) : (string * string list) list UuidMap.t =
  let eids =
    result_eids
      (Datascript.q_string db "[:find [?e ...] :where [?e :block/uuid]]")
  in
  List.fold_left
    (fun m eid ->
      match Datascript.entity db (Entity_id eid) with
      | Some ent ->
          let page = Ldb.ref_ent ent "block/page" in
          if
            (not (Ldb.built_in ent))
            && Ldb.value ent "logseq.property/deleted-at" = None
            && (is_page ent || page <> None
                (* property/class/closed-value entities carry no
                   block/page — they're part of the user schema and
                   must converge like content *)
                || Ldb.ident_of ent <> None
                || Ldb.value ent "logseq.property/type" <> None
                || Ldb.value ent "db/valueType" <> None)
          then (
            match ent_uuid ent with
            | Some u ->
                let attrs = Hashtbl.create 16 in
                Seq.iter
                  (fun (d : datom) ->
                    if
                      d.a <> "block/uuid"
                      && d.a <> "block/tx-id"
                      (* block/tx-id is the per-replica tx counter —
                         legitimately divergent like eids *)
                      && d.a <> "block/refs"
                      && d.a <> "block/updated-at"
                      (* block/refs + block/updated-at are non-canonical
                         per the sync checksum (relevant_attrs covers only
                         uuid/parent/page/order/title/name): refs is
                         write-time materialization that legitimately
                         differs when a verbatim create tx upserts onto a
                         live entity vs a fresh one, and updated-at is
                         client-clock LWW metadata *)
                      && not (Ns_util.str_starts_with d.a "block.temp/")
                    then
                      Hashtbl.replace attrs d.a
                        (norm_datom_value db d.v
                         :: Option.value (Hashtbl.find_opt attrs d.a)
                              ~default:[]))
                  (Datascript.datoms db Eavt ~e:eid ());
                let props =
                  Hashtbl.fold
                    (fun a vs acc -> (a, List.sort compare vs) :: acc)
                    attrs []
                  |> List.sort compare
                in
                UuidMap.add u props m
            | None -> m)
          else m
      | None -> m)
    UuidMap.empty eids

(* report (and count) the first divergences between two full_attr_maps *)
let attr_diffs (a : (string * string list) list UuidMap.t)
    (b : (string * string list) list UuidMap.t) : string list =
  let diffs = ref [] in
  UuidMap.iter
    (fun u pa ->
      match UuidMap.find_opt u b with
      | None -> diffs := Printf.sprintf "%s only-in-first" u :: !diffs
      | Some pb ->
          if pa <> pb then begin
            let amap = List.to_seq pa |> Hashtbl.of_seq
            and bmap = List.to_seq pb |> Hashtbl.of_seq in
            let keys =
              List.sort_uniq compare
                (Hashtbl.fold (fun k _ acc -> k :: acc) amap []
                 @ Hashtbl.fold (fun k _ acc -> k :: acc) bmap [])
            in
            List.iter
              (fun k ->
                let va = Option.value (Hashtbl.find_opt amap k) ~default:[]
                and vb = Option.value (Hashtbl.find_opt bmap k) ~default:[] in
                if va <> vb then
                  diffs :=
                    Printf.sprintf "%s %s: %s <> %s" u k
                      (String.concat "," va) (String.concat "," vb)
                    :: !diffs)
              keys
          end)
    a;
  UuidMap.iter
    (fun u _ ->
      if not (UuidMap.mem u a) then
        diffs := Printf.sprintf "%s only-in-second" u :: !diffs)
    b;
  List.rev !diffs

let assert_full_attrs_bang (seed : int) (history : history)
    (labeled_maps : (string * (string * string list) list UuidMap.t) list)
    : unit =
  match labeled_maps with
  | [] -> ()
  | (first_label, first) :: rest ->
      List.iter
        (fun (label, m) ->
          if not (UuidMap.equal (fun x y -> x = y) first m) then begin
            report_history_bang seed history
              (Some
                 [ "type", kw "full-attrs-mismatch"
                 ; "repo", Wire.String label ]);
            let diffs = attr_diffs first m in
            List.iteri
              (fun i s ->
                if i < 10 then
                  Printf.eprintf "[chaos] diff %s<>%s: %s\n%!" first_label
                    label s)
              diffs;
            (* dump both sides' full attr sets for the first diverging
               entities — derived attrs (block/refs, block/page,
               block/updated-at) only make sense next to the attrs they
               derive from *)
            List.iteri
              (fun i s ->
                if i < 3 then
                  match String.index_opt s ' ' with
                  | Some sp -> (
                      let u = String.sub s 0 sp in
                      match
                        (UuidMap.find_opt u first, UuidMap.find_opt u m)
                      with
                      | Some pa, Some pb ->
                          let show l =
                            l
                            |> List.map (fun (a, vs) ->
                                   Printf.sprintf "%s=%s" a
                                     (String.concat "," vs))
                            |> String.concat " "
                          in
                          Printf.eprintf
                            "[chaos] entity %s\n  %s: %s\n  %s: %s\n%!" u
                            first_label (show pa) label (show pb)
                      | _ -> ())
                  | None -> ())
              diffs;
            check
              (Printf.sprintf "attrs %s = %s" first_label label)
              false
          end
          else
            check (Printf.sprintf "attrs %s = %s" first_label label) true)
        rest

(* validate-db on every conn the model owns — server image + display
   projections + the sim server's own conn. This is the RTC validator:
   it skips closed-values membership checks, which cljs only enables
   for non-RTC graphs ("we can't ensure this when merging updates from
   server") — a property that gains closed-values can coexist with
   pre-existing free-text values on a synced graph *)
let assert_valid_dbs_bang (seed : int) (history : history)
    (labeled_dbs : (string * db) list) : unit =
  List.iter
    (fun (label, db) ->
      match (Db_validate.validate_db db).errors with
      | [] ->
          check (Printf.sprintf "validate_db empty (%s)" label) true
      | errors ->
          report_history_bang seed history
            (Some
               [ "type", kw "invalid-db"; "label", Wire.String label
               ; ( "errors"
                 , Wire.Int (List.length errors) ) ]);
          List.iteri
            (fun i (g : Db_validate.grouped_error) ->
              if i < 5 then begin
                Printf.eprintf "[chaos] validate %s: %s errs=%d\n%!" label
                  g.ge_dispatch_key (List.length g.ge_errors);
                List.iteri
                  (fun j (e : Malli.error) ->
                    if j < 6 then
                      Printf.eprintf "[chaos]   err %s: %s\n%!"
                        (String.concat "/"
                           (List.map
                              (fun v -> Ds_wire.edn_of_transit
                                  (Ds_wire.transit_of_value v))
                              e.e_in))
                        e.e_message)
                  g.ge_errors
              end)
            errors;
          check (Printf.sprintf "validate_local_db empty (%s)" label) false)
    labeled_dbs

(* ---------- pending-sync chaos driver ----------

   Brute-force property testing of the display-conn pending model:
   random op sequences interleaved with random offline flips, client
   restarts (re-split + un-apply + replay), and a server that randomly
   rejects whole batches (stale), rejects one entry mid-batch
   (failed-tx-id with a confirmed prefix, tail left pending), or fails
   on a genuinely bad apply. Final asserts: queues drain to empty
   (every op confirmed or failed), no invalid tx, no db issues, client
   attr sets converge, and stored checksums equal the server image. *)

type chaos_client =
  { c_repo : string
  ; mutable c_conn : conn (* current display conn — swapped on restart *)
  ; c_client : Sync_state.client
  ; mutable c_online : bool
  ; c_gen : (unit -> string) option
  ; c_ops_path : string option (* pending-queue sqlite file, reopened on restart *) }

type upload_outcome =
  { u_stale : bool
  ; u_applied : string list
  ; u_failed : string option }

(* applies one tx entry exactly like server_upload_bang's inner loop —
   cljs apply-tx-entry! runs tx-sanitize with flags keyed on the entry's
   outliner-op before transacting *)
let chaos_apply_entry (server : server) (tx_entry : Wire.t) : unit =
  let tx_id = Wire.get "tx-id" tx_entry in
  if tx_id <> None && List.exists (fun row -> row.srv_tx_id = tx_id) server.srv_txs then ()
  else begin
    let tx_data =
      match Wire.get "tx-data" tx_entry with
      | Some w -> tx_items_of w
      | None -> []
    in
    let op =
      match Wire.get "outliner-op" tx_entry with
      | Some (Wire.Keyword s) -> s
      | _ -> ""
    in
    let delete_op = op = "delete-blocks" || op = "delete-page" in
    let tx_data =
      List.map strip_datom_tx tx_data
      |> List.map Ds_wire.value_of_transit
      |> Db_sync_tx_sanitize.sanitize_tx (Conn.db server.srv_conn)
           ~drop_missing_retract_ops:(delete_op || op = "fix")
           ~drop_ops_targeting_retracted_entities:delete_op
           ~retract_touched_descendants:delete_op
      |> List.map Ds_wire.transit_of_value
    in
    let report =
      Db_transact.transact server.srv_conn tx_data
        [ "op", Keyword "apply-client-tx" ]
    in
    let normalized =
      match report with
      | Some r ->
          Sync_apply.normalize_tx_data r.db_after r.db_before r.tx_data
      | None -> []
    in
    server.srv_counter <- server.srv_counter + 1;
    server.srv_txs <-
      server.srv_txs
      @ [ { srv_t = server.srv_counter; srv_tx = normalized
          ; srv_tx_id = tx_id; srv_outliner_op = Wire.get "outliner-op" tx_entry } ]
  end

let chaos_upload_bang (rng : unit -> float) (server : server)
    (tx_entries : Wire.t list) : upload_outcome =
  if rand_int_bang rng 8 = 0 then
    { u_stale = true; u_applied = []; u_failed = None }
  else begin
    let n = List.length tx_entries in
    (* 75%: whole batch accepted. Otherwise the server applies a prefix,
       rejects the next entry (failed-tx-id), and never processes the
       tail — the real handle-tx-batch! stops at the first failure *)
    let cut =
      if n <= 1 || rand_int_bang rng 4 <> 0 then n
      else rand_int_bang rng (n - 1)
    in
    let applied = ref [] in
    let failed = ref None in
    let stop = ref false in
    List.iteri
      (fun i entry ->
        if not !stop then begin
          let id =
            match Wire.get "tx-id" entry with
            | Some (Wire.String s) -> Some s
            | _ -> None
          in
          if i >= cut then begin
            failed := id;
            stop := true
          end
          else
            (try
               chaos_apply_entry server entry;
               (match id with
                | Some s -> applied := s :: !applied
                | None -> ())
             with
             | Invalid_argument message as error
               when find_sub message "Nothing found for entity id [:block/uuid" <> None ->
                 raise error
             | _ ->
               (* a bad apply is also a reject: the server reports
                  failed-tx-id and stops, never touching the tail *)
               failed := id;
               stop := true)
        end)
      tx_entries;
    { u_stale = false
    ; u_applied = List.rev !applied
    ; u_failed = !failed }
  end

(* close + reopen the client's pending-queue sqlite — the file-level
   half of a real restart (the datascript conn reload is
   restart_sim_client's job) *)
let reopen_client_ops_db (repo : string) (ops_path : string) : unit =
  (match Hashtbl.find_opt Sync_state.client_ops_conns repo with
   | Some db -> (try Sqlite.close db with _ -> ())
   | None -> ());
  let db = Sqlite.open_db ~path:ops_path in
  Sync_client_op.ensure_schema db;
  Hashtbl.replace Sync_state.client_ops_conns repo db

(* production graph open: the loaded conn carries only the durable
   server image — the display conn is rebuilt on top of it and pending
   rows replay forward *)
let restart_sim_client ?(ops_path : string option) (repo : string) : conn =
  (match ops_path with
   | Some path -> reopen_client_ops_db repo path
   | None -> ());
  let srv =
    match Sync_state.server_conn repo with
    | Some s -> s
    | None -> failwith "chaos restart before split"
  in
  let loaded = conn_from_db (db_of srv) in
  Sync_state.drop_server_conn repo;
  Worker_state.set_datascript_conn repo loaded;
  Sync_replay.split_off_server_if_remote repo;
  match Worker_state.datascript_conn repo with
  | Some display ->
      ignore
        (Datascript.listen display
           (Printf.sprintf "db-sync-sim/%s" repo)
           (enqueue_listener repo));
      display
  | None -> failwith "chaos restart produced no display conn"

(* sync_client_bang with the chaos uploader and production reject
   handling: confirmed prefix lands on the server conn first, the
   failed entry drops through fail_pending_txs, the tail stays queued *)
let chaos_sync_client_bang (rng : unit -> float) (server : server)
    (c : chaos_client) : bool =
  if not c.c_online then false
  else begin
    let progress = ref false in
    let repo = c.c_repo in
    let local_tx =
      Option.value (Sync_client_op.get_local_tx repo) ~default:0
    in
    let server_t = server.srv_counter in
    (if local_tx < server_t then begin
       let remote_txs = server_pull_entries server local_tx in
       await_unit (Sync_replay.apply_remote_txs repo c.c_client remote_txs);
       Sync_client_op.update_local_tx repo server_t;
       progress := true
     end);
    let pending = Sync_apply.pending_tx_rows repo () in
    let local_tx' =
      Option.value (Sync_client_op.get_local_tx repo) ~default:0
    in
    let server_t' = server.srv_counter in
    (if pending <> [] && local_tx' = server_t' then begin
       let tx_entries, drop_txs =
         build_upload_plan ~repo ~server c.c_conn pending
       in
       (if drop_txs <> [] then begin
          let failed_ids, benign_ids = partition_drops drop_txs in
          ignore (Sync_apply.mark_failed_txs repo failed_ids);
          ignore (Sync_apply.mark_pending_txs_false repo benign_ids);
          progress := true
        end);
       (if tx_entries <> [] then begin
          let res = chaos_upload_bang rng server tx_entries in
          if res.u_applied <> [] && rand_int_bang rng 16 = 0 then begin
            (* lost response: the server committed the prefix but the
               upload reply never reached the client — pending rows stay
               queued until a journal echo confirms their tx ids. The
               server deduplicates any retransmission. The client may die (conn
               close+reopen, queue persisted) or drop offline here. *)
            progress := true;
            (if rand_int_bang rng 2 = 0 then
               c.c_conn <-
                 restart_sim_client ?ops_path:c.c_ops_path repo);
            if rand_int_bang rng 2 = 0 then c.c_online <- false
          end
          else if not res.u_stale then begin
             (if res.u_applied <> [] then begin
                (* Confirm only through a successfully applied journal echo,
                   including empty entries and duplicate upload acknowledgements. *)
                let own_remote = server_pull_entries server local_tx' in
                await_unit
                  (Sync_replay.apply_remote_txs repo c.c_client
                     own_remote);
                Sync_client_op.update_local_tx repo server.srv_counter;
                progress := true
              end);
             (match res.u_failed with
              | Some id -> Sync_apply.fail_pending_txs repo [ id ]
              | None -> ())
           end
        end)
     end);
    !progress
  end

let chaos_sync_loop_bang (rng : unit -> float) (server : server)
    (clients : chaos_client list) : unit =
  let rec loop i =
    if i < 64 then begin
      let progress = ref false in
      List.iter
        (fun c -> if chaos_sync_client_bang rng server c then progress := true)
        clients;
      if !progress then loop (i + 1)
    end
  in
  loop 0

(* generalized to N clients: every client shares one uuid pool, gets
   its own display conn + pending-queue file, and runs the same chaos
   rolls; final asserts compare every client against every other AND
   against the sim server's own image *)
(* Changing operation weights changes every subsequent choice. Preserve the
   exact streams of the named regression seeds from before editor batches. *)
let pre_editor_ops =
  List.filter (fun op -> not (String.starts_with ~prefix:"editor-" op.op_name)) op_table

let chaos_run_seed ?op_table_override (repos : string list) (seed : int) : unit =
  (* deterministic uuid draws: lib internals (outliner_page/property,
     sync_apply) fall back to Uuid_gen.uuid which is /dev/urandom-seeded,
     and block-id generation falls back to datascript squuid (wall-clock
     + Random) — without reseeding, identical seeds diverge run to run *)
  Uuid_gen.seed_for_test seed;
  Common_uuid.new_block_id_override := Some Uuid_gen.uuid;
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conns = List.map (fun _ -> create_remote_conn ()) repos in
  let ops = List.map (fun _ -> new_client_ops_db_with_path ()) repos in
  let sync_clients = List.map make_client repos in
  let server = make_server () in
  let history = ref [] in
  with_test_repos
    (List.map
       (fun (repo, (conn, (_, ops_db))) ->
         repo, { conn; ops_conn = Some ops_db })
       (List.combine repos (List.combine conns ops)))
    (fun () ->
      (* These fresh server images contain no pending overlay to unapply.
         Production initial split records this before subsequent restarts. *)
      List.iter Sync_client_op.mark_pending_unapply_done repos;
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect ~finally:restore (fun () ->
          let clients =
            List.map
              (fun (repo, conn, (ops_path, _), client) ->
                { c_repo = repo; c_conn = conn; c_client = client
                ; c_online = true; c_gen = Some gen_uuid
                ; c_ops_path = Some ops_path })
              (List.map
                 (fun ((repo, conn), (ops, client)) -> (repo, conn, ops, client))
                 (List.combine (List.combine repos conns)
                    (List.combine ops sync_clients)))
          in
          (* shared pool: all clients pick targets from every uuid
             any side ever created — this is what manufactures the
             remote-delete-vs-pending races the model has to survive *)
          let shared = new_state base_uuid in
          let states = List.map (fun r -> r, shared) repos in
          let rounds = 150 in
          for i = 1 to rounds do
            (match rand_nth_bang rng clients with
             | Some c ->
                 run_ops_bang rng
                   { repo = Some c.c_repo; conn = c.c_conn
                   ; base_uuid = Some base_uuid
                   ; state = List.assoc c.c_repo states
                   ; gen_uuid = c.c_gen }
                   1 history
                   { pick_op_opts =
                       { enable_ops = None; disable_ops = None }
                   ; op_table_override
                   ; context =
                       Some
                         (wire_map
                            [ "phase", kw "chaos"
                            ; "round", Wire.Int i ]) }
             | None -> ());
            (* chaos: offline flips, offline op bursts, and restarts
               (re-split + un-apply + replay) — restarts must never
               resurrect ops into the pending queue *)
            (match rand_nth_bang rng clients with
             | Some c ->
                 let roll = rand_int_bang rng 20 in
                 (if roll < 4 then c.c_online <- not c.c_online
                  else if roll < 6 then begin
                    c.c_online <- false;
                    run_ops_bang rng
                      { repo = Some c.c_repo; conn = c.c_conn
                      ; base_uuid = Some base_uuid
                      ; state = List.assoc c.c_repo states
                      ; gen_uuid = c.c_gen }
                      (3 + rand_int_bang rng 6) history
                      { pick_op_opts =
                          { enable_ops = None; disable_ops = None }
                      ; op_table_override
                      ; context =
                          Some
                            (wire_map
                               [ "phase", kw "chaos-offline-burst"
                               ; "round", Wire.Int i ]) }
                  end
                  else if roll < 8 then begin
                    let before_ids =
                      List.map
                        (fun (t : Sync_client_op.local_tx_entry) -> t.tx_id)
                        (Sync_apply.pending_txs c.c_repo ())
                    in
                    c.c_conn <-
                      restart_sim_client ?ops_path:c.c_ops_path c.c_repo;
                    let after_rows = Sync_apply.pending_txs c.c_repo () in
                    let after_ids =
                      List.map
                        (fun (t : Sync_client_op.local_tx_entry) -> t.tx_id)
                        after_rows
                    in
                    let new_ids =
                      List.filter
                        (fun id -> not (List.mem id before_ids))
                        after_ids
                    in
                    let before = List.length before_ids in
                    let after = List.length after_ids in
                    (if after > before then begin
                       report_history_bang seed history
                         (Some
                            [ "type", kw "pending-grew-on-restart"
                            ; "repo", Wire.String c.c_repo
                            ; "before", Wire.Int before
                            ; "after", Wire.Int after ]);
                       List.iter
                         (fun (t : Sync_client_op.local_tx_entry) ->
                            if List.mem t.tx_id new_ids then
                              Printf.eprintf
                                "[chaos] repo=%s NEW pending tx_id=%s op=%s\n"
                                c.c_repo t.tx_id
                                (Option.value t.outliner_op ~default:"nil"))
                         after_rows
                     end);
                    check "pending did not grow on restart"
                      (after <= before)
                  end)
             | None -> ());
            chaos_sync_loop_bang rng server clients
          done;
          (* Settle through the same journal path, with draws that disable
             injected failures, partial acceptance, and lost responses. *)
          List.iter (fun c -> c.c_online <- true) clients;
          chaos_sync_loop_bang (fun () -> 0.99) server clients;
          assert_no_invalid_tx_bang seed history repro;
          List.iter
            (fun c ->
              let pend = Sync_apply.pending_txs c.c_repo () in
              (if pend <> [] then
                 report_history_bang seed history
                   (Some
                      ([ "type", kw "pending-undrained"
                      ; "repo", Wire.String c.c_repo
                      ; "count", Wire.Int (List.length pend) ]
                       @ List.concat_map
                           (fun (e : Sync_client_op.local_tx_entry) ->
                              [ "tx-id", Wire.String e.tx_id
                              ; "outliner-op"
                              , (match e.outliner_op with
                                 | Some o -> kw o
                                 | None -> Wire.Nil)
                              ; "tx-data", e.tx ])
                           pend)));
              check
                (Printf.sprintf "pending drained (%s)" c.c_repo)
                (pend = []))
            clients;
          let all_issues =
            List.map
              (fun c -> (c.c_repo, db_issues (db_of_conn c.c_conn)))
              clients
          in
          (if List.exists (fun (_, l) -> l <> []) all_issues then begin
             report_history_bang seed history
               (Some [ "type", kw "db-issues" ]);
             List.iter
               (fun (repo, issues) ->
                 List.iter
                   (fun (i : issue) ->
                      Printf.eprintf "[chaos] issue %s %s %s\n%!" repo
                        i.issue_type i.issue_uuid)
                   issues)
               all_issues
           end);
          List.iter
            (fun (repo, issues) ->
              check
                (Printf.sprintf "db %s issues empty" repo)
                (issues = []))
            all_issues;
          (* uuid-keyed full projection: every display conn must match
             the sim server's own image — block content, structure,
             properties, tags, refs, collapsed *)
          let display_maps =
            List.map
              (fun c ->
                (c.c_repo, full_attr_map (db_of_conn c.c_conn)))
              clients
          in
          assert_full_attrs_bang seed history
            ( ("server", full_attr_map (db_of_conn server.srv_conn))
             :: display_maps );
          assert_valid_dbs_bang seed history
            ( ("server", db_of_conn server.srv_conn)
            :: List.concat_map
                 (fun c ->
                   (c.c_repo ^ "-display", db_of_conn c.c_conn)
                   :: (match Sync_state.server_conn c.c_repo with
                       | Some srv ->
                           [ (c.c_repo ^ "-server", db_of_conn srv) ]
                       | None -> []))
                 clients );
          assert_checksum_cache_aligned_bang seed server
            (List.map (fun c -> (c.c_repo, c.c_conn)) clients)))

let test_pending_chaos_property_sim () =
  let base_seed = Option.value (env_seed ()) ~default:default_seed in
  let seed_count =
    match Sys.getenv_opt "DB_SYNC_CHAOS_SEEDS" with
    | Some s -> (try int_of_string s with _ -> 6)
    | None -> 6
  in
  for s = 0 to seed_count - 1 do
    let seed = base_seed + (7919 * s) in
    Printf.eprintf "[chaos] running seed=%d\n%!" seed;
    chaos_run_seed [ repo_a; repo_b ] seed
  done

(* 3 clients — same machinery, third party on the shared pool *)
let test_three_clients_chaos_property_sim () =
  let base_seed = Option.value (env_seed ()) ~default:default_seed in
  let seed_count =
    match Sys.getenv_opt "DB_SYNC_CHAOS3_SEEDS" with
    | Some s -> (try int_of_string s with _ -> 6)
    | None -> 6
  in
  for s = 0 to seed_count - 1 do
    let seed = base_seed + (7919 * s) in
    Printf.eprintf "[chaos3] running seed=%d\n%!" seed;
    chaos_run_seed [ repo_a; repo_b; repo_c ] seed
  done

(* Reduced from three-client seed 20364161. The offline insert uses a
   lookup ref for its destination and a string tempid inside the subtree. *)
let test_offline_subtree_inherits_moved_parent_page () =
  let server = make_server () in
  let conn = server.srv_conn in
  let rng = make_rng 20364161 in
  let old_page = rng_uuid rng and new_page = rng_uuid rng in
  let parent = rng_uuid rng and root = rng_uuid rng and child = rng_uuid rng in
  let block u = Option.get (ent_at_uuid (db_of_conn conn) u) in
  create_page_bang conn "old page" old_page;
  create_page_bang conn "new page" new_page;
  create_block_bang conn (block old_page) "parent" parent;
  let lookup u = Wire.Array [kw "block/uuid"; Wire.Uuid u] in
  let insert u target =
    let add a v = Wire.Array [kw "db/add"; Wire.String u; kw a; v] in
    [ add "block/uuid" (Wire.Uuid u); add "block/parent" target
    ; add "block/page" (lookup old_page) ]
  in
  let tx = insert root (lookup parent) @ insert child (Wire.String root) in
  move_block_bang conn parent new_page;
  chaos_apply_entry server
    (wire_map ["outliner-op", kw "insert-blocks"; "tx-data", Wire.Array tx]);
  let ref_uuid u a = ent_uuid (Option.get (Ldb.ref_ent (block u) a)) in
  check "nested parent preserved" (ref_uuid child "block/parent" = Some root);
  List.iter (fun u -> check "inherits moved page" (ref_uuid u "block/page" = Some new_page))
    [parent; root; child]

let test_three_clients_missing_reference_seeds () =
  List.iter (chaos_run_seed ~op_table_override:pre_editor_ops [ repo_a; repo_b; repo_c ]) [ 159717; 175555; 191393; 246826; 270583 ]

(* ---------- tests (cljs deftest order) ---------- *)

(* deftest rng-uuid-deterministic-test *)
let test_rng_uuid_deterministic () =
  let rng_a = make_rng 42
  and rng_b = make_rng 42
  and rng_c = make_rng 43 in
  let seq_a = List.init 3 (fun _ -> rng_uuid rng_a) in
  let seq_b = List.init 3 (fun _ -> rng_uuid rng_b) in
  let seq_c = List.init 3 (fun _ -> rng_uuid rng_c) in
  check "seq-a = seq-b" (seq_a = seq_b);
  check "seq-a <> seq-c" (seq_a <> seq_c)

(* deftest invalid-tx-repro-callback-test *)
let test_invalid_tx_repro_callback () =
  let seed = 7 in
  let history = ref [ [ ("type", kw "op"); ("op", kw "create-page") ] ] in
  let dummy_db = db_of (create_conn ()) in
  let tx_report =
    { db_before = dummy_db
    ; db_after = dummy_db
    ; tx_data =
        [ Datascript.datom ~e:1 ~a:"block/title" ~v:(String "oops") ~tx:1
            ~added:true () ]
    ; tx_meta = [ ("db-sync-sim", Bool true) ]
    ; tempids = [] }
  in
  let errors = [ "missing required key: block/page" ] in
  let { repro; restore } = install_invalid_tx_repro_bang seed history in
  Fun.protect
    ~finally:restore
    (fun () ->
      (match !Db_tx.transact_invalid_callback with
       | Some f -> f tx_report errors
       | None -> failwith "transact-invalid-callback not installed");
      let expected =
        Wire.Map
          [ kw "type", kw "invalid-tx"
          ; kw "tx-meta", Ds_wire.transit_of_tx_meta tx_report.tx_meta
          ; ( kw "tx-data"
            , Wire.List
                (List.map Ds_wire.transit_of_datom tx_report.tx_data) )
          ; ( kw "errors"
            , Wire.List (List.map (fun s -> Wire.String s) errors) ) ]
      in
      check "repro payload" (!repro = Some expected))

(* deftest sync-loop-all-offline-no-error-test *)
let test_sync_loop_all_offline_no_error () =
  let conn = create_conn () in
  let client = make_client repo_a in
  let server = make_server () in
  let clients =
    [ { repo = repo_a; conn; client; online = false; gen_uuid = None } ]
  in
  sync_loop_bang server clients;
  check "sync-loop returned" true

(* deftest two-clients-initial-sync-keeps-shared-base-page-test *)
let test_two_clients_initial_sync_keeps_shared_base_page () =
  let seed =
    match env_seed () with Some s -> s | None -> default_seed
  in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_conn ()
  and conn_b = create_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      Hashtbl.reset Sync_apply.repo_latest_remote_tx;
      List.iter
        (fun conn -> ensure_base_page_bang conn base_uuid)
        [ conn_a; conn_b ];
      List.iter
        (fun repo -> Sync_client_op.update_local_tx repo 0)
        [ repo_a; repo_b ];
      let base_a = ent_at_uuid (db_of_conn conn_a) base_uuid in
      let parent_uuid = gen_uuid ()
      and child_uuid = gen_uuid ()
      and target_uuid = gen_uuid () in
      let clients =
        [ { repo = repo_a; conn = conn_a; client = client_a; online = true
          ; gen_uuid = Some gen_uuid }
        ; { repo = repo_b; conn = conn_b; client = client_b; online = true
          ; gen_uuid = Some gen_uuid } ]
      in
      (match base_a with
       | Some base -> create_block_bang conn_a base "seed-parent" parent_uuid
       | None -> ());
      (match ent_at_uuid (db_of_conn conn_a) parent_uuid with
       | Some parent ->
           create_block_bang conn_a parent "seed-child" child_uuid
       | None -> ());
      (match base_a with
       | Some base -> create_block_bang conn_a base "" target_uuid
       | None -> ());
      ignore (sync_until_idle_bang server clients 64);
      match ent_at_uuid (db_of_conn conn_b) base_uuid with
      | Some base_b ->
          check "client-b shares base page uuid" true;
          check "client-b base page is a page" (is_page base_b);
          check "client-b base page not deleted"
            (Ldb.value base_b "logseq.property/deleted-at" = None)
      | None -> check "client-b shares base page uuid" false)

let test_retry_after_pending_insert_failure () =
  let conn = create_remote_conn () and ops = new_client_ops_db () in
  let page = Uuid_gen.uuid () in
  with_test_repos [ repo_a, { conn; ops_conn = Some ops } ] (fun () ->
      Datascript.unlisten conn ("db-sync-sim/" ^ repo_a);
      Db_listener.listen_db_changes ~handler_keys:[ "db-sync" ] repo_a conn;
      Sync_client_op.update_local_tx repo_a 0;
      let sql sql = Sqlite.exec ops ~sql ~bind:[||] in
      let save () = create_page_bang conn "Retry after failure" page in
      let visible c = Option.is_some (ent_at_uuid (db_of_conn c) page) in
      sql "create temp trigger reject_tx before insert on client_ops when new.kind='tx' \
           begin select raise(abort, 'pending insert failed'); end";
      let rejected =
        match save () with
        | () -> false
        | exception Db_listener.Pending_tx_rolled_back (Sqlite.Sqlite_error _) -> true
      in
      check "save reports the failed pending insert" rejected;
      check "failed edit is absent from display and queue"
        (not (visible conn) && Sync_apply.pending_txs repo_a () = []);
      sql "drop trigger reject_tx";
      save ();
      check "retry queues exactly one edit" (List.length (Sync_apply.pending_txs repo_a ()) = 1);
      check "retry survives display restart" (visible (restart_sim_client repo_a)))

let test_retry_history_after_pending_failure () =
  let conn = create_remote_conn () and ops = new_client_ops_db () in
  let page = Uuid_gen.uuid () and block = Uuid_gen.uuid () in
  with_test_repos [ repo_a, { conn; ops_conn = Some ops } ] (fun () ->
      Sync_client_op.update_local_tx repo_a 0;
      ensure_base_page_bang conn page;
      let entity id = Option.get (ent_at_uuid (db_of_conn conn) id) in
      create_block_bang conn (entity page) "before" block;
      update_title_bang conn block "after";
      Datascript.unlisten conn ("db-sync-sim/" ^ repo_a);
      Db_listener.listen_db_changes ~handler_keys:[ "db-sync" ] repo_a conn;
      let sql sql = Sqlite.exec ops ~sql ~bind:[||] in
      let retry action before after =
        sql "create temp trigger reject_tx before insert on client_ops when new.kind='tx' \
             begin select raise(abort, 'pending insert failed'); end";
        let result = action repo_a in
        check "failed history action leaves the title unchanged"
          (Wire.get "applied?" result = Some (Wire.Bool false)
           && ent_title_value (entity block) = Some before);
        sql "drop trigger reject_tx";
        ignore (action repo_a);
        check "retry applies the same history entry" (ent_title_value (entity block) = Some after)
      in
      retry Undo_redo.undo "after" "before";
      retry Undo_redo.redo "before" "after")

let test_offline_delete_preserves_concurrent_move () =
  let page = Uuid_gen.uuid ()
  and parent = Uuid_gen.uuid ()
  and moved = Uuid_gen.uuid ()
  and inserted = Uuid_gen.uuid ()
  and independent = Uuid_gen.uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let a =
    { repo = repo_a; conn = conn_a; client = make_client repo_a; online = true
    ; gen_uuid = None }
  and b =
    { repo = repo_b; conn = conn_b; client = make_client repo_b; online = true
    ; gen_uuid = None }
  in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some (new_client_ops_db ()) }
    ; repo_b, { conn = conn_b; ops_conn = Some (new_client_ops_db ()) } ]
    (fun () ->
      List.iter (fun repo -> Sync_client_op.update_local_tx repo 0) [repo_a; repo_b];
      let block conn uuid = Option.get (ent_at_uuid (db_of_conn conn) uuid) in
      ensure_base_page_bang conn_a page;
      create_block_bang conn_a (block conn_a page) "delete me" parent;
      create_block_bang conn_a (block conn_a page) "move me" moved;
      sync_loop_bang server [ a; b ];

      delete_block_bang conn_a parent;
      create_block_bang conn_a (block conn_a moved) "offline insert" inserted;
      create_block_bang conn_a (block conn_a page) "independent insert" independent;
      move_block_bang conn_b moved parent;
      sync_loop_bang server [ b ];
      check "the authoritative graph has the concurrent move"
        (Option.bind (Ldb.ref_ent (block server.srv_conn moved) "block/parent")
           ent_uuid = Some parent);

      ignore (sync_client_bang server a);
      check "the unsafe cascade stays recoverable"
        (Sync_client_op.get_failed_local_tx_count repo_a = 1);

      sync_loop_bang server [ a; b ];
      List.iter
        (fun conn ->
          check "the independent insert reaches every replica"
            (ent_at_uuid (db_of_conn conn) independent <> None);
          let insert = ent_at_uuid (db_of_conn conn) inserted in
          let parent_uuid =
            Option.bind insert (fun entity ->
              Option.bind (Ldb.ref_ent entity "block/parent") ent_uuid)
          in
          Alcotest.(check (option string)) "the moved parent survives"
            (Some parent) (Option.bind (Ldb.ref_ent (block conn moved) "block/parent") ent_uuid);
          Alcotest.(check (option string)) "the offline insert keeps its parent"
            (Some moved) parent_uuid;
          Alcotest.(check (option string)) "the offline insert keeps its title"
            (Some "offline insert")
            (Option.bind insert (fun entity -> Ldb.string_value entity "block/title")))
        [ server.srv_conn; conn_a; conn_b ])

let with_worker_pipeline (f : unit -> 'a) : 'a =
  let previous = !Db_tx.transact_pipeline_fn in
  Db_tx.transact_pipeline_fn := Some Worker_pipeline.transact_pipeline;
  Fun.protect f
    ~finally:(fun () -> Db_tx.transact_pipeline_fn := previous)

let annotate_subtree conn child linked =
  with_worker_pipeline (fun () ->
    let prop = Option.get (ensure_property_bang conn "Related node"
        (edn_wire "{:logseq.property/type :node :db/cardinality :db.cardinality/one}")) in
    let ident = Option.get (Ldb.ident_of prop) in
    let eid id = (Option.get (ent_at_uuid (db_of_conn conn) id)).id in
    ignore (apply_ops_bang conn
      (edn_wire (Printf.sprintf
        "[[:set-block-property [%d :%s %d]] [:collapse-expand-blocks [[{:block/uuid %s :block/collapsed? true}] {}]]]"
        (eid child) ident (eid linked) (uuid_lit child))) (Wire.Map []));
    ident)

(* The pre-edit tree and the intended edit determine the expected result.
   Agreement between replicas alone allows every replica to lose a subtree. *)
let editor_tree conn =
  block_attr_map (db_of_conn conn)
  |> UuidMap.filter_map (fun _ attrs ->
       if attrs.a_page then None
       else Some (attrs.a_title, attrs.a_parent, attrs.a_page_uuid))

let editor_case rng seed action =
  let gen () = rng_uuid rng in
  let page = gen () in
  let conn = create_remote_conn () and peer = create_remote_conn () in
  let server = make_server () in
  let clients =
    List.map (fun (repo, conn) ->
      { repo; conn; client = make_client repo; online = true; gen_uuid = Some gen })
      [ repo_a, conn; repo_b, peer ]
  in
  with_test_repos
    [ repo_a, { conn; ops_conn = Some (new_client_ops_db ()) }
    ; repo_b, { conn = peer; ops_conn = Some (new_client_ops_db ()) } ]
    (fun () ->
      List.iter (fun repo -> Sync_client_op.update_local_tx repo 0) [ repo_a; repo_b ];
      List.iter Sync_client_op.mark_pending_unapply_done [ repo_a; repo_b ];
      ensure_base_page_bang conn page;
      let add parent title =
        let id = gen () in
        create_block_bang conn (Option.get (ent_at_uuid (db_of_conn conn) parent)) title id;
        id
      in
      let root = add page "untouched" in
      let promote = action = "editor-promote" in
      let b = add root (if promote then "" else "B") in
      let a = add root "A-tail" in
      let target = if action = "cut-paste-block-with-child" then Some (add a "") else None in
      let child = add b "child" in
      let leaf = ref child in
      for i = 0 to rand_int_bang rng 4 do leaf := add !leaf (Printf.sprintf "depth-%d" i) done;
      for i = 1 to rand_int_bang rng 4 do ignore (add b (Printf.sprintf "sibling-%d" i)) done;
      let promoted = if promote then Some (add b "next") else None in
      let linked = gen () in
      create_page_bang conn "Linked page" linked;
      let property = annotate_subtree conn child linked in
      let split = gen () in
      let nested = gen () in
      let ids = Queue.of_seq (List.to_seq [ split; nested ]) in
      sync_loop_bang server clients;
      let before = editor_tree conn in
      let children replica id =
        Option.get (ent_at_uuid (db_of_conn replica) id) |> Ldb.get_children |> List.map ent_uuid_exn
      in
      let original_order = children conn b in
      let row text parent = Some text, Some parent, Some page in
      let reparent parent =
        UuidMap.remove b before
        |> UuidMap.map (fun (text, p, pg) -> text, (if p = Some b then Some parent else p), pg)
      in
      let expected, candidates =
        match action, promoted, target with
        | "editor-paste", _, _ ->
            (before |> UuidMap.add split (row "pasted" root) |> UuidMap.add nested (row "nested" split)), [ a ]
        | "editor-split", _, _ ->
            (before |> UuidMap.add a (row "A-" root) |> UuidMap.add split (row "tail" root)), [ a ]
        | _, Some next, _ ->
            UuidMap.add next (row "next" root) (reparent next), [ b ]
        | _, _, Some blank ->
            UuidMap.add b (row "B" a) (UuidMap.remove blank before), [ b; blank ]
        | _ -> UuidMap.add a (row "A-tailB" root) (reparent a), [ b ]
      in
      let history = ref [] in
      let ctx =
        { repo = Some repo_a; conn; base_uuid = Some page
        ; state = { pages = [ page ]; blocks = candidates }; gen_uuid = Some (fun () -> Queue.take ids) }
      in
      let verify label model replica =
        let prefix = Printf.sprintf "seed=%d %s %s " seed action label in
        check (prefix ^ "tree") (UuidMap.equal ( = ) model (editor_tree replica));
        let ent = Option.get (ent_at_uuid (db_of_conn replica) child) in
        let targets attr = List.map ent_uuid_exn (Ldb.ref_ents ent attr) in
        check (prefix ^ "property") (targets property = [ linked ]);
        check (prefix ^ "backlink") (List.mem linked (targets "block/refs"));
        check (prefix ^ "folded") (Ldb.value ent "block/collapsed?" = Some (Bool true))
      in
      let sync_and_verify model =
        sync_loop_bang server clients;
        verify "server" model server.srv_conn;
        verify "uploader" model conn;
        verify "peer" model peer
      in
      verify "fixture" before conn;
      run_ops_bang rng ctx 1 history
        { default_run_ops_opts with pick_op_opts = { enable_ops = Some [ action ]; disable_ops = None } };
      check ("generated " ^ action) (op_count history action = 1);
      verify "local" expected conn;
      sync_and_verify expected;
      let parent, order =
        match action, promoted, target with
        | ("editor-split" | "editor-paste"), _, _ -> root, [ a; split; b ]
        | _, Some next, _ -> next, List.tl original_order
        | _, _, Some _ -> b, original_order
        | _ -> a, original_order
      in
      List.iter (fun replica ->
        check (Printf.sprintf "seed=%d %s sibling order" seed action)
          (children replica parent = order)) [ conn; peer; server.srv_conn ];
      if Option.is_none target then begin
        ignore (Undo_redo.undo repo_a);
        verify "undo" before conn;
        sync_and_verify before;
        ignore (Undo_redo.redo repo_a);
        verify "redo" expected conn;
        sync_and_verify expected
      end;
      update_title_bang peer !leaf "edited on peer";
      let edited = UuidMap.update !leaf (Option.map (fun (_, p, pg) -> Some "edited on peer", p, pg)) expected in
      sync_and_verify edited;
      (* A peer writes to the deepest descendant while A moves the subtree
         to another page. Both writes must survive in either upload order. *)
      let destination =
        if action = "editor-paste" then
          ent_uuid_exn (Option.get (sim_journal_page_bang rng conn))
        else (
          let id = gen () in
          create_page_bang conn "Destination" id;
          id)
      in
      sync_and_verify edited;
      let moving = block_and_descendant_uuids (db_of_conn conn)
          (Option.get (ent_at_uuid (db_of_conn conn) child)) in
      move_block_bang conn child destination;
      update_title_bang peer !leaf "offline draft";
      update_title_bang peer !leaf "offline final";
      let moved = UuidMap.mapi (fun id (title, parent, pg) ->
        ( (if id = !leaf then Some "offline final" else title)
        , (if id = child then Some destination else parent)
        , (if UuidSet.mem id moving then Some destination else pg) )) edited in
      (* Reopen the peer with two unacknowledged writes before reconnecting. *)
      let reopened = restart_sim_client repo_b in
      verify "offline restart"
        (UuidMap.update !leaf (Option.map (fun (_, p, pg) -> Some "offline final", p, pg)) edited)
        reopened;
      let peer_client = { (List.nth clients 1) with conn = reopened } in
      let writer = List.hd clients in
      let order = if rand_int_bang rng 2 = 0 then [ peer_client; writer ] else [ writer; peer_client ] in
      sync_loop_bang server order;
      verify "reconnected server" moved server.srv_conn;
      verify "reconnected uploader" moved conn;
      verify "reconnected peer" moved reopened;
      if action = "editor-forward-delete" then begin
        let replicas = [ "writer", conn; "peer", reopened; "server", server.srv_conn ] in
        delete_page_bang conn destination;
        sync_loop_bang server order;
        let recycled replica = List.mem destination (recycled_uuids (db_of_conn replica)) in
        List.iter (fun (name, replica) -> check (name ^ " recycled") (recycled replica)) replicas;
        ignore (apply_ops_bang reopened
          (edn_wire (Printf.sprintf "[[:restore-recycled [%s]]]" (uuid_lit destination)))
          (Wire.Map []));
        sync_loop_bang server order;
        List.iter (fun (name, replica) ->
          check (name ^ " restored") (not (recycled replica));
          verify (name ^ " restored subtree") moved replica) replicas
      end)

let test_merge_node_reference action linked =
  let rng = make_rng 453124065 in
  let gen () = rng_uuid rng in
  let page = gen () in
  let conn = create_remote_conn () and peer = create_remote_conn () in
  let server = make_server () in
  let clients = List.map (fun (repo, conn) ->
      { repo; conn; client = make_client repo; online = true; gen_uuid = Some gen })
      [ repo_a, conn; repo_b, peer ] in
  with_test_repos
    [ repo_a, { conn; ops_conn = Some (new_client_ops_db ()) }
    ; repo_b, { conn = peer; ops_conn = Some (new_client_ops_db ()) } ]
    (fun () ->
      List.iter (fun repo -> Sync_client_op.update_local_tx repo 0) [ repo_a; repo_b ];
      let left = gen () in
      let right = gen () in
      let child = gen () in
      let ent c id = Option.get (ent_at_uuid (db_of_conn c) id) in
      let eid id = (ent conn id).id in
      let refs c = Ldb.ref_ents (ent c left) "block/refs" |> List.map ent_uuid_exn in
      let apply str = ignore (apply_ops_bang conn (edn_wire str) (Wire.Map [])) in
      with_worker_pipeline (fun () ->
        ensure_base_page_bang conn page;
        create_block_bang conn (ent conn page) "Beta" right;
        create_block_bang conn (ent conn page) "Alpha-" left;
        create_block_bang conn (ent conn right) "note" child;
        let tag = Option.get (ensure_class_bang rng conn) in
        apply (Printf.sprintf "[[:batch-set-property [[%d] :block/tags %d {}]]]" (eid right) tag.id);
        let prop = Option.get (ensure_property_bang conn "Related"
            (edn_wire "{:logseq.property/type :node :db/cardinality :db.cardinality/one}")) in
        if linked then
          apply (Printf.sprintf "[[:set-block-property [%d :%s %d]]]" (eid left)
            (Option.get (Ldb.ident_of prop)) (eid right)));
      sync_loop_bang server clients;
      List.iter (fun c -> check "initial backlink" (List.mem right (refs c) = linked))
        [conn; server.srv_conn; peer];
      with_worker_pipeline (fun () ->
        ignore (Option.get (op_editor action rng conn { pages = [page]; blocks = [right] } (Some gen))));
      check "local merge" (ent_title_value (ent conn left) = Some "Alpha-Beta");
      sync_loop_bang server clients;
      List.iter (fun (name, c) ->
        check (name ^ " child moved") (Option.bind (Ldb.ref_ent (ent c child) "block/parent") ent_uuid = Some left);
        check (name ^ " right removed") (ent_at_uuid (db_of_conn c) right = None);
        Alcotest.(check (option string)) (name ^ " merged title")
          (Some "Alpha-Beta") (ent_title_value (ent c left)))
        [ "server", server.srv_conn; "peer", peer; "writer", conn ])

let test_editor_subtree_preservation_property () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  List.iter (editor_case rng seed)
    [ "editor-backspace"; "editor-forward-delete"; "editor-promote"; "editor-split"
    ; "editor-paste"; "cut-paste-block-with-child" ]

(* Duplicate fractional keys may be repaired during sync. Compare the
   ordered children a user sees, including a child's position after a move. *)
let user_facts conn =
  let db = db_of_conn conn in
  UuidMap.mapi (fun id attrs ->
    let ent = Option.get (ent_at_uuid db id) in
    let children = List.map ent_uuid_exn (Ldb.get_children ent) in
    ("children", children) :: List.remove_assoc "block/order" attrs)
    (full_attr_map db)

(* Take a snapshot before the ACK can overwrite the writer's display.
   With one writer, reconnect must preserve the entire accepted batch. *)
let serial_edit_batches seed =
  let rng = make_rng seed in
  let gen () = rng_uuid rng in
  let page = gen () in
  let state = new_state page and history = ref [] in
  let server = make_server () in
  let clients =
    List.map (fun repo ->
      { repo; conn = create_remote_conn (); client = make_client repo
      ; online = true; gen_uuid = Some gen }) [ repo_a; repo_b ]
  in
  with_test_repos
    (List.map (fun (c : sim_client) -> c.repo, { conn = c.conn; ops_conn = Some (new_client_ops_db ()) }) clients)
    (fun () ->
      List.iter (fun (c : sim_client) -> Sync_client_op.update_local_tx c.repo 0) clients;
      ensure_base_page_bang (List.hd clients).conn page;
      sync_loop_bang server clients;
      for batch = 1 to 12 do
        let writer = Option.get (rand_nth_bang rng clients) in
        let ctx =
          { repo = Some writer.repo; conn = writer.conn; base_uuid = Some page
          ; state; gen_uuid = Some gen }
        in
        let label = Printf.sprintf "before sync seed=%d batch=%d" seed batch in
        (* Some actions have no eligible target. Count recorded edits, not draws. *)
        let target = List.length !history + 1 + rand_int_bang rng 8 in
        let rec fill attempts =
          let remaining = target - List.length !history in
          if remaining > 0 then begin
            if attempts = 0 then failwith (label ^ " no eligible operations");
            run_ops_bang rng ctx remaining history default_run_ops_opts;
            fill (attempts - 1)
          end
        in
        fill 32;
        let expected = user_facts writer.conn in
        sync_loop_bang server clients;
        assert_full_attrs_bang seed history
          ((label, expected) :: ("server", user_facts server.srv_conn)
           :: List.map (fun (c : sim_client) -> c.repo, user_facts c.conn) clients);
        List.iter (fun (c : sim_client) ->
          check (label ^ " pending drained") (Sync_apply.pending_txs c.repo () = []);
          check (label ^ " no failed edits") (Sync_client_op.get_failed_local_tx_count c.repo = 0))
          clients
      done)

(* Each writer owns its own rows, even when the destination page is shared.
   Derive the oracle before any remote apply can overwrite a local edit. *)
module Independent_clients = struct
  let block conn id = Option.get (ent_at_uuid (db_of conn) id)

  let edit (c : sim_client) seed root destination =
    let rng = make_rng seed in
    let gen () = rng_uuid rng in
    let conn = c.conn in
    let text value =
      Printf.sprintf "**离线** 📝 %s %s-%s [file](../assets/note.pdf)"
        (Db_test_util.unicode_sample "e_nfd") c.repo value in
    let size = if rand_int_bang rng 12 = 0 then 64 else 4 + rand_int_bang rng 9 in
    let ids = List.init size (fun _ -> gen ()) in
    let rows = List.mapi (fun i id ->
        wire_map ["block/uuid", Wire.Uuid id; "block/title", Wire.String (text (string_of_int i))]) ids in
    let extra = gen () in
    let anchor = gen () in
    let opts = wire_map ["keep-uuid?", Wire.Bool true; "sibling?", Wire.Bool false; "outliner-op", kw "paste"] in
    ignore (apply_ops_bang conn
              (Wire.Array [Wire.Array [kw "insert-blocks"; Wire.Array [Wire.Array rows; Wire.Uuid root; opts]]])
              (wire_map ["outliner-op", kw "paste"]));
    List.iter (fun id -> ignore (block conn id)) ids;
    create_block_bang conn (block conn destination) (c.repo ^ "-target") anchor;
    create_block_bang conn (block conn (List.hd ids)) (text "child") extra;
    move_block_bang conn (List.hd ids) anchor;
    let links = wire_map
        [ "block/uuid", Wire.Uuid anchor
        ; "block/title", Wire.String (Printf.sprintf "%s [[%s]] [[%s]]" (text "links") root extra)
        ; "block/refs", Wire.Array (List.map (fun id -> wire_map ["block/uuid", Wire.Uuid id]) [root; extra]) ] in
    ignore (apply_ops_bang conn
              (Wire.Array [Wire.Array [kw "save-block"; Wire.Array [links; Wire.Map []]]]) (Wire.Map []));
    let live = ref (List.tl ids) in
    let steps = if size = 64 then 64 else 8 + rand_int_bang rng 13 in
    for i = 0 to steps - 1 do
      let id = Option.get (rand_nth_bang rng !live) in
      let parent = Option.get (rand_nth_bang rng [root; anchor]) in
      match rand_int_bang rng 5 with
      | 0 ->
          let fresh = gen () in
          create_block_bang conn (block conn parent) (text fresh) fresh;
          live := !live @ [fresh]
      | 1 -> move_block_bang conn id parent
      | 2 ->
          if List.length !live > 2 then begin
            delete_block_bang conn id;
            live := List.filter ((<>) id) !live
          end
      | 3 ->
          let row = wire_map ["block/uuid", Wire.Uuid id; "block/collapsed?", Wire.Bool (i mod 2 = 0)] in
          ignore (apply_ops_bang conn
            (Wire.Array [Wire.Array [kw "collapse-expand-blocks"; Wire.Array [Wire.Array [row]; Wire.Map []]]])
            (Wire.Map []))
      | _ -> update_title_bang conn id (text (string_of_int i))
    done;
    let before = editor_tree conn in
    List.iter (fun value -> update_title_bang conn extra (text value)) ["draft"; "final"];
    for _ = 1 to 2 do ignore (Undo_redo.undo c.repo) done;
    check (c.repo ^ " undo") (UuidMap.equal (=) before (editor_tree conn));
    for _ = 1 to 2 do ignore (Undo_redo.redo c.repo) done;
    check (c.repo ^ " redo") (ent_title_value (block conn extra) = Some (text "final"));
    Printf.printf "stream %s %d %d %d\n%!" c.repo seed size steps;
    root :: anchor :: List.hd ids :: extra :: !live

  let restart (clients : sim_client array) paths i =
    let c = clients.(i) in
    let before = editor_tree c.conn in
    let cursor = Sync_client_op.get_local_tx c.repo in
    let pending () = Sync_client_op.get_pending_local_tx_ids c.repo () in
    let queue = pending () in
    let conn = restart_sim_client ~ops_path:paths.(i) c.repo in
    clients.(i) <- { c with conn; client = make_client c.repo };
    check (c.repo ^ " restart cursor") (Sync_client_op.get_local_tx c.repo = cursor);
    check (c.repo ^ " restart queue") (pending () = queue);
    check (c.repo ^ " restart graph") (UuidMap.equal (=) before (editor_tree conn))

  let reconnect server (clients : sim_client array) paths rng =
    let first = rand_int_bang rng 3 in
    let second = (first + 1 + rand_int_bang rng 2) mod 3 in
    let order = [first; second; 3 - first - second] in
    let plan i =
      let c = clients.(i) in
      fst (build_upload_plan ~repo:c.repo ~server c.conn (Sync_apply.pending_tx_rows c.repo ())) in
    let before = server.srv_counter in
    let delayed = plan second in
    let entries = plan first in
    let prefix = 1 + rand_int_bang rng (List.length entries) in
    let pre = rand_int_bang rng 3 in
    Printf.printf "network %d %d restart %d lost-ack %d\n%!" first second pre prefix;
    restart clients paths pre;
    check "delayed request" (delayed <> []);
    (* Lose the response after a prefix is durable. The retry and the
       other writer's delayed request must both use their original cursor. *)
    check "accepted prefix" (fst (server_upload_bang server before (take prefix entries)));
    restart clients paths first;
    let confirmed = server.srv_counter in
    List.iter (fun batch ->
        check "stale request" (not (fst (server_upload_bang server before batch)));
        check "no duplicate commit" (confirmed = server.srv_counter)) [delayed; entries];
    for _ = 1 to 2 + rand_int_bang rng 6 do
      let i = rand_int_bang rng 3 in
      match rand_int_bang rng 4 with
      | 0 -> restart clients paths i
      | 1 ->
          let repo = clients.(i).repo in
          let cursor = Option.get (Sync_client_op.get_local_tx repo) in
          ignore (server_pull server cursor);
          check "lost pull keeps cursor" (Sync_client_op.get_local_tx repo = Some cursor)
      | _ -> ignore (sync_client_bang server clients.(i))
    done;
    sync_loop_bang server (List.map (Array.get clients) order)

  let encrypted_replay base server =
    let key = await (!Sync_crypt.generate_aes_key_fn ()) in
    let receiver = conn_from_db base in
    let encrypted = ref false in
    List.iter (fun entry ->
        let input = Wire.Array entry.srv_tx in
        let sealed = await (Sync_crypt.encrypt_tx_data key input) in
        if sealed <> input then encrypted := true;
        let wire = Transit_codec.to_string sealed in
        let opened = await (Sync_crypt.decrypt_tx_data key (Transit_codec.of_string wire)) in
        if Transit_codec.to_string opened <> Transit_codec.to_string input then failwith "encrypted journal mismatch";
        ignore (Db_transact.transact receiver (Wire.as_seq opened) []))
      server.srv_txs;
    check "encrypted titles" !encrypted;
    check "encrypted replay" (UuidMap.equal (=) (user_facts receiver) (user_facts server.srv_conn))

  let with_offline_clients server names f =
    let clients = Array.map (fun repo ->
        let conn = create_remote_conn ~db:(db_of server.srv_conn) () in
        { repo; conn; client = make_client repo; online = true; gen_uuid = None })
        names in
    let stores = Array.map (fun _ -> new_client_ops_db_with_path ()) clients in
    let paths = Array.map fst stores in
    let repos = Array.mapi (fun i (c : sim_client) ->
        c.repo, { conn = c.conn; ops_conn = Some (snd stores.(i)) }) clients in
    Fun.protect ~finally:(fun () -> Array.iter Sys.remove paths) (fun () ->
      with_test_repos (Array.to_list repos) (fun () ->
        Array.iter (fun (c : sim_client) ->
            Sync_client_op.mark_pending_unapply_done c.repo;
            Sync_client_op.update_local_tx c.repo 0) clients;
        f clients paths))

  let change_descendant conn leaf sibling added kind =
    let apply name args =
      ignore (apply_ops_bang conn (Wire.Array [Wire.Array [kw name; Wire.Array args]]) (Wire.Map []))
    in
    match kind with
    | `Local -> update_title_bang conn sibling "unrelated"
    | `Edit -> update_title_bang conn leaf "remote edit"
    | `Insert -> create_block_bang conn (block conn leaf) "remote child" added
    | `Move_in -> move_block_bang conn sibling leaf
    | `Move_out ->
        move_block_bang conn leaf sibling;
        update_title_bang conn leaf "moved and edited"
    | `Fold ->
        let row = wire_map ["block/uuid", Wire.Uuid leaf; "block/collapsed?", Wire.Bool true] in
        apply "collapse-expand-blocks" [Wire.Array [row]; Wire.Map []]
    | `Property ->
        let p = Option.get (ensure_property_bang conn sim_default_property_title sim_default_property_schema) in
        apply "set-block-property" [Wire.Uuid leaf; kw (Option.get (Ldb.ident_of p)); Wire.String "remote value"]
    | `Tag ->
        let tag = Option.get (ensure_class_bang (make_rng 1337) conn) in
        apply "set-block-property" [Wire.Uuid leaf; kw "block/tags"; Wire.Int tag.id]

  let delete_history seed kind history interrupted =
    let rng = make_rng seed in
    let gen () = rng_uuid rng in
    let page = gen () in
    let root = gen () in
    let leaf = gen () in
    let sibling = gen () in
    let added = gen () in
    let server = make_server () in
    let db = server.srv_conn in
    ensure_base_page_bang db page;
    create_block_bang db (block db page) "parent" root;
    create_block_bang db (block db root) "leaf" leaf;
    create_block_bang db (block db page) "sibling" sibling;
    let delete conn =
      ignore (apply_ops_bang conn
                (Wire.Array [Wire.Array [kw "delete-blocks";
                  Wire.Array [Wire.Array [Wire.Uuid root]; Wire.Map []]]])
                (wire_map ["outliner-op", kw "delete-blocks"]))
    in
    let present conn id = ent_at_uuid (db_of conn) id <> None in
    with_offline_clients server [|repo_a; repo_b|] (fun clients paths ->
        let a () = clients.(0).conn and b = clients.(1) in
        let change conn = change_descendant conn leaf sibling added kind in
        let change_first = history <> `Delete_first in
        if change_first then begin
          if kind = `Local then update_title_bang (a ()) leaf "my draft";
          delete (a ());
          check "offline delete" (not (present (a ()) leaf));
          if history <> `Delete then begin
            ignore (Undo_redo.undo repo_a);
            check "offline undo" (present (a ()) leaf);
            if history = `Redo then begin
              ignore (Undo_redo.redo repo_a);
              check "offline redo" (not (present (a ()) root))
            end
          end
        end else begin
          change (a ());
          let id, text = if kind = `Edit then leaf, "remote edit" else added, "remote child" in
          check "offline write applied" (ent_title_value (block (a ()) id) = Some text)
        end;
        let pending = Sync_apply.pending_tx_rows repo_a () in
        if interrupted then begin
          update_title_bang b.conn sibling "first pull";
          sync_loop_bang server [b];
          let disconnect _ _ _ = false, server.srv_counter in
          check "pulled without uploading" (sync_client_bang ~upload:disconnect server clients.(0));
          let ids rows = List.map (fun (r : Sync_client_op.pending_tx_row) -> r.tx_id) rows in
          check "original history still pending" (ids pending = ids (Sync_apply.pending_tx_rows repo_a ()))
        end;
        restart clients paths 0;
        let initial = user_facts db in
        if change_first then change b.conn else delete b.conn;
        sync_loop_bang server [b];
        let expected = user_facts db in
        let target = if kind = `Local then sibling else leaf in
        check "remote change committed" (UuidMap.find_opt target initial <> UuidMap.find_opt target expected);
        sync_loop_bang server [b; clients.(0)];
        restart clients paths 0;
        let failed = Sync_client_op.get_failed_local_tx_count repo_a in
        if not change_first then begin
          check "committed delete retained" (not (present db root || present db leaf));
          if kind = `Edit then begin
            let row = List.hd pending in
            check "offline edit retained in failed history" (failed = 1 &&
                (Option.get (Sync_client_op.get_local_tx_entry repo_a row.tx_id)).tx = row.tx)
          end else begin
            let child = block db added in
            check "orphaned insertion recovered" (failed = 0 && ent_title_value child = Some "remote child");
            check "reachable from the page" (Option.bind (Ldb.ref_ent child "block/parent") ent_uuid = Some page)
          end
        end else if kind = `Local then begin
          check "no self conflict" (failed = 0);
          check "unrelated change" (ent_title_value (block db sibling) = Some "unrelated");
          check "local delete history" (present db root = (history = `Undo));
          if history = `Undo then check "local draft" (ent_title_value (block db leaf) = Some "my draft")
        end else begin
          check "each stale history entry is recoverable" (failed > 0 && failed = List.length pending);
          check "accepted subtree retained" (UuidMap.equal (=) expected (user_facts db))
        end;
        List.iter (fun conn -> check "replica after restart" (UuidMap.equal (=) (user_facts db) (user_facts conn)))
          [a (); b.conn];
        update_title_bang (a ()) sibling "after restart";
        sync_loop_bang server [clients.(0); b];
        check "follow-up saved" (ent_title_value (block b.conn sibling) = Some "after restart");
        if not change_first && kind = `Edit then begin
          let row = List.hd pending in
          check "failed payload survives subsequent upload"
            ((Option.get (Sync_client_op.get_local_tx_entry repo_a row.tx_id)).tx = row.tx)
        end;
        check "no additional failures" (Sync_client_op.get_failed_local_tx_count repo_a = failed);
        check "peer writes accepted" (Sync_client_op.get_failed_local_tx_count repo_b = 0);
        List.iter (fun repo ->
            check "settled" (Sync_apply.pending_txs repo () = []);
            check "caught up" (Sync_client_op.get_local_tx repo = Some server.srv_counter))
          [repo_a; repo_b])

  let delete_history_cases interrupted =
    let case label kind (action, history) =
      Alcotest.test_case (label ^ " " ^ action) `Quick
        (fun () -> delete_history (Option.value (env_seed ()) ~default:default_seed) kind history interrupted)
    in
    List.concat_map (fun (label, kind) ->
        let actions = ["delete", `Delete; "undo", `Undo; "redo", `Redo] in
        let actions = if kind = `Edit || kind = `Insert then ("delete first", `Delete_first) :: actions else actions in
        List.map (case label kind) actions)
      ["local", `Local; "edit", `Edit; "insert", `Insert; "move in", `Move_in; "move out", `Move_out;
       "fold", `Fold; "property", `Property; "tag", `Tag]

  let property_clear batch kind interrupted () =
    let rng = make_rng (Option.value (env_seed ()) ~default:default_seed) in
    let gen () = rng_uuid rng in
    let page = gen () and leaf = gen () and root = gen () and sibling = gen () in
    let value = gen () and other = gen () and note = gen () in
    let owners = if batch then [leaf, value; root, other] else [leaf, value] in
    let conflict = List.mem kind [`Edit; `Insert; `Direct; `Wrapped] in
    let server = make_server () in
    let db = server.srv_conn in
    ensure_base_page_bang db page;
    create_block_bang db (block db page) "parent" root;
    create_block_bang db (block db root) "leaf" leaf;
    create_block_bang db (block db page) "sibling" sibling;
    with_offline_clients server [|repo_a; repo_b|] (fun clients paths ->
        let a () = clients.(0).conn and b = clients.(1) in
        let apply name args =
          ignore (apply_ops_bang (a ()) (Wire.Array [Wire.Array [kw name; Wire.Array args]])
                    (wire_map ["outliner-op", kw name]))
        in
        let p = Option.get (ensure_property_bang (a ()) sim_default_property_title sim_default_property_schema) in
        let ident = Option.get (Ldb.ident_of p) in
        let link_property = Option.get (ensure_property_bang (a ()) "Link Test"
            (edn_wire "{:logseq.property/type :node :db/cardinality :db.cardinality/one}")) in
        let link = Option.get (Ldb.ident_of link_property) in
        let target conn = Ldb.ref_ent (block conn sibling) link in
        let check_link conn =
          match kind with
          | `Direct -> check "direct reference" (Option.bind (target conn) ent_uuid = Some value)
          | `Wrapped -> check "wrapped reference" (Option.bind (target conn) ent_title_value = Some value)
          | `Plain -> check "plain title" (ent_title_value (block conn sibling) = Some value)
          | _ -> ()
        in
        let title conn id = Option.bind (ent_at_uuid (db_of conn) id) ent_title_value in
        let linked conn owner = Option.bind (Ldb.ref_ent (block conn owner) ident) ent_uuid in
        List.iter (fun (owner, id) ->
            apply "create-property-text-block"
              [Wire.Uuid owner; kw ident; Wire.String "text value"; wire_map ["new-block-id", Wire.Uuid id]]) owners;
        if kind = `Existing_child then create_block_bang (a ()) (block (a ()) value) "old note" note;
        sync_loop_bang server [clients.(0); b];
        List.iter (fun (owner, id) -> check "initial value" (linked db owner = Some id)) owners;
        if batch then apply "batch-remove-property" [Wire.Array [Wire.Uuid leaf; Wire.Uuid root]; kw ident]
        else apply "remove-block-property" [Wire.Uuid leaf; kw ident];
        List.iter (fun (owner, _) -> check "offline clear" (linked (a ()) owner = None)) owners;
        if interrupted then begin
          update_title_bang b.conn sibling "first pull";
          sync_loop_bang server [b];
          let disconnect _ _ _ = false, server.srv_counter in
          check "pulled without uploading" (sync_client_bang ~upload:disconnect server clients.(0))
        end;
        restart clients paths 0;
        (match kind with
         | `Edit -> update_title_bang b.conn value "peer edit"
         | `Insert -> create_block_bang b.conn (block b.conn value) "peer note" note
         | `Direct | `Wrapped ->
             let v = if kind = `Direct then Wire.Int (block b.conn value).id else Wire.String value in
             ignore (apply_ops_bang b.conn
                       (Wire.Array [Wire.Array [kw "set-block-property"; Wire.Array [Wire.Uuid sibling; kw link; v]]])
                       (Wire.Map []))
         | `Plain -> update_title_bang b.conn sibling value
         | `Unrelated | `Existing_child -> update_title_bang b.conn sibling "unrelated");
        sync_loop_bang server [b];
        check_link db;
        if kind = `Edit then check "peer edit accepted" (title db value = Some "peer edit");
        if kind = `Insert then check "peer note accepted" (title db note = Some "peer note");
        sync_loop_bang server [clients.(0); b];
        restart clients paths 0;
        update_title_bang (a ()) root "after restart";
        sync_loop_bang server [clients.(0); b];
        check "failed clear" (Sync_client_op.get_failed_local_tx_count repo_a = (if conflict then 1 else 0));
        check "queue drained" (Sync_apply.pending_tx_rows repo_a () = []);
        List.iter (fun conn ->
            check_link conn;
            check "subsequent upload" (title conn root = Some "after restart");
            List.iter (fun (owner, id) ->
                check "owner link" (linked conn owner = (if conflict then Some id else None));
                if conflict || (id = value && kind = `Existing_child) then
                  check "value text" (title conn id = Some (if id = value && kind = `Edit then "peer edit" else "text value"))
                else check "unused value removed" (ent_at_uuid (db_of conn) id = None)) owners;
            if kind = `Insert || kind = `Existing_child then begin
              check "note text" (title conn note = Some (if kind = `Insert then "peer note" else "old note"));
              check "note parent" (Option.bind (Ldb.ref_ent (block conn note) "block/parent") ent_uuid = Some value)
            end) [db; a (); b.conn])

  let property_clear_cases =
    List.concat_map (fun (mode, batch) ->
        List.concat_map (fun (name, kind) ->
            List.map (fun (suffix, interrupted) ->
                Alcotest.test_case (mode ^ " " ^ name ^ suffix) `Quick (property_clear batch kind interrupted))
              ["", false; " interrupted", true])
          ["edit", `Edit; "insert", `Insert; "direct", `Direct; "wrapped", `Wrapped; "plain", `Plain;
           "unrelated", `Unrelated; "existing child", `Existing_child])
      ["single", false; "batch", true]

  let escaped_subtree seed =
    let rng = make_rng seed in
    let gen () = rng_uuid rng in
    let page = gen () in
    let dest = gen () in
    let chain = List.init (4 + rand_int_bang rng 6) (fun _ -> gen ()) in
    let index = 1 + rand_int_bang rng (List.length chain - 2) in
    let moved = List.nth chain index in
    let leaf = List.hd (List.rev chain) in
    let added = gen () in
    let server = make_server () in
    let db = server.srv_conn in
    ensure_base_page_bang db page;
    create_page_bang db "Escape" dest;
    ignore (List.fold_left (fun parent id ->
        create_block_bang db (block db parent) id id;
        id) page chain);
    let client repo =
      { repo; conn = create_remote_conn ~db:(db_of db) (); online = true
      ; client = make_client repo; gen_uuid = None } in
    let a = client repo_a and b = client repo_b and c = client repo_c in
    let writers = if rand_int_bang rng 2 = 0 then [b; c] else [c; b] in
    Printf.printf "escape %d %d %s\n%!" (List.length chain) index (List.hd writers).repo;
    with_test_repos
      (List.map (fun (c : sim_client) -> c.repo, {conn = c.conn; ops_conn = Some (new_client_ops_db ())})
         [a; b; c])
      (fun () ->
        List.iter (fun repo -> Sync_client_op.update_local_tx repo 0) [repo_a; repo_b; repo_c];
        ignore (apply_ops_bang a.conn
                  (Wire.Array [Wire.Array [kw "delete-blocks";
                    Wire.Array [Wire.Array [Wire.Uuid (List.hd chain)]; Wire.Map []]]])
                  (wire_map ["outliner-op", kw "delete-blocks"]));
        check "offline deletion applied" (ent_at_uuid (db_of a.conn) (List.hd chain) = None);
        move_block_bang b.conn moved dest;
        update_title_bang c.conn leaf "edited offline";
        create_block_bang c.conn (block c.conn leaf) "added offline" added;
        (* Publish the move and edit before replaying the stale ancestor delete. *)
        sync_loop_bang server writers;
        let survivors = added :: List.drop index chain in
        let select conn = UuidMap.filter (fun id _ -> List.mem id survivors) (user_facts conn) in
        let expected = select db in
        check "entire escaped branch present" (UuidMap.cardinal expected = List.length survivors);
        check "moved out" (Option.bind (Ldb.ref_ent (block db moved) "block/parent") ent_uuid = Some dest);
        check "edited leaf" (ent_title_value (block db leaf) = Some "edited offline");
        check "added child" (ent_title_value (block db added) = Some "added offline");
        sync_loop_bang server (writers @ [a]);
        (* The conflicting upload is blocked as a whole, including the original root. *)
        check "one recoverable delete" (Sync_client_op.get_failed_local_tx_count repo_a = 1);
        List.iter (fun repo ->
            check "no other failed writes" (Sync_client_op.get_failed_local_tx_count repo = 0))
          [repo_b; repo_c];
        List.iter (fun conn ->
            check "blocked delete retains the root" (ent_at_uuid (db_of conn) (List.hd chain) <> None);
            check "stale delete preserves the moved subtree" (UuidMap.equal (=) expected (select conn)))
          [db; a.conn; b.conn; c.conn];
        List.iter (fun repo ->
            check "settled" (Sync_apply.pending_txs repo () = []);
            check "caught up" (Sync_client_op.get_local_tx repo = Some server.srv_counter))
          [repo_a; repo_b; repo_c])

  let run seed =
    Printf.printf "fault seed %d\n%!" seed;
    let rng = make_rng seed in
    let gen () = rng_uuid rng in
    let page = gen () in
    let dest = gen () in
    let roots = Array.init 3 (fun _ -> gen ()) in
    let server = make_server () in
    ensure_base_page_bang server.srv_conn page;
    create_page_bang server.srv_conn "Destination" dest;
    Array.iter (fun id -> create_block_bang server.srv_conn (block server.srv_conn page) id id) roots;
    with_offline_clients server [|repo_a; repo_b; repo_c|] (fun clients paths ->
        let base = db_of server.srv_conn in
        let expected = ref (user_facts server.srv_conn) in
        let anchors = ref [] in
        Array.iteri (fun i c ->
            let ids = edit c (1 + rand_int_bang rng 2147483646) roots.(i) dest in
            anchors := List.nth ids 1 :: !anchors;
            let facts = user_facts c.conn in
            List.iter (fun id -> expected := UuidMap.add id (UuidMap.find id facts) !expected) ids)
          clients;
        reconnect server clients paths rng;
        let final = user_facts server.srv_conn in
        let children id = List.sort String.compare (List.assoc "children" (UuidMap.find id final)) in
        check "source roots" (children page = List.sort String.compare (Array.to_list roots));
        check "destination anchors" (children dest = List.sort String.compare !anchors);
        encrypted_replay base server;
        List.iter (fun id -> expected := UuidMap.add id (UuidMap.find id final) !expected) [page; dest];
        let replicas = Array.to_list (Array.map (fun (c : sim_client) ->
            check (c.repo ^ " pending") (Sync_apply.pending_txs c.repo () = []);
            check (c.repo ^ " cursor") (Sync_client_op.get_local_tx c.repo = Some server.srv_counter);
            check (c.repo ^ " failed writes") (Sync_client_op.get_failed_local_tx_count c.repo = 0);
            c.repo, user_facts c.conn) clients) in
        assert_full_attrs_bang seed (ref []) (("expected", !expected) :: ("server", final) :: replicas))
end

(* master db-sync-test/merge-delete-keeps-moved-children-on-server-and-other-clients-test.
   The LUI server journal is simulated here, but the oracle is unchanged:
   deleting the merged block must close over the children that the editor
   moved out and over server-only descendants that the deleting client did
   not know about. *)
let test_merge_delete_keeps_moved_children_on_server_and_other_clients () =
  let page = Uuid_gen.uuid ()
  and prev = Uuid_gen.uuid ()
  and merged = Uuid_gen.uuid ()
  and moved = Uuid_gen.uuid ()
  and grandchild = Uuid_gen.uuid ()
  and concurrent_child = Uuid_gen.uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let a =
    { repo = repo_a; conn = conn_a; client = make_client repo_a; online = true
    ; gen_uuid = None }
  and b =
    { repo = repo_b; conn = conn_b; client = make_client repo_b; online = true
    ; gen_uuid = None }
  in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some (new_client_ops_db ()) }
    ; repo_b, { conn = conn_b; ops_conn = Some (new_client_ops_db ()) } ]
    (fun () ->
      List.iter (fun repo -> Sync_client_op.update_local_tx repo 0) [ repo_a; repo_b ];
      let block conn uuid = Option.get (ent_at_uuid (db_of_conn conn) uuid) in
      ensure_base_page_bang conn_a page;
      create_block_bang conn_a (block conn_a page) "prev" prev;
      create_block_bang conn_a (block conn_a page) "merged" merged;
      create_block_bang conn_a (block conn_a merged) "moved" moved;
      create_block_bang conn_a (block conn_a moved) "grandchild" grandchild;
      create_block_bang conn_a (block conn_a merged) "concurrent child" concurrent_child;
      sync_loop_bang server [ a; b ];
      check "the concurrent child reached the other client"
        (ent_at_uuid (db_of_conn conn_b) concurrent_child <> None);

      (* Client A is behind that confirmed shape. This raw write mirrors
         master's pre-listener retraction: it is not an uploadable local
         delete, so the server still has to expand the later delete. *)
      let lookup uuid = Wire.Array [ kw "block/uuid"; Wire.Uuid uuid ] in
      ignore
        (Db_transact.transact conn_a
           [ Wire.Array [ kw "db/retractEntity"; lookup concurrent_child ] ]
           [ "persist-op?", Bool false; "skip-validate-db?", Bool true ]);
      check "client A does not know the concurrent child"
        (ent_at_uuid (db_of_conn conn_a) concurrent_child = None);

      ignore
        (apply_ops_bang conn_a
           (edn_wire
              (Printf.sprintf
                 "[[:move-blocks [[%s] %s {:sibling? false}]] [:delete-blocks [[%s] {}]]]"
                 (uuid_lit moved) (uuid_lit prev) (uuid_lit merged)))
           (wire_map [ "outliner-op", kw "delete-blocks" ]));
      let tree conn =
        let entity uuid = ent_at_uuid (db_of_conn conn) uuid in
        let parent_uuid uuid =
          Option.bind (entity uuid) (fun child ->
            Option.bind (Ldb.ref_ent child "block/parent") ent_uuid)
        in
        ( entity merged <> None
        , entity concurrent_child <> None
        , parent_uuid moved
        , parent_uuid grandchild )
      in
      let expected = (false, false, Some prev, Some moved) in
      check "local merge-delete shape" (tree conn_a = expected);
      check "one delete-blocks upload shape"
        (List.exists
           (fun (row : Sync_client_op.local_tx_entry) -> row.outliner_op = Some "delete-blocks")
           (Sync_apply.pending_txs repo_a ()));

      sync_loop_bang server [ a; b ];
      check "server merge-delete shape" (tree server.srv_conn = expected);
      check "other client merge-delete shape" (tree conn_b = expected);
      check "server journal contains the server-only descendant delete"
        (List.exists
           (fun stx ->
              List.exists
                (fun item ->
                   match item with
                   | Wire.Array [ op; target ] | Wire.List [ op; target ] ->
                       op = kw "db/retractEntity"
                       && target = lookup concurrent_child
                   | _ -> false)
                stx.srv_tx)
           server.srv_txs);
      check "client checksums converge"
        (Db_sync_checksum.recompute_checksum (db_of_conn conn_a)
         = Db_sync_checksum.recompute_checksum (db_of_conn conn_b)))

(* deftest recycled-entities-are-excluded-from-sim-comparison-test *)
let test_recycled_entities_are_excluded_from_sim_comparison () =
  let base_uuid = Uuid_gen.uuid ()
  and block_uuid = Uuid_gen.uuid () in
  let conn = create_conn () in
  ensure_base_page_bang conn base_uuid;
  (match ent_at_uuid (db_of_conn conn) base_uuid with
   | Some base_page ->
       create_block_bang conn base_page "to recycle" block_uuid;
       delete_block_bang conn block_uuid;
       check "deleted block not in active uuids"
         (not (UuidSet.mem block_uuid (active_block_uuids (db_of_conn conn))));
       check "deleted block not in block-attr-map"
         (not (UuidMap.mem block_uuid (block_attr_map (db_of_conn conn))))
   | None -> check "base page exists" false)

(* deftest uploaded-pending-txs-are-cleared-in-sim-test *)
let test_uploaded_pending_txs_are_cleared_in_sim () =
  let base_uuid = Uuid_gen.uuid ()
  and block_uuid = Uuid_gen.uuid () in
  let conn = create_conn () in
  let ops_conn = new_client_ops_db () in
  let client = make_client repo_a in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn; ops_conn = Some ops_conn } ]
    (fun () ->
      Hashtbl.reset Sync_apply.repo_latest_remote_tx;
      Sync_client_op.update_local_tx repo_a 0;
      ensure_base_page_bang conn base_uuid;
      match ent_at_uuid (db_of_conn conn) base_uuid with
      | Some base_page ->
          create_block_bang conn base_page "synced block" block_uuid;
          check "pending txs exist before sync"
            (Sync_apply.pending_txs repo_a () <> []);
          check "sync-client! returns true"
            (sync_client_bang server
               { repo = repo_a; conn; client; online = true
               ; gen_uuid = None });
          check "pending txs empty after sync"
            (Sync_apply.pending_txs repo_a () = []);
          check "server t == local-tx"
            (Some server.srv_counter = Sync_client_op.get_local_tx repo_a);
          check "server has the synced block"
            (ent_at_uuid (db_of_conn server.srv_conn) block_uuid <> None)
      | None -> check "base page exists" false)

(* deftest two-clients-online-offline-sim-test *)
let test_two_clients_online_offline_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_conn () in
  let ops_a = new_client_ops_db () in
  let client_a = make_client repo_a in
  let server = make_server () in
  let history = ref [] in
  let state_a = new_state base_uuid in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid ];
          ensure_base_page_bang conn_a base_uuid;
          Sync_client_op.update_local_tx repo_a 0;
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          (* Phase A: online *)
          List.iter
            (fun _ ->
              (match clients with
               | client :: _ ->
                   run_ops_bang rng
                     { repo = Some client.repo
                     ; conn = client.conn
                     ; base_uuid = Some base_uuid
                     ; state = state_a
                     ; gen_uuid = client.gen_uuid }
                     1 history
                     { pick_op_opts =
                         { enable_ops = None
                         ; disable_ops = Some [ "undo"; "redo" ] }
                     ; op_table_override = None
                     ; context = Some (wire_map [ "phase", kw "phase-a" ]) }
               | [] -> ());
              sync_loop_bang server clients)
            (List.init 500 Fun.id);
          (* Phase B: offline *)
          let clients_a =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = false; gen_uuid = None } ]
          in
          List.iter
            (fun _ ->
              run_ops_bang rng
                { repo = Some repo_a; conn = conn_a
                ; base_uuid = Some base_uuid; state = state_a
                ; gen_uuid = Some gen_uuid }
                1 history
                { pick_op_opts =
                    { enable_ops = None
                    ; disable_ops = Some [ "undo"; "redo" ] }
                ; op_table_override = None
                ; context =
                    Some (wire_map [ "phase", kw "phase-b-offline" ]) };
              sync_loop_bang server clients_a)
            (List.init 500 Fun.id);
          (* Phase C: reconnect. Each hard delete can end an upload. *)
          let pending = List.length (Sync_apply.pending_tx_rows repo_a ()) in
          ignore (sync_until_idle_bang server clients (pending + 1));
          (* Final sync *)
          sync_loop_bang server clients;
          let issues_a = db_issues (db_of_conn conn_a) in
          (if issues_a <> [] then
             report_history_bang seed history
               (Some
                  [ "type", kw "db-issues"; "repo", Wire.String repo_a ]));
          check "db A issues empty" (issues_a = []);
          let attrs_a = block_attr_map (db_of_conn conn_a) in
          check "db not empty" (UuidMap.cardinal attrs_a > 0)))

(* deftest two-clients-offline-concurrent-undo-redo-merge-sim-test *)
let test_two_clients_offline_concurrent_undo_redo_merge_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let state_a = new_state base_uuid
  and state_b = new_state base_uuid in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:(fun () -> restore ())
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid ];
          List.iter
            (fun conn -> ensure_base_page_bang conn base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          Sync_client_op.update_local_checksum repo_a
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_a conn_a))
            (srv_db_or_display repo_a conn_a).max_tx;
          Sync_client_op.update_local_checksum repo_b
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_b conn_b))
            (srv_db_or_display repo_b conn_b).max_tx;
          (* Seed stable anchors (non-empty titles) that A won't touch. *)
          let anchor_uuids =
            List.init 10 (fun i ->
                let u = gen_uuid () in
                (match ent_at_uuid (db_of_conn conn_a) base_uuid with
                 | Some base_a ->
                     create_block_bang conn_a base_a
                       (Printf.sprintf "anchor-%d" i) u
                 | None -> ());
                u)
          in
          let clients_online =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = false; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_online;
          (* A online: heavy add/remove/cut-paste + undo/redo while B offline. *)
          let a_parent = gen_uuid ()
          and a_child = gen_uuid ()
          and a_target = gen_uuid () in
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base_a ->
               create_block_bang conn_a base_a "a-parent" a_parent;
               (match ent_at_uuid (db_of_conn conn_a) a_parent with
                | Some p ->
                    create_block_bang conn_a p "a-child" a_child
                | None -> ());
               create_block_bang conn_a base_a "" a_target
           | None -> ());
          List.iter
            (fun u -> state_a.blocks <- set_add state_a.blocks u)
            [ a_parent; a_child; a_target ];
          (* B local workspace (separate from anchors). *)
          let b_parent = gen_uuid ()
          and b_child = gen_uuid ()
          and b_target = gen_uuid () in
          (match ent_at_uuid (db_of_conn conn_b) base_uuid with
           | Some base_b ->
               create_block_bang conn_b base_b "b-parent" b_parent;
               (match ent_at_uuid (db_of_conn conn_b) b_parent with
                | Some p ->
                    create_block_bang conn_b p "b-child" b_child
                | None -> ());
               create_block_bang conn_b base_b "" b_target
           | None -> ());
          List.iter
            (fun u -> state_b.blocks <- set_add state_b.blocks u)
            [ b_parent; b_child; b_target ];
          List.iter
            (fun _ ->
              run_ops_bang rng
                { repo = Some repo_a; conn = conn_a
                ; base_uuid = Some base_uuid; state = state_a
                ; gen_uuid = Some gen_uuid }
                1 history
                { pick_op_opts =
                    { enable_ops =
                        Some
                          [ "undo"; "redo"; "create-block"; "delete-block"
                          ; "cut-paste-block-with-child" ]
                    ; disable_ops = None }
                ; op_table_override = None
                ; context =
                    Some
                      (wire_map [ "phase", kw "a-online-b-offline" ]) };
              sync_loop_bang server clients_a_only)
            (List.init op_runs Fun.id);
          (* B offline: local edits to anchors + local block ops. *)
          for i = 0 to op_runs - 1 do
            (match rand_nth_bang rng anchor_uuids with
             | Some anchor_uuid -> (
                 match ent_at_uuid (db_of_conn conn_b) anchor_uuid with
                 | Some _ent ->
                     let new_title =
                       Printf.sprintf "b-local-%d" i
                     in
                     update_title_bang conn_b anchor_uuid new_title;
                     history :=
                       !history
                       @ [ [ "type", kw "op"
                           ; "op", kw "update-title"
                           ; "repo", Wire.String repo_b
                           ; "uuid", Wire.Uuid anchor_uuid
                           ; "title", Wire.String new_title
                           ; "step", Wire.Int i
                           ; "anchor-existed?", Wire.Bool true
                           ; ( "context"
                             , wire_map
                                 [ "phase"
                                 , kw "b-offline-local-anchor-edit" ] ) ] ]
                 | None -> ())
             | None -> ());
            run_ops_bang rng
              { repo = Some repo_b; conn = conn_b
              ; base_uuid = Some base_uuid; state = state_b
              ; gen_uuid = Some gen_uuid }
              1 history
              { pick_op_opts =
                  { enable_ops =
                      Some
                        [ "undo"; "redo"; "create-block"; "delete-block"
                        ; "cut-paste-block-with-child" ]
                  ; disable_ops = None }
              ; op_table_override = None
              ; context =
                  Some (wire_map [ "phase", kw "b-offline-local-ops" ]) }
          done;
          (* Reconnect and merge (large backlogs need many rounds). *)
          let rounds =
            sync_until_idle_bang server clients_online 300
          in
          check "sync became idle" (rounds < 300);
          let issues_a = db_issues (db_of_conn conn_a)
          and issues_b = db_issues (db_of_conn conn_b) in
          let attrs_a = block_attr_map (db_of_conn conn_a)
          and attrs_b = block_attr_map (db_of_conn conn_b) in
          check "db A issues empty" (issues_a = []);
          check "db B issues empty" (issues_b = []);
          assert_synced_attrs_bang seed history attrs_a attrs_b attrs_b;
          check "checksum A == cached A"
            (Db_sync_checksum.recompute_checksum (srv_db_or_display repo_a conn_a)
             = Option.value
                 (Sync_client_op.get_local_checksum repo_a)
                 ~default:"");
          check "checksum B == cached B"
            (Db_sync_checksum.recompute_checksum (srv_db_or_display repo_b conn_b)
             = Option.value
                 (Sync_client_op.get_local_checksum repo_b)
                 ~default:"");
          List.iter
            (fun anchor_uuid ->
              let ent_a = ent_at_uuid (db_of_conn conn_a) anchor_uuid
              and ent_b = ent_at_uuid (db_of_conn conn_b) anchor_uuid in
              check "anchor present in A" (ent_a <> None);
              check "anchor present in B" (ent_b <> None);
              check "anchor title non-blank in A"
                (match ent_a with
                 | Some e ->
                     not
                       (str_blank
                          (Option.value (ent_title_value e)
                             ~default:""))
                 | None -> false);
              check "anchor title non-blank in B"
                (match ent_b with
                 | Some e ->
                     not
                       (str_blank
                          (Option.value (ent_title_value e)
                             ~default:""))
                 | None -> false))
            anchor_uuids;
          assert_no_invalid_tx_bang seed history repro))

(* deftest two-clients-rebase-keeps-local-title-after-reverse-tx-test *)
let test_two_clients_rebase_keeps_local_title_after_reverse_tx () =
  let base_uuid = "11111111-1111-1111-1111-111111111111" in
  let block_uuid = "22222222-2222-2222-2222-222222222222" in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      Fun.protect
        ~finally:(fun () -> ())
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          Sync_client_op.update_local_tx repo_a 0;
          Sync_client_op.update_local_tx repo_b 0;
          Sync_client_op.update_local_checksum repo_a
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_a conn_a))
            (srv_db_or_display repo_a conn_a).max_tx;
          Sync_client_op.update_local_checksum repo_b
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_b conn_b))
            (srv_db_or_display repo_b conn_b).max_tx;
          ensure_base_page_bang conn_a base_uuid;
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base ->
               create_block_bang conn_a base "before" block_uuid
           | None -> ());
          sync_loop_bang server
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = None } ];
          sync_loop_bang server
            [ { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = None } ];
          check "client-b sees title before"
            ((match ent_at_uuid (db_of_conn conn_b) block_uuid with
              | Some e -> ent_title_value e
              | None -> None)
             = Some "before");
          update_title_bang conn_a block_uuid "test";
          check "pending txs after title update"
            (Sync_apply.pending_txs repo_a () <> []);
          (* cljs (d/transact! conn-b [[:db/add [:block/uuid ...] ...]]) *)
          ignore
            (Datascript.transact_conn_string conn_b
               (Printf.sprintf
                  "[[:db/add [:block/uuid %s] :block/updated-at \
                   1710000000000]]"
                  (uuid_lit block_uuid)));
          sync_loop_bang server
            [ { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = None } ];
          sync_loop_bang server
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = None } ];
          check "client-a keeps local title"
            ((match ent_at_uuid (db_of_conn conn_a) block_uuid with
              | Some e -> ent_title_value e
              | None -> None)
             = Some "test");
          check "checksum A == cached A"
            (Db_sync_checksum.recompute_checksum (srv_db_or_display repo_a conn_a)
             = Option.value
                 (Sync_client_op.get_local_checksum repo_a)
                 ~default:"");
          check "checksum B == cached B"
            (Db_sync_checksum.recompute_checksum (srv_db_or_display repo_b conn_b)
             = Option.value
                 (Sync_client_op.get_local_checksum repo_b)
                 ~default:"")))

(* deftest undo-redo-indent-sequence-does-not-produce-invalid-entity-test *)
let test_undo_redo_indent_sequence_does_not_produce_invalid_entity () =
  let seed = 20260321 in
  let base_uuid = "61111111-1111-1111-1111-111111111111" in
  let block_1_uuid = "62222222-2222-2222-2222-222222222222" in
  let block_2_uuid = "63333333-3333-3333-3333-333333333333" in
  let conn_a =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              { Db_test_util.default_page with
                pg_title = Some base_page_title
              ; pg_uuid = Some base_uuid }
          ; blocks = [] } ]
      ()
  in
  let ops_a = new_client_ops_db () in
  let history = ref [] in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a } ]
    (fun () ->
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          Sync_client_op.update_local_tx repo_a 0;
          let base_page = ent_at_uuid (db_of_conn conn_a) base_uuid in
          let tx_meta =
            wire_map
              [ "client-id", Wire.String "db-sync-sim-client"
              ; "local-tx?", Wire.Bool true ]
          in
          (match base_page with
           | Some base ->
               ignore
                 (apply_ops_bang conn_a
                    (edn_wire
                       (Printf.sprintf
                          "[[:insert-blocks [[{:block/uuid %s :block/title \
                           \"\"}] %d {:sibling? false :keep-uuid? true}]]]"
                          (uuid_lit block_1_uuid)
                          base.id))
                    tx_meta)
           | None -> ());
          ignore
            (apply_ops_bang conn_a
               (edn_wire
                  (Printf.sprintf
                     "[[:save-block [{:block/uuid %s :block/title \"1\"} \
                      nil]]]"
                     (uuid_lit block_1_uuid)))
               tx_meta);
          (match ent_at_uuid (db_of_conn conn_a) block_1_uuid with
           | Some block_1 ->
               ignore
                 (apply_ops_bang conn_a
                    (edn_wire
                       (Printf.sprintf
                          "[[:insert-blocks [[{:block/uuid %s :block/title \
                           \"\"}] %d {:sibling? true :keep-uuid? true}]]]"
                          (uuid_lit block_2_uuid)
                          block_1.id))
                    tx_meta)
           | None -> ());
          ignore
            (apply_ops_bang conn_a
               (edn_wire
                  (Printf.sprintf
                     "[[:save-block [{:block/uuid %s :block/title \"2\"} \
                      nil]]]"
                     (uuid_lit block_2_uuid)))
               tx_meta);
          (match ent_at_uuid (db_of_conn conn_a) block_2_uuid with
           | Some block_2 ->
               ignore
                 (apply_ops_bang conn_a
                    (edn_wire
                       (Printf.sprintf
                          "[[:indent-outdent-blocks [[%d] true {}]]]"
                          block_2.id))
                    tx_meta)
           | None -> ());
          (* undo until empty stack, then redo until empty stack *)
          let undo_count =
            let rec loop n =
              if
                Undo_redo.undo repo_a
                = Undo_redo.empty_stack_result ~undo:true
              then n
              else loop (n + 1)
            in
            loop 0
          in
          check "undo steps > 0" (undo_count > 0);
          let redo_count =
            let rec loop n =
              if
                Undo_redo.redo repo_a
                = Undo_redo.empty_stack_result ~undo:false
              then n
              else loop (n + 1)
            in
            loop 0
          in
          check "undo steps == redo steps" (undo_count = redo_count);
          (match ent_at_uuid (db_of_conn conn_a) block_2_uuid with
           | Some block_2_after_redo ->
               check "block-2 present after redo-all" true;
               check "block-2 parent is block-1 after redo-all"
                 ((match Ldb.ref_ent block_2_after_redo "block/parent" with
                   | Some p -> ent_uuid p
                   | None -> None)
                  = Some block_1_uuid)
           | None -> check "block-2 present after redo-all" false);
          check "one more undo succeeds"
            (Undo_redo.undo repo_a
             <> Undo_redo.empty_stack_result ~undo:true);
          (match ent_at_uuid (db_of_conn conn_a) block_2_uuid with
           | Some block_2 ->
               check "block-2 page is base after final undo"
                 ((match Ldb.ref_ent block_2 "block/page" with
                   | Some p -> ent_uuid p
                   | None -> None)
                  = Some base_uuid);
               check "block-2 parent is base after final undo"
                 ((match Ldb.ref_ent block_2 "block/parent" with
                   | Some p -> ent_uuid p
                   | None -> None)
                  = Some base_uuid)
           | None -> check "block-2 present after final undo" false);
          check "no invalid tx payload" (!repro = None)))

(* deftest two-clients-undo-stops-at-conflicted-move-test *)
let test_two_clients_undo_stops_at_conflicted_move () =
  let base_uuid = "31111111-1111-1111-1111-111111111111" in
  let parent_a_uuid = "32222222-2222-2222-2222-222222222222" in
  let parent_b_uuid = "33333333-3333-3333-3333-333333333333" in
  let child_uuid = "34444444-4444-4444-4444-444444444444" in
  let conn_a = create_conn ()
  and conn_b = create_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let seed = 20260311 in
  let history = ref [] in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          Sync_client_op.update_local_tx repo_a 0;
          Sync_client_op.update_local_tx repo_b 0;
          ensure_base_page_bang conn_a base_uuid;
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base_a ->
               create_block_bang conn_a base_a "parent-a" parent_a_uuid;
               create_block_bang conn_a base_a "parent-b" parent_b_uuid;
               (match ent_at_uuid (db_of_conn conn_a) parent_a_uuid with
                | Some parent_a ->
                    create_block_bang conn_a parent_a "seed-child"
                      child_uuid
                | None -> ())
           | None -> ());
          let clients_online () =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = None }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = None } ]
          in
          ignore (sync_until_idle_bang server (clients_online ()) 20);
          update_title_bang conn_a child_uuid "local-title";
          move_block_bang conn_a child_uuid parent_b_uuid;
          ignore (sync_until_idle_bang server (clients_online ()) 50);
          delete_block_bang conn_b parent_a_uuid;
          ignore (sync_until_idle_bang server (clients_online ()) 50);
          check "a missing original parent blocks just the move"
            (Wire.get "reason" (Undo_redo.undo repo_a) = Some (kw "history-conflict"));
          check "the conflict must not also undo the preceding title edit"
            (Option.bind (ent_at_uuid (db_of_conn conn_a) child_uuid) ent_title_value
             = Some "local-title");
          check "a second explicit undo reaches the title edit"
            (Undo_redo.undo repo_a <> Undo_redo.empty_stack_result ~undo:true);
          let rounds =
            sync_until_idle_bang server (clients_online ()) 50
          in
          let child_a = ent_at_uuid (db_of_conn conn_a) child_uuid in
          let child_b = ent_at_uuid (db_of_conn conn_b) child_uuid in
          let attrs_a = block_attr_map (db_of_conn conn_a)
          and attrs_b = block_attr_map (db_of_conn conn_b) in
          let issues_a = db_issues (db_of_conn conn_a)
          and issues_b = db_issues (db_of_conn conn_b) in
          check "sync became idle" (rounds < 50);
          check "child-a title is seed-child"
            ((match child_a with
              | Some e -> ent_title_value e
              | None -> None)
             = Some "seed-child");
          check "child-b title is seed-child"
            ((match child_b with
              | Some e -> ent_title_value e
              | None -> None)
             = Some "seed-child");
          check "child-a parent is parent-b"
            ((match child_a with
              | Some e ->
                  (match Ldb.ref_ent e "block/parent" with
                   | Some p -> ent_uuid p
                   | None -> None)
              | None -> None)
             = Some parent_b_uuid);
          check "child-b parent is parent-b"
            ((match child_b with
              | Some e ->
                  (match Ldb.ref_ent e "block/parent" with
                   | Some p -> ent_uuid p
                   | None -> None)
              | None -> None)
             = Some parent_b_uuid);
          check "db A issues empty" (issues_a = []);
          check "db B issues empty" (issues_b = []);
          assert_synced_attrs_bang seed history attrs_a attrs_b attrs_b;
          assert_no_invalid_tx_bang seed history repro))

(* deftest two-clients-syncs-undo-of-new-block-test *)
let test_two_clients_syncs_undo_of_new_block () =
  let base_uuid = "51111111-1111-1111-1111-111111111111" in
  let block_uuid = "52222222-2222-2222-2222-222222222222" in
  let conn_a = create_conn ()
  and conn_b = create_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      Hashtbl.reset Sync_apply.repo_latest_remote_tx;
      List.iter
        (fun repo -> Sync_client_op.update_local_tx repo 0)
        [ repo_a; repo_b ];
      ensure_base_page_bang conn_a base_uuid;
      let clients_online () =
        [ { repo = repo_a; conn = conn_a; client = client_a
          ; online = true; gen_uuid = None }
        ; { repo = repo_b; conn = conn_b; client = client_b
          ; online = true; gen_uuid = None } ]
      in
      sync_loop_bang server (clients_online ());
      (match ent_at_uuid (db_of_conn conn_a) base_uuid with
       | Some base_a ->
           create_block_bang conn_a base_a "temp" block_uuid
       | None -> ());
      sync_loop_bang server (clients_online ());
      check "block on A" (ent_at_uuid (db_of_conn conn_a) block_uuid <> None);
      check "block on B" (ent_at_uuid (db_of_conn conn_b) block_uuid <> None);
      check "undo succeeds"
        (Undo_redo.undo repo_a
         <> Undo_redo.empty_stack_result ~undo:true);
      let pending = Sync_apply.pending_txs repo_a () in
      let is_retract_block (item : Wire.t) =
        let expected_lookup =
          Wire.Array [ kw "block/uuid"; Wire.Uuid block_uuid ]
        in
        match wire_nth item 0, wire_nth item 1 with
        | Some (Wire.Keyword "db/retractEntity"), Some lookup ->
            lookup = expected_lookup
            || lookup
               = Wire.List [ kw "block/uuid"; Wire.Uuid block_uuid ]
        | _ -> false
      in
      check "pending txs exist" (pending <> []);
      check "pending contains retractEntity for the block"
        (List.exists
           (fun (e : Sync_client_op.local_tx_entry) ->
             List.exists is_retract_block (tx_items_of e.tx))
           pending);
      sync_loop_bang server (clients_online ());
      check "block gone on A" (ent_at_uuid (db_of_conn conn_a) block_uuid = None);
      check "block gone on B" (ent_at_uuid (db_of_conn conn_b) block_uuid = None);
      check "block gone on server"
        (ent_at_uuid (db_of_conn server.srv_conn) block_uuid = None))

(* deftest two-clients-offline-insert-delete-indent-undo-redo-keeps-checksum-cache-aligned-test *)
let test_two_clients_offline_insert_delete_indent_undo_redo_checksum () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let run_offline_seq repo conn label_prefix =
        match ent_at_uuid (db_of_conn conn) base_uuid with
        | Some base -> (
            let p1 = gen_uuid ()
            and child = gen_uuid ()
            and temp = gen_uuid () in
            create_block_bang conn base
              (Printf.sprintf "%s-p1" label_prefix) p1;
            (match ent_at_uuid (db_of_conn conn) p1 with
             | Some p1_ent ->
                 create_block_bang conn p1_ent
                   (Printf.sprintf "%s-child" label_prefix) child
             | None -> ());
            (match ent_at_uuid (db_of_conn conn) child with
             | Some child_ent ->
                 Outliner_core.indent_outdent_blocks_conn conn [ child_ent ]
                   false [];
                 Outliner_core.indent_outdent_blocks_conn conn [ child_ent ]
                   true []
             | None -> ());
            create_block_bang conn base
              (Printf.sprintf "%s-temp" label_prefix) temp;
            delete_block_bang conn temp;
            ignore (undo_all repo 256);
            ignore (redo_all repo 256))
        | None -> ()
      in
      Fun.protect
        ~finally:(fun () -> ())
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          ensure_base_page_bang conn_a base_uuid;
          sync_loop_bang server
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = None }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = None } ];
          Sync_client_op.update_local_checksum repo_a
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_a conn_a))
            (srv_db_or_display repo_a conn_a).max_tx;
          Sync_client_op.update_local_checksum repo_b
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_b conn_b))
            (srv_db_or_display repo_b conn_b).max_tx;
          run_offline_seq repo_a conn_a "a";
          run_offline_seq repo_b conn_b "b";
          let rounds =
            sync_until_idle_bang server
              [ { repo = repo_a; conn = conn_a; client = client_a
                ; online = true; gen_uuid = None }
              ; { repo = repo_b; conn = conn_b; client = client_b
                ; online = true; gen_uuid = None } ]
              300
          in
          check "sync became idle" (rounds < 300);
          let checksum_a =
            Db_sync_checksum.recompute_checksum (srv_db_or_display repo_a conn_a)
          and checksum_b =
            Db_sync_checksum.recompute_checksum (srv_db_or_display repo_b conn_b)
          and cached_a = Sync_client_op.get_local_checksum repo_a
          and cached_b = Sync_client_op.get_local_checksum repo_b in
          check "checksum A == checksum B" (checksum_a = checksum_b);
          check "checksum A == cached A" (Some checksum_a = cached_a);
          check "checksum B == cached B" (Some checksum_b = cached_b)))

(* deftest two-clients-empty-child-undo-redo-reconnect-keeps-checksum-cache-aligned-test *)
let test_two_clients_empty_child_undo_redo_reconnect_checksum () =
  let base_uuid = "81111111-1111-1111-1111-111111111111" in
  let root_uuid = "82222222-2222-2222-2222-222222222222" in
  let child_a_uuid = "83333333-3333-3333-3333-333333333333" in
  let child_b_uuid = "84444444-4444-4444-4444-444444444444" in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      Fun.protect
        ~finally:(fun () ->
          ())
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          (* Both clients start with one shared block. *)
          ensure_base_page_bang conn_a base_uuid;
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base_a ->
               create_block_bang conn_a base_a "1" root_uuid
           | None -> ());
          ignore
            (sync_until_idle_bang server
               [ { repo = repo_a; conn = conn_a; client = client_a
                 ; online = true; gen_uuid = None }
               ; { repo = repo_b; conn = conn_b; client = client_b
                 ; online = true; gen_uuid = None } ]
               128);
          Sync_client_op.update_local_checksum repo_a
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_a conn_a))
            (srv_db_or_display repo_a conn_a).max_tx;
          Sync_client_op.update_local_checksum repo_b
            (Db_sync_checksum.recompute_checksum
               (srv_db_or_display repo_b conn_b))
            (srv_db_or_display repo_b conn_b).max_tx;
          (* A stays online and adds an empty child under block 1. *)
          (match ent_at_uuid (db_of_conn conn_a) root_uuid with
           | Some root_a ->
               create_block_bang conn_a root_a "" child_a_uuid
           | None -> ());
          ignore
            (sync_until_idle_bang server
               [ { repo = repo_a; conn = conn_a; client = client_a
                 ; online = true; gen_uuid = None }
               ; { repo = repo_b; conn = conn_b; client = client_b
                 ; online = false; gen_uuid = None } ]
               128);
          (* B offline adds an empty child under block 1, then undo + redo. *)
          (match ent_at_uuid (db_of_conn conn_b) root_uuid with
           | Some root_b ->
               create_block_bang conn_b root_b "" child_b_uuid
           | None -> ());
          check "B undo succeeds"
            (Undo_redo.undo repo_b
             <> Undo_redo.empty_stack_result ~undo:true);
          check "B redo succeeds"
            (Undo_redo.redo repo_b
             <> Undo_redo.empty_stack_result ~undo:false);
          (* B reconnects. *)
          let rounds =
            sync_until_idle_bang server
              [ { repo = repo_a; conn = conn_a; client = client_a
                ; online = true; gen_uuid = None }
              ; { repo = repo_b; conn = conn_b; client = client_b
                ; online = true; gen_uuid = None } ]
              300
          in
          check "sync became idle" (rounds < 300);
          let checksum_a =
            Db_sync_checksum.recompute_checksum (srv_db_or_display repo_a conn_a)
          and checksum_b =
            Db_sync_checksum.recompute_checksum (srv_db_or_display repo_b conn_b)
          and checksum_server =
            Db_sync_checksum.recompute_checksum
              (db_of_conn server.srv_conn)
          and cached_a = Sync_client_op.get_local_checksum repo_a
          and cached_b = Sync_client_op.get_local_checksum repo_b in
          check "checksum A == checksum B" (checksum_a = checksum_b);
          check "checksum A == checksum server"
            (checksum_a = checksum_server);
          check "checksum A == cached A" (Some checksum_a = cached_a);
          check "checksum B == cached B" (Some checksum_b = cached_b)))

(* deftest all-core-outliner-ops-local-undo-redo-random-sim-test *)
let test_all_core_outliner_ops_local_undo_redo_random_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let coverage_ops = local_undo_redo_coverage_ops in
  let coverage_op_table =
    build_weighted_op_table coverage_ops local_undo_redo_op_weights
      "coverage"
  in
  let cycle_ops = List.map fst local_undo_redo_cycle_op_weights in
  let cycle_op_table =
    build_weighted_op_table cycle_ops local_undo_redo_cycle_op_weights
      "cycle"
  in
  let base_uuid = gen_uuid () in
  let conn = create_conn () in
  let ops_conn = new_client_ops_db () in
  let history = ref [] in
  let state = new_state base_uuid in
  let client_context : run_ctx =
    { repo = Some repo_a
    ; conn
    ; base_uuid = Some base_uuid
    ; state
    ; gen_uuid = Some gen_uuid }
  in
  with_test_repos
    [ repo_a, { conn; ops_conn = Some ops_conn } ]
    (fun () ->
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed
            ; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "local-undo-redo-stress"
            ; "run-count", Wire.Int local_undo_redo_run_count
            ; "full-cycle-runs", Wire.Int local_undo_redo_full_cycle_runs ];
          ensure_base_page_bang conn base_uuid;
          Sync_client_op.update_local_tx repo_a 0;
          (* Random warmup to provide realistic, non-trivial local history. *)
          run_ops_bang rng client_context 50 history
            { pick_op_opts =
                { enable_ops = Some coverage_ops
                ; disable_ops = Some [ "undo"; "redo" ] }
            ; op_table_override = Some coverage_op_table
            ; context = Some (wire_map [ "phase", kw "warmup" ]) };
          (* Guarantee every required op is exercised at least once. *)
          List.iter
            (fun op ->
              let executed =
                op_count history op > 0
                || ensure_op_recorded_bang rng client_context history op
                     120 ~op_table_override:coverage_op_table ()
              in
              check
                (Printf.sprintf "op executed: %s (seed %d)" op seed)
                executed)
            (List.sort compare coverage_ops);
          (* Keep all-core coverage checks separate from full undo/redo cycles. *)
          let issues = db_issues (db_of_conn conn) in
          check "db issues before cycle stress empty" (issues = []);
          assert_no_invalid_tx_bang seed history repro;
          Undo_redo.clear_history repo_a;
          (* Long weighted random stress run on undo-safe op families. *)
          run_ops_bang rng client_context local_undo_redo_run_count history
            { pick_op_opts =
                { enable_ops = Some cycle_ops; disable_ops = None }
            ; op_table_override = Some cycle_op_table
            ; context = Some (wire_map [ "phase", kw "cycle-stress" ]) };
          (* Ensure at least one concrete undoable change before undo-all. *)
          check "undo stack prepared"
            (ensure_op_recorded_bang rng client_context history
               "create-block" 120 ~op_table_override:cycle_op_table ());
          let max_stack_steps =
            (2 * local_undo_redo_run_count) + 5000
          in
          for cycle_idx = 0 to local_undo_redo_full_cycle_runs - 1 do
            let undo_steps = undo_all repo_a max_stack_steps in
            let issues_after_undo = db_issues (db_of_conn conn) in
            check
              (Printf.sprintf "undo steps > 0 (cycle %d)" cycle_idx)
              (undo_steps > 0);
            check
              (Printf.sprintf "db issues after undo-all (cycle %d)"
                 cycle_idx)
              (issues_after_undo = []);
            assert_no_invalid_tx_bang seed history repro;
            let redo_steps = redo_all repo_a max_stack_steps in
            let issues_after_redo = db_issues (db_of_conn conn) in
            let attrs_after_redo = block_attr_map (db_of_conn conn) in
            check
              (Printf.sprintf "redo steps > 0 (cycle %d)" cycle_idx)
              (redo_steps > 0);
            check
              (Printf.sprintf "db issues after redo-all (cycle %d)"
                 cycle_idx)
              (issues_after_redo = []);
            check
              (Printf.sprintf "db not empty after redo-all (cycle %d)"
                 cycle_idx)
              (UuidMap.cardinal attrs_after_redo > 0);
            assert_no_invalid_tx_bang seed history repro
          done;
          let issues = db_issues (db_of_conn conn) in
          check "db issues empty" (issues = []);
          assert_no_invalid_tx_bang seed history repro))

(* deftest every-core-outliner-op-uploads-with-and-without-rebase-test
   (f6fc6f78ac — cljs (with-redefs [server-upload! ...]) routes each
   upload entry through #'sync-handler/apply-tx-entry! on a forked
   server db and asserts the forked checksum converges with the live
   server. The D1 sync-handler is not ported; the faithful equivalent
   applies the entry's normalized tx-data via tx-ops-of-tx-data onto a
   conn forked from the server db, then runs the real server upload. *)
let test_every_core_outliner_op_uploads_with_and_without_rebase () =
  List.iter
    (fun op ->
       List.iter
         (fun rebase ->
            let tag =
              Printf.sprintf "%s rebase=%b" op rebase
            in
            let rng = make_rng 1337 in
            let gen_uuid () = rng_uuid rng in
            let base_uuid = gen_uuid () in
            let remote_uuid = gen_uuid () in
            let conn = create_conn () in
            let server = make_server () in
            let history = ref [] in
            let state = new_state base_uuid in
            let client =
              { repo = repo_a; conn; client = make_client repo_a
              ; online = true; gen_uuid = Some gen_uuid }
            in
            let client_context : run_ctx =
              { repo = Some repo_a; conn; base_uuid = Some base_uuid
              ; state; gen_uuid = Some gen_uuid }
            in
            with_test_repos
              [ repo_a, { conn; ops_conn = Some (new_client_ops_db ()) } ]
              (fun () ->
                Hashtbl.reset Sync_apply.repo_latest_remote_tx;
                Sync_client_op.update_local_tx repo_a 0;
                ensure_base_page_bang conn base_uuid;
                create_page_bang conn "Remote marker" remote_uuid;
                ignore (sync_client_bang server client);
                check (tag ^ " op recorded")
                  (ensure_op_recorded_bang rng client_context history op
                     120 ());
                (if rebase then
                   ignore
                     (server_upload_bang server server.srv_counter
                        [ Wire.Map
                            [ ( kw "tx-data"
                              , Wire.List
                                  [ Wire.Array
                                      [ kw "db/add"
                                      ; Wire.Array
                                          [ kw "block/uuid"
                                          ; Wire.Uuid remote_uuid ]
                                      ; kw "block/title"
                                      ; Wire.String
                                          "Remote marker edited" ] ] )
                            ] ]));
                let shadow_upload srv t_before entries =
                  let actual_server =
                    conn_from_db (db_of_conn srv.srv_conn)
                  in
                  List.iter
                    (fun entry ->
                       match Wire.get "tx-data" entry with
                       | Some tx_data ->
                           let ops =
                             Db_transact.tx_ops_of_tx_data
                               (Datascript.db actual_server)
                               (Wire.as_seq tx_data)
                           in
                           ignore
                             (Datascript.transact_conn actual_server ops)
                       | None -> ())
                    entries;
                  let result = server_upload_bang srv t_before entries in
                  check (tag ^ " shadow/server checksums converge")
                    (Db_sync_checksum.recompute_checksum
                       (Datascript.db actual_server)
                     = Db_sync_checksum.recompute_checksum
                         (db_of_conn srv.srv_conn));
                  result
                in
                let pending = List.length (Sync_apply.pending_tx_rows repo_a ()) in
                ignore (sync_until_idle_bang ~upload:shadow_upload server
                          [ client ] (pending + 1));
                check (tag ^ " pending empty after upload")
                  (Sync_apply.pending_txs repo_a () = []);
                check (tag ^ " client/server checksums converge")
                  (Db_sync_checksum.recompute_checksum (Datascript.db conn)
                   = Db_sync_checksum.recompute_checksum
                       (db_of_conn server.srv_conn))))
         [ false; true ])
    local_undo_redo_coverage_ops

(* deftest two-clients-online-sim-test *)
let test_two_clients_online_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_conn ()
  and conn_b = create_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let state_a = new_state base_uuid
  and state_b = new_state base_uuid in
  let repo_state = [ repo_a, state_a; repo_b, state_b ] in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid ];
          List.iter
            (fun conn -> ensure_base_page_bang conn base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          run_random_ops_bang rng server clients repo_state base_uuid
            history
            { pick_op_opts =
                { enable_ops = None
                ; disable_ops = Some [ "undo"; "redo" ] }
            ; op_table_override = None
            ; context = Some (wire_map [ "phase", kw "phase-a" ]) }
            op_runs;
          sync_loop_bang server clients;
          let issues_a = db_issues (db_of_conn conn_a)
          and issues_b = db_issues (db_of_conn conn_b) in
          (if issues_a <> [] then
             report_history_bang seed history
               (Some
                  [ "type", kw "db-issues"; "repo", Wire.String repo_a ]));
          (if issues_b <> [] then
             report_history_bang seed history
               (Some
                  [ "type", kw "db-issues"; "repo", Wire.String repo_b ]));
          check "db A issues empty" (issues_a = []);
          check "db B issues empty" (issues_b = []);
          let attrs_a = block_attr_map (db_of_conn conn_a)
          and attrs_b = block_attr_map (db_of_conn conn_b) in
          assert_synced_attrs_bang seed history attrs_a attrs_b attrs_b))

(* deftest two-clients-cut-paste-random-sim-test (^:fix-me in cljs — still runs) *)
let test_two_clients_cut_paste_random_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let cut_paste_runs = min op_runs 80 in
  let base_uuid = gen_uuid () in
  let conn_a = create_conn ()
  and conn_b = create_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let state_a = new_state base_uuid in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid ];
          List.iter
            (fun conn -> ensure_base_page_bang conn base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          let parent_uuid = gen_uuid ()
          and child_uuid = gen_uuid ()
          and target_uuid = gen_uuid () in
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base_a ->
               create_block_bang conn_a base_a "seed-parent" parent_uuid;
               (match ent_at_uuid (db_of_conn conn_a) parent_uuid with
                | Some parent ->
                    create_block_bang conn_a parent "seed-child"
                      child_uuid
                | None -> ());
               create_block_bang conn_a base_a "" target_uuid
           | None -> ());
          List.iter
            (fun u -> state_a.blocks <- set_add state_a.blocks u)
            [ parent_uuid; child_uuid; target_uuid ];
          List.iter
            (fun _ ->
              run_ops_bang rng
                { repo = Some repo_a; conn = conn_a
                ; base_uuid = Some base_uuid; state = state_a
                ; gen_uuid = Some gen_uuid }
                1 history
                { pick_op_opts =
                    { enable_ops =
                        Some
                          [ "cut-paste-block-with-child"; "create-block"
                          ; "move-block" ]
                    ; disable_ops = None }
                ; op_table_override = None
                ; context =
                    Some (wire_map [ "phase", kw "cut-paste-random" ]) };
              sync_loop_bang server clients)
            (List.init cut_paste_runs Fun.id);
          sync_loop_bang server clients;
          let issues_a = db_issues (db_of_conn conn_a)
          and issues_b = db_issues (db_of_conn conn_b) in
          let attrs_a = block_attr_map (db_of_conn conn_a)
          and attrs_b = block_attr_map (db_of_conn conn_b) in
          check "expected cut-paste ops"
            (op_count history "cut-paste-block-with-child" > 0);
          check "db A issues empty" (issues_a = []);
          check "db B issues empty" (issues_b = []);
          assert_synced_attrs_bang seed history attrs_a attrs_b attrs_b;
          assert_no_invalid_tx_bang seed history repro))

(* deftest two-clients-undo-redo-add-remove-cut-paste-random-sim-test *)
let test_two_clients_undo_redo_add_remove_cut_paste_random_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_conn ()
  and conn_b = create_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let state_a = new_state base_uuid in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid ];
          List.iter
            (fun conn -> ensure_base_page_bang conn base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          let parent_uuid = gen_uuid ()
          and child_uuid = gen_uuid ()
          and target_uuid = gen_uuid () in
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base_a ->
               create_block_bang conn_a base_a "seed-parent" parent_uuid;
               (match ent_at_uuid (db_of_conn conn_a) parent_uuid with
                | Some parent ->
                    create_block_bang conn_a parent "seed-child"
                      child_uuid
                | None -> ());
               create_block_bang conn_a base_a "" target_uuid
           | None -> ());
          List.iter
            (fun u -> state_a.blocks <- set_add state_a.blocks u)
            [ parent_uuid; child_uuid; target_uuid ];
          let sync_or_report phase () =
            try sync_loop_bang server clients
            with e ->
              report_history_bang seed history
                (Some
                   [ "type", kw "sync-loop-error"; "phase", kw phase ]);
              raise e
          in
          sync_or_report "undo-redo-add-remove-cut-paste-initial-sync" ();
          List.iter
            (fun _ ->
              run_ops_bang rng
                { repo = Some repo_a; conn = conn_a
                ; base_uuid = Some base_uuid; state = state_a
                ; gen_uuid = Some gen_uuid }
                1 history
                { pick_op_opts =
                    { enable_ops =
                        Some
                          [ "undo"; "redo"; "create-block"; "delete-block"
                          ; "cut-paste-block-with-child" ]
                    ; disable_ops = None }
                ; op_table_override = None
                ; context =
                    Some
                      (wire_map
                         [ "phase"
                         , kw "undo-redo-add-remove-cut-paste" ]) };
              sync_or_report "undo-redo-add-remove-cut-paste" ())
            (List.init op_runs Fun.id);
          sync_or_report "undo-redo-add-remove-cut-paste-final" ();
          let issues_a = db_issues (db_of_conn conn_a)
          and issues_b = db_issues (db_of_conn conn_b) in
          let attrs_a = block_attr_map (db_of_conn conn_a)
          and attrs_b = block_attr_map (db_of_conn conn_b) in
          check "expected undo/redo ops"
            (op_count history "undo" + op_count history "redo" > 0);
          check "db A issues empty" (issues_a = []);
          check "db B issues empty" (issues_b = []);
          assert_synced_attrs_bang seed history attrs_a attrs_b attrs_b;
          assert_no_invalid_tx_bang seed history repro))

(* cljs refresh-state! helper *)
let refresh_state_bang (state : sim_state) (conn : conn)
    (base_uuid : string) : unit =
  let db = db_of_conn conn in
  let block_uuids =
    UuidSet.fold
      (fun u acc ->
        match ent_at_uuid db u with
        | Some e when is_page e -> acc
        | _ -> u :: acc)
      (active_block_uuids db) []
  in
  state.pages <- [ base_uuid ];
  state.blocks <- block_uuids

(* deftest two-clients-online-add-vs-delete-with-undo-redo-random-sim-test *)
let test_two_clients_online_add_vs_delete_with_undo_redo_random_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let scenario_runs = op_runs in
  let base_uuid = gen_uuid () in
  let conn_a = create_conn ()
  and conn_b = create_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let state_a = new_state base_uuid
  and state_b = new_state base_uuid in
  let ops =
    [ "create-block"; "delete-blocks"; "delete-block"
    ; "indent-outdent-blocks"; "undo"; "redo" ]
  in
  let op_weights =
    [ "create-block", 16
    ; "delete-block", 10
    ; "delete-blocks", 10
    ; "indent-outdent-blocks", 10
    ; "undo", 8
    ; "redo", 8 ]
  in
  let a_op_table =
    build_weighted_op_table ops op_weights "a-add-undo-redo"
  in
  let b_op_table =
    build_weighted_op_table ops op_weights "b-delete-undo-redo"
  in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed
            ; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "two-clients-online-add-vs-delete"
            ; "scenario-runs", Wire.Int scenario_runs ];
          List.iter
            (fun conn -> ensure_base_page_bang conn base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          (* Bootstrap one local block on A so B has a deletion target. *)
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base_a ->
               let seed_uuid = gen_uuid () in
               create_block_bang conn_a base_a "seed" seed_uuid;
               state_a.blocks <- set_add state_a.blocks seed_uuid
           | None -> ());
          sync_loop_bang server clients;
          refresh_state_bang state_a conn_a base_uuid;
          refresh_state_bang state_b conn_b base_uuid;
          for i = 0 to scenario_runs - 1 do
            run_ops_bang rng
              { repo = Some repo_a; conn = conn_a
              ; base_uuid = Some base_uuid; state = state_a
              ; gen_uuid = Some gen_uuid }
              1 history
              { pick_op_opts =
                  { enable_ops = None; disable_ops = None }
              ; op_table_override = Some a_op_table
              ; context =
                  Some
                    (wire_map
                       [ "phase", kw "a-add-undo-redo"
                       ; "iter", Wire.Int i ]) };
            sync_loop_bang server clients;
            refresh_state_bang state_a conn_a base_uuid;
            refresh_state_bang state_b conn_b base_uuid;
            run_ops_bang rng
              { repo = Some repo_b; conn = conn_b
              ; base_uuid = Some base_uuid; state = state_b
              ; gen_uuid = Some gen_uuid }
              1 history
              { pick_op_opts =
                  { enable_ops = None; disable_ops = None }
              ; op_table_override = Some b_op_table
              ; context =
                  Some
                    (wire_map
                       [ "phase", kw "b-delete-undo-redo"
                       ; "iter", Wire.Int i ]) };
            sync_loop_bang server clients;
            refresh_state_bang state_a conn_a base_uuid;
            refresh_state_bang state_b conn_b base_uuid
          done;
          sync_loop_bang server clients;
          let issues_a = db_issues (db_of_conn conn_a)
          and issues_b = db_issues (db_of_conn conn_b) in
          let attrs_a = block_attr_map (db_of_conn conn_a)
          and attrs_b = block_attr_map (db_of_conn conn_b) in
          check "expected create-block ops"
            (op_count history "create-block" > 0);
          check "expected delete ops"
            (op_count history "delete-block"
             + op_count history "delete-blocks"
             > 0);
          check "db A issues empty" (issues_a = []);
          check "db B issues empty" (issues_b = []);
          assert_synced_attrs_bang seed history attrs_a attrs_b attrs_b;
          assert_no_invalid_tx_bang seed history repro))

(* deftest two-clients-a-wins-b-overlap-rebase-3-tries-test *)
let test_two_clients_a_wins_b_overlap_rebase_3_tries () =
  List.iter
    (fun seed ->
      let rng = make_rng seed in
      let gen_uuid () = rng_uuid rng in
      let scenario_runs = 90 in
      let base_uuid = gen_uuid () in
      let conn_a = create_remote_conn ()
      and conn_b = create_remote_conn () in
      let ops_a = new_client_ops_db ()
      and ops_b = new_client_ops_db () in
      let client_a = make_client repo_a
      and client_b = make_client repo_b in
      let server = make_server () in
      let history = ref [] in
      let state_a = new_state base_uuid
      and state_b = new_state base_uuid in
      let a_ops =
        [ "create-block"; "delete-block"; "move-block"
        ; "indent-outdent-blocks"
        ; "copy-paste-block-tree-into-empty-target"; "undo"; "redo" ]
      in
      let a_op_weights =
        [ "create-block", 18
        ; "delete-block", 10
        ; "move-block", 10
        ; "indent-outdent-blocks", 10
        ; "copy-paste-block-tree-into-empty-target", 8
        ; "undo", 8
        ; "redo", 8 ]
      in
      let b_ops = [ "delete-block"; "delete-blocks" ] in
      let b_op_weights = [ "delete-block", 14; "delete-blocks", 14 ] in
      let a_op_table =
        build_weighted_op_table a_ops a_op_weights "a-overlap-rebase"
      in
      let b_op_table =
        build_weighted_op_table b_ops b_op_weights "b-overlap-rebase"
      in
      let overlap_apply_count = ref 0
      and b_rebase_with_pending = ref 0 in
      with_test_repos
        [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
        ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
        (fun () ->
          let { repro; restore } =
            install_invalid_tx_repro_bang seed history
          in
          let sync_a_then_overlap_b (iter_idx : int) =
            ignore
              (sync_client_bang server
                 { repo = repo_a; conn = conn_a; client = client_a
                 ; online = true; gen_uuid = Some gen_uuid });
            let local_tx_b =
              Option.value (Sync_client_op.get_local_tx repo_b)
                ~default:0
            in
            let server_t = server.srv_counter in
            (if local_tx_b < server_t then begin
               let pending_before =
                 Sync_apply.pending_txs repo_b () <> []
               in
               let remote_txs =
                 List.map
                   (fun tx_data ->
                     Wire.Map [ kw "tx-data", Wire.List tx_data ])
                   (server_pull server local_tx_b)
               in
               let slices =
                 if List.length remote_txs <= 1 then [ remote_txs ]
                 else
                   let split =
                     1 + rand_int_bang rng (List.length remote_txs - 1)
                   in
                   let left = sub_list remote_txs 0 split in
                   (* Intentional overlap to mimic duplicated pulls. *)
                   let right = sub_list remote_txs (max 0 (split - 1)) (List.length remote_txs) in
                   [ left; right ]
               in
               (if pending_before then incr b_rebase_with_pending);
               List.iter
                 (fun slice ->
                   if slice <> [] then
                     try
                       await_unit
                         (Sync_replay.apply_remote_txs repo_b client_b
                            slice)
                     with e ->
                       report_history_bang seed history
                         (Some
                            [ "type", kw "b-overlap-apply-remote-failed"
                            ; "iter", Wire.Int iter_idx
                            ; "slice-size", Wire.Int (List.length slice)
                            ; "local-tx", Wire.Int local_tx_b
                            ; "server-t", Wire.Int server_t
                            ; "pending-before", Wire.Bool pending_before ]);
                       raise e)
                 slices;
               (if List.length slices > 1 then incr overlap_apply_count);
               Sync_client_op.update_local_tx repo_b server_t
             end);
            refresh_state_bang state_a conn_a base_uuid;
            refresh_state_bang state_b conn_b base_uuid
          in
          Fun.protect
            ~finally:restore
            (fun () ->
              Hashtbl.reset Sync_apply.repo_latest_remote_tx;
              record_meta_bang history
                [ "seed", Wire.Int seed
                ; "base-uuid", Wire.Uuid base_uuid
                ; "phase", kw "a-wins-b-overlap-rebase"
                ; "scenario-runs", Wire.Int scenario_runs ];
              List.iter
                (fun conn -> ensure_base_page_bang conn base_uuid)
                [ conn_a; conn_b ];
              List.iter
                (fun repo -> Sync_client_op.update_local_tx repo 0)
                [ repo_a; repo_b ];
              (match ent_at_uuid (db_of_conn conn_a) base_uuid with
               | Some base_a ->
                   for i = 0 to 9 do
                     let seed_block_uuid = gen_uuid () in
                     create_block_bang conn_a base_a
                       (Printf.sprintf "seed-overlap-%d" i)
                       seed_block_uuid;
                     state_a.blocks <-
                       set_add state_a.blocks seed_block_uuid
                   done
               | None -> ());
              sync_a_then_overlap_b (-1);
              for i = 0 to scenario_runs - 1 do
                run_ops_bang rng
                  { repo = Some repo_a; conn = conn_a
                  ; base_uuid = Some base_uuid; state = state_a
                  ; gen_uuid = Some gen_uuid }
                  1 history
                  { pick_op_opts =
                      { enable_ops = None; disable_ops = None }
                  ; op_table_override = Some a_op_table
                  ; context =
                      Some
                        (wire_map
                           [ "phase", kw "a-overlap-op"
                           ; "iter", Wire.Int i ]) };
                run_ops_bang rng
                  { repo = Some repo_b; conn = conn_b
                  ; base_uuid = Some base_uuid; state = state_b
                  ; gen_uuid = Some gen_uuid }
                  1 history
                  { pick_op_opts =
                      { enable_ops = None; disable_ops = None }
                  ; op_table_override = Some b_op_table
                  ; context =
                      Some
                        (wire_map
                           [ "phase", kw "b-delete-op"
                           ; "iter", Wire.Int i ]) };
                sync_a_then_overlap_b i
              done;
              sync_a_then_overlap_b scenario_runs;
              let issues_a = db_issues (db_of_conn conn_a)
              and issues_b = db_issues (db_of_conn conn_b) in
              let checksum_a =
                Db_sync_checksum.recompute_checksum (srv_db_or_display repo_a conn_a)
              and checksum_server =
                Db_sync_checksum.recompute_checksum
                  (db_of_conn server.srv_conn)
              in
              check "db A issues empty" (issues_a = []);
              check "db B issues empty" (issues_b = []);
              check "winner/server checksum match"
                (checksum_a = checksum_server);
              check "expected rebases with pending deletes"
                (!b_rebase_with_pending > 0);
              check "expected overlapping apply-remote slices"
                (!overlap_apply_count > 0);
              assert_no_invalid_tx_bang seed history repro)))
    [ 301; 302; 303 ]

(* Pending replay onto a server base where remote deletes removed op
   targets: insert ops fall back to the closest surviving ancestor (page
   root at worst), value-position refs to deleted uuids drop, while
   entity-position refs and move ops still fail. *)
let test_pending_replay_deleted_target_fallbacks () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let uuid_p = gen_uuid ()
  and uuid_s = gen_uuid ()
  and uuid_p2 = gen_uuid ()
  and uuid_r = gen_uuid ()
  and uuid_x = gen_uuid ()
  and uuid_mv = gen_uuid ()
  and uuid_bx = gen_uuid ()
  and uuid_by = gen_uuid () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "pending-replay-deleted-targets" ];
          List.iter
            (fun c -> ensure_base_page_bang c base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          (* A seeds: base -> {p -> s}, p2, r, x, mv *)
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base ->
               create_block_bang conn_a base "p" uuid_p;
               (match ent_at_uuid (db_of_conn conn_a) uuid_p with
                | Some p -> create_block_bang conn_a p "s" uuid_s
                | None -> ());
               create_block_bang conn_a base "p2" uuid_p2;
               create_block_bang conn_a base "r" uuid_r;
               create_block_bang conn_a base "x" uuid_x;
               create_block_bang conn_a base "mv" uuid_mv
           | None -> ());
          sync_loop_bang server clients;
          (* B queues pending ops while offline *)
          let db_b = db_of_conn conn_b in
          let s_b = ent_at_uuid db_b uuid_s
          and p2_b = ent_at_uuid db_b uuid_p2
          and mv_b = ent_at_uuid db_b uuid_mv in
          let tx_meta =
            [ "client-id", String repo_b
            ; "local-tx?", Bool true ]
          in
          let ops_opts =
            wire_map
              [ "client-id", Wire.String repo_b
              ; "local-tx?", Wire.Bool true ]
          in
          (match s_b with
           | Some s ->
               (* insert after s — sibling target remote deletes *)
               ignore
                 (apply_ops_bang conn_b
                    (edn_wire
                       (Printf.sprintf
                          "[[:insert-blocks [[{:block/uuid %s :block/title \
                           \"bx\"}] %d {:sibling? true :keep-uuid? \
                           true}]]]"
                          (uuid_lit uuid_bx) s.id))
                    ops_opts);
               (* move mv after s — no page-root fallback for move ops *)
               (match mv_b with
                | Some mv ->
                    ignore
                      (apply_ops_bang conn_b
                         (edn_wire
                            (Printf.sprintf
                               "[[:move-blocks [[%d] %d {:sibling? \
                                true}]]]"
                               mv.id s.id))
                         ops_opts)
                | None -> ())
           | None -> ());
          (* insert under p2 — parent target remote deletes *)
          (match p2_b with
           | Some p2 ->
               ignore
                 (apply_ops_bang conn_b
                    (edn_wire
                       (Printf.sprintf
                          "[[:insert-blocks [[{:block/uuid %s :block/title \
                           \"by\"}] %d {:sibling? false :keep-uuid? \
                           true}]]]"
                          (uuid_lit uuid_by) p2.id))
                    ops_opts)
           | None -> ());
          (* raw tx: value-position ref to r — dropped on replay *)
          ignore
            (Db_transact.transact conn_b
               [ Wire.List
                   [ kw "db/add"
                   ; Wire.List [ kw "block/uuid"; Wire.Uuid uuid_x ]
                   ; kw "block/refs"
                   ; Wire.List [ kw "block/uuid"; Wire.Uuid uuid_r ] ] ]
               tx_meta);
          (* raw tx: entity-position ref to r — fails, marked failed *)
          ignore
            (Db_transact.transact conn_b
               [ Wire.List
                   [ kw "db/add"
                   ; Wire.List [ kw "block/uuid"; Wire.Uuid uuid_r ]
                   ; kw "block/title"; Wire.String "dead" ] ]
               tx_meta);
          check "pending queued on B"
            (List.length (Sync_apply.pending_txs repo_b ()) >= 5);
          (* A deletes p (cascades s), p2 and r while B is offline *)
          delete_block_bang conn_a uuid_p;
          delete_block_bang conn_a uuid_p2;
          delete_block_bang conn_a uuid_r;
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_a_only;
          (* B reconnects: remote deletes apply, pending replays *)
          sync_loop_bang server clients;
          sync_loop_bang server clients;
          let db_b = db_of_conn conn_b in
          let parent_uuid_of u =
            match ent_at_uuid db_b u with
            | Some e -> (
                match Ldb.ref_ent e "block/parent" with
                | Some p -> ent_uuid p
                | None -> None)
            | None -> None
          in
          check "insert-after-deleted-sibling lands at page root"
            (parent_uuid_of uuid_bx = Some base_uuid);
          check "insert-under-deleted-parent lands at page root"
            (parent_uuid_of uuid_by = Some base_uuid);
          check "entity whose ref dropped still exists"
            (ent_at_uuid db_b uuid_x <> None);
          let failed_count =
            match
              Sqlite.query ops_b
                ~sql:"select count(*) from client_ops where failed = 1"
                ~bind:[||]
            with
            | [| Sqlite.Integer n |] :: _ -> Int64.to_int n
            | _ -> -1
          in
          (* the move op's forward outliner ops rebase at upload time —
             the semantic re-derive lands mv at the page root like the
             insert fallbacks above, so only the raw entity-position-ref
             tx (no forward ops to re-derive) is marked failed *)
          check "move op rebased to page root"
            (parent_uuid_of uuid_mv = Some base_uuid);
          check "entity-position-ref tx marked failed" (failed_count = 1);
          check "pending queue drained"
            (Sync_apply.pending_txs repo_b () = [])))

(* Pending insert-after op whose sibling target was remotely deleted:
   with surviving siblings the fallback lands on the nearest left
   sibling (same parent, order between it and the next sibling), not on
   the page root. *)
let test_pending_replay_fallback_surviving_left_sibling () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let uuid_l1 = gen_uuid ()
  and uuid_l2 = gen_uuid ()
  and uuid_l3 = gen_uuid ()
  and uuid_new = gen_uuid () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "pending-replay-fallback-left-sibling" ];
          List.iter
            (fun c -> ensure_base_page_bang c base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          (* A seeds: base -> {l1, l2, l3}. parent inserts land at the
             top, so l3 goes in first to end up displayed l1, l2, l3 *)
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base ->
               create_block_bang conn_a base "l3" uuid_l3;
               create_block_bang conn_a base "l2" uuid_l2;
               create_block_bang conn_a base "l1" uuid_l1
           | None -> ());
          sync_loop_bang server clients;
          (* B queues insert-after-l2 while offline *)
          let ops_opts =
            wire_map
              [ "client-id", Wire.String repo_b
              ; "local-tx?", Wire.Bool true ]
          in
          ignore
            (apply_ops_bang conn_b
               (edn_wire
                  (Printf.sprintf
                     "[[:insert-blocks [[{:block/uuid %s :block/title \
                      \"new\"}] %s {:sibling? true :keep-uuid? \
                      true}]]]"
                     (uuid_lit uuid_new) (uuid_lit uuid_l2)))
               ops_opts);
          check "pending queued on B"
            (List.length (Sync_apply.pending_txs repo_b ()) >= 1);
          (* A deletes l2 only — l1 and l3 survive *)
          delete_block_bang conn_a uuid_l2;
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_a_only;
          (* B reconnects: l2's delete lands, the pending insert replays *)
          sync_loop_bang server clients;
          sync_loop_bang server clients;
          let db_b = db_of_conn conn_b in
          let parent_uuid_of u =
            match ent_at_uuid db_b u with
            | Some e -> (
                match Ldb.ref_ent e "block/parent" with
                | Some p -> ent_uuid p
                | None -> None)
            | None -> None
          in
          let order_of u =
            match ent_at_uuid db_b u with
            | Some e -> Ldb.live_order db_b e.id
            | None -> None
          in
          check "new block lands under base"
            (parent_uuid_of uuid_new = Some base_uuid);
          (match order_of uuid_l1, order_of uuid_new, order_of uuid_l3 with
           | Some o1, Some on, Some o3 ->
               check "new block sorts after l1" (String.compare o1 on < 0);
               check "new block sorts before l3" (String.compare on o3 < 0)
           | _ -> check "l1/new/l3 orders present" false);
          let failed_count =
            match
              Sqlite.query ops_b
                ~sql:"select count(*) from client_ops where failed = 1"
                ~bind:[||]
            with
            | [| Sqlite.Integer n |] :: _ -> Int64.to_int n
            | _ -> -1
          in
          check "entry replayed, not marked failed" (failed_count = 0);
          check "pending queue drained"
            (Sync_apply.pending_txs repo_b () = [])))

(* Pending insert-under op whose parent target was remotely deleted:
   resolve_ancestor_or_page climbs db_before and lands on the closest
   surviving ancestor (base -> a -> b -> c, c and b deleted -> parent a),
   not the page root. *)
let test_pending_replay_fallback_multi_level_ancestor () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let uuid_a = gen_uuid ()
  and uuid_b = gen_uuid ()
  and uuid_c = gen_uuid ()
  and uuid_new = gen_uuid () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "pending-replay-fallback-multi-level-ancestor" ];
          List.iter
            (fun c -> ensure_base_page_bang c base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          (* A seeds: base -> a -> b -> c *)
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base ->
               create_block_bang conn_a base "a" uuid_a;
               (match ent_at_uuid (db_of_conn conn_a) uuid_a with
                | Some a ->
                    create_block_bang conn_a a "b" uuid_b;
                    (match ent_at_uuid (db_of_conn conn_a) uuid_b with
                     | Some b -> create_block_bang conn_a b "c" uuid_c
                     | None -> ())
                | None -> ())
           | None -> ());
          sync_loop_bang server clients;
          (* B queues insert-under-c while offline *)
          let ops_opts =
            wire_map
              [ "client-id", Wire.String repo_b
              ; "local-tx?", Wire.Bool true ]
          in
          ignore
            (apply_ops_bang conn_b
               (edn_wire
                  (Printf.sprintf
                     "[[:insert-blocks [[{:block/uuid %s :block/title \
                      \"new\"}] %s {:sibling? false :keep-uuid? \
                      true}]]]"
                     (uuid_lit uuid_new) (uuid_lit uuid_c)))
               ops_opts);
          check "pending queued on B"
            (List.length (Sync_apply.pending_txs repo_b ()) >= 1);
          (* A deletes c AND b — a survives *)
          delete_block_bang conn_a uuid_c;
          delete_block_bang conn_a uuid_b;
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_a_only;
          sync_loop_bang server clients;
          sync_loop_bang server clients;
          let db_b = db_of_conn conn_b in
          let parent_uuid_of u =
            match ent_at_uuid db_b u with
            | Some e -> (
                match Ldb.ref_ent e "block/parent" with
                | Some p -> ent_uuid p
                | None -> None)
            | None -> None
          in
          check "new block lands under closest surviving ancestor a"
            (parent_uuid_of uuid_new = Some uuid_a);
          let failed_count =
            match
              Sqlite.query ops_b
                ~sql:"select count(*) from client_ops where failed = 1"
                ~bind:[||]
            with
            | [| Sqlite.Integer n |] :: _ -> Int64.to_int n
            | _ -> -1
          in
          check "entry replayed, not marked failed" (failed_count = 0);
          check "pending queue drained"
            (Sync_apply.pending_txs repo_b () = [])))

(* Pending apply-template op whose sibling target was remotely deleted:
   page_root_fallback applies to apply-template too, so the template
   content lands at the page root instead of failing the entry. *)
let test_pending_replay_apply_template_fallback () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let uuid_tpl = gen_uuid ()
  and uuid_tc = gen_uuid ()
  and uuid_tgt = gen_uuid () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "pending-replay-apply-template-fallback" ];
          List.iter
            (fun c -> ensure_base_page_bang c base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          let ops_opts_a =
            wire_map
              [ "client-id", Wire.String repo_a
              ; "local-tx?", Wire.Bool true ]
          in
          (* A seeds: template tpl -> tc (minimal one-block template) and
             a plain target block tgt, both under base *)
          ignore
            (apply_ops_bang conn_a
               (edn_wire
                  (Printf.sprintf
                     "[[:insert-blocks [[{:block/uuid %s :block/title \
                      \"tpl\" :block/tags #{:logseq.class/Template}} \
                      {:block/uuid %s :block/title \"tc\" :block/parent \
                      [:block/uuid %s]}] %s {:sibling? false \
                      :keep-uuid? true}]]]"
                     (uuid_lit uuid_tpl) (uuid_lit uuid_tc)
                     (uuid_lit uuid_tpl) (uuid_lit base_uuid)))
               ops_opts_a);
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base -> create_block_bang conn_a base "tgt" uuid_tgt
           | None -> ());
          sync_loop_bang server clients;
          (* B queues apply-template tgt while offline *)
          let ops_opts =
            wire_map
              [ "client-id", Wire.String repo_b
              ; "local-tx?", Wire.Bool true ]
          in
          ignore
            (apply_ops_bang conn_b
               (edn_wire
                  (Printf.sprintf
                     "[[:apply-template [%s %s {:sibling? true}]]]"
                     (uuid_lit uuid_tpl) (uuid_lit uuid_tgt)))
               ops_opts);
          check "pending queued on B"
            (List.length (Sync_apply.pending_txs repo_b ()) >= 1);
          (* A deletes the template's target *)
          delete_block_bang conn_a uuid_tgt;
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_a_only;
          sync_loop_bang server clients;
          sync_loop_bang server clients;
          (* the applied copy of "tc" lands as a child of base *)
          let db_b = db_of_conn conn_b in
          let tc_copy =
            match ent_at_uuid db_b base_uuid with
            | Some base ->
                List.find_opt
                  (fun e ->
                     Ldb.string_value e "block/title" = Some "tc")
                  (Ldb.get_children base)
            | None -> None
          in
          check "template content landed at page root"
            (tc_copy <> None);
          let failed_count =
            match
              Sqlite.query ops_b
                ~sql:"select count(*) from client_ops where failed = 1"
                ~bind:[||]
            with
            | [| Sqlite.Integer n |] :: _ -> Int64.to_int n
            | _ -> -1
          in
          check "entry replayed, not marked failed" (failed_count = 0);
          check "pending queue drained"
            (Sync_apply.pending_txs repo_b () = [])))

(* One pending entry containing two ops — an insert that succeeds and a
   move whose target was remotely deleted (moves get no fallback): the
   entry is marked failed and the second rebuild pass drops the insert's
   residue, leaving no trace on the display conn. *)
let test_pending_replay_residue_multi_op_entry () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let uuid_mv = gen_uuid ()
  and uuid_new = gen_uuid () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "pending-replay-residue-multi-op" ];
          List.iter
            (fun c -> ensure_base_page_bang c base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          (* A seeds: base -> mv (the move target) *)
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base -> create_block_bang conn_a base "mv" uuid_mv
           | None -> ());
          sync_loop_bang server clients;
          (* B queues ONE batch: insert new under live base, then move it
             under mv — one pending entry holding both forward ops *)
          let ops_opts =
            wire_map
              [ "client-id", Wire.String repo_b
              ; "local-tx?", Wire.Bool true ]
          in
          ignore
            (apply_ops_bang conn_b
               (edn_wire
                  (Printf.sprintf
                     "[[:insert-blocks [[{:block/uuid %s :block/title \
                      \"new\"}] %s {:sibling? false :keep-uuid? true}]] \
                      [:move-blocks [[%s] %s {:sibling? false}]]]"
                     (uuid_lit uuid_new) (uuid_lit base_uuid)
                     (uuid_lit uuid_new) (uuid_lit uuid_mv)))
               ops_opts);
          check "single pending entry queued on B"
            (List.length (Sync_apply.pending_txs repo_b ()) = 1);
          (* A deletes the move target *)
          delete_block_bang conn_a uuid_mv;
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_a_only;
          sync_loop_bang server clients;
          sync_loop_bang server clients;
          let db_b = db_of_conn conn_b in
          let failed_count =
            match
              Sqlite.query ops_b
                ~sql:"select count(*) from client_ops where failed = 1"
                ~bind:[||]
            with
            | [| Sqlite.Integer n |] :: _ -> Int64.to_int n
            | _ -> -1
          in
          check "multi-op entry marked failed" (failed_count = 1);
          check "insert residue gone from display conn"
            (ent_at_uuid db_b uuid_new = None);
          check "pending queue drained"
            (Sync_apply.pending_txs repo_b () = [])))

(* Pending verbatim txs creating and then using a user.property attr:
   the attr ident only exists inside the pending queue, so replay must
   treat it as pending-created (kept) rather than remotely deleted —
   the block keeps its pending property value after reconnect. *)
let test_pending_property_attrs_verbatim_replay () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let uuid_blk = gen_uuid ()
  and uuid_r = gen_uuid () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } = install_invalid_tx_repro_bang seed history in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "pending-property-attrs-verbatim-replay" ];
          List.iter
            (fun c -> ensure_base_page_bang c base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base -> create_block_bang conn_a base "blk" uuid_blk
           | None -> ());
          sync_loop_bang server clients;
          (* B queues two verbatim txs while offline: (a) create property
             entity user.property/x, (b) set it on blk *)
          let tx_meta =
            [ "client-id", String repo_b
            ; "local-tx?", Bool true ]
          in
          ignore
            (Db_transact.transact conn_b
               [ Sqlite_util.build_new_property "user.property/x"
                   (Wire.Map []) ]
               tx_meta);
          Outliner_property.set_block_property conn_b
            (Wire.Array [ kw "block/uuid"; Wire.Uuid uuid_blk ])
            "user.property/x" (Wire.String "local value");
          check "pending queued on B"
            (List.length (Sync_apply.pending_txs repo_b ()) >= 2);
          (* A sends any remote tx — forces B's pending queue to rebase *)
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base -> create_block_bang conn_a base "r" uuid_r
           | None -> ());
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_a_only;
          sync_loop_bang server clients;
          sync_loop_bang server clients;
          let db_b = db_of_conn conn_b in
          check "block keeps pending property value"
            (match ent_at_uuid db_b uuid_blk with
             | Some e -> (
                 match Ldb.value e "user.property/x" with
                 | Some (Ref id) -> (
                     match
                       Datascript.entity db_b (Entity_id id)
                     with
                     | Some ve ->
                         Ldb.value ve "block/title"
                         = Some (String "local value")
                     | None -> false)
                 | _ -> false)
             | None -> false);
          check "pending queue drained"
            (Sync_apply.pending_txs repo_b () = [])))

(* A verbatim pending tx that would close a parent cycle against the
   newer server base must be dropped on both the display replay and the
   server-conn confirm — the mutual-move merge artifact the server
   accepts unchecked *)
let test_verbatim_apply_drops_cycle_parent_edge () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b in
  let server = make_server () in
  let history = ref [] in
  let uuid_x = gen_uuid ()
  and uuid_y = gen_uuid () in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b } ]
    (fun () ->
      let { repro = _; restore } =
        install_invalid_tx_repro_bang seed history
      in
      Fun.protect
        ~finally:restore
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid
            ; "phase", kw "verbatim-apply-drops-cycle-parent-edge" ];
          List.iter
            (fun c -> ensure_base_page_bang c base_uuid)
            [ conn_a; conn_b ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          (* X and Y siblings under base, visible on both clients *)
          (match ent_at_uuid (db_of_conn conn_a) base_uuid with
           | Some base ->
               create_block_bang conn_a base "x" uuid_x;
               create_block_bang conn_a base "y" uuid_y
           | None -> ());
          sync_loop_bang server clients;
          (* B enqueues a VERBATIM tx moving X under Y — a raw transact
             carries no forward_outliner_ops so the entry replays and
             uploads verbatim, exercising the .tx verbatim seam *)
          ignore
            (Db_transact.transact conn_b
               [ Wire.Array
                   [ kw "db/add"
                   ; Wire.Array [ kw "block/uuid"; Wire.Uuid uuid_x ]
                   ; kw "block/parent"
                   ; Wire.Array [ kw "block/uuid"; Wire.Uuid uuid_y ] ] ]
               [ "client-id", String repo_b; "local-tx?", Bool true ]);
          check "verbatim pending queued on B"
            (Sync_apply.pending_txs repo_b () <> []);
          (* A moves Y under X and syncs — the remote edge lands on B's
             server conn before B's pending X->Y confirms *)
          move_block_bang conn_a uuid_y uuid_x;
          let clients_a_only =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          sync_loop_bang server clients_a_only;
          (* B syncs: pulls Y->X, replays + uploads + confirms its own
             verbatim X->Y — the closing edge must be dropped on both
             conns *)
          sync_loop_bang server clients;
          sync_loop_bang server clients;
          let has_cycle (d : db) : bool =
            List.exists
              (fun (i : issue) -> i.issue_type = "cycle")
              (db_issues d)
          in
          check "display conn has no parent cycle"
            (not (has_cycle (db_of_conn conn_b)));
          match Sync_state.server_conn repo_b with
          | Some srv ->
              check "server conn has no parent cycle"
                (not (has_cycle (Conn.db srv)));
              check "closing edge not applied on server conn"
                (match ent_at_uuid (Conn.db srv) uuid_x with
                 | Some x -> (
                     match Ldb.ref_ent x "block/parent" with
                     | Some p -> ent_uuid p <> Some uuid_y
                     | None -> true)
                 | None -> false)
          | None -> check "server conn exists" false))

(* deftest three-clients-single-repo-sim-test *)
let test_three_clients_single_repo_sim () =
  let seed = Option.value (env_seed ()) ~default:default_seed in
  let rng = make_rng seed in
  let gen_uuid () = rng_uuid rng in
  let base_uuid = gen_uuid () in
  let conn_a = create_remote_conn ()
  and conn_b = create_remote_conn ()
  and conn_c = create_remote_conn () in
  let ops_a = new_client_ops_db ()
  and ops_b = new_client_ops_db ()
  and ops_c = new_client_ops_db () in
  let client_a = make_client repo_a
  and client_b = make_client repo_b
  and client_c = make_client repo_c in
  let server = make_server () in
  let history = ref [] in
  let state_a = new_state base_uuid
  and state_b = new_state base_uuid
  and state_c = new_state base_uuid in
  let repo_state =
    [ repo_a, state_a; repo_b, state_b; repo_c, state_c ]
  in
  with_test_repos
    [ repo_a, { conn = conn_a; ops_conn = Some ops_a }
    ; repo_b, { conn = conn_b; ops_conn = Some ops_b }
    ; repo_c, { conn = conn_c; ops_conn = Some ops_c } ]
    (fun () ->
      let { repro = _; restore } =
        install_invalid_tx_repro_bang seed history
      in
      Fun.protect
        ~finally:(fun () -> restore ())
        (fun () ->
          Hashtbl.reset Sync_apply.repo_latest_remote_tx;
          record_meta_bang history
            [ "seed", Wire.Int seed; "base-uuid", Wire.Uuid base_uuid ];
          List.iter
            (fun conn -> ensure_base_page_bang conn base_uuid)
            [ conn_a; conn_b; conn_c ];
          List.iter
            (fun repo -> Sync_client_op.update_local_tx repo 0)
            [ repo_a; repo_b; repo_c ];
          List.iter
            (fun (repo, conn) ->
              Sync_client_op.update_local_checksum repo
                (Db_sync_checksum.recompute_checksum
                   (srv_db_or_display repo conn))
                (srv_db_or_display repo conn).max_tx)
            [ repo_a, conn_a; repo_b, conn_b; repo_c, conn_c ];
          let clients =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_c; conn = conn_c; client = client_c
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          let run_ops_opts =
            { pick_op_opts =
                { enable_ops = None
                ; disable_ops = Some [ "undo"; "redo" ] }
            ; op_table_override = None
            ; context = None }
          in
          let sync_or_report phase =
            try sync_loop_bang server clients
            with e ->
              report_history_bang seed history
                (Some [ "type", kw "sync-loop-error"; "phase", kw phase ]);
              raise e
          in
          (* Phase A: all online *)
          run_random_ops_bang rng server clients repo_state base_uuid
            history
            { run_ops_opts with
              context = Some (wire_map [ "phase", kw "phase-a" ]) }
            op_runs;
          (* Phase B: C offline, A/B online *)
          let clients_phase_b =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_c; conn = conn_c; client = client_c
              ; online = false; gen_uuid = Some gen_uuid } ]
          in
          run_random_ops_bang rng server
            (sub_list clients_phase_b 0 2)
            repo_state base_uuid history
            { run_ops_opts with
              context =
                Some (wire_map [ "phase", kw "phase-b-ab-online" ]) }
            op_runs;
          run_local_ops_bang rng conn_c base_uuid state_c
            (Some gen_uuid) op_runs history
            { run_ops_opts with
              context =
                Some (wire_map [ "phase", kw "phase-b-c-offline" ]) };
          (* Phase C: reconnect C *)
          sync_or_report "phase-c-reconnect";
          (* Phase D: A offline, B/C online *)
          let clients_phase_d =
            [ { repo = repo_a; conn = conn_a; client = client_a
              ; online = false; gen_uuid = Some gen_uuid }
            ; { repo = repo_b; conn = conn_b; client = client_b
              ; online = true; gen_uuid = Some gen_uuid }
            ; { repo = repo_c; conn = conn_c; client = client_c
              ; online = true; gen_uuid = Some gen_uuid } ]
          in
          run_random_ops_bang rng server
            (sub_list clients_phase_d 1 3)
            repo_state base_uuid history
            { run_ops_opts with
              context =
                Some (wire_map [ "phase", kw "phase-d-bc-online" ]) }
            op_runs;
          run_local_ops_bang rng conn_a base_uuid state_a
            (Some gen_uuid) op_runs history
            { run_ops_opts with
              context =
                Some (wire_map [ "phase", kw "phase-d-a-offline" ]) };
          (* Final sync *)
          sync_or_report "final-sync";
          let issues_a = db_issues (db_of_conn conn_a)
          and issues_b = db_issues (db_of_conn conn_b)
          and issues_c = db_issues (db_of_conn conn_c) in
          (if issues_a <> [] then
             report_history_bang seed history
               (Some
                  [ "type", kw "db-issues"; "repo", Wire.String repo_a ]));
          (if issues_b <> [] then
             report_history_bang seed history
               (Some
                  [ "type", kw "db-issues"; "repo", Wire.String repo_b ]));
          (if issues_c <> [] then
             report_history_bang seed history
               (Some
                  [ "type", kw "db-issues"; "repo", Wire.String repo_c ]));
          check "db A issues empty" (issues_a = []);
          check "db B issues empty" (issues_b = []);
          check "db C issues empty" (issues_c = []);
          let attrs_a = block_attr_map (db_of_conn conn_a)
          and attrs_b = block_attr_map (db_of_conn conn_b)
          and attrs_c = block_attr_map (db_of_conn conn_c) in
          assert_synced_attrs_bang seed history attrs_a attrs_b attrs_c;
          assert_checksum_cache_aligned_bang seed server
            [ repo_a, conn_a; repo_b, conn_b; repo_c, conn_c ]))

(* Regression: a burst of Enters on a synced graph leaves every insert
   pending; as each upload's journal echo lands, apply_remote_txs must
   NOT rebuild the display projection — the echo is a verbatim own-echo
   whose facts the display already holds. Before the verbatim-confirm
   gate each echo replayed the whole pending queue (40 echoes replayed
   39+38+…+1 = 780 entries), which is what stalled the worker on rapid
   Enter presses. *)
let test_rapid_enter_burst_rebuild_cost () =
  let base_uuid = Uuid_gen.uuid () in
  let conn = create_remote_conn () in
  let ops_conn = new_client_ops_db () in
  let client = make_client repo_a in
  let server = make_server () in
  with_test_repos
    [ repo_a, { conn; ops_conn = Some ops_conn } ]
    (fun () ->
      Hashtbl.reset Sync_apply.repo_latest_remote_tx;
      Sync_client_op.update_local_tx repo_a 0;
      ensure_base_page_bang conn base_uuid;
      let c =
        { repo = repo_a; conn; client; online = true; gen_uuid = None }
      in
      (* flush the seed tx so the burst starts from a clean watermark *)
      ignore (sync_client_bang server c);
      let confirm_oldest () =
        let local_t =
          Option.value (Sync_client_op.get_local_tx repo_a) ~default:0
        in
        match Sync_apply.pending_tx_rows repo_a ~limit:1 () with
        | [] -> ()
        | row :: _ -> (
            let entries, _drops =
              build_upload_plan ~repo:repo_a ~server conn [ row ]
            in
            let accepted, t = server_upload_bang server local_t entries in
            if accepted then begin
              let echo = server_pull_entries server local_t in
              await_unit
                (Sync_replay.apply_remote_txs repo_a client echo);
              Sync_client_op.update_local_tx repo_a t
            end)
      in
      (match ent_at_uuid (db_of_conn conn) base_uuid with
       | Some base ->
           (* burst: all Enters land as pending before the first echo
              catches up *)
           let burst = 40 in
           for i = 1 to burst do
             create_block_bang conn base (Printf.sprintf "b%d" i)
               (Uuid_gen.uuid ())
           done;
           Sync_state.replayed_pending_count := 0;
           for _ = 1 to burst do
             confirm_oldest ()
           done;
           check "pending queue drained"
             (List.length (Sync_apply.pending_tx_rows repo_a ()) = 0);
           check "verbatim own echoes triggered no pending replay"
             (!Sync_state.replayed_pending_count = 0);
           (* the projection still holds every burst block, in order *)
           let titles =
             match ent_at_uuid (db_of_conn conn) base_uuid with
             | Some ent ->
                 Ldb.sort_by_order (Ldb.ref_ents ent "block/_parent")
                 |> List.filter_map ent_title_value
             | None -> []
           in
           check "all burst blocks present in order"
             (titles
              = List.init burst (fun i -> Printf.sprintf "b%d" (burst - i)))
       | None -> check "base page exists" false))

(* Concurrent property writes that touch different fields, different
   many-valued members, or different blocks are independent user edits.
   History invalidation must not archive either upload merely because both
   transactions share derived refs or the same property definition. *)
let test_independent_concurrent_property_writes_merge () =
  let page = "61111111-1111-1111-1111-111111111111"
  and block1 = "62222222-2222-2222-2222-222222222222"
  and block2 = "63333333-3333-3333-3333-333333333333" in
  let run_case label kind =
    let a = create_remote_conn () and b = create_remote_conn () in
    let server = make_server () in
    let client repo conn =
      { repo; conn; client = make_client repo; online = true; gen_uuid = None }
    in
    let ca = client repo_a a and cb = client repo_b b in
    with_test_repos
      [ repo_a, { conn = a; ops_conn = Some (new_client_ops_db ()) }
      ; repo_b, { conn = b; ops_conn = Some (new_client_ops_db ()) } ]
      (fun () ->
        Hashtbl.reset Sync_apply.repo_latest_remote_tx;
        List.iter (fun r -> Sync_client_op.update_local_tx r 0) [ repo_a; repo_b ];
        ensure_base_page_bang a page;
        sync_loop_bang server [ ca; cb ];
        let page_ent = Option.get (ent_at_uuid (db_of_conn a) page) in
        create_block_bang a page_ent "first target" block1;
        create_block_bang a page_ent "second target" block2;
        ignore (ensure_property_bang a "Property A" sim_default_property_schema);
        ignore (ensure_property_bang a "Property B" sim_default_property_schema);
        ignore
          (ensure_property_bang a "Property Many"
             (edn_wire
                "{:logseq.property/type :default :db/cardinality :db.cardinality/many}"));
        sync_loop_bang server [ ca; cb ];
        let ident conn title =
          Option.get
            (Ldb.ident_of
               (Option.get (find_property_by_title (db_of_conn conn) title)))
        in
        let set_value conn block_uuid property_title value =
          let ops =
            Printf.sprintf "[[:set-block-property [%s :%s %s]]]"
              (uuid_lit block_uuid) (ident conn property_title)
              (Ds_wire.edn_of_transit (Wire.String value))
          in
          ignore
            (Outliner_op.apply_ops conn (edn_wire ops)
               (wire_map [ "gen-undo-ops?", Wire.Bool true ]))
        in
        (match kind with
         | `Different_properties ->
             set_value a block1 "Property A" "text-a";
             set_value b block1 "Property B" "text-b"
         | `Many_values ->
             set_value a block1 "Property Many" "many-a";
             set_value b block1 "Property Many" "many-b"
         | `Different_blocks ->
             set_value a block1 "Property A" "first-value";
             set_value b block2 "Property A" "second-value"
         | `Task_dates ->
             Outliner_property.batch_set_property a [ Wire.Uuid block1 ]
               "logseq.property/scheduled" (Wire.Int64 1783612800000L) ();
             Outliner_property.batch_set_property b [ Wire.Uuid block1 ]
               "logseq.property/deadline" (Wire.Int64 1783699200000L) ());
        sync_loop_bang server [ ca; cb ];
        let values conn block_uuid property_title =
          match ent_at_uuid (db_of_conn conn) block_uuid with
          | None -> []
          | Some block ->
              Ldb.ref_ents block (ident conn property_title)
              |> List.filter_map ent_title_value
              |> List.sort compare
        in
        List.iter
          (fun (name, conn) ->
             let check_values block_uuid property_title expected =
               check
                 (label ^ "/" ^ name ^ "/" ^ property_title)
                 (values conn block_uuid property_title = expected)
             in
             match kind with
             | `Different_properties ->
                 check_values block1 "Property A" [ "text-a" ];
                 check_values block1 "Property B" [ "text-b" ]
             | `Many_values ->
                 check_values block1 "Property Many" [ "many-a"; "many-b" ]
             | `Different_blocks ->
                 check_values block1 "Property A" [ "first-value" ];
                 check_values block2 "Property A" [ "second-value" ]
             | `Task_dates ->
                 let block = Option.get (ent_at_uuid (db_of_conn conn) block1) in
                 check (label ^ "/" ^ name ^ "/scheduled")
                   (Ldb.value block "logseq.property/scheduled" <> None);
                 check (label ^ "/" ^ name ^ "/deadline")
                   (Ldb.value block "logseq.property/deadline" <> None);
                 let task_tags =
                   Ldb.ref_ents block "block/tags"
                   |> List.filter (fun tag ->
                       Ldb.ident_of tag = Some "logseq.class/Task")
                 in
                 check (label ^ "/" ^ name ^ "/one task tag")
                   (List.length task_tags = 1))
          [ "A", a; "B", b; "server", server.srv_conn ];
        check (label ^ "/no failed writes")
          (Sync_client_op.get_failed_local_tx_count repo_a = 0
           && Sync_client_op.get_failed_local_tx_count repo_b = 0))
  in
  run_case "different-properties" `Different_properties;
  run_case "many-values" `Many_values;
  run_case "different-blocks" `Different_blocks;
  run_case "task-dates" `Task_dates

(* Derived block/refs are part of the synced fact stream even though they
   are generated from titles, tags, links, and property values. Concurrent
   semantic edits can therefore make an originally correct refs delta stale:
   removing a title reference must not erase the backlink while a peer-added
   property still points at the same target. *)
let test_block_refs_reconcile_independent_edits () =
  let page = "64111111-1111-1111-1111-111111111111"
  and block = "64222222-2222-2222-2222-222222222222"
  and target = "64333333-3333-3333-3333-333333333333"
  and target_child = "64444444-4444-4444-4444-444444444444"
  and other = "64555555-5555-5555-5555-555555555555" in
  let run_order label ordered_repos =
    let a = create_remote_conn () and b = create_remote_conn () in
    let server = make_server () in
    let client repo conn =
      { repo; conn; client = make_client repo; online = true; gen_uuid = None }
    in
    let ca = client repo_a a and cb = client repo_b b in
    let by_repo = function
      | r when r = repo_a -> ca
      | _ -> cb
    in
    with_test_repos
      [ repo_a, { conn = a; ops_conn = Some (new_client_ops_db ()) }
      ; repo_b, { conn = b; ops_conn = Some (new_client_ops_db ()) } ]
      (fun () ->
        Hashtbl.reset Sync_apply.repo_latest_remote_tx;
        List.iter (fun r -> Sync_client_op.update_local_tx r 0) [ repo_a; repo_b ];
        with_worker_pipeline (fun () -> ensure_base_page_bang a page);
        sync_loop_bang server [ ca; cb ];
        with_worker_pipeline (fun () ->
          let page_ent = Option.get (ent_at_uuid (db_of_conn a) page) in
          create_page_bang a "Refs Target" target;
          create_page_bang a "Refs Other" other;
          let target_ent = Option.get (ent_at_uuid (db_of_conn a) target) in
          create_block_bang a target_ent "target content" target_child;
          create_block_bang a page_ent
            ("uses [[" ^ target ^ "]] and [[" ^ other ^ "]]") block;
          ignore
            (ensure_property_bang a "Refs Property"
               (edn_wire
                  "{:logseq.property/type :node :db/cardinality :db.cardinality/one}")));
        sync_loop_bang server [ ca; cb ];
        let target_id conn =
          (Option.get (ent_at_uuid (db_of_conn conn) target)).id
        in
        let ref_ids conn uuid =
          let block_ent = Option.get (ent_at_uuid (db_of_conn conn) uuid) in
          Ldb.ref_ents block_ent "block/refs"
          |> List.map (fun (r : entity) -> r.id)
          |> List.sort_uniq compare
        in
        check (label ^ "/A/other page exists")
          (ent_at_uuid (db_of_conn a) other <> None);
        List.iter
          (fun (name, conn) ->
            check (label ^ "/" ^ name ^ "/initial target backlink")
              (List.mem (target_id conn) (ref_ids conn block)))
          [ "A", a; "B", b; "server", server.srv_conn ];
        let property_ident =
          Option.get
            (Ldb.ident_of
               (Option.get (find_property_by_title (db_of_conn b) "Refs Property")))
        in
        with_worker_pipeline (fun () ->
          ignore
            (apply_ops_bang a
               (edn_wire
                  (Printf.sprintf
                     "[[:logseq.outliner/save-block-input [{:block/uuid %s :block/title \"uses no link but keeps [[%s]]\"} {}]]]"
                     (uuid_lit block) other))
               (Wire.Map []));
          check (label ^ "/A/title edit removes target backlink")
            (not (List.mem (target_id a) (ref_ids a block)));
          let block_id = (Option.get (ent_at_uuid (db_of_conn b) block)).id in
          ignore
            (apply_ops_bang b
               (edn_wire
                  (Printf.sprintf "[[:set-block-property [%d :%s %d]]]"
                     block_id property_ident (target_id b)))
               (Wire.Map [])));
        sync_loop_bang server (List.map by_repo ordered_repos);
        List.iter
          (fun (name, conn) ->
            let db = db_of_conn conn in
            let block_ent = Option.get (ent_at_uuid db block) in
            let actual = ref_ids conn block in
            let expected =
              Outliner_pipeline.db_rebuild_block_refs db block_ent ()
              |> List.sort_uniq compare
            in
            check (label ^ "/" ^ name ^ "/title edit preserved")
              (ent_title_value block_ent
               = Some
                   ("uses no link but keeps [[" ^ other ^ "]]"));
            let property_targets =
              Ldb.ref_ents block_ent property_ident
              |> List.map (fun (r : entity) -> r.id)
            in
            check (label ^ "/" ^ name ^ "/property target preserved")
              (property_targets = [ target_id conn ]);
            check (label ^ "/" ^ name ^ "/target backlink")
              (List.mem (target_id conn) actual);
            check (label ^ "/" ^ name ^ "/refs match semantic state")
              (actual = expected))
          [ "A", a; "B", b; "server", server.srv_conn ];
        check (label ^ "/no failed writes")
          (Sync_client_op.get_failed_local_tx_count repo_a = 0
           && Sync_client_op.get_failed_local_tx_count repo_b = 0))
  in
  run_order "title-first" [ repo_a; repo_b ];
  run_order "property-first" [ repo_b; repo_a ]

module History_preservation = struct
  type event =
    | Edit | Undo | Redo | Peer of string | Child | Side | Sync | Peer_sync
    | Local_child | Peer_child_edit | Lose_reply | Expect of string
    | Batch | Peer_second | Delete_second | Expect_second of string option
    | Peer_delete | Peer_move | Local_move | Set_value | Drop_property | Make_many

  let page = "51111111-1111-1111-1111-111111111111"
  let block = "52222222-2222-2222-2222-222222222222"
  let child = "53333333-3333-3333-3333-333333333333"
  let side = "54444444-4444-4444-4444-444444444444"

  let run events expected archived_count () =
    let a = create_remote_conn () and b = create_remote_conn () in
    let server = make_server () in
    let client repo conn =
      { repo; conn; client = make_client repo; online = true; gen_uuid = None } in
    let ca = client repo_a a and cb = client repo_b b in
    let ent conn uuid = Option.get (ent_at_uuid (db_of_conn conn) uuid) in
    let title conn uuid =
      Option.bind (ent_at_uuid (db_of_conn conn) uuid) (fun e ->
        check "live block" (Ldb.value e "logseq.property/deleted-at" = None);
        ent_title_value e) in
    let check_all uuid value =
      List.iter (fun (name, conn) ->
        Alcotest.(check (option string)) (name ^ " " ^ uuid) value (title conn uuid))
        ["A", a; "B", b; "server", server.srv_conn] in
    let sources = ref [] in
    let source_id (e : Sync_client_op.local_tx_entry) = e.tx_id in
    let remember () =
      let writes = Sync_apply.pending_txs repo_a () in
      check "source recorded" (writes <> []);
      sources := List.rev_append writes !sources in
    let sync () =
      (* Publish B first so A sees every foreign write at the journal boundary. *)
      if Sync_apply.pending_txs repo_b () <> [] then sync_loop_bang server [cb];
      sync_loop_bang server [ca; cb] in
    let save_titles edits =
      (match edits with
       | [uuid, value] -> update_title_bang a uuid value
       | _ ->
           let save (uuid, value) =
             Wire.Array [kw "save-block"; Wire.Array
               [Wire.Map [kw "block/uuid", Wire.Uuid uuid; kw "block/title", Wire.String value];
                Wire.Nil]] in
           ignore (apply_ops_bang a (Wire.Array (List.map save edits))
             (wire_map ["outliner-op", kw "apply-outliner-ops"])))
    in
    let property conn = Option.get (find_property_by_title (db_of_conn conn) "Study") in
    let property_values conn =
      let ident = Option.get (Ldb.ident_of (property conn)) in
      Ldb.ref_ents (ent conn block) ident |> List.filter_map ent_title_value in
    let migrated = ref None in
    let step = function
      | Local_move ->
          move_block_bang a block child;
          check "local placement changed"
            (Option.bind (Ldb.ref_ent (ent a block) "block/parent") ent_uuid = Some child)
      | Peer_delete -> delete_block_bang b block
      | Peer_move ->
          create_block_bang b (ent b page) "destination" side;
          move_block_bang b block side
      | Set_value ->
          let p = property a in
          let ident = Option.get (Ldb.ident_of p) in
          Outliner_property.set_block_property a (Wire.Int (ent a block).id) ident
            (Wire.String "local value");
          check "local value exists" (Ldb.value (ent a block) ident <> None)
      | Drop_property ->
          ignore (Outliner_page.delete_conn b (ent_uuid_exn (property b)) (Wire.Map []))
      | Make_many ->
          let ident = Option.get (Ldb.ident_of (property b)) in
          ignore (apply_ops_bang b (edn_wire (Printf.sprintf
            "[[:upsert-property [:%s {:logseq.property/type :default :db/cardinality :many} {}]]]"
            ident)) (Wire.Map []));
          migrated := Some (property_values b)
      | Edit -> save_titles [block, "Alice"]
      | Batch ->
          save_titles [block, "Alice"; side, "second edit"];
          check "one history entry" (List.length (Undo_redo.referenced_history_tx_ids repo_a) = 1);
          check "one pending batch" (List.length (Sync_apply.pending_txs repo_a ()) = 1)
      | Peer_second -> update_title_bang b side "Bob"
      | Delete_second -> delete_block_bang b side
      | Expect_second expected -> check_all side expected
      | Undo -> ignore (Undo_redo.undo repo_a)
      | Redo -> ignore (Undo_redo.redo repo_a)
      | Peer value -> update_title_bang b block value
      | Local_child -> create_block_bang a (ent a block) "local child" child
      | Peer_child_edit -> update_title_bang b child "peer child"
      | Child -> create_block_bang b (ent b block) "peer child" child
      | Side -> create_block_bang a (ent a page) "local sibling" side
      | Sync -> sync ()
      | Peer_sync -> sync_loop_bang server [cb]
      | Expect value -> check_all block (Some value)
      | Lose_reply ->
          let entries, drops =
            build_upload_plan ~repo:repo_a ~server a (Sync_apply.pending_tx_rows repo_a ()) in
          check "send one write" (List.length entries = 1 && drops = []);
          let cursor = Option.get (Sync_client_op.get_local_tx repo_a) in
          check "committed without reply" (fst (server_upload_bang server cursor entries)) in
    let path, ops = new_client_ops_db_with_path () in
    with_test_repos
      [repo_a, { conn = a; ops_conn = Some ops };
       repo_b, { conn = b; ops_conn = Some (new_client_ops_db ()) }]
      (fun () ->
        Hashtbl.reset Sync_apply.repo_latest_remote_tx;
        List.iter (fun r -> Sync_client_op.update_local_tx r 0) [repo_a; repo_b];
        ensure_base_page_bang a page;
        sync ();
        Undo_redo.clear_history repo_a;
        ignore (Sync_client_op.cleanup_finished_history_ops repo_a []);
        create_block_bang a (ent a page) "base" block;
        remember ();
        sync ();
        check_all block (Some "base");
        if List.mem Set_value events then begin
          ignore (ensure_property_bang a "Study" sim_default_property_schema);
          remember ();
          sync ()
        end;
        if List.mem Batch events then begin
          create_block_bang a (ent a page) "second" side;
          sync ()
        end;
        if List.mem Local_move events then begin
          create_block_bang a (ent a page) "original destination" child;
          sync ()
        end;
        if List.exists (function Edit | Batch | Set_value | Local_move -> true | _ -> false) events
        then begin
          Undo_redo.clear_history repo_a;
          ignore (Sync_client_op.cleanup_finished_history_ops repo_a []);
          sources := []
        end;
        List.iter (fun event ->
          match event with
          | Edit | Batch | Set_value | Local_move | Local_child | Undo | Redo ->
              (* A compensation can emit only derived reference changes.
                 Group by the ids produced, never by guessing from its attrs. *)
              let prior = List.map source_id (Sync_apply.pending_txs repo_a ()) in
              step event;
              let fresh = Sync_apply.pending_txs repo_a ()
                |> List.filter (fun e -> not (List.mem (source_id e) prior)) in
              sources := List.rev_append fresh !sources
          | _ -> step event) events;
        sync ();
        if List.mem Child events || List.mem Peer_child_edit events then begin
          check_all child (Some "peer child");
          List.iter (fun c ->
            check "child still attached"
              (Option.bind (Ldb.ref_ent (ent c child) "block/parent") ent_uuid = Some block))
            [a; b; server.srv_conn]
        end;
        if List.mem Side events then check_all side (Some "local sibling");
        check_all block expected;
        List.iter (fun c ->
          if List.mem Peer_move events then
            check "peer placement survives"
              (Option.bind (Ldb.ref_ent (ent c block) "block/parent") ent_uuid = Some side);
          if List.mem Drop_property events then
            check "property stays deleted"
              (find_property_by_title (db_of_conn c) "Study" = None);
          if List.mem Make_many events then begin
            let p = property c in
            check "new cardinality survives"
              (Ldb.value p "db/cardinality" = Some (Keyword "db.cardinality/many"));
            Alcotest.(check (list string)) "respect the peer's migrated value"
              (Option.get !migrated) (property_values c)
          end)
          [a; b; server.srv_conn];
        check "outbox drained" (Sync_apply.pending_txs repo_a () = []);
        ignore (Sync_client_op.cleanup_finished_history_ops repo_a
          (Undo_redo.referenced_history_tx_ids repo_a)));
    (* Check exact payloads on a fresh SQLite handle, after normal cleanup. *)
    let reopened = Sqlite.open_db ~path in
    Fun.protect ~finally:(fun () -> Sqlite.close reopened) (fun () ->
      let rows = Sqlite.query reopened ~bind:[||]
        ~sql:"select tx_id, normalized_tx_data, reversed_tx_data, failed, history_blocked from client_ops where kind = 'tx'" in
      let failed = List.filter (fun row -> Sync_client_op.col_int row 3 = 1) rows in
      Alcotest.(check int) "retained writes" archived_count (List.length failed);

      let check_payload rows (e : Sync_client_op.local_tx_entry) =
        check "recoverable forward and reverse data" (List.exists (fun row ->
          Sync_client_op.col_text row 0 = e.tx_id
          && Sync_client_op.read_transit (Sync_client_op.col_text row 1) = e.tx
          && Sync_client_op.read_transit (Sync_client_op.col_text row 2) = e.reversed_tx) rows) in
      let blocked = List.filter (fun row -> Sync_client_op.col_int row 4 = 1) rows in
      let conflict = List.exists (function
          | Peer_child_edit | Peer _ | Peer_delete | Peer_second | Delete_second | Drop_property | Make_many -> true
          | Child | Peer_move -> not (List.mem Edit events)
          | _ -> false) events in
      if conflict then List.iter (check_payload blocked) !sources
      else check "independent history still usable" (blocked = []))

  (* Enumerate all sync boundaries in a short edit/undo/redo trace. The
     oracle depends only on the last acknowledged step, never on the
     worker's conflict predicate, outbox or current display. *)
  let properties =
    let traces = List.concat_map (fun depth ->
      List.init (1 lsl depth) (fun mask -> depth, mask)) [1; 2; 3; 4] in
    let generate (depth, mask) =
      let synced i = mask land (1 lsl (i - 1)) <> 0 in
      let rec acknowledged i = if i = 0 || synced i then i else acknowledged (i - 1) in
      let confirmed = acknowledged depth in
      let queued = depth - confirmed in
      let toggle i = if i mod 2 = 0 then Undo else Redo in
      let trace first =
        List.init depth (fun index ->
          let i = index + 1 in
          let step = if i = 1 then first else toggle i in
          if synced i then [step; Sync] else [step])
        |> List.flatten in
      let title i = if i mod 2 = 0 then "base" else "Alice" in
      let second i = if i mod 2 = 0 then "second" else "second edit" in
      let case name first peer expected count tail =
        let events = trace first @ [peer; Peer_sync; Sync; toggle (depth + 1); Sync] @ tail in
        let label = Printf.sprintf "%s depth=%d sync-mask=%d" name depth mask in
        Alcotest.test_case label `Quick (run events expected count) in
      let blocked name first peer expected = case name first peer expected queued [] in
      let independent name peer = case name Edit peer (Some (title (depth + 1))) 0 [] in
      [ blocked "peer title" Edit (Peer "Bob") (Some "Bob")
      ; blocked "peer deletion" Edit Peer_delete None
      ; independent "independent move" Peer_move
      ; independent "independent child" Child
      ; blocked "conflicting placement" Local_move Peer_move (Some "base")
      ; blocked "missing property" Set_value Drop_property (Some "base")
      ; blocked "changed cardinality" Set_value Make_many (Some "base")
      ; case "batch first" Batch (Peer "Bob") (Some "Bob") queued
          [Expect_second (Some (second confirmed))]
      ; case "batch second" Batch Peer_second (Some (title confirmed)) queued
          [Expect_second (Some "Bob")]
      ; case "batch deleted member" Batch Delete_second (Some (title confirmed)) queued
          [Expect_second None]
      ] in
    List.concat_map generate traces

  (* All legal prefixes of one to four keypresses on a two-entry stack,
     shuffled with a peer editing the child, publishing, then our pull.
     A press before the pull queues one row. After the pull neither the
     child nor the enclosing parent can be removed or replayed. *)
  let nested_interleavings =
    let rec presses depth n =
      if n = 0 then [[]]
      else
        let extend step next = List.map (fun rest -> step :: rest) (presses next (n - 1)) in
        (if depth < 2 then extend Undo (depth + 1) else [])
        @ (if depth > 0 then extend Redo (depth - 1) else []) in
    let rec shuffle a b =
      match a, b with
      | [], xs | xs, [] -> [xs]
      | x :: xs, y :: ys ->
          List.map (fun tail -> x :: tail) (shuffle xs b)
          @ List.map (fun tail -> y :: tail) (shuffle a ys) in
    let rec queued = function
      | [] | Sync :: _ -> 0
      | (Undo | Redo) :: rest -> 1 + queued rest
      | _ :: rest -> queued rest in
    let label = function
      | Undo -> "undo" | Redo -> "redo" | Peer_child_edit -> "edit"
      | Peer_sync -> "publish" | Sync -> "pull" | _ -> assert false in
    List.concat_map (presses 0) [1; 2; 3; 4]
    |> List.concat_map (fun keys -> shuffle keys [Peer_child_edit; Peer_sync; Sync])
    |> List.map (fun events ->
        Alcotest.test_case (String.concat " " (List.map label events)) `Quick
          (run (Local_child :: Sync :: events) (Some "base") (queued events)))

  let plugin_property ~recreate () =
    let a = create_remote_conn () and b = create_remote_conn () in
    let server = make_server () in
    let client repo conn =
      { repo; conn; client = make_client repo; online = true; gen_uuid = None } in
    let ca = client repo_a a and cb = client repo_b b in
    let sync () = sync_loop_bang server [ca; cb] in
    let ident = "plugin.property.calendar/priority" in
    let entity conn uuid = Option.get (ent_at_uuid (db_of_conn conn) uuid) in
    let prop conn = Option.get (Datascript.entity (db_of_conn conn) (Ident ident)) in
    let set conn uuid value create =
      let define = if create then Printf.sprintf
          "[:upsert-property [:%s {:logseq.property/type :string :db/cardinality :db.cardinality/one} {:property-name \"Priority\"}]]"
          ident else "" in
      let ops = Printf.sprintf "[%s [:set-block-property [%s :%s %s]]]"
          define (uuid_lit uuid) ident (Ds_wire.edn_of_transit (Wire.String value)) in
      ignore (Outliner_op.apply_ops conn (edn_wire ops)
        (wire_map ["gen-undo-ops?", Wire.Bool (conn == a)])) in
    with_test_repos
      [repo_a, {conn = a; ops_conn = Some (new_client_ops_db ())};
       repo_b, {conn = b; ops_conn = Some (new_client_ops_db ())}]
      (fun () ->
        List.iter (fun repo -> Sync_client_op.update_local_tx repo 0) [repo_a; repo_b];
        ensure_base_page_bang a page;
        create_block_bang a (entity a page) "first" block;
        create_block_bang a (entity a page) "second" side;
        sync ();
        Undo_redo.clear_history repo_a;
        set a block "one" true;
        sync ();
        let original = ent_uuid_exn (prop b) in
        if recreate then begin
          set a block "two" false;
          sync ();
          ignore (Undo_redo.undo repo_a);
          sync ();
          check "value restored before replacement" (Ldb.value (entity b block) ident = Some (String "one"));
          ignore (Outliner_page.delete_conn b original (Wire.Map []));
          check "property absent before recreation"
            (Datascript.entity (db_of_conn b) (Ident ident) = None);
          set b side "peer" true;
          check "the SDK derives the same UUID from the same ident" (ent_uuid_exn (prop b) = original)
        end else set b side "peer" false;
        sync ();
        let result = (if recreate then Undo_redo.redo else Undo_redo.undo) repo_a in
        check "cannot undo a shared definition or target a new identity"
          (Wire.get "reason" result = Some (kw "history-conflict"));
        sync ();
        List.iter (fun c ->
            check "peer value survives" (Ldb.value (entity c side) ident = Some (String "peer"));
            check "no stale assignment" (Ldb.value (entity c block) ident =
                (if recreate then None else Some (String "one"))))
          [a; b; server.srv_conn])

  let cases =
    let peer = Peer "Bob" in
    let case name events expected archived =
      Alcotest.test_case name `Quick (run events expected archived) in
    [ Alcotest.test_case "manual property used by plugin on another block" `Quick (plugin_property ~recreate:false)
    ; Alcotest.test_case "plugin recreates property before manual redo" `Quick (plugin_property ~recreate:true)
    ; case "undo after peer edit" [Edit; Sync; peer; Sync; Expect "Bob"; Undo] (Some "Bob") 0
    ; case "redo after peer edit" [Edit; Sync; Undo; Sync; Expect "base"; peer; Sync; Redo] (Some "Bob") 0
    ; case "peer restores equal text" [Edit; Sync; peer; Sync; Peer "Alice"; Sync; Undo] (Some "Alice") 0
    ; case "offline edit and undo" [Edit; Undo; peer; Peer_sync] (Some "Bob") 2
    ; case "pending undo" [Edit; Sync; Undo; peer; Peer_sync] (Some "Bob") 1
    ; case "insert gained a child" [Child; Sync; Undo] (Some "base") 0
    ; case "insert edited" [peer; Sync; Undo] (Some "Bob") 0
    ; case "title and independent child" [Edit; Sync; Child; Sync; Undo] (Some "base") 0
    ; case "overlap before upload" [Edit; peer; Peer_sync; Sync; Undo] (Some "Bob") 1
    ; case "online round trip" [Edit; Sync; Undo; Sync; Expect "base"; Redo] (Some "Alice") 0
    ; case "offline round trip" [Edit; Undo; Sync; Expect "base"; Redo] (Some "Alice") 0
    ; case "second undo cannot erase a peer edit to a later child"
        [Local_child; Sync; Peer_child_edit; Peer_sync; Sync; Undo; Undo] (Some "base") 0
    ; case "offline undo of parent and child meets a peer edit"
        [Local_child; Sync; Undo; Undo; Peer_child_edit; Peer_sync] (Some "base") 2
    ; case "untouched insert" [Undo] None 0
    ; case "independent upload" [Edit; Undo; Side; peer; Peer_sync] (Some "Bob") 2
    ; case "lost reply" [Edit; Lose_reply; Sync; Expect "Alice"; Undo] (Some "base") 0
    ; case "own receipt then peer" [Edit; Lose_reply; Peer_sync; peer; Peer_sync; Sync; Undo] (Some "Bob") 0
    ; case "offline removal meets peer child" [Undo; Child; Peer_sync] (Some "base") 1
    ; case "deleted block stays deleted" [Edit; Sync; Peer_delete; Sync; Undo] None 0
    ; case "offline edit meets deletion" [Edit; Peer_delete; Peer_sync; Sync; Undo] None 1
    ; case "title undo after peer move" [Edit; Sync; Peer_move; Sync; Undo] (Some "base") 0
    ; case "insert moved by peer" [Peer_move; Sync; Undo] (Some "base") 0
    ; case "property removed" [Set_value; Drop_property; Peer_sync; Sync; Undo] (Some "base") 1
    ; case "cardinality changed" [Set_value; Make_many; Peer_sync; Sync; Undo] (Some "base") 1
    ; case "redo after deletion" [Edit; Sync; Undo; Sync; Peer_delete; Sync; Redo] None 0
    ; case "redo after move" [Edit; Sync; Undo; Sync; Peer_move; Sync; Redo] (Some "Alice") 0
    ; case "move after move" [Local_move; Sync; Peer_move; Sync; Undo] (Some "base") 0
    ; case "pending move" [Local_move; Peer_move; Peer_sync] (Some "base") 1
    ; case "property deleted before undo" [Set_value; Sync; Drop_property; Sync; Undo] (Some "base") 0
    ; case "property deleted before redo" [Set_value; Sync; Undo; Sync; Drop_property; Sync; Redo] (Some "base") 0
    ; case "schema changed before undo" [Set_value; Sync; Make_many; Sync; Undo] (Some "base") 0
    ; case "schema changed before redo" [Set_value; Sync; Undo; Sync; Make_many; Sync; Redo] (Some "base") 0
    ; case "redo after pending undo conflicts" [Edit; Sync; Undo; peer; Peer_sync; Sync; Redo] (Some "Bob") 1
    ; case "offline redo meets edit" [Edit; Sync; Undo; Sync; Redo; peer; Peer_sync] (Some "Bob") 1
    ; case "offline redo meets move" [Edit; Sync; Undo; Sync; Redo; Peer_move; Peer_sync] (Some "Alice") 0
    ; case "offline redo meets deletion" [Edit; Sync; Undo; Sync; Redo; Peer_delete; Peer_sync] None 1
    ; case "offline redo meets property deletion"
        [Set_value; Sync; Undo; Sync; Redo; Drop_property; Peer_sync] (Some "base") 1
    ; case "offline redo meets schema change"
        [Set_value; Sync; Undo; Sync; Redo; Make_many; Peer_sync] (Some "base") 1
    ; case "lost redo reply before peer edit"
        [Edit; Sync; Undo; Sync; Redo; Lose_reply; Peer_sync; peer; Peer_sync; Sync; Undo] (Some "Bob") 0
    ; case "redo after peer restores equal text"
        [Edit; Sync; Undo; Sync; peer; Sync; Peer "base"; Sync; Redo] (Some "base") 0
    ; case "batch round trip"
        [Batch; Sync; Undo; Sync; Expect "base"; Expect_second (Some "second");
         Redo; Sync; Expect_second (Some "second edit")] (Some "Alice") 0
    ; case "batch undo blocked by first edit"
        [Batch; Sync; peer; Sync; Undo; Sync; Expect_second (Some "second edit")] (Some "Bob") 0
    ; case "batch undo blocked by second deletion"
        [Batch; Sync; Delete_second; Sync; Undo; Sync; Expect_second None] (Some "Alice") 0
    ; case "batch redo blocked by second edit"
        [Batch; Sync; Undo; Sync; Peer_second; Sync; Redo; Sync; Expect_second (Some "Bob")] (Some "base") 0
    ; case "offline batch redo blocked as a unit"
        [Batch; Sync; Undo; Sync; Redo; Peer_second; Peer_sync; Sync; Expect_second (Some "Bob")] (Some "base") 1
    ; case "pending batch blocked as a unit"
        [Batch; Peer_second; Peer_sync; Sync; Expect_second (Some "Bob")] (Some "base") 1
    ]
end

(* ---------- alcotest registration ---------- *)

let () =
  Alcotest.run "db-worker"
    [ "history-properties", History_preservation.properties
    ; "history-preservation", History_preservation.cases
    ; "history-interleavings", History_preservation.nested_interleavings
    ; "merge-node-reference",
      List.concat_map (fun action ->
        List.map (fun linked ->
          Alcotest.test_case (Printf.sprintf "%s linked=%b" action linked) `Quick
            (fun () -> test_merge_node_reference action linked)) [ false; true ])
        [ "editor-backspace"; "editor-forward-delete" ]
    ; "delete-history", Independent_clients.delete_history_cases false
    ; "interrupted-history", Independent_clients.delete_history_cases true
    ; "property-clear", Independent_clients.property_clear_cases
    ; "editor-faults",
      [ Alcotest.test_case "independent offline writers" `Quick
          (fun () -> Independent_clients.run (Option.value (env_seed ()) ~default:default_seed))
      ; Alcotest.test_case "stale delete after a deep move" `Quick
          (fun () -> Independent_clients.escaped_subtree (Option.value (env_seed ()) ~default:default_seed)) ]
    ; "editor-regressions",
      [ Alcotest.test_case "merging into a referrer preserves text" `Quick
          (fun () -> serial_edit_batches 453124065)
      ; Alcotest.test_case "a closed choice does not move an undo anchor" `Quick
          (fun () -> serial_edit_batches 470292435) ]
    ; "editor-properties",
      [ Alcotest.test_case "editor subtree preservation" `Quick test_editor_subtree_preservation_property
      ; Alcotest.test_case "serial edit batches" `Quick
          (fun () -> serial_edit_batches (Option.value (env_seed ()) ~default:default_seed)) ]
    ; ( "db-sync-sim"
      , [ Alcotest.test_case "rapid-enter-burst-rebuild-cost" `Quick
            test_rapid_enter_burst_rebuild_cost
        ; Alcotest.test_case "rng-uuid-deterministic-test" `Quick
            test_rng_uuid_deterministic
        ; Alcotest.test_case "invalid-tx-repro-callback-test" `Quick
            test_invalid_tx_repro_callback
        ; Alcotest.test_case "sync-loop-all-offline-no-error-test" `Quick
            test_sync_loop_all_offline_no_error
        ; Alcotest.test_case
            "two-clients-initial-sync-keeps-shared-base-page-test" `Quick
            test_two_clients_initial_sync_keeps_shared_base_page
        ; Alcotest.test_case
            "recycled-entities-are-excluded-from-sim-comparison-test"
            `Quick test_recycled_entities_are_excluded_from_sim_comparison
        ; Alcotest.test_case
            "uploaded-pending-txs-are-cleared-in-sim-test" `Quick
            test_uploaded_pending_txs_are_cleared_in_sim
        ; Alcotest.test_case "two-clients-online-offline-sim-test" `Quick
            test_two_clients_online_offline_sim
        ; Alcotest.test_case
            "two-clients-offline-concurrent-undo-redo-merge-sim-test"
            `Quick
            test_two_clients_offline_concurrent_undo_redo_merge_sim
        ; Alcotest.test_case
            "two-clients-rebase-keeps-local-title-after-reverse-tx-test"
            `Quick
            test_two_clients_rebase_keeps_local_title_after_reverse_tx
        ; Alcotest.test_case
            "undo-redo-indent-sequence-does-not-produce-invalid-entity-test"
            `Quick
            test_undo_redo_indent_sequence_does_not_produce_invalid_entity
        ; Alcotest.test_case
            "two-clients-undo-stops-at-conflicted-move-test"
            `Quick
            test_two_clients_undo_stops_at_conflicted_move
        ; Alcotest.test_case "two-clients-syncs-undo-of-new-block-test"
            `Quick test_two_clients_syncs_undo_of_new_block
        ; Alcotest.test_case
            "two-clients-offline-insert-delete-indent-undo-redo-keeps-checksum-cache-aligned-test"
            `Quick
            test_two_clients_offline_insert_delete_indent_undo_redo_checksum
        ; Alcotest.test_case
            "two-clients-empty-child-undo-redo-reconnect-keeps-checksum-cache-aligned-test"
            `Quick
            test_two_clients_empty_child_undo_redo_reconnect_checksum
        ; Alcotest.test_case
            "all-core-outliner-ops-local-undo-redo-random-sim-test"
            `Quick
            test_all_core_outliner_ops_local_undo_redo_random_sim
        ; Alcotest.test_case
            "every-core-outliner-op-uploads-with-and-without-rebase-test"
            `Quick
            test_every_core_outliner_op_uploads_with_and_without_rebase
        ; Alcotest.test_case "two-clients-online-sim-test" `Quick
            test_two_clients_online_sim
        ; Alcotest.test_case "two-clients-cut-paste-random-sim-test"
            `Quick test_two_clients_cut_paste_random_sim
        ; Alcotest.test_case
            "two-clients-undo-redo-add-remove-cut-paste-random-sim-test"
            `Quick
            test_two_clients_undo_redo_add_remove_cut_paste_random_sim
        ; Alcotest.test_case
            "two-clients-online-add-vs-delete-with-undo-redo-random-sim-test"
            `Quick
            test_two_clients_online_add_vs_delete_with_undo_redo_random_sim
        ; Alcotest.test_case
            "two-clients-a-wins-b-overlap-rebase-3-tries-test" `Quick
            test_two_clients_a_wins_b_overlap_rebase_3_tries
        ; Alcotest.test_case
            "pending-replay-deleted-target-fallbacks-test" `Quick
            test_pending_replay_deleted_target_fallbacks
        ; Alcotest.test_case
            "pending-replay-fallback-surviving-left-sibling" `Quick
            test_pending_replay_fallback_surviving_left_sibling
        ; Alcotest.test_case
            "pending-replay-fallback-multi-level-ancestor" `Quick
            test_pending_replay_fallback_multi_level_ancestor
        ; Alcotest.test_case "pending-replay-apply-template-fallback"
            `Quick test_pending_replay_apply_template_fallback
        ; Alcotest.test_case "pending-replay-residue-multi-op-entry"
            `Quick test_pending_replay_residue_multi_op_entry
        ; Alcotest.test_case "pending-property-attrs-verbatim-replay"
            `Quick test_pending_property_attrs_verbatim_replay
        ; Alcotest.test_case "independent-concurrent-property-writes-merge"
            `Quick test_independent_concurrent_property_writes_merge
        ; Alcotest.test_case "block-refs-reconcile-independent-edits"
            `Quick test_block_refs_reconcile_independent_edits
        ; Alcotest.test_case "three-clients-single-repo-sim-test" `Quick
            test_three_clients_single_repo_sim
        ; Alcotest.test_case
            "verbatim-apply-drops-cycle-parent-edge-test" `Quick
            test_verbatim_apply_drops_cycle_parent_edge
        ; Alcotest.test_case "pending-chaos-property-sim-test" `Quick
            test_pending_chaos_property_sim
        ; Alcotest.test_case "three-clients-chaos-property-sim-test" `Quick
            test_three_clients_chaos_property_sim
        ; Alcotest.test_case "three-clients-missing-reference-seeds" `Quick
            test_three_clients_missing_reference_seeds
        ; Alcotest.test_case "offline-delete-and-concurrent-move" `Quick
            test_offline_delete_preserves_concurrent_move
        ; Alcotest.test_case
            "merge-delete-keeps-moved-children-on-server-and-other-clients"
            `Quick test_merge_delete_keeps_moved_children_on_server_and_other_clients
        ; Alcotest.test_case "offline-subtree-inherits-moved-parent-page" `Quick
            test_offline_subtree_inherits_moved_parent_page
        ; Alcotest.test_case "three-clients-offline-subtree-seed" `Quick
            (fun () -> chaos_run_seed ~op_table_override:pre_editor_ops [ repo_a; repo_b; repo_c ] 20364161)
        ; Alcotest.test_case "retry-after-pending-insert-failure" `Quick
            test_retry_after_pending_insert_failure
        ; Alcotest.test_case "retry-history-after-pending-failure" `Quick
            test_retry_history_after_pending_failure ] ) ]
