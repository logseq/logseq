(* Port of the validate endpoints in frontend.worker.handler.export
   (src/main/frontend/worker/handler/export.cljs).

   Endpoints registered at module load:
     thread-api/validate-db
     thread-api/recompute-checksum-diagnostics
   init () wiring: Worker_core.init touches
     Endpoint_validate.validate_db_endpoint
     Endpoint_validate.recompute_checksum_diagnostics *)


let arg args i = List.nth_opt args i

let repo_of args =
  match arg args 0 with
  | Some (Wire.String s) -> s
  | Some Wire.Nil | None -> ""
  | _ -> invalid_arg "first arg must be repo name"

(* :thread-api/validate-db [repo & [opts]] *)
let validate_db_endpoint args =
  let repo = repo_of args in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      let fix =
        match arg args 1 with
        | Some (Wire.Map kvs) ->
            (match List.assoc_opt (Wire.keyword "fix") kvs with
             | Some (Wire.Bool b) -> b
             | _ -> true)
        | _ -> true
      in
      Db_worker_effect.pure (Worker_db_validate.validate_db ~fix conn)

let () = Dispatcher.register "thread-api/validate-db" validate_db_endpoint

(* cljs checksum-diagnostics helper *)
let checksum_diagnostics repo =
  let local =
    match Sync_client_op.get_local_checksum repo with
    | Some s -> Wire.String s
    | None -> Wire.Nil
  in
  let remote =
    match Sync_apply.latest_remote_checksum repo with
    | Some s -> Wire.String s
    | None -> Wire.Nil
  in
  (local, remote)

(* :thread-api/recompute-checksum-diagnostics [repo] *)
let recompute_checksum_diagnostics args =
  let repo = repo_of args in
  match Sync_state.confirmed_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      (* The cached checksum covers the confirmed graph, before pending edits. *)
      let local, remote = checksum_diagnostics repo in
      Db_worker_effect.pure
        (Worker_db_validate.recompute_checksum_diagnostics repo conn
           (Ds_wire.value_of_transit local)
           (Ds_wire.value_of_transit remote))

let () =
  Dispatcher.register "thread-api/recompute-checksum-diagnostics"
    recompute_checksum_diagnostics
