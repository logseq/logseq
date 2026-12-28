(* Port of the validate endpoints in frontend.worker.handler.export
   (src/main/frontend/worker/handler/export.cljs).
   Endpoint registration is explicit in init (). *)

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
      let notify = Option.bind (arg args 1) (fun opts -> Cljs_map.get opts "notify-clients?")
        <> Some (Wire.Bool false) in
      Db_worker_effect.pure (Worker_db_validate.validate_db ~notify ~fix conn)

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
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some _ ->
      (* the stored checksum is computed over the confirmed conn — on a
         remote graph datascript_conn is the display projection, whose
         pending-inclusive db and display-domain max_tx would corrupt
         the stored checksum and covered_tx *)
      let conn = Option.get (Sync_state.confirmed_conn repo) in
      let local, remote = checksum_diagnostics repo in
      let result =
        Worker_db_validate.recompute_checksum_diagnostics repo conn
          (Ds_wire.value_of_transit local)
          (Ds_wire.value_of_transit remote)
      in
      let recomputed =
        match result with
        | Wire.Map kvs -> List.assoc_opt (Wire.keyword "recomputed-checksum") kvs
        | _ -> None
      in
      (match recomputed with
       | Some (Wire.String checksum) ->
           (match Sync_state.client_ops_conn_opt repo with
            | Some _client_ops_conn ->
                Sync_client_op.update_local_checksum repo checksum
                  (Datascript.db conn).max_tx
            | None -> ())
       | _ -> ());
      let result =
        match recomputed with
        | Some (Wire.String _) ->
            (match result with
             | Wire.Map kvs ->
                 Wire.Map
                   (List.map
                      (fun (k, v) ->
                        if k = Wire.keyword "local-checksum" then
                          (k, Option.get recomputed)
                        else (k, v))
                      kvs)
             | _ -> result)
        | _ -> result
      in
      Db_worker_effect.pure result

let register_recompute_checksum_diagnostics () =
  Dispatcher.register "thread-api/recompute-checksum-diagnostics"
    recompute_checksum_diagnostics

let init () =
  Dispatcher.register "thread-api/validate-db" validate_db_endpoint;
  register_recompute_checksum_diagnostics ()
