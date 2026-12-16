(* cljs frontend.common.idb / idbkv: browser workers keep KV in
   IndexedDB — db "localforage" version 2, store "keyvaluepairs",
   values are structured-clone JS values (strings / Uint8Array).
   Node keeps a transit-encoded {key value} map in
   <LOGSEQ_WORKER_KV_DIR>/kv-store.json (platform/node.cljs kv-store). *)

(* ---------- IndexedDB (browser) ---------- *)

module Idb_db = struct
  type idb
  type db
  type tx
  type store
  type request
  type idb_error
  type event

  external indexed_db : idb Js.Undefined.t = "indexedDB"
    [@@mel.scope "globalThis"]

  external open_ : idb -> string -> int -> request = "open" [@@mel.send]

  external event_target_request : event -> request = "target" [@@mel.get]

  external event_target_tx : event -> tx = "target" [@@mel.get]

  external set_onsuccess : request -> (event -> unit) -> unit = "onsuccess"
    [@@mel.set]

  external set_onerror : request -> (event -> unit) -> unit = "onerror"
    [@@mel.set]

  external set_onupgradeneeded : request -> (event -> unit) -> unit
    = "onupgradeneeded" [@@mel.set]

  external req_error : request -> idb_error Js.Nullable.t = "error" [@@mel.get]
  external error_message : idb_error -> string = "message" [@@mel.get]
  external result_db : request -> db = "result" [@@mel.get]

  external result_string : request -> string Js.Undefined.t = "result"
    [@@mel.get]

  (* result re-read as an opaque value for runtime type sniffing: IDB stores
     structured-clone JS values, so a key written via set_binary comes back
     as a Uint8Array and must not flow through the string-typed getters. *)
  type any_value

  external result_any : request -> any_value Js.Undefined.t = "result"
    [@@mel.get]

  external is_view : any_value -> bool = "isView" [@@mel.scope "ArrayBuffer"]

  external u8_of_any : any_value -> Js.Typed_array.Uint8Array.t
    = "Uint8Array" [@@mel.new]

  external result_keys : request -> string array = "result" [@@mel.get]
  external create_object_store : db -> string -> unit = "createObjectStore"
    [@@mel.send]

  external transaction : db -> string -> string -> tx = "transaction"
    [@@mel.send]

  external set_tx_oncomplete : tx -> (event -> unit) -> unit = "oncomplete"
    [@@mel.set]

  external set_tx_onerror : tx -> (event -> unit) -> unit = "onerror"
    [@@mel.set]

  external set_tx_onabort : tx -> (event -> unit) -> unit = "onabort"
    [@@mel.set]
  external tx_error : tx -> idb_error Js.Nullable.t = "error" [@@mel.get]
  external object_store : tx -> string -> store = "objectStore" [@@mel.send]
  external store_get : store -> string -> request = "get" [@@mel.send]
  external store_put : store -> 'a -> string -> unit = "put" [@@mel.send]
  external store_delete : store -> string -> unit = "delete" [@@mel.send]
  external store_get_all_keys : store -> request = "getAllKeys" [@@mel.send]
end

let error_message = function
  | Some err -> Idb_db.error_message err
  | None -> "IndexedDB error"

(* cljs make-store caches the open promise in the store state; a failed
   open stays memoized the same way. *)
let db_task_ref : (Idb_db.db, exn) result Db_worker_effect.t option ref =
  ref None

let db_task () =
  let task =
    match !db_task_ref with
    | Some t -> t
    | None ->
        let task, resolver = Db_worker_effect.wait () in
        (match Js.Undefined.toOption Idb_db.indexed_db with
         | None ->
             Db_worker_effect.wakeup resolver
               (Error (Failure "indexedDB is not available"))
         | Some idb ->
             let req = Idb_db.open_ idb "localforage" 2 in
             Idb_db.set_onupgradeneeded req (fun event ->
                 Idb_db.create_object_store
                   (Idb_db.result_db (Idb_db.event_target_request event))
                   "keyvaluepairs");
             Idb_db.set_onsuccess req (fun event ->
                 Db_worker_effect.wakeup resolver
                   (Ok (Idb_db.result_db (Idb_db.event_target_request event))));
             Idb_db.set_onerror req (fun event ->
                 Db_worker_effect.wakeup resolver
                   (Error
                      (Failure
                         (error_message
                            (Js.Nullable.toOption
                               (Idb_db.req_error
                                  (Idb_db.event_target_request event))))))));
        db_task_ref := Some task;
        task
  in
  Db_worker_effect.bind task (function
    | Ok db -> Db_worker_effect.pure db
    | Error exn -> Db_worker_effect.error exn)

