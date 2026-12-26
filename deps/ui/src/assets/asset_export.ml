(* Browser export: a page cannot rely on writing into a chosen folder, so the
   selected files are downloaded as one ZIP. *)
open Promise_ext

type outcome =
  | Cancelled
  | Inside_graph
  | Saved of { saved : int; missing : int }

let read ~repo (file : Asset_export_plan.file) =
  (let* data = Asset_store.read_asset ~repo ~name:file.stored in
   Js.Promise.resolve (Some (String.init (Js.Typed_array.Uint8Array.length data)
     (fun i -> Char.chr (Js.Typed_array.Uint8Array.unsafe_get data i)))))
  |> Js.Promise.catch (fun error ->
    Ui_services.log_error ("Asset export could not read a file", error);
    Js.Promise.resolve None)

let save ~repo files =
  let used = Hashtbl.create 16 in
  let rec claim file n =
    let name = Asset_export_plan.file_name file n in
    let key = String.lowercase_ascii name in
    if Hashtbl.mem used key then claim file (n + 1)
    else (Hashtbl.add used key (); name) in
  let rec collect entries missing = function
    | [] -> Js.Promise.resolve (List.rev entries, missing)
    | file :: rest ->
        let* data = read ~repo file in
        (match data with
         | Some data -> collect ((claim file 1, data) :: entries) missing rest
         | None -> collect entries (missing + 1) rest) in
  let* entries, missing = collect [] 0 files in
  if entries <> [] then
    (* Not [files_download_binary]: its save dialog can be cancelled without
       notice, and the caller reports the files as exported. *)
    Web_dom.download_blob ~filename:"files.zip" ~mime:"application/zip"
      (Web_dom.binary_to_u8 (Zip.build entries));
  Js.Promise.resolve (Saved { saved = List.length entries; missing })
