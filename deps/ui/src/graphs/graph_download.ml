open Promise_ext

let verify_assets result assets =
  let present = Hashtbl.create 64 in
  List.iter (fun (path, _) -> Hashtbl.replace present path ()) assets;
  match Wire.get result "required-assets" with
  | Some (Wire.Array files) ->
      List.iter (function
        | Wire.String name when Hashtbl.mem present ("assets/" ^ name) -> ()
        | _ -> failwith "Missing ZIP attachment") files
  | _ -> failwith "Missing ZIP attachment manifest"

let save ~graph ~filename format =
  match format with
  | `Sqlite ->
      let* data = Graphs_ops.snapshot graph in
      Ui_services.files_download_binary ~filename ~mime:"application/octet-stream" data;
      Js.Promise.resolve ()
  | `Zip ->
      let* result = Runtime.invoke1 "thread-api/export-zip-snapshot" (Wire.String graph) in
      let data = match Wire.get result "database" with
        | Some (Wire.Binary data) -> data
        | _ -> failwith "Missing ZIP database snapshot" in
      let include_file = Graphs_ops.zip_asset_filter result in
      let* assets = Asset_store.backup_entries ~repo:graph ~include_file in
      verify_assets result assets;
      let archive = Zip.build (("db.sqlite", data) :: assets) in
      Ui_services.files_download_binary ~filename ~mime:"application/zip" archive;
      Js.Promise.resolve ()