(* cljs with-idb-store: run f on the "keyvaluepairs" objectStore inside
   a "readwrite" tx; resolve on tx-complete, reject on error/abort or
   on a synchronous throw inside the callback. *)
let with_store f =
  Db_worker_effect.bind (db_task ()) (fun db ->
      let task, resolver = Db_worker_effect.wait () in
      let finish result =
        if Db_worker_effect.is_pending task then Db_worker_effect.wakeup resolver result
      in
      let tx = Idb_db.transaction db "keyvaluepairs" "readwrite" in
      Idb_db.set_tx_oncomplete tx (fun _ -> finish (Ok ()));
      let error_result event =
        Error
          (Failure
             (error_message
                (Js.Nullable.toOption
                   (Idb_db.tx_error (Idb_db.event_target_tx event)))))
      in
      Idb_db.set_tx_onerror tx (fun event -> finish (error_result event));
      Idb_db.set_tx_onabort tx (fun event -> finish (error_result event));
      (try f (Idb_db.object_store tx "keyvaluepairs")
       with exn -> finish (Error exn));
      Db_worker_effect.bind task (function
        | Ok () -> Db_worker_effect.pure ()
        | Error exn -> Db_worker_effect.error exn))

(* ---------- node kv-store.json ---------- *)

let kv_dir () =
  match Runtime_env.env "LOGSEQ_WORKER_KV_DIR" with
  | Some d when d <> "" -> d
  | _ -> "./.worker-kv"

let kv_path () = Filename.concat (kv_dir ()) "kv-store.json"
let kv_lock_path () = Filename.concat (kv_dir ()) ".kv-store-write.sqlite"

(* cljs parse-kv-state: transit-read and require a map. Writes reject bad
   existing contents instead of replacing them with an empty map. *)
let load_state () =
  Db_worker_effect.bind (File_sys.exists (kv_path ())) (function
    | false -> Db_worker_effect.pure []
    | true ->
        Db_worker_effect.catch
          (Db_worker_effect.map
             (fun contents ->
               match Transit_codec.of_string contents with
               | Wire.Map kvs -> kvs
               | _ -> failwith "Invalid KV store contents")
             (File_sys.read_text (kv_path ())))
          (fun exn ->
            Worker_log.warn "db-worker-node-kv-parse-failed"
              [ "error", Printexc.to_string exn ];
            Db_worker_effect.error exn))

module Kv_file = struct
  (* node:fs openSync's optional mode argument is absent from melange.node;
     credentials replacement files must be owner-only from creation. *)
  external openSync_mode : string -> string -> int -> int = "openSync"
    [@@mel.module "fs"]
  external writeFileSync_fd : int -> string -> unit = "writeFileSync"
    [@@mel.module "fs"]
  external closeSync : int -> unit = "closeSync" [@@mel.module "fs"]
  external renameSync : string -> string -> unit = "renameSync" [@@mel.module "fs"]
  external rmSync : string -> < force : bool > Js.t -> unit = "rmSync"
    [@@mel.module "fs"]
end

let write_private_atomic path contents =
  let dir = Filename.dirname path in
  Db_worker_effect.bind (File_sys.mkdir_p dir) (fun () ->
      let tmp =
        Filename.concat dir
          ("." ^ Filename.basename path ^ ".tmp-" ^ Uuid_gen.uuid ())
      in
      let result =
        try
          let fd = Kv_file.openSync_mode tmp "wx" 0o600 in
          (try
             Kv_file.writeFileSync_fd fd contents;
             Kv_file.closeSync fd
           with exn ->
             (try Kv_file.closeSync fd with _ -> ());
             raise exn);
          Kv_file.renameSync tmp path;
          Ok ()
        with exn ->
          (try Kv_file.rmSync tmp [%mel.obj { force = true }]
           with cleanup_error ->
             Worker_log.warn "db-worker-node-kv-cleanup-failed"
               [ "error", Printexc.to_string cleanup_error ]);
          Error exn
      in
      match result with
      | Ok () -> Db_worker_effect.pure ()
      | Error exn -> Db_worker_effect.error exn)

let store_state kvs =
  write_private_atomic (kv_path ()) (Transit_codec.to_string (Wire.Map kvs))

