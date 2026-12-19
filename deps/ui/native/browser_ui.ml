(* Native twin of graphs/browser_ui.ml — file pickers + downloads go
   through host requests. The DOM element stubs the web module carried
   had no native callers and were removed. *)

open Promise_ext

let later ~(ms : int) (f : unit -> unit) : unit =
  ignore (Host.set_timeout f ms)

let open_url (u : string) : unit = Host.open_url u

let prefers_dark () : bool = Host.prefers_dark ()

let json_props (pairs : (string * Js.Json.t) list) : Js.Json.t =
  Js.Json.object_list pairs

let make_blob (_ : Js.Json.t array) (_ : Js.Json.t) : Webapi.Blob.t = 0
let u8_of_buffer (_ : Js.Typed_array.ArrayBuffer.t) : string = ""
let file_text (_ : Js.Json.t) : string Js.Promise.t =
  Js.Promise.resolve ""

(* ---- downloads / picks ---- *)

let b64_encode (data : string) : string =
  let tbl = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" in
  let b = Buffer.create (String.length data * 4 / 3 + 4) in
  let n = String.length data in
  let i = ref 0 in
  while !i < n do
    let a = Char.code data.[!i] in
    let b2 = if !i + 1 < n then Char.code data.[!i + 1] else 0 in
    let c = if !i + 2 < n then Char.code data.[!i + 2] else 0 in
    Buffer.add_char b tbl.[a lsr 2];
    Buffer.add_char b tbl.[((a land 3) lsl 4) lor (b2 lsr 4)];
    Buffer.add_char b
      (if !i + 1 < n then tbl.[((b2 land 15) lsl 2) lor (c lsr 6)] else '=');
    Buffer.add_char b
      (if !i + 2 < n then tbl.[c land 63] else '=');
    i := !i + 3
  done;
  Buffer.contents b

let binary_to_u8 (s : string) : Js.Typed_array.Uint8Array.t =
  Bytes.of_string s

let download_text ~(filename : string) ~(mime : string)
    (text : string) : unit =
  Host.dom_op "download-text"
    (Js.Json.stringify
       (Js.Json.JObject
          [ ("name", Js.Json.JString filename)
          ; ("mime", Js.Json.JString mime)
          ; ("text", Js.Json.JString text) ]))

let download_binary ~(filename : string) ~(mime : string)
    (data : string) : unit =
  (* the dom-op payload is a JSON body — binary goes base64 so it
     survives the envelope; the host decodes it in saveFile *)
  Host.dom_op "download-binary"
    (Js.Json.stringify
       (Js.Json.JObject
          [ ("name", Js.Json.JString filename)
          ; ("mime", Js.Json.JString mime)
          ; ("data-b64", Js.Json.JString (b64_encode data)) ]))

(* Directory picks carry root-relative names and captured bytes; ordinary
   file picks and drag-drop payloads carry a host path. *)
let pick_pending : (int, bool * (Js.Json.t array -> unit)) Hashtbl.t =
  Hashtbl.create 4

let pick_req = ref 0
let pick_listener = ref false
let directory_error_key = "import-directory-picker-error"

let install_pick_listener () =
  if not !pick_listener then begin
    pick_listener := true;
    Platform.add_event_listener "files-picked" (fun j ->
        match Dom_ext.num_prop "request" j with
        | Some n -> (
            let id = int_of_float n in
            match Hashtbl.find_opt pick_pending id with
            | Some (directory, cb) ->
                Hashtbl.remove pick_pending id;
                (match Dom_ext.str_prop "error" j with
                 | Some error ->
                     Ui_services.log_error_message ("file picker: " ^ error);
                     Ui_services.dom_dispatch_json "ls:toast"
                       (Json.Object
                          ([ "msg", Json.String (I18n.t "import/import-error")
                           ; "cls", Json.String "error" ]
                           @ if directory then ["key", Json.String directory_error_key] else []))
                 | None when Dom_ext.bool_prop "cancelled" j = Some true -> ()
                 | None ->
                     let files =
                       match Dom_ext.prop "files" j with
                       | Js.Json.JArray a -> a
                       | _ -> [||]
                     in
                     if directory && Array.length files > 0 then
                       Ui_services.dom_dispatch_json "ls:toast-close"
                         (Json.Object ["key", Json.String directory_error_key]);
                     cb files)
            | None -> ())
        | None -> ())
  end

