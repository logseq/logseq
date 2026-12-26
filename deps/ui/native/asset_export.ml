(* Desktop export: copy the selected files into a folder. The graph is only
   read, and nothing already in the folder is replaced. *)
open Promise_ext

type outcome =
  | Cancelled
  | Inside_graph
  | Saved of { saved : int; missing : int }

(* Common filesystems allow 255 bytes per name. Leave room for " (n)". *)
let max_stem_bytes = 200

let limit_stem (file : Asset_export_plan.file) n =
  let name = Asset_export_plan.file_name file n in
  let excess = String.length file.stem - max_stem_bytes in
  if excess <= 0 then name
  else
    let rec boundary i =
      if i > 0 && Char.code file.stem.[i] land 0xC0 = 0x80 then boundary (i - 1) else i in
    let stem_length = String.length file.stem in
    String.sub file.stem 0 (boundary max_stem_bytes)
    ^ String.sub name stem_length (String.length name - stem_length)

let rec create folder file n =
  let path = Filename.concat folder (limit_stem file n) in
  match Unix.openfile path
      [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC] 0o644 with
  | descriptor -> path, Unix.out_channel_of_descr descriptor
  | exception Unix.Unix_error (Unix.EEXIST, _, _) -> create folder file (n + 1)

let copy input folder file =
  let path, output = create folder file 1 in
  try
    set_binary_mode_out output true;
    let chunk = Bytes.create (256 * 1024) in
    let rec go () =
      match In_channel.input input chunk 0 (Bytes.length chunk) with
      | 0 -> ()
      | length -> Out_channel.output output chunk 0 length; go () in
    go ();
    close_out output
  with error ->
    close_out_noerr output;
    Sys.remove path;
    raise error

let inside ~root folder =
  let root = Unix.realpath root and folder = Unix.realpath folder in
  folder = root || String.starts_with ~prefix:(Filename.concat root "") folder

let copy_all ~repo ~folder files =
  if inside ~root:(Asset_store.graph_dir repo) folder then Inside_graph
  else
    let saved = List.fold_left (fun saved (file : Asset_export_plan.file) ->
      let source = Asset_store.asset_path repo file.stored in
      if Sys.file_exists source then begin
        In_channel.with_open_bin source (fun input -> copy input folder file);
        saved + 1
      end else saved) 0 files in
    Saved { saved; missing = List.length files - saved }

(* The host drains dialog requests outside the app entry lock. *)
let pending = Queue.create ()

let choose_folder () =
  let promise, resolve, reject = Js.Promise.pending () in
  Queue.push (fun choose ->
    match choose () with
    | folder -> Host.enqueue (fun () -> resolve folder)
    | exception error -> Host.enqueue (fun () -> reject error)) pending;
  promise

let drain ~choose =
  while not (Queue.is_empty pending) do
    Queue.pop pending choose
  done

let save ~repo files =
  let* folder = choose_folder () in
  match folder with
  | None -> Js.Promise.resolve Cancelled
  | Some folder ->
      let promise, resolve, reject = Js.Promise.pending () in
      ignore (Thread.create (fun () ->
        match copy_all ~repo ~folder files with
        | outcome -> Host.enqueue (fun () -> resolve outcome)
        | exception error -> Host.enqueue (fun () -> reject error)) ());
      promise
