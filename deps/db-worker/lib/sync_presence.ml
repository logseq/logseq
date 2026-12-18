(* frontend.worker.sync.presence — sync-counts, rtc-state payload,
   online-user bookkeeping. *)

module Sync_msg = Db_sync_coerce

let current_client repo : Sync_state.client option =
  match !Sync_state.db_sync_client with
  | Some c when c.Sync_state.repo = repo -> Some c
  | _ -> None

let int_or_nil = function Some n -> Wire.Int n | None -> Wire.Nil
let str_or_nil = function Some s -> Wire.String s | None -> Wire.Nil

(* presence/sync-counts — remote values come from the apply_txs-side
   latest-remote tables; asset helpers from sync_assets. *)
let sync_counts ~get_missing_asset_upload_files ~latest_remote_tx
    ~latest_remote_checksum repo : Wire.t option =
  match Worker_state.datascript_conn repo with
  | None -> None
  | Some _ ->
      let pending_local = Sync_client_op.get_pending_local_tx_count repo in
      let failed_local = Sync_client_op.get_failed_local_tx_count repo in
      let pending_asset = Sync_client_op.get_unpushed_asset_ops_count repo in
      let missing_files = get_missing_asset_upload_files repo in
      let local_tx = Sync_client_op.get_local_tx repo in
      let remote_tx = Hashtbl.find_opt latest_remote_tx repo in
      let local_checksum = Sync_client_op.get_local_checksum repo in
      let remote_checksum = Hashtbl.find_opt latest_remote_checksum repo in
      let pending_server =
        match (local_tx, remote_tx) with
        | Some l, Some r -> Some (max 0 (r - l))
        | _ -> None
      in
      let graph_uuid = Sync_client_op.get_graph_uuid repo in
      let client = current_client repo in
      let ws_url =
        match Worker_state.db_sync_config () with
        | Wire.Map _ as c -> Wire.get "ws-url" c
        | _ -> None
      in
      let ws_state =
        match client with
        | Some c -> !(c.Sync_state.ws_state)
        | None ->
            (match ws_url with
             | Some (Wire.String s) when s <> "" -> Sync_state.Ws_stopped
             | _ -> Sync_state.Ws_inactive)
      in
      let last_error =
        match client with
        | Some c -> (match !(c.Sync_state.last_sync_error) with Some e -> e | None -> Wire.Nil)
        | None -> Wire.Nil
      in
      Some
        (Wire.Map
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "graph-id", str_or_nil graph_uuid
           ; Wire.Keyword "pending-local", Wire.Int pending_local
           ; Wire.Keyword "failed-local", Wire.Int failed_local
           ; Wire.Keyword "pending-asset", Wire.Int pending_asset
           ; Wire.Keyword "missing-asset-upload-files", Wire.Array missing_files
           ; Wire.Keyword "pending-server", int_or_nil pending_server
           ; Wire.Keyword "local-tx", int_or_nil local_tx
           ; Wire.Keyword "remote-tx", int_or_nil remote_tx
           ; Wire.Keyword "local-checksum", str_or_nil local_checksum
           ; Wire.Keyword "remote-checksum", str_or_nil remote_checksum
           ; ( Wire.Keyword "ws-state"
             , Wire.Keyword (Sync_state.string_of_ws_state ws_state) )
           ; Wire.Keyword "last-error", last_error ])

let normalize_online_users (users : Sync_msg.user_presence_message list)
    : Wire.t list =
  (* Different sessions can report the same user. An idle session must
     not hide the editing block from an active session in the snapshot. *)
  let editing_blocks = Hashtbl.create 8 in
  List.iter
    (fun u ->
      let user_id = u.Sync_msg.user_presence_user_id in
      match u.Sync_msg.user_presence_editing_block_uuid with
      | Some uuid when uuid <> "" && not (Hashtbl.mem editing_blocks user_id) ->
          Hashtbl.add editing_blocks user_id uuid
      | _ -> ())
    users;
  users
  |> List.map (fun u ->
         let user_id = u.Sync_msg.user_presence_user_id in
         let display_name =
           match
             u.Sync_msg.user_presence_username, u.Sync_msg.user_presence_name
           with
           | Some username, _ -> username
           | None, Some name -> name
           | None, None -> user_id
         in
         let base =
           [ Wire.Keyword "user/uuid", Wire.String user_id
           ; Wire.Keyword "user/name", Wire.String display_name ]
         in
         let base =
           match u.Sync_msg.user_presence_email with
           | Some email -> base @ [ (Wire.Keyword "user/email", Wire.String email) ]
           | None -> base
         in
         let fields =
           match Hashtbl.find_opt editing_blocks user_id with
           | Some uuid ->
               (Wire.Keyword "user/editing-block-uuid", Wire.String uuid) :: base
           | None -> base
         in
         Wire.Map fields)
  |> Sync_state.distinct_by (fun u ->
         match Wire.get "user/uuid" u with
         | Some (Wire.String s) -> s
         | _ -> "")

