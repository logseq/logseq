(* cljs platform/node.cljs kv-store: a single transit-json map at
   <LOGSEQ_WORKER_KV_DIR>/kv-store.json — the same file the node daemon
   writes. Byte-compatible: string values stay strings; binaries use
   cljs's custom {"~#uint8array":[byte ints]} tag. *)

let kv_dir () =
  match Runtime_env.env "LOGSEQ_WORKER_KV_DIR" with
  | Some d when d <> "" -> d
  | _ -> "./.worker-kv"

let kv_path () = Filename.concat (kv_dir ()) "kv-store.json"
let kv_lock_path () = Filename.concat (kv_dir ()) ".kv-store-write.sqlite"

let load_kv path =
  try
    match Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 with
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Db_worker_effect.pure []
    | fd ->
        let input = Unix.in_channel_of_descr fd in
        let text =
          Fun.protect ~finally:(fun () -> close_in_noerr input) (fun () ->
              In_channel.set_binary_mode input true;
              In_channel.input_all input)
        in
        (match Transit_codec.of_string text with
         | Wire.Map kvs ->
             Db_worker_effect.pure
               (List.filter_map
                  (fun (k, v) -> Option.map (fun key -> key, v) (Wire.as_string k))
                  kvs)
         | _ -> Db_worker_effect.error (Failure "Invalid native KV store"))
  with exn -> Db_worker_effect.error exn

(* Native filesystem operations are synchronous. SQLite serializes the
   read/replace across threads and processes, including the Node daemon. *)
let with_kv_write_lock f =
  let lock_path = kv_lock_path () in
  Db_worker_effect.bind (File_sys.mkdir_p (Filename.dirname lock_path)) (fun () ->
      try
        let db = Sqlite.open_db ~path:lock_path in
        Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () ->
            Sqlite.exec db ~sql:"pragma busy_timeout = 10000" ~bind:[||];
            Sqlite.exec db ~sql:"begin immediate" ~bind:[||];
            f ())
      with exn -> Db_worker_effect.error exn)

let write_private_atomic path text =
  let dir = Filename.dirname path in
  Db_worker_effect.bind (File_sys.mkdir_p dir) (fun () ->
      let tmp, output =
        Filename.open_temp_file ~temp_dir:dir ~mode:[ Open_binary ] ~perms:0o600
          ".kv-store-" ".tmp"
      in
      let replace =
        try
          Fun.protect ~finally:(fun () -> close_out_noerr output) (fun () ->
              output_string output text;
              close_out output);
          File_sys.rename tmp path
        with exn -> Db_worker_effect.error exn
      in
      Db_worker_effect.finally replace (fun () -> File_sys.remove tmp))

let write_kv key value_opt =
  let path = kv_path () in
  with_kv_write_lock (fun () ->
      Db_worker_effect.bind (load_kv path) (fun m ->
          let m =
            match value_opt with
            | Some v -> (key, v) :: List.remove_assoc key m
            | None -> List.remove_assoc key m
          in
          let wire = Wire.Map (List.map (fun (k, v) -> Wire.String k, v) m) in
          write_private_atomic path (Transit_codec.to_string wire)))

(* cljs kv-transit-writer "uint8array" handler — Uint8Array <-> vector
   of byte ints under a custom transit tag. *)
let uint8array_tag = "uint8array"

let bytes_of_tagged = function
  | Wire.Binary s -> Some s
  | Wire.Tagged (tag, Wire.Array xs) when tag = uint8array_tag ->
      Some
        (String.concat ""
           (List.filter_map
              (fun w ->
                match w with
                | Wire.Int n -> Some (String.make 1 (Char.chr n))
                | Wire.Int64 n -> Some (String.make 1 (Char.chr (Int64.to_int n)))
                | Wire.Float f -> Some (String.make 1 (Char.chr (int_of_float f)))
                | _ -> None)
              xs))
  | _ -> None

let b64_alphabet =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

let b64_encode s =
  let n = String.length s in
  let buf = Buffer.create (((n + 2) / 3) * 4) in
  let byte i = Char.code (String.unsafe_get s i) in
  let emit v pad =
    Buffer.add_char buf b64_alphabet.[(v lsr 18) land 63];
    Buffer.add_char buf b64_alphabet.[(v lsr 12) land 63];
    Buffer.add_char buf
      (if pad >= 2 then '=' else b64_alphabet.[(v lsr 6) land 63]);
    Buffer.add_char buf (if pad >= 1 then '=' else b64_alphabet.[v land 63])
  in
  let i = ref 0 in
  while !i + 3 <= n do
    emit ((byte !i lsl 16) lor (byte (!i + 1) lsl 8) lor byte (!i + 2)) 0;
    i := !i + 3
  done;
  (match n - !i with
   | 1 -> emit (byte !i lsl 16) 2
   | 2 -> emit ((byte !i lsl 16) lor (byte (!i + 1) lsl 8)) 1
   | _ -> ());
  Buffer.contents buf

(* Binary values come back through the string-typed [get] wrapped as
   "b64:" strings — the kv layer (sync_crypt kv_get_impl) decodes them
   back to Wire.Binary. *)
let get key =
  Db_worker_effect.catch
    (Db_worker_effect.map
       (fun m ->
         match List.assoc_opt key m with
         | Some v ->
             (match Wire.as_string v with
              | Some s -> Some s
              | None ->
                  (match bytes_of_tagged v with
                   | Some b -> Some ("b64:" ^ b64_encode b)
                   | None -> None))
         | None -> None)
       (load_kv (kv_path ())))
    (fun _ -> Db_worker_effect.pure None)

let set key value = write_kv key (Some (Wire.String value))
let delete key = write_kv key None
let keys () = Db_worker_effect.map (fun m -> List.map fst m) (load_kv (kv_path ()))

(* cljs idb/init! — no-op on file stores. *)
let init () = Db_worker_effect.pure ()

let get_binary key =
  Db_worker_effect.map
    (fun m ->
      match List.assoc_opt key m with
      | Some v ->
          (match bytes_of_tagged v with
           | Some b -> Some b
           | None -> Wire.as_string v)
      | None -> None)
    (load_kv (kv_path ()))

let set_binary key value =
  write_kv key
    (Some
       (Wire.Tagged
          ( uint8array_tag
          , Wire.Array
              (List.init (String.length value)
                 (fun i -> Wire.Int (Char.code value.[i]))) )))
