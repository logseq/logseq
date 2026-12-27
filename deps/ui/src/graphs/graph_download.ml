open Promise_ext

let save ~graph ~filename format =
  match format with
  | `Sqlite ->
      let* data = Graphs_ops.snapshot graph in
      Ui_services.files_download_binary ~filename ~mime:"application/octet-stream" data;
      Js.Promise.resolve ()
  | `Zip ->
      let* result = Runtime.invoke2 "thread-api/export-db-binary"
          (Wire.String graph) Graphs_ops.zip_options in
      let data = match Wire.get result "database" with
        | Some (Wire.Binary data) -> data
        | _ -> failwith "Missing ZIP database snapshot" in
      let include_file = Graphs_ops.zip_asset_filter result in
      let* assets = Asset_store.backup_entries ~repo:graph ~include_file in
      let archive = Zip.build (("db.sqlite", data) :: assets) in
      Ui_services.files_download_binary ~filename ~mime:"application/zip" archive;
      Js.Promise.resolve ()
