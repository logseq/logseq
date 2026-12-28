(* A missing entity alone says nothing about plugin files or imported files.
   Only suppress a filename recorded by an actual asset retraction. Keep the
   record with the graph so that redo and reopening do not expose the file. *)
let record_deletions repo assets =
  match assets, Worker_state.sqlite_conn repo with
  | [], _ | _, None -> ()
  | _, Some sql ->
      Sqlite.transaction sql (fun () ->
          Sqlite.exec sql ~bind:[||]
            ~sql:"create table if not exists deleted_assets (uuid text, ext text, primary key (uuid, ext))";
          List.iter (fun asset ->
              match Wire.get "block/uuid" asset, Wire.get "ext" asset with
              | Some (Wire.Uuid uuid), Some (Wire.String ext) ->
                  Sqlite.exec sql
                    ~sql:"insert or ignore into deleted_assets (uuid, ext) values (?, ?)"
                    ~bind:[| Sqlite.Text uuid; Sqlite.Text ext |]
              | _ -> ())
            assets)

let requested options =
  Option.bind options (Wire.get "asset-exclusions?") = Some (Wire.Bool true)

let current repo =
  match Worker_state.datascript_conn repo, Sync_state.confirmed_conn repo with
  | Some display, Some confirmed -> Datascript.db display, Datascript.db confirmed
  | _ -> failwith "ZIP export requires an open graph"

let required confirmed =
  let open Datascript in
  let files =
    datoms confirmed Aevt ~a:"logseq.property.asset/type" ()
    |> Seq.filter_map (fun (d : datom) ->
        match find_datom confirmed Eavt ~e:d.e ~a:"logseq.property.asset/external-url" () with
        | Some { v = String url; _ } when url <> "" -> None
        | _ ->
            match d.v, find_datom confirmed Eavt ~e:d.e ~a:"block/uuid" () with
            | String ext, Some { v = (Uuid uuid | String uuid); _ } ->
                Some (Wire.String (uuid ^ "." ^ ext))
            | _ -> failwith "Invalid ZIP asset reference")
    |> List.of_seq
  in
  Wire.Keyword "required-assets", Wire.Array files

let exclusions repo (display, confirmed) =
  let open Datascript in
  let shown, stored = current repo in
  if display != shown || confirmed != stored then failwith "Graph changed during ZIP export";
  let sql = Option.get (Worker_state.sqlite_conn repo) in
  let names =
    match Sqlite.query sql ~bind:[||]
            ~sql:"select 1 from sqlite_master where type='table' and name='deleted_assets'" with
    | [] -> []
    | _ ->
        Sqlite.query sql ~bind:[||] ~sql:"select uuid, ext from deleted_assets"
        |> List.filter_map (function
          | [| Sqlite.Text uuid; Sqlite.Text ext |] ->
              let present snapshot =
                match entity snapshot (Lookup_ref ("block/uuid", Uuid uuid)) with
                | Some block -> Ldb.string_value block "logseq.property.asset/type" = Some ext
                | None -> false
              in
              (* The SQLite snapshot contains confirmed data. A pending deletion
                 or undo must not leak a file or leave a dangling reference. *)
              let restored = present confirmed in
              if display != confirmed && present display <> restored then
                failwith "Asset changes must finish syncing before ZIP export";
              if restored then None else Some (Wire.String (uuid ^ "." ^ ext))
          | _ -> failwith "Invalid deleted asset record")
  in
  Wire.Keyword "excluded-assets", Wire.Array names