let contains_substring haystack needle =
  let hlen = String.length haystack and nlen = String.length needle in
  let rec go i =
    i + nlen <= hlen
    && (String.sub haystack i nlen = needle || go (i + 1))
  in
  nlen = 0 || go 0

let sqlite_busy_error exn =
  let message = String.lowercase_ascii (Printexc.to_string exn) in
  contains_substring message "sqlite_busy"
  || contains_substring message "database is locked"

let lock_retry_ms = 25.
let lock_timeout_ms = 10000.

let close_kv_lock db =
  try
    (* The lock is the transaction itself; no row is ever written. Roll it
       back explicitly before close so every backend releases the write lock. *)
    (try Sqlite.exec db ~sql:"rollback" ~bind:[||] with _ -> ());
    Sqlite.close db;
    Db_worker_effect.pure ()
  with exn -> Db_worker_effect.error exn

(* cljs platform/node.cljs <with-kv-write-lock: hold BEGIN IMMEDIATE on a
   small SQLite database across the JSON read and atomic rename. SQLite
   releases the write lock when the connection closes or the process exits. *)
let with_kv_write_lock f =
  let lock_path = kv_lock_path () in
  Db_worker_effect.bind (File_sys.mkdir_p (Filename.dirname lock_path)) (fun () ->
      let opened =
        try Db_worker_effect.pure (Sqlite.open_db ~path:lock_path)
        with exn -> Db_worker_effect.error exn
      in
      Db_worker_effect.bind opened (fun db ->
          let started = Time.monotonic_now () in
          let rec begin_locked () =
            try
              Sqlite.exec db ~sql:"begin immediate" ~bind:[||];
              Db_worker_effect.pure ()
            with exn ->
              if sqlite_busy_error exn then
                if Time.diff_monotonic_ms started (Time.monotonic_now ()) >= lock_timeout_ms then
                  Db_worker_effect.error (Failure "Timed out waiting for KV write lock")
                else
                  Db_worker_effect.bind (Db_worker_effect.sleep lock_retry_ms) begin_locked
              else Db_worker_effect.error exn
          in
          Db_worker_effect.finally
            (Db_worker_effect.bind (begin_locked ()) (fun () -> f ()))
            (fun () -> close_kv_lock db)))

(* Writes in this process run one after another so none reads kv-store.json
   before the previous write replaced it. The start gate installs the queue
   tail before the write body can run. *)
let last_write = ref (Db_worker_effect.pure ())

let enqueue_write f =
  let start, start_resolver = Db_worker_effect.wait () in
  let previous = !last_write in
  let queued =
    Db_worker_effect.bind start (fun () ->
        Db_worker_effect.bind
          (Db_worker_effect.catch previous (fun _ -> Db_worker_effect.pure ()))
          (fun () -> f ()))
  in
  last_write := queued;
  Db_worker_effect.wakeup start_resolver ();
  queued

let write_state key value_opt =
  enqueue_write (fun () ->
      with_kv_write_lock (fun () ->
          Db_worker_effect.bind (load_state ()) (fun kvs ->
              let key_wire = Wire.String key in
              let kvs =
                match value_opt with
                | Some value -> List.remove_assoc key_wire kvs @ [ key_wire, value ]
                | None -> List.remove_assoc key_wire kvs
              in
              store_state kvs)))

(* transit "uint8array" tag — node.cljs kv-transit-writer encodes
   Uint8Array as a tagged vector of byte ints. *)
let wire_of_bytes s =
  Wire.Tagged
    ( "uint8array",
      Wire.Array
        (List.init (String.length s)
           (fun i -> Wire.Int (Char.code (String.unsafe_get s i)))) )

let bytes_of_wire = function
  | Wire.Tagged ("uint8array", Wire.Array items) ->
      Some
        (String.init (List.length items) (fun i ->
             match List.nth items i with
             | Wire.Int n -> Char.chr (n land 0xFF)
             | _ -> '\000'))
  | _ -> None

(* b64: wrapper for binary values read through the string-typed [get].
   IDB stores Uint8Array via structured clone; the kv layer (sync_crypt
   kv_get_impl) already understands "b64:"-prefixed strings, so binary
   results are wrapped on read rather than cast to string. *)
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

let b64_val c =
  match String.index_opt b64_alphabet c with
  | Some i -> i
  | None -> -1

