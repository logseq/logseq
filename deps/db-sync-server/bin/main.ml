external process_env : string Js.Dict.t = "env" [@@mel.module "process"]

let env_or name default =
  match Js.Dict.get process_env name with
  | Some value when String.length value > 0 -> value
  | _ -> default

let () =
  let host = env_or "DB_SYNC_HOST" "127.0.0.1" in
  let port = int_of_string (env_or "DB_SYNC_PORT" "8787") in
  let data_dir = env_or "DB_SYNC_DATA_DIR" "./db-sync-data" in
  let allow_unverified =
    match env_or "DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS" "" with
    | "true" | "1" -> true
    | _ -> false
  in
  let admin_token =
    match env_or "DB_SYNC_ADMIN_TOKEN" "" with
    | "" -> None
    | value -> Some value
  in
  let optional_env name =
    match env_or name "" with
    | "" -> None
    | value -> Some value
  in
  let client_ids =
    let primary = optional_env "COGNITO_CLIENT_ID" in
    let additional =
      env_or "COGNITO_CLIENT_IDS" ""
      |> String.split_on_char ','
      |> List.map String.trim
      |> List.filter (fun value -> value <> "")
    in
    (match primary with Some value -> [ value ] | None -> []) @ additional
  in
  let issuer = optional_env "COGNITO_ISSUER" in
  let jwks_url = optional_env "COGNITO_JWKS_URL" in
  (match jwks_url with
   | Some url -> Logseq_db_sync_server_node.Auth.start_jwks_refresh url
   | None -> ());
  (* the cljs node adapter hard-sets DB_SYNC_SNAPSHOT_STREAM_GZIP=false to
     avoid browser/adapter content-encoding mismatches, so gzip is off unless
     explicitly enabled; the accepted values mirror the worker's parsing. *)
  let snapshot_gzip =
    match Sys.getenv_opt "DB_SYNC_SNAPSHOT_STREAM_GZIP" with
    | None -> false
    | Some value -> not (List.mem (String.lowercase_ascii value) [ "false"; "0"; "off"; "no" ])
  in
  let registry =
    Logseq_db_sync_server_node.Graph_service.make_registry
      ~allow_unverified_auth:allow_unverified
      ?issuer
      ~client_ids
      ?jwks_url
      ?admin_token
      ~snapshot_gzip
      data_dir
  in
  let server =
    Logseq_db_sync_server_node.Node_http.serve ~host ~port (fun request ->
        Logseq_db_sync_server_node.Graph_service.handle registry request)
  in
  Logseq_db_sync_server_node.Graph_service.setup_websockets registry server
