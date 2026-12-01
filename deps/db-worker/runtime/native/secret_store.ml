(* The desktop uses the host keychain. Only the opted-in CLI E2E runtime
   stores secrets in the worker's file-backed KV store. *)
let with_cli_e2e_store f =
  let enabled =
    match Runtime_env.env "CLI_E2E_TEST" with
    | Some value ->
        List.mem (String.lowercase_ascii (String.trim value))
          [ "1"; "true"; "yes"; "on" ]
    | None -> false
  in
  if enabled && String.equal (Runtime_env.owner_source ()) "cli" then f ()
  else Db_worker_effect.error (Failure "Native secrets require the OS keychain host")

let save ~key text = with_cli_e2e_store (fun () -> Idb.set key text)
let read ~key = with_cli_e2e_store (fun () -> Idb.get key)
let delete ~key = with_cli_e2e_store (fun () -> Idb.delete key)