let open_file_picker ?accept ?(multiple : bool = false)
    ?(directory : bool = false) (on_files : Js.Json.t array -> unit)
    : unit =
  install_pick_listener ();
  incr pick_req;
  Hashtbl.replace pick_pending !pick_req (directory, on_files);
  Host.dom_op "open-file-picker"
    (Js.Json.stringify
       (Js.Json.JObject
          ([ ("request", Js.Json.JNumber (float_of_int !pick_req))
           ; ("multiple", Js.Json.JBoolean multiple)
           ; ("directory", Js.Json.JBoolean directory) ]
          @
          match accept with
          | Some a -> [ ("accept", Js.Json.JString a) ]
          | None -> [])))

let confirm (_ : string) : bool = false

(* Directory selections carry eager bytes and root-relative metadata;
   ordinary file selections retain the selected host path. *)
let file_name (f : Js.Json.t) : string =
  match Dom_ext.str_prop "name" f with
  | Some s -> s
  | None -> ""

let file_size (f : Js.Json.t) : float =
  Option.value (Dom_ext.num_prop "size" f) ~default:0.

(* A standalone WAL-mode backup on read-only media cannot create its sidecars.
   SQLite's immutable mode ignores locks and journals, so only use it after
   SQLITE_READONLY_DIRECTORY and reject any sidecar or concurrent change. *)
let copy_standalone_backup path copy =
  let path = Unix.realpath path in
  let check_source () =
    List.iter (fun suffix ->
      match Unix.lstat (path ^ suffix) with
      | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
      | _ -> raise (Sqlite3.SqliteError "READONLY"))
      ["-wal"; "-shm"; "-journal"];
    let stat = Unix.stat path in
    stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime, stat.st_ctime
  in
  let before = check_source () in
  let open Sqlite3 in
  let& src = db_open ~mode:`READONLY ~uri:true
      (Platform_native.resource_url path ^ "?immutable=1") in
  copy src;
  if check_source () <> before then raise (SqliteError "BUSY")

(* Recovery must include committed WAL pages or fail if the writer excludes readers. *)
let sqlite_snapshot path =
  let open Sqlite3 in
  let copy target src =
    let& dst = db_open ~mode:`NO_CREATE target in
    let backup = Backup.init ~src ~src_name:"main" ~dst ~dst_name:"main" in
    let result =
      Fun.protect ~finally:(fun () -> Rc.check (Backup.finish backup))
        (fun () -> Backup.step backup (-1))
    in
    if result <> Rc.DONE then raise (SqliteError (Rc.to_string result))
  in
  let target = Filename.temp_file "logseq-recovery-" ".sqlite" in
  Fun.protect ~finally:(fun () -> Sys.remove target) (fun () ->
    let& src = db_open ~mode:`READONLY path in
    (match exec src "PRAGMA schema_version" with
     | Rc.READONLY when extended_errcode_int src = 1544 ->
         copy_standalone_backup path (copy target)
     | rc -> Rc.check rc; copy target src);
    In_channel.with_open_bin target In_channel.input_all)

let file_buffer (f : Js.Json.t) : Js.Typed_array.Uint8Array.t Js.Promise.t =
  try
    let data =
      match Dom_ext.str_prop "data-raw" f, Dom_ext.str_prop "data-b64" f with
      | Some data, _ -> data
      | None, Some data -> Transit.base64_decode data
      | None, None ->
          (match Dom_ext.str_prop "path" f with
           | Some path when Dom_ext.bool_prop "sqlite-snapshot" f = Some true ->
               sqlite_snapshot path
           | Some path ->
               let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_NONBLOCK] 0 in
               let ic = Unix.in_channel_of_descr fd in
               Fun.protect ~finally:(fun () -> close_in_noerr ic)
                 (fun () ->
                   if (Unix.fstat fd).st_kind <> Unix.S_REG then
                     failwith "File snapshot path is not a regular file";
                   In_channel.input_all ic)
           | None -> failwith "File snapshot has neither bytes nor a host path")
    in
    Js.Promise.resolve (Bytes.of_string data)
  with error ->
    Ui_services.log_error_message
      ("read file " ^ file_name f ^ ": " ^ Printexc.to_string error);
    Js.Promise.reject error
