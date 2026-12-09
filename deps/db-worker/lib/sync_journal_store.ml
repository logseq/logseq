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

let checkpoint db ~graph_id ~generation =
  match Sqlite.query db
          ~sql:"select t from sync_journal_checkpoint where id = 1 and graph_id = ? and generation = ?"
          ~bind:[| Sqlite.Text graph_id; Sqlite.Text generation |]
  with
  | [ [| Sqlite.Integer t |] ] -> Datascript.Util.int64_to_int t
  | _ -> None

let write_journal_checkpoint db ~graph_id ~generation ~t =
  Sqlite.exec db
    ~sql:{|insert into sync_journal_checkpoint (id, graph_id, generation, t) values (1, ?, ?, ?)
           on conflict (id) do update set graph_id = excluded.graph_id,
               generation = excluded.generation, t = excluded.t|}
    ~bind:[| Sqlite.Text graph_id; Sqlite.Text generation; Sqlite.Integer (Int64.of_int t) |]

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
