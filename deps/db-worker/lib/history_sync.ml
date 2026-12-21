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

let fetch_entity_projection repo ~uuids ~after : (Wire.t list * int * int) Db_worker_effect.t =
  match graph_url repo "/history/entity-projection" with
  | None ->
      Db_worker_effect.error
        (Failure "Entity history projection is unavailable for this graph")
  | Some endpoint ->
      let uuid_params =
        String.concat ""
          (List.map
             (fun uuid -> "&uuid=" ^ Sync_transport.uri_encode uuid)
             uuids)
      in
      let url = endpoint ^ "?after=" ^ string_of_int after ^ uuid_params in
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

let projection_refs_meta_key page_uuid = "history-page-projection-refs/" ^ page_uuid

let entity_projection_meta_key uuid = "history-entity-projection/" ^ uuid

let rec collect_wire_uuid_refs acc wire =
  let acc =
    match Wire.get "block/uuid" wire with
    | Some (Wire.Uuid uuid) | Some (Wire.String uuid) when uuid <> "" -> uuid :: acc
    | _ -> acc
  in
  match wire with
  | Wire.Map entries ->
      List.fold_left
        (fun acc (key, value) ->
          match key with
          | Wire.Keyword ("block/page" | "block/parent")
          | Wire.String ("block/page" | "block/parent") -> acc
          | Wire.Keyword "block/title" -> (
              match value with
              | Wire.String title when Ldb.is_uuid_string title -> title :: acc
              | _ -> collect_wire_uuid_refs acc value)
          | _ -> collect_wire_uuid_refs acc value)
        acc entries
  | Wire.List xs | Wire.Array xs | Wire.Set xs ->
      List.fold_left collect_wire_uuid_refs acc xs
  | _ -> acc

let unique_strings values =
  let seen = Hashtbl.create 32 in
  List.filter
    (fun value ->
      if Hashtbl.mem seen value then false
      else begin
        Hashtbl.replace seen value ();
        true
      end)
    values

let payload_ref_uuids payload =
  let wire = Transit_codec.of_string payload in
  let wire =
    match wire with
    | Wire.Map entries ->
        Wire.Map
          (List.filter
             (fun (key, _) ->
               match key with
               | Wire.Keyword "block/uuid" | Wire.String "block/uuid" -> false
               | _ -> true)
             entries)
    | _ -> wire
  in
  collect_wire_uuid_refs [] wire
  |> unique_strings

let row_ref_uuids row =
  let payload_refs field acc =
    match Wire.get field row with
    | Some (Wire.String payload) -> payload_ref_uuids payload @ acc
    | _ -> acc
  in
  [] |> payload_refs "payload" |> payload_refs "baseline-payload" |> unique_strings

let rows_ref_uuids rows =
  List.fold_left (fun acc row -> List.rev_append (row_ref_uuids row) acc) [] rows
  |> unique_strings

(* Rows already inside the page only need their direct references hydrated:
   rendering a reference summary does not recursively render that target's own
   references. Follow only the small closure that changes how those direct
   references themselves are interpreted: node-property wrapper targets,
   property definitions, class inheritance, and property descriptions. Following
   every nested reference would hydrate large unrelated portions of the graph. *)
let recursive_reference_keys =
  [ "logseq.temporal/property-refs"
  ; "logseq.property.class/properties"
  ; "logseq.property.class/extends"
  ; "logseq.property/description" ]

let collect_closure_uuid_refs acc wire =
  match wire with
  | Wire.Map entries ->
      List.fold_left
        (fun acc (key, value) ->
          match key with
          | Wire.Keyword name when List.mem name recursive_reference_keys ->
              collect_wire_uuid_refs acc value
          | Wire.Keyword "block/title" -> (
              match value with
              | Wire.String title when Ldb.is_uuid_string title -> title :: acc
              | _ -> acc)
          | _ -> acc)
        acc entries
  | _ -> acc

let closure_payload_ref_uuids payload =
  collect_closure_uuid_refs [] (Transit_codec.of_string payload) |> unique_strings

