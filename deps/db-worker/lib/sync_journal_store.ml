(* Journal coverage is local metadata kept outside the exported KVS rows. *)
open Datascript

let create_table db =
  Sqlite.exec db ~bind:[||]
    ~sql:{|create table if not exists sync_journal_checkpoint (
             id integer primary key check (id = 1),
             graph_id text not null,
             generation text not null,
             t integer not null check (t >= 0)
           )|}

(* The previous format used the generation verbatim and did not
   force its first commit to disk. Keep recognizing those checkpoints. *)
let anchored_generation generation = "anchored/" ^ generation

let read_checkpoint db ~graph_id ~generation =
  match Sqlite.query db
          ~sql:"select t, generation from sync_journal_checkpoint where id = 1 and graph_id = ?"
          ~bind:[| Sqlite.Text graph_id |]
  with
  | [ [| Sqlite.Integer t; Sqlite.Text stored_generation |] ] ->
      let anchored = stored_generation = anchored_generation generation in
      if anchored || stored_generation = generation then
        Some (Datascript.Util.int64_to_int_exn "journal checkpoint" t, anchored)
      else None
  | [] -> None
  | _ -> failwith "Invalid journal checkpoint row"

let checkpoint db ~graph_id ~generation =
  Option.map fst (read_checkpoint db ~graph_id ~generation)

let write_journal_checkpoint db ~graph_id ~generation ~t =
  Sqlite.exec db
    ~sql:{|insert into sync_journal_checkpoint (id, graph_id, generation, t) values (1, ?, ?, ?)
           on conflict (id) do update set graph_id = excluded.graph_id,
               generation = excluded.generation, t = excluded.t|}
    ~bind:[| Sqlite.Text graph_id; Sqlite.Text generation; Sqlite.Integer (Int64.of_int t) |]

let with_durable_write db write =
  let synchronous =
    match Sqlite.query db ~sql:"pragma main.synchronous" ~bind:[||] with
    | [ [| Sqlite.Integer level |] ] -> level
    | _ -> failwith "Cannot read SQLite synchronous setting"
  in
  let set_synchronous level =
    Sqlite.exec db ~sql:("pragma main.synchronous = " ^ Int64.to_string level) ~bind:[||]
  in
  if synchronous = 3L then write ()
  else begin
    set_synchronous 3L;
    Fun.protect write ~finally:(fun () -> set_synchronous synchronous)
  end

let write_durable_checkpoint db ~graph_id ~generation ~t =
  (* Make at least one graph position survive a power loss, even if the
     whole suffix of ordinary WAL commits disappears. EXTRA also covers
     the rollback journal mode. Restore the normal per-window setting. *)
  with_durable_write db (fun () ->
      write_journal_checkpoint db ~graph_id ~generation:(anchored_generation generation) ~t)

(* The graph seed and this outbox intent share one SQLite commit. The
   transaction ID remains stable until client-ops durably installs it. *)
type bootstrap_outbox =
  { tx_id : string
  ; tx_data : Wire.t
  ; reversed_tx_data : Wire.t
  }

let create_bootstrap_outbox_table db =
  Sqlite.exec db ~bind:[||]
    ~sql:{|create table if not exists sync_bootstrap_outbox (
             id integer primary key check (id = 1),
             tx_id text not null,
             tx_data text not null,
             reversed_tx_data text not null
           )|}

let write_bootstrap_outbox db { tx_id; tx_data; reversed_tx_data } =
  create_bootstrap_outbox_table db;
  Sqlite.exec db
    ~sql:"insert into sync_bootstrap_outbox (id, tx_id, tx_data, reversed_tx_data) values (1, ?, ?, ?)"
    ~bind:[| Sqlite.Text tx_id
           ; Sqlite.Text (Transit_codec.to_string tx_data)
           ; Sqlite.Text (Transit_codec.to_string reversed_tx_data) |]

let has_bootstrap_outbox_table db =
  Sqlite.query db ~bind:[||]
    ~sql:"select 1 from sqlite_master where type = 'table' and name = 'sync_bootstrap_outbox'"
  <> []

let pending_bootstrap_outbox db =
  if not (has_bootstrap_outbox_table db) then None
  else
    match Sqlite.query db ~bind:[||]
            ~sql:"select tx_id, tx_data, reversed_tx_data from sync_bootstrap_outbox where id = 1"
    with
    | [ [| Sqlite.Text tx_id; Sqlite.Text tx_data; Sqlite.Text reversed_tx_data |] ] ->
        Some { tx_id
             ; tx_data = Transit_codec.of_string tx_data
             ; reversed_tx_data = Transit_codec.of_string reversed_tx_data }
    | [] -> None
    | _ -> failwith "Invalid graph bootstrap outbox intent"

let clear_bootstrap_outbox db =
  if has_bootstrap_outbox_table db then
    Sqlite.exec db ~sql:"delete from sync_bootstrap_outbox where id = 1" ~bind:[||]

(* A pending install is recorded in the journal checkpoint row alongside
   the replacement KVS. Graph open changes it to an anchored checkpoint
   once the separate client-ops database has durably switched generation. *)