let b64_decode s =
  let n = String.length s in
  let buf = Buffer.create ((n / 4) * 3) in
  let i = ref 0 in
  while !i + 4 <= n do
    let a = b64_val s.[!i] and b = b64_val s.[!i + 1] in
    let c = if s.[!i + 2] = '=' then -1 else b64_val s.[!i + 2] in
    let d = if s.[!i + 3] = '=' then -1 else b64_val s.[!i + 3] in
    if a >= 0 && b >= 0 then begin
      let v = (a lsl 18) lor (b lsl 12) in
      Buffer.add_char buf (Char.chr ((v lsr 16) land 0xFF));
      if c >= 0 then begin
        let v = v lor (c lsl 6) in
        Buffer.add_char buf (Char.chr ((v lsr 8) land 0xFF));
        if d >= 0 then begin
          let v = v lor d in
          Buffer.add_char buf (Char.chr (v land 0xFF))
        end
      end
    end;
    i := !i + 4
  done;
  Buffer.contents buf

let b64_prefix = "b64:"

let has_b64_prefix s =
  String.length s >= 4 && String.sub s 0 4 = b64_prefix

(* Classify the JS value returned by IDB before handing it to a typed
   getter: strings stay strings, TypedArray/DataView results become
   binary, anything else counts as missing. *)
type stored_value =
  | Stored_none
  | Stored_string of string
  | Stored_binary of string

let classify_result (r : Idb_db.request) : stored_value =
  match Js.Undefined.toOption (Idb_db.result_any r) with
  | None -> Stored_none
  | Some v ->
      if Js.typeof v = "string" then
        (match Js.Undefined.toOption (Idb_db.result_string r) with
         | Some s -> Stored_string s
         | None -> Stored_none)
      else if Idb_db.is_view v then
        Stored_binary (U8a.to_string (Idb_db.u8_of_any v))
      else Stored_none

(* ---------- spec ops ---------- *)

let is_browser () =
  match Runtime_env.kind () with
  | Runtime_env.Browser_worker -> true
  | _ -> false

let init () =
  if is_browser () then Db_worker_effect.map (fun _ -> ()) (db_task ())
  else Db_worker_effect.pure ()

let get key =
  if is_browser () then begin
    let req = ref None in
    Db_worker_effect.map
      (fun () ->
        match !req with
        | Some r ->
            (match classify_result r with
             | Stored_string s -> Some s
             | Stored_binary b -> Some (b64_prefix ^ b64_encode b)
             | Stored_none -> None)
        | None -> None)
      (with_store (fun os -> req := Some (Idb_db.store_get os key)))
  end
  else
    Db_worker_effect.catch
      (Db_worker_effect.map (fun kvs ->
           match List.assoc_opt (Wire.String key) kvs with
           | Some (Wire.String s) -> Some s
           | Some other ->
               (match bytes_of_wire other with
                | Some b -> Some (b64_prefix ^ b64_encode b)
                | None -> None)
           | None -> None)
         (load_state ()))
      (fun _ -> Db_worker_effect.pure None)

let set key value =
  if is_browser () then
    with_store (fun os -> Idb_db.store_put os value key)
  else
    write_state key (Some (Wire.String value))

let delete key =
  if is_browser () then with_store (fun os -> Idb_db.store_delete os key)
  else
    write_state key None

let keys () =
  if is_browser () then begin
    let req = ref None in
    Db_worker_effect.map
      (fun () ->
        match !req with
        | Some r -> Array.to_list (Idb_db.result_keys r)
        | None -> [])
      (with_store (fun os -> req := Some (Idb_db.store_get_all_keys os)))
  end
  else
    Db_worker_effect.map
      (fun kvs ->
        List.filter_map
          (fun (k, _) -> match k with Wire.String s -> Some s | _ -> None)
          kvs)
      (load_state ())

let get_binary key =
  if is_browser () then begin
    let req = ref None in
    Db_worker_effect.map
      (fun () ->
        match !req with
        | Some r ->
            (match classify_result r with
             | Stored_binary b -> Some b
             | Stored_string s ->
                 Some
                   (if has_b64_prefix s then
                      b64_decode (String.sub s 4 (String.length s - 4))
                    else s)
             | Stored_none -> None)
        | None -> None)
      (with_store (fun os -> req := Some (Idb_db.store_get os key)))
  end
  else
    Db_worker_effect.map
      (fun kvs ->
        match List.assoc_opt (Wire.String key) kvs with
        | Some v -> bytes_of_wire v
        | None -> None)
      (load_state ())

let set_binary key value =
  if is_browser () then
    with_store (fun os -> Idb_db.store_put os (U8a.of_string value) key)
  else
    write_state key (Some (wire_of_bytes value))
