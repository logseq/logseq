open Promise_ext

let save ~graph ~filename format =
  let* data = Graphs_ops.snapshot graph in
  match format with
  | `Sqlite ->
      Ui_services.files_download_binary ~filename ~mime:"application/octet-stream" data;
      Js.Promise.resolve ()
  | `Zip ->
      let* assets = Asset_store.backup_entries ~repo:graph in
      let archive = Zip.build (("db.sqlite", data) :: assets) in
      Ui_services.files_download_binary ~filename ~mime:"application/zip" archive;
      Js.Promise.resolve ()