(* rtc-state-payload *)
let rtc_state_payload ~sync_counts (client : Sync_state.client) : Wire.t =
  let counts =
    match sync_counts client.repo with
    | Some c -> c
    | None -> Wire.Map []
  in
  let get name = Option.value (Wire.get name counts) ~default:Wire.Nil in
  let missing_files =
    match get "missing-asset-upload-files" with
    | Wire.Array xs | Wire.List xs -> xs
    | _ -> []
  in
  let ws_state = !(client.Sync_state.ws_state) in
  Wire.Map
    [ Wire.Keyword "repo", Wire.String client.repo
    ; Wire.Keyword "rtc-state"
    , Wire.Map
        [ ( Wire.Keyword "ws-state"
          , Wire.Keyword (Sync_state.string_of_ws_state ws_state) ) ]
    ; Wire.Keyword "rtc-lock", Wire.Bool (ws_state = Sync_state.Ws_open)
    ; Wire.Keyword "online-users", Wire.Array !(client.online_users)
    ; Wire.Keyword "unpushed-block-update-count"
    , (match get "pending-local" with Wire.Int n -> Wire.Int n | _ -> Wire.Int 0)
    ; Wire.Keyword "failed-local-ops-count", get "failed-local"
    ; Wire.Keyword "pending-asset-ops-count"
    , (match get "pending-asset" with Wire.Int n -> Wire.Int n | _ -> Wire.Int 0)
    ; Wire.Keyword "missing-asset-upload-files", Wire.Array missing_files
    ; Wire.Keyword "missing-asset-upload-files-count"
    , Wire.Int (List.length missing_files)
    ; Wire.Keyword "pending-server-ops-count"
    , (match get "pending-server" with Wire.Int n -> Wire.Int n | _ -> Wire.Int 0)
    ; Wire.Keyword "local-tx", get "local-tx"
    ; Wire.Keyword "remote-tx", get "remote-tx"
    ; Wire.Keyword "local-checksum", get "local-checksum"
    ; Wire.Keyword "remote-checksum", get "remote-checksum"
    ; Wire.Keyword "graph-uuid", get "graph-id" ]

(* set-ws-state! / update-online-users! / update-user-presence!
   broadcast-f = enqueue-broadcast-rtc-state (sync.cljs-side) *)
let set_ws_state ~broadcast (client : Sync_state.client) ws_state =
  client.ws_state := ws_state;
  broadcast client

let update_online_users ~broadcast (client : Sync_state.client)
    (users : Sync_msg.user_presence_message list) =
  let users' = normalize_online_users users in
  if users' <> !(client.online_users) then begin
    client.online_users := users';
    broadcast client
  end

let update_user_presence ~broadcast (client : Sync_state.client)
    ~(user_id : string) ~(editing_block_uuid : string option) =
  (* a missing editing-block-uuid means the user stopped editing (the
     server clears it the same way): drop their editing block *)
  client.online_users :=
    List.map
      (fun u ->
         match Wire.get "user/uuid" u with
         | Some (Wire.String id) when id = user_id ->
             (match u with
              | Wire.Map kvs ->
                  let kvs' =
                    List.filter
                      (fun (k, _) -> k <> Wire.Keyword "user/editing-block-uuid")
                      kvs
                  in
                  Wire.Map
                    (match editing_block_uuid with
                     | Some uuid ->
                         kvs'
                         @ [ ( Wire.Keyword "user/editing-block-uuid"
                             , Wire.String uuid ) ]
                     | None -> kvs')
              | _ -> u)
         | _ -> u)
      !(client.online_users);
  broadcast client
