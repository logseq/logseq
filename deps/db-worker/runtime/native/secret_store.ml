(* Native worker secret storage: Linux Secret Service when available, with
   the typed kv-store fallback used by the Node worker. CLI_E2E_TEST keeps
   the master behavior of bypassing the OS keychain for CLI-owned tests. *)

external credential_call : int -> string -> string -> string -> bool -> int * string option
  = "logseq_native_worker_credential"

let service = "Logseq E2EE"

let truthy_env name =
  match Runtime_env.env name with
  | Some v ->
      List.mem
        (String.lowercase_ascii (String.trim v))
        [ "1"; "true"; "yes"; "on" ]
  | None -> false

let use_keychain () =
  not
    (String.equal (Runtime_env.owner_source ()) "cli"
     && truthy_env "CLI_E2E_TEST")

let keychain_call key code input =
  if use_keychain () then
    (* Desktop-owned workers may unlock interactively. CLI workers are often
       headless, so they use silent reads and fall back when access requires
       user interaction. *)
    Some (credential_call code service key input (Runtime_env.electron_owner ()))
  else None

let warn operation key =
  Worker_log.warn "db-worker/keychain-operation-failed"
    [ ("operation", operation); ("key", key) ]

let save ~key text =
  match keychain_call key 1 text with
  | Some (0, _) -> Db_worker_effect.pure ()
  | Some (4, _) | None -> Idb.set key text
  | Some _ ->
      warn "save" key;
      Idb.set key text

let read ~key =
  match keychain_call key 0 "" with
  | Some (0, value) -> Db_worker_effect.pure value
  | Some (1, _) -> Db_worker_effect.pure None
  | Some (4, _) | None -> Idb.get key
  | Some _ ->
      warn "read" key;
      Idb.get key

let delete ~key =
  match keychain_call key 2 "" with
  | Some ((0 | 1), _) -> Db_worker_effect.pure ()
  | Some (4, _) | None -> Idb.delete key
  | Some _ ->
      warn "delete" key;
      Idb.delete key