(* A reference can already be hydrated globally because another page fetched
   it. Expand its per-page dependency closure from the local temporal rows in
   that case; the global entity watermark alone does not prove that this page
   registered the reference's class/property dependencies. First registration
   scans all indexed rows because a row newer than the page head can carry the
   baseline that represents the page head; later hydration scans only rows
   after the entity's previous watermark. *)
let local_closure_ref_uuids repo ?(after = 0) uuids =
  if uuids = [] then []
  else
    Sync_client_op.rows (History_store.db repo)
      ( "select payload, baseline_payload from history_entity_version "
        ^ "where source = ? and uuid in ("
        ^ History_temporal.sql_string_list uuids
        ^ ") and version > ?" )
      [ Sqlite.Text History_store.source_server
      ; Sqlite.Integer (Int64.of_int after) ]
    |> List.fold_left
         (fun acc row ->
           let acc =
             match Sync_client_op.col_text_opt row 0 with
             | Some payload -> closure_payload_ref_uuids payload @ acc
             | None -> acc
           in
           match Sync_client_op.col_text_opt row 1 with
           | Some payload -> closure_payload_ref_uuids payload @ acc
           | None -> acc)
         []
    |> unique_strings

let projection_ref_meta_key refs_key uuid = refs_key ^ "/" ^ uuid

let read_uuid_set db refs_key =
  let prefix = refs_key ^ "/" in
  Sync_client_op.rows db "select key from sync_meta where key like ?" [ Sqlite.Text (prefix ^ "%") ]
  |> List.filter_map (fun row -> Sync_client_op.col_text_opt row 0)
  |> List.filter_map (fun key ->
         if String.length key > String.length prefix
         then Some (String.sub key (String.length prefix) (String.length key - String.length prefix))
         else None)
  |> unique_strings

let write_uuid_set db refs_key values =
  List.iter
    (fun uuid -> Sync_client_op.set_meta db (projection_ref_meta_key refs_key uuid) "1")
    (unique_strings values)

let int_meta db key =
  match Sync_client_op.get_meta db key with
  | Some value -> (try int_of_string value with _ -> 0)
  | None -> 0

let effect_fold_left f initial items =
  let rec loop acc remaining =
    match remaining with
    | [] -> Db_worker_effect.pure acc
    | item :: rest ->
        f acc item >>= fun acc -> loop acc rest
  in
  loop initial items

let chunks_of size values =
  let items = Array.of_list values in
  let length = Array.length items in
  let rec loop start acc =
    if start >= length then acc
    else
      let stop = min length (start + size) in
      let chunk = Array.sub items start (stop - start) |> Array.to_list in
      loop stop (chunk :: acc)
  in
  List.rev (loop 0 [])

let hydrate_entity_projection_rows repo rows aes_key retention_before =
  decrypt_projection_rows rows aes_key
  >>= fun rows ->
  rehydrate_large_titles_in_projection_rows repo rows aes_key
  >>= fun rows ->
  ignore (History_temporal.insert_server_rows repo rows);
  History_store.prune_entity_versions_through repo ~source:History_store.source_server
    ~version:retention_before;
  Db_worker_effect.pure rows

let hydrate_entity_references repo ~page_uuid ~seed_rows ~head : unit Db_worker_effect.t =
  let db = History_store.db repo in
  let refs_key = projection_refs_meta_key page_uuid in
  let merge_refs refs =
    let before = read_uuid_set db refs_key in
    let merged = unique_strings (before @ refs) in
    write_uuid_set db refs_key merged;
    let before_seen = Hashtbl.create (List.length before) in
    List.iter (fun uuid -> Hashtbl.replace before_seen uuid ()) before;
    let added = List.filter (fun uuid -> not (Hashtbl.mem before_seen uuid)) merged in
    merged, added
  in
  let _, seed_added = merge_refs (rows_ref_uuids seed_rows) in
  let pending_groups () =
    let groups = Hashtbl.create 16 in
    read_uuid_set db refs_key
    |> List.iter
         (fun uuid ->
           let through = int_meta db (entity_projection_meta_key uuid) in
           if through < head then
             Hashtbl.replace groups through
               (uuid :: Option.value (Hashtbl.find_opt groups through) ~default:[]));
    Hashtbl.fold (fun through uuids acc -> (through, List.rev uuids) :: acc) groups []
  in
  let hydrate_group (through, uuids) =
    effect_fold_left
      (fun rows_acc chunk ->
        fetch_entity_projection repo ~uuids:chunk ~after:through
        >>= fun (rows, server_head, retention_before) ->
        if server_head < head then
          Db_worker_effect.error
            (Failure "Entity history projection is behind the synced graph")
        else
          projection_aes_key_if_needed repo rows
          >>= fun aes_key ->
          hydrate_entity_projection_rows repo rows aes_key retention_before
          >>= fun rows ->
          List.iter
            (fun uuid ->
              Sync_client_op.set_meta db (entity_projection_meta_key uuid)
                (string_of_int server_head))
            chunk;
          Db_worker_effect.pure (List.rev_append rows rows_acc))
      [] (chunks_of 128 uuids)
  in
  let rec loop refs_to_expand =
    let groups = pending_groups () in
    effect_fold_left
      (fun rows_acc group ->
        hydrate_group group >>= fun rows ->
        Db_worker_effect.pure (List.rev_append rows rows_acc))
      [] groups
    >>= fun _hydrated_rows ->
    let first_expansion_refs = local_closure_ref_uuids repo refs_to_expand in
    let first_expansion_seen = Hashtbl.create (List.length refs_to_expand) in
    List.iter (fun uuid -> Hashtbl.replace first_expansion_seen uuid ()) refs_to_expand;
    let incremental_refs =
      groups
      |> List.concat_map
           (fun (through, uuids) ->
             let uuids =
               List.filter
                 (fun uuid -> not (Hashtbl.mem first_expansion_seen uuid))
                 uuids
             in
             local_closure_ref_uuids repo ~after:through uuids)
    in
    let new_refs = unique_strings (first_expansion_refs @ incremental_refs) in
    let _, added = merge_refs new_refs in
    if added = [] then Db_worker_effect.pure () else loop added
  in
  loop seed_added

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
      if hydrated_through >= head then
        hydrate_entity_references repo ~page_uuid ~seed_rows:[] ~head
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
                hydrate_entity_references repo ~page_uuid ~seed_rows:rows ~head:server_head
              end
            in
            let task =
              Db_worker_effect.finally task (fun () ->
                  Hashtbl.remove projection_inflight inflight_key;
                  Db_worker_effect.pure ())
            in
            Hashtbl.replace projection_inflight inflight_key task;
            task)