let snapshot_generation_prefix = "snapshot/"
let repair_snapshot_generation_prefix = "repair/"

let mark_snapshot_install ?receipts db ~graph_id ~generation ~t =
  clear_bootstrap_outbox db;
  Option.iter (fun receipts ->
      Sqlite.exec db ~bind:[||]
        ~sql:{|create table if not exists sync_snapshot_repair (
                 id integer primary key check (id = 1), generation text not null, receipts text not null)|};
      let encoded = Wire.Array (List.map (fun (id, t) -> Wire.Array [ Wire.String id; Wire.Int t ]) receipts) in
      Sqlite.exec db
        ~sql:"insert or replace into sync_snapshot_repair (id, generation, receipts) values (1, ?, ?)"
        ~bind:[| Sqlite.Text generation; Sqlite.Text (Transit_codec.to_string encoded) |]) receipts;
  let generation = if Option.is_some receipts then repair_snapshot_generation_prefix ^ generation else generation in
  write_journal_checkpoint db ~graph_id ~generation:(snapshot_generation_prefix ^ generation) ~t

let pending_snapshot_install db =
  let prefix_length = String.length snapshot_generation_prefix in
  match Sqlite.query db
          ~sql:{|select graph_id, generation, t from sync_journal_checkpoint
                 where id = 1 and substr(generation, 1, ?) = ?|}
          ~bind:[| Sqlite.Integer (Int64.of_int prefix_length); Sqlite.Text snapshot_generation_prefix |]
  with
  | [ [| Sqlite.Text graph_id; Sqlite.Text stored_generation; Sqlite.Integer t |] ] ->
      let generation = String.sub stored_generation prefix_length
          (String.length stored_generation - prefix_length) in
      let repair = String.starts_with ~prefix:repair_snapshot_generation_prefix generation in
      let generation = if repair then
          let start = String.length repair_snapshot_generation_prefix in
          String.sub generation start (String.length generation - start)
        else generation in
      Some (graph_id, generation, Datascript.Util.int64_to_int_exn "snapshot checkpoint" t, repair)
  | [] -> None
  | _ -> failwith "Invalid snapshot checkpoint row"

let has_snapshot_repair db =
  Sqlite.query db ~bind:[||]
    ~sql:"select 1 from sqlite_master where type = 'table' and name = 'sync_snapshot_repair'" <> []

let snapshot_repair_receipts db ~generation =
  if not (has_snapshot_repair db) then None
  else
    match Sqlite.query db
            ~sql:"select receipts from sync_snapshot_repair where id = 1 and generation = ?"
            ~bind:[| Sqlite.Text generation |]
    with
    | [ [| Sqlite.Text payload |] ] ->
        (match Transit_codec.of_string payload with
         | Wire.Array receipts ->
             Some (List.map (function
                 | Wire.Array [ Wire.String id; Wire.Int t ] -> id, t
                 | _ -> failwith "Invalid snapshot repair receipt") receipts)
         | _ -> failwith "Invalid snapshot repair receipts")
    | [] -> None
    | _ -> failwith "Invalid snapshot repair row"

let finish_snapshot_install db ~graph_id ~generation ~t =
  with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          if has_snapshot_repair db then
            Sqlite.exec db ~sql:"delete from sync_snapshot_repair where id = 1" ~bind:[||];
          write_journal_checkpoint db ~graph_id ~generation:(anchored_generation generation) ~t))

let ensure_durable_checkpoint db ~graph_id ~generation ~baseline =
  match read_checkpoint db ~graph_id ~generation with
  | Some (t, true) -> t
  | previous ->
      let t = Option.value (Option.map fst previous) ~default:baseline in
      write_durable_checkpoint db ~graph_id ~generation ~t;
      t

type journal_commit =
  { db : Sqlite.db
  ; graph_id : string
  ; generation : string
  ; t : int
  ; mutable stored : bool
  }

(* Only the synchronous commit of a validated journal window sets this.
   Its checkpoint is written by the same SQL transaction as the graph. *)
let journal_commit : journal_commit option ref = ref None

let commit_window db ~graph_id ~generation ~t (apply : unit -> tx_report option) =
  if Option.is_some !journal_commit then invalid_arg "Nested journal commit";
  let generation = anchored_generation generation in
  let commit = { db; graph_id; generation; t; stored = false } in
  journal_commit := Some commit;
  let report = Fun.protect apply ~finally:(fun () -> journal_commit := None) in
  (if not commit.stored then
    match report with
    | None | Some { tx_data = []; _ } ->
        (* Empty rows and already satisfied edits need no graph write. *)
        write_journal_checkpoint db ~graph_id ~generation ~t
    | Some _ -> failwith "Journal transaction did not commit to the graph store");
  report

let write_graph_rows db write_rows =
  let checkpoint =
    match !journal_commit with
    | Some commit when commit.db == db && not commit.stored -> Some commit
    | _ -> None
  in
  Sqlite.transaction db (fun () ->
      write_rows ();
      Option.iter
        (fun commit ->
           write_journal_checkpoint db ~graph_id:commit.graph_id
             ~generation:commit.generation ~t:commit.t)
        checkpoint);
  Option.iter (fun commit -> commit.stored <- true) checkpoint
