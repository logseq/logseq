(* Identity normalization for whole-graph SQLite imports. *)

open Datascript

let local_uuid_string db =
  match Ldb.get_graph_local_uuid db with
  | Some (Uuid u) -> Some u
  | _ -> None

let remote_idents =
  [ "logseq.kv/graph-uuid"; "logseq.kv/graph-local-tx"
  ; "logseq.kv/remote-schema-version"; "logseq.kv/graph-rtc-e2ee?"
  ; "logseq.kv/graph-remote?" ]

(* Imported content must not keep the source graph's local instance id or
   its sync identity. Appending these operations after the import data makes
   the target's preserved id win even if a hand-built payload carries either
   kind of metadata. *)
let tx_ops db ~preserved_uuid =
  let uuid =
    match preserved_uuid with
    | Some u -> u
    | None -> "00000000" ^ String.sub (Uuid_gen.uuid ()) 8 28
  in
  List.map (fun ident -> RetractEntity (Ident ident)) remote_idents
  @ [ Sqlite_create_graph.entity_tx db
        [ "db/ident", Keyword "logseq.kv/local-graph-uuid"
        ; "kv/value", Uuid uuid ] ]

let normalize conn ~preserved_uuid =
  let tx = tx_ops (Datascript.db conn) ~preserved_uuid in
  ignore
    (Datascript.transact_conn conn tx
       ~tx_meta:
         [ "graph-import/normalize-identity?", Bool true
         ; "persist-op?", Bool false ])
