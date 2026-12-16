(* HTTP synchronization of server-side Time Machine projection rows. *)

open Db_worker_effect.Infix

let http_base () = Sync_auth.http_base_url (Worker_state.db_sync_config ())

let graph_url repo path =
  match http_base (), Sync_client_op.get_graph_uuid repo with
  | Some base, Some graph_id when base <> "" && graph_id <> "" ->
      Some (base ^ "/sync/" ^ Sync_transport.uri_encode graph_id ^ path)
  | _ -> None

let wire_list = function
  | Some (Wire.Array xs) | Some (Wire.List xs) -> xs
  | _ -> []

let fetch_page_versions repo ~page_uuid ~before ~limit : Wire.t list Db_worker_effect.t =
  match graph_url repo "/history/page" with
  | None -> Db_worker_effect.error (Failure "Page history is unavailable for this graph")
  | Some endpoint ->
      let url =
        endpoint ^ "?page=" ^ Sync_transport.uri_encode page_uuid
        ^ "&before=" ^ string_of_int before ^ "&limit=" ^ string_of_int limit
      in
      Sync_util.fetch_json url () >>= fun response ->
      Db_worker_effect.pure (wire_list (Wire.get "versions" response))

let wire_int key w =
  match Wire.get key w with
  | Some (Wire.Int n) -> Some n
  | Some (Wire.Int64 n) -> Some (Int64.to_int n)
  | Some (Wire.Float n) -> Some (int_of_float n)
  | _ -> None

let fetch_page_projection repo ~page_uuid ~after : (Wire.t list * int * int) Db_worker_effect.t =
  match graph_url repo "/history/page-projection" with
  | None ->
      Db_worker_effect.error
        (Failure "Page history projection is unavailable for this graph")
  | Some endpoint ->
      let url =
        endpoint ^ "?page=" ^ Sync_transport.uri_encode page_uuid
        ^ "&after=" ^ string_of_int after
      in
      Sync_util.fetch_json url () >>= fun response ->
      let head = Option.value (wire_int "head-version" response) ~default:0 in
      let retention_before = Option.value (wire_int "retention-before" response) ~default:0 in
      Db_worker_effect.pure (wire_list (Wire.get "rows" response), head, retention_before)

let encrypted_text_attr = function
  | Wire.Keyword key | Wire.String key -> key = "block/title" || key = "block/name"
  | _ -> false

let replace_wire_field key value row =
  Wire.Map
    (List.map
       (fun (existing, current) ->
         let matches =
           match existing with
           | Wire.Keyword name | Wire.String name -> name = key
           | _ -> false
         in
         if matches then (existing, value) else (existing, current))
       (Wire.as_map row))

let decrypt_payload_text aes_key payload =
  match Transit_codec.of_string payload with
  | Wire.Map entries ->
      Db_worker_effect.all
        (List.map
           (fun (key, value) ->
             match value with
             | Wire.String encrypted when encrypted_text_attr key ->
                 Sync_deps.require "decrypt_text_value" Sync_deps.decrypt_text_value aes_key encrypted
                 >>= fun decrypted -> Db_worker_effect.pure (key, Wire.String decrypted)
             | _ -> Db_worker_effect.pure (key, value))
           entries)
      >>= fun entries ->
      Db_worker_effect.pure (Transit_codec.to_string (Wire.Map entries))
  | _ -> Db_worker_effect.pure payload

let decrypt_projection_row aes_key row =
  let decrypt_field field row =
    match Wire.get field row with
    | Some (Wire.String payload) ->
        decrypt_payload_text aes_key payload
        >>= fun payload -> Db_worker_effect.pure (replace_wire_field field (Wire.String payload) row)
    | _ -> Db_worker_effect.pure row
  in
  let decrypt_text_field field row =
    match Wire.get field row with
    | Some (Wire.String encrypted) ->
        Sync_deps.require "decrypt_text_value" Sync_deps.decrypt_text_value aes_key encrypted
        >>= fun decrypted ->
        Db_worker_effect.pure (replace_wire_field field (Wire.String decrypted) row)
    | _ -> Db_worker_effect.pure row
  in
  decrypt_field "payload" row
  >>= decrypt_field "baseline-payload"
  >>= decrypt_text_field "title"
  >>= decrypt_text_field "baseline-title"

let graph_e2ee repo =
  match Worker_state.datascript_conn repo with
  | Some conn ->
      Sync_deps.require "graph_e2ee" Sync_deps.graph_e2ee (Datascript.Conn.db conn)
  | None -> false

let projection_aes_key_if_needed repo rows =
  if rows = [] || not (graph_e2ee repo) then Db_worker_effect.pure None
  else
    Sync_deps.require "ensure_graph_aes_key" Sync_deps.ensure_graph_aes_key repo None
    >>= fun aes_key_wire ->
    match aes_key_wire with
    | Wire.String "" | Wire.Binary "" | Wire.Nil ->
        Db_worker_effect.error (Failure "Page history projection encryption key is unavailable")
    | _ -> Db_worker_effect.pure (Some aes_key_wire)

let decrypt_projection_rows rows aes_key =
  match aes_key with
  | None -> Db_worker_effect.pure rows
  | Some aes_key ->
      Db_worker_effect.all (List.map (decrypt_projection_row aes_key) rows)

let upsert_wire_field key value row =
  let entries = Wire.as_map row in
  let matches existing =
    match existing with
    | Wire.Keyword name | Wire.String name -> name = key
    | _ -> false
  in
  if List.exists (fun (existing, _) -> matches existing) entries then
    Wire.Map
      (List.map
         (fun (existing, current) ->
           if matches existing then (existing, value) else (existing, current))
         entries)
  else Wire.Map (entries @ [ Wire.Keyword key, value ])

