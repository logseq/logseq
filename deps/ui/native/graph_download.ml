(* Keep the database and attachments on disk. Only the save dialog and
   promise completion need the UI thread. *)
open Promise_ext

let write_zip output files =
  Zip.check_count files;
  let chunk = Bytes.create (256 * 1024) in
  let write_entry (name, path) =
    In_channel.with_open_bin path (fun input ->
      let size = in_channel_length input and offset = pos_out output in
      let entry = Zip.entry ~name ~size ~offset ~crc:0l in
      output_string output (Zip.local_header entry);
      let rec copy crc =
        match In_channel.input input chunk 0 (Bytes.length chunk) with
        | 0 -> crc
        | length ->
            Out_channel.output output chunk 0 length;
            copy (Zip.crc32_update crc (Bytes.unsafe_to_string chunk) ~offset:0 ~length)
      in
      let crc = copy 0l in
      let finish = pos_out output in
      if pos_in input <> size then failwith "Attachment size changed during export";
      (* Patch the CRC in the local header without a second pass over the file. *)
      let entry = { entry with crc } in
      seek_out output offset;
      output_string output (Zip.local_header entry);
      seek_out output finish;
      entry)
  in
  let entries = List.map write_entry files in
  output_string output (Zip.directory ~cd_offset:(pos_out output) entries)

let write_archive ~graph ~database ~destination ~include_file =
  let assets = Graph_assets.backup_files (Asset_store.asset_dir graph)
    |> List.filter (fun (name, _) -> include_file name) in
  let stage, output = Filename.open_temp_file ~mode:[Open_binary]
      ~temp_dir:(Filename.dirname destination) ".logseq-download-" ".tmp" in
  try
    write_zip output (("db.sqlite", database) :: assets);
    close_out output;
    Unix.rename stage destination
  with error ->
    close_out_noerr output;
    Sys.remove stage;
    raise error

let archive ~graph ~database ~destination ~include_file =
  let promise, resolve, reject = Js.Promise.pending () in
  ignore (Thread.create (fun () ->
    match write_archive ~graph ~database ~destination ~include_file with
    | () -> Host.enqueue resolve
    | exception error -> Host.enqueue (fun () -> reject error)) ());
  promise

(* The host drains dialog requests outside the app entry lock. *)
let pending = Queue.create ()

let choose_destination filename =
  let promise, resolve, reject = Js.Promise.pending () in
  Queue.push (fun choose ->
    match choose filename with
    | path -> Host.enqueue (fun () -> resolve path)
    | exception error -> Host.enqueue (fun () -> reject error)) pending;
  promise

let drain ~choose =
  while not (Queue.is_empty pending) do
    Queue.pop pending choose
  done

let save ~graph ~filename format =
  let* destination = choose_destination filename in
  match destination with
  | None -> Js.Promise.resolve ()
  | Some destination ->
      let source = Filename.concat (Asset_store.graph_dir graph) "db.sqlite" in
      if Sys.file_exists destination && Unix.realpath source = Unix.realpath destination then
        invalid_arg "Cannot replace the open graph database";
      let temp_dir = match format with
        | `Sqlite -> Filename.dirname destination
        | `Zip -> Filename.get_temp_dir_name () in
      let database = Filename.temp_file ~temp_dir ".logseq-download-" ".tmp" in
      (let* () = Js.Promise.resolve () in
       let* snapshot =
         match format with
         | `Sqlite ->
             let* () = Native_backup.snapshot graph database in
             Js.Promise.resolve Wire.Nil
         | `Zip ->
             Runtime.invoke3 "thread-api/backup-db-sqlite" (Wire.String graph)
               (Wire.String database) Graphs_ops.zip_options
       in
       if (Unix.stat database).st_size = 0 then failwith "Worker returned an empty database snapshot";
       match format with
       | `Sqlite -> Unix.rename database destination; Js.Promise.resolve ()
       | `Zip ->
           if Wire.map_get_string snapshot "path" <> Some database then failwith "Database backup failed";
           let include_file = Graphs_ops.zip_asset_filter snapshot in
           let* () = archive ~graph ~database ~destination ~include_file in
           Sys.remove database;
           Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
        if Sys.file_exists database then Sys.remove database;
        Js.Promise.reject error)
