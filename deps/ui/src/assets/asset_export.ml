(* Browser export: a page cannot rely on writing into a chosen folder, so the
   selected files are downloaded as one ZIP. *)
open Promise_ext

type outcome =
  | Cancelled
  | Inside_graph
  | Saved of { saved : int; missing : int }

let archive_parts files =
  let module U8 = Js.Typed_array.Uint8Array in
  Zip.check_count files;
  let offset = ref 0 and parts = ref [] in
  let entries = List.map (fun (name, data) ->
    let size = U8.length data in
    let crc = Zip.crc32_bytes 0l ~offset:0 ~length:size (fun i -> U8.unsafe_get data i) in
    let entry = Zip.entry ~name ~size ~offset:!offset ~crc in
    let header = Zip.local_header entry in
    parts := data :: Web_dom.binary_to_u8 header :: !parts;
    offset := !offset + String.length header + size;
    entry) files in
  let directory = Web_dom.binary_to_u8 (Zip.directory ~cd_offset:!offset entries) in
  Array.of_list (List.rev (directory :: !parts))

let save ~repo files =
  let used = Hashtbl.create 16 in
  let rec claim file n =
    let name = Asset_export_plan.file_name file n in
    let key = String.lowercase_ascii name in
    if Hashtbl.mem used key then claim file (n + 1)
    else (Hashtbl.add used key (); name) in
  let rec collect entries missing = function
    | [] -> Js.Promise.resolve (List.rev entries, missing)
    | (file : Asset_export_plan.file) :: rest ->
        let* data = Asset_store.read_asset_if_present ~repo ~name:file.stored in
        (match data with
         | Some data -> collect ((claim file 1, data) :: entries) missing rest
         | None -> collect entries (missing + 1) rest) in
  let* entries, missing = collect [] 0 files in
  if entries <> [] then
    (* Not [files_download_binary]: its save dialog can be cancelled without
       notice, and the caller reports the files as exported. *)
    Web_dom.download_blob_parts ~filename:"files.zip" ~mime:"application/zip"
      (archive_parts entries);
  Js.Promise.resolve (Saved { saved = List.length entries; missing })