let replace_payload_title payload title =
  match Transit_codec.of_string payload with
  | Wire.Map entries ->
      let found = ref false in
      let entries =
        List.map
          (fun (key, value) ->
            let matches =
              match key with
              | Wire.Keyword name | Wire.String name -> name = "block/title"
              | _ -> false
            in
            if matches then begin
              found := true;
              (key, Wire.String title)
            end else (key, value))
          entries
      in
      let entries =
        if !found then entries
        else entries @ [ Wire.Keyword "block/title", Wire.String title ]
      in
      Transit_codec.to_string (Wire.Map entries)
  | _ -> payload

let payload_title_placeholder payload =
  match Transit_codec.of_string payload with
  | Wire.Map _ as payload_wire ->
      (match Wire.get "block/title" payload_wire with
       | Some (Wire.String "") -> true
       | _ -> false)
  | _ -> false

let payload_large_title_object payload =
  match Transit_codec.of_string payload with
  | Wire.Map _ as payload_wire ->
      (match Wire.get Db_sync_checksum.large_title_object_attr payload_wire with
       | Some obj -> Sync_large_title.large_title_object_wire_of obj
       | None -> None)
  | _ -> None

let rehydrate_large_titles_in_projection_rows repo rows aes_key : Wire.t list Db_worker_effect.t =
  let graph_id = Option.value (Sync_client_op.get_graph_uuid repo) ~default:"" in
  let aes_key = Option.value aes_key ~default:Wire.Nil in
  let cache = Hashtbl.create 8 in
  let object_key obj =
    match Wire.get "asset-uuid" obj, Wire.get "asset-type" obj with
    | Some (Wire.String uuid), Some (Wire.String asset_type) -> uuid ^ "/" ^ asset_type
    | _ -> Transit_codec.to_string obj
  in
  let download obj =
    let key = object_key obj in
    match Hashtbl.find_opt cache key with
    | Some title -> Db_worker_effect.pure title
    | None ->
        Sync_large_title.download_large_title ~repo ~graph_id ~obj ~aes_key
          ~http_base:(Option.value (http_base ()) ~default:"")
          ~auth_headers:(Sync_auth.auth_headers ())
        >>= fun title ->
        (match Wire.get "title-checksum" obj with
         | Some (Wire.String expected)
           when Db_sync_checksum.title_checksum title <> expected ->
             Sync_util.fail_fast "db-sync/large-title-checksum-mismatch"
               (Wire.kw_map [ "repo", Wire.String repo; "obj", obj ])
         | _ -> ());
        Hashtbl.replace cache key title;
        Db_worker_effect.pure title
  in
  let empty_text_field row field =
    match Wire.get field row with
    | Some (Wire.String "") -> true
    | _ -> false
  in
  let rehydrate_side row payload_field title_field =
    match Wire.get payload_field row with
    | Some (Wire.String payload)
      when empty_text_field row title_field && payload_title_placeholder payload -> (
        match payload_large_title_object payload with
        | Some obj ->
            download obj >>= fun title ->
            let payload = replace_payload_title payload title in
            let row = upsert_wire_field payload_field (Wire.String payload) row in
            Db_worker_effect.pure (upsert_wire_field title_field (Wire.String title) row)
        | None -> Db_worker_effect.pure row)
    | _ -> Db_worker_effect.pure row
  in
  let rec loop acc remaining =
    match remaining with
    | [] -> Db_worker_effect.pure (List.rev acc)
    | row :: rest ->
        rehydrate_side row "payload" "title"
        >>= fun row -> rehydrate_side row "baseline-payload" "baseline-title"
        >>= fun row -> loop (row :: acc) rest
  in
  loop [] rows

let projection_meta_key page_uuid = "history-page-projection/" ^ page_uuid

let projection_inflight : (string, unit Db_worker_effect.t) Hashtbl.t = Hashtbl.create 8

let rec ensure_page_projection repo ~page_uuid ~head : unit Db_worker_effect.t =
  match graph_url repo "/history/page-projection" with
  | None -> Db_worker_effect.pure ()
  | Some _ -> (
      let key = projection_meta_key page_uuid in
      let hydrated_through =
        match Sync_client_op.get_meta (History_store.db repo) key with
        | Some value -> (try int_of_string value with _ -> 0)
        | None -> 0
      in
      if hydrated_through >= head then Db_worker_effect.pure ()
      else
        let inflight_key = repo ^ "/" ^ page_uuid in
        match Hashtbl.find_opt projection_inflight inflight_key with
        | Some pending when Db_worker_effect.is_pending pending ->
            pending >>= fun () -> ensure_page_projection repo ~page_uuid ~head
        | _ ->
            let task =
              fetch_page_projection repo ~page_uuid ~after:hydrated_through
              >>= fun (rows, server_head, retention_before) ->
              if server_head < head then
                Db_worker_effect.error
                  (Failure "Page history projection is behind the synced graph")
              else begin
                projection_aes_key_if_needed repo rows
                >>= fun aes_key ->
                decrypt_projection_rows rows aes_key
                >>= fun rows ->
                rehydrate_large_titles_in_projection_rows repo rows aes_key
                >>= fun rows ->
                ignore (History_temporal.insert_server_rows repo rows);
                History_store.prune_entity_versions_through repo ~source:History_store.source_server
                  ~version:retention_before;
                Sync_client_op.set_meta (History_store.db repo) key (string_of_int server_head);
                Db_worker_effect.pure ()
              end
            in
            let task =
              Db_worker_effect.finally task (fun () ->
                  Hashtbl.remove projection_inflight inflight_key;
                  Db_worker_effect.pure ())
            in
            Hashtbl.replace projection_inflight inflight_key task;
            task)
