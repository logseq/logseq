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
  | _ -> invalid_arg "Missing history rows"

let wire_int key w =
  match Wire.get key w with
  | Some (Wire.Int n) -> Some n
  | Some (Wire.Int64 n) -> Some (Int64.to_int n)
  | Some (Wire.Float n) -> Some (int_of_float n)
  | _ -> None

let required_int key response =
  match wire_int key response with
  | Some n when n >= 0 -> n
  | _ -> invalid_arg ("Invalid history field " ^ key)

let request_guard repo =
  let db = History_store.db repo in
  let generation = Sync_client_op.journal_generation repo in
  let graph = Sync_client_op.get_graph_uuid repo in
  let conn = Sync_state.server_conn repo in
  let head = Sync_client_op.get_local_tx repo in
  let valid () =
    History_store.db repo == db
    && Sync_client_op.journal_generation repo = generation
    && Sync_client_op.get_graph_uuid repo = graph
    && Option.equal ( == ) conn (Sync_state.server_conn repo)
    && Sync_client_op.get_local_tx repo = head
  in
  fun () ->
    if valid () then Db_worker_effect.pure ()
    else Db_worker_effect.error (Failure "Graph changed while loading history")

let fetch_page_versions repo ~page_uuid ~before ~limit : (Wire.t list * int option) Db_worker_effect.t =
  match graph_url repo "/history/page" with
  | None -> Db_worker_effect.error (Failure "Page history is unavailable for this graph")
  | Some endpoint ->
      let url =
        endpoint ^ "?page=" ^ Sync_transport.uri_encode page_uuid
        ^ "&before=" ^ string_of_int before ^ "&limit=" ^ string_of_int limit
      in
      let guard = request_guard repo in
      Sync_util.fetch_json url () >>= fun response ->
      guard () >>= fun () ->
      if Sync_client_op.get_local_tx repo <> Some (required_int "head-version" response) then
        Db_worker_effect.error (Failure "History timeline does not match the synced graph")
      else
        Db_worker_effect.pure
          (wire_list (Wire.get "versions" response), wire_int "baseline-version" response)

type boundary = { head : int; open_version : int; retention_before : int }

let projection response =
  let head = required_int "head-version" response in
  let open_version = required_int "open-version" response in
  let retention_before = required_int "retention-before" response in
  if open_version > head || retention_before > head then
    invalid_arg "Invalid history projection boundary";
  let rows = wire_list (Wire.get "rows" response) in
  List.iter
    (fun row ->
      if required_int "version" row > head then invalid_arg "Future history row")
    rows;
  rows, { head; open_version; retention_before }

let fetch_page_projection_page repo ~page_uuid ~after =
  match graph_url repo "/history/page-projection" with
  | None -> Db_worker_effect.error (Failure "Page history projection is unavailable")
  | Some endpoint ->
      let url =
        endpoint ^ "?page=" ^ Sync_transport.uri_encode page_uuid
        ^ "&after=" ^ string_of_int after
      in
      Sync_util.fetch_json url () >>= fun response ->
      let rows, boundary = projection response in
      let next = required_int "next-after" response in
      match Wire.get "page-uuid" response, Wire.get "has-more" response with
      | Some (Wire.String id), Some (Wire.Bool more)
        when id = page_uuid &&
             (if more then next > after && next < boundary.head else next = boundary.head) ->
          Db_worker_effect.pure (rows, boundary, if more then Some next else None)
      | _ -> Db_worker_effect.error (Failure "Invalid page history cursor")

let fetch_entity_projection repo ~uuids ~after =
  match graph_url repo "/history/entity-projection" with
  | None -> Db_worker_effect.error (Failure "Entity history projection is unavailable")
  | Some endpoint ->
      let params =
        String.concat "" (List.map (fun uuid -> "&uuid=" ^ Sync_transport.uri_encode uuid) uuids)
      in
      Sync_util.fetch_json (endpoint ^ "?after=" ^ string_of_int after ^ params) ()
      >>= fun response -> Db_worker_effect.pure (projection response)

let encrypted_text_attr = function
  | Wire.Keyword key | Wire.String key -> key = "block/title" || key = "block/name"
  | _ -> false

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
  let decrypt_payload row =
    match Wire.get "payload" row with
    | Some (Wire.String payload) ->
        decrypt_payload_text aes_key payload
        >>= fun payload -> Db_worker_effect.pure (upsert_wire_field "payload" (Wire.String payload) row)
    | _ -> Db_worker_effect.pure row
  in
  let decrypt_title row =
    match Wire.get "title" row with
    | Some (Wire.String encrypted) when encrypted <> "" ->
        Sync_deps.require "decrypt_text_value" Sync_deps.decrypt_text_value aes_key encrypted
        >>= fun decrypted ->
        Db_worker_effect.pure (upsert_wire_field "title" (Wire.String decrypted) row)
    | _ -> Db_worker_effect.pure row
  in
  decrypt_payload row >>= decrypt_title

let graph_e2ee repo =
  match Worker_state.datascript_conn repo with
  | Some conn ->
      Sync_deps.require "graph_e2ee" Sync_deps.graph_e2ee (Datascript.Conn.db conn)
  | None -> false

let projection_aes_key_if_needed repo =
  if not (graph_e2ee repo) then Db_worker_effect.pure None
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

let payload_large_title_object payload =
  match Transit_codec.of_string payload with
  | Wire.Map _ as payload_wire -> (
      match Wire.get Db_sync_checksum.large_title_object_attr payload_wire with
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
  let rehydrate_row row =
    let is_empty_title =
      match Wire.get "title" row with
      | Some (Wire.String "") -> true
      | _ -> false
    in
    match is_empty_title, Wire.get "payload" row with
    | true, Some (Wire.String payload) -> (
        match payload_large_title_object payload with
        | Some obj ->
            download obj >>= fun title ->
            Db_worker_effect.pure (upsert_wire_field "title" (Wire.String title) row)
        | None -> Db_worker_effect.pure row)
    | _ -> Db_worker_effect.pure row
  in
  let rec loop acc = function
    | [] -> Db_worker_effect.pure (List.rev acc)
    | row :: rest ->
        rehydrate_row row >>= fun row -> loop (row :: acc) rest
  in
  loop [] rows

let projection_meta_key page_uuid = "history-page-projection/" ^ page_uuid
let projection_refs_meta_key page_uuid = "history-page-projection-refs/" ^ page_uuid
let resume_key uuid = "history-page-resume/" ^ uuid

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

let payload_wire_refs wire =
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
  collect_wire_uuid_refs [] wire |> unique_strings

let row_ref_uuids row =
  let acc =
    match Wire.get "title" row with
    | Some (Wire.String title) when Ldb.is_uuid_string title -> [ title ]
    | _ -> []
  in
  let acc =
    match Wire.get "payload" row with
    | Some (Wire.String payload) -> List.rev_append (payload_wire_refs (Transit_codec.of_string payload)) acc
    | _ -> acc
  in
  unique_strings acc

let rows_ref_uuids rows =
  List.fold_left (fun acc row -> List.rev_append (row_ref_uuids row) acc) [] rows
  |> unique_strings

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

let live_refs repo page_uuid =
  match Sync_state.server_conn repo with
  | None -> []
  | Some conn ->
      let db = Datascript.db conn in
      match Ldb.get_page db (Datascript.Uuid page_uuid) with
      | None -> []
      | Some page ->
          let refs acc (row : History_temporal.state_row) =
            let acc =
              match row.state_title with
              | Some title when Ldb.is_uuid_string title -> title :: acc
              | _ -> acc
            in
            match History_temporal.payload_wire row.state_payload with
            | None -> acc
            | Some wire -> List.rev_append (payload_wire_refs wire) acc
          in
          let root =
            match History_temporal.pulled_payload db page.id with
            | None -> []
            | Some wire -> payload_wire_refs wire
          in
          List.fold_left refs root (History_temporal.current_state_rows db ~page_eid:page.id)

let nested_refs row =
  let refs =
    match Wire.get "payload" row with
    | Some (Wire.String payload) -> closure_payload_ref_uuids payload
    | _ -> []
  in
  match Wire.get "title" row with
  | Some (Wire.String title) when Ldb.is_uuid_string title -> title :: refs
  | _ -> refs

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
  let rec loop acc = function
    | [] -> Db_worker_effect.pure acc
    | item :: rest -> f acc item >>= fun acc -> loop acc rest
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

let prepare_rows repo guard key rows =
  (if rows = [] then Db_worker_effect.pure None else Lazy.force key) >>= fun aes_key ->
  decrypt_projection_rows rows aes_key >>= fun rows ->
  guard () >>= fun () ->
  rehydrate_large_titles_in_projection_rows repo rows aes_key

let prune_server_cache db cutoff =
  let key = "history-server-retention-before" in
  if cutoff > int_meta db key then begin
    (* The cache is partial: an unseen later edit may need an evicted baseline.
       Only the page being published has complete coverage at this cutoff. *)
    History_store.prune_entity_versions_through_txn db ~source:History_store.source_server
      ~version:cutoff;
    Sync_client_op.run db
      "delete from sync_meta where key glob 'history-page-resume/*' or key glob 'history-page-projection/*'" [];
    Sync_client_op.set_meta db key (string_of_int cutoff)
  end

let rec hydrate repo ~page_uuid ~head =
  let db = History_store.db repo in
  let guard = request_guard repo in
  let refs_key = projection_refs_meta_key page_uuid in
  let after = int_meta db (resume_key page_uuid) in
  let previous = read_uuid_set db refs_key in
  let key = lazy (projection_aes_key_if_needed repo) in
  let fetch after = fetch_page_projection_page repo ~page_uuid ~after in
  let rec pages request expected batches =
    request >>= fun (rows, boundary, next) ->
    if boundary.head <> head || Option.fold ~none:false ~some:(( <> ) boundary) expected then
      Db_worker_effect.error (Failure "History changed during pagination")
    else
      guard () >>= fun () ->
      (* Keep at most one request ahead while decrypting the current page. *)
      let pending = Option.map fetch next in
      prepare_rows repo guard key rows >>= fun rows ->
      let batches = rows :: batches in
      match pending with
      | Some next_page -> pages next_page (Some boundary) batches
      | None -> Db_worker_effect.pure (boundary, batches)
  in
  pages (fetch after) None [] >>= fun (boundary, page_batches) ->
  guard () >>= fun () ->
  let seen = Hashtbl.create 64 in
  let discover refs =
    List.filter (fun uuid ->
        if Hashtbl.mem seen uuid then false
        else (Hashtbl.add seen uuid (); true)) refs
  in
  let known = discover previous in
  let fresh = discover (live_refs repo page_uuid @ List.concat_map rows_ref_uuids page_batches) in
  let rec expand batches groups =
    match groups with
    | [] -> Db_worker_effect.pure batches
    | (cursor, uuids) :: rest ->
        effect_fold_left
          (fun (batches, pending) chunk ->
            guard () >>= fun () ->
            fetch_entity_projection repo ~uuids:chunk ~after:cursor
            >>= fun (rows, observed) ->
            if observed <> boundary then
              Db_worker_effect.error (Failure "History changed during reference hydration")
            else
              guard () >>= fun () ->
              prepare_rows repo guard key rows >>= fun rows ->
              let added = discover (List.concat_map nested_refs rows) in
              Db_worker_effect.pure (rows :: batches, List.rev_append added pending))
          (batches, []) (chunks_of 128 uuids)
        >>= fun (batches, added) ->
        expand batches (if added = [] then rest else (0, added) :: rest)
  in
  expand page_batches [after, known; 0, fresh] >>= fun batches ->
  guard () >>= fun () ->
  let resume = if boundary.open_version = 0 then head else boundary.open_version - 1 in
  let publish () =
    if after <> int_meta db (resume_key page_uuid) then false
    else begin
      (* Eleven bindings per state row. Keep each statement under 999 variables. *)
      List.iter
        (fun batch ->
          List.iter
            (fun chunk ->
              History_temporal.insert_state_rows_txn db ~source:History_store.source_server
                (List.map History_temporal.server_row chunk))
            (chunks_of 80 batch))
        (List.rev batches);
      prune_server_cache db boundary.retention_before;
      write_uuid_set db refs_key (List.of_seq (Hashtbl.to_seq_keys seen));
      Sync_client_op.set_meta db (resume_key page_uuid) (string_of_int resume);
      Sync_client_op.set_meta db (projection_meta_key page_uuid) (string_of_int head);
      true
    end
  in
  if Sqlite.transaction db publish then begin
    (* Projection edges changed, but the live DB used for reference discovery did not. *)
    History_temporal.invalidate_candidates ();
    Db_worker_effect.pure ()
  end else
    (* Another page pruned the cache while this incremental fetch was in flight. *)
    hydrate repo ~page_uuid ~head

let projection_inflight = Hashtbl.create 8

let ensure_page_projection repo ~page_uuid ~head =
  let db = History_store.db repo in
  let key = repo, Sync_client_op.get_graph_uuid repo, Sync_client_op.journal_generation repo, page_uuid, head in
  if Sync_client_op.get_local_tx repo <> Some head then
    Db_worker_effect.error (Failure "History request no longer matches the synced graph")
  else if int_meta db (projection_meta_key page_uuid) = head then Db_worker_effect.pure ()
  else
    match Hashtbl.find_opt projection_inflight key with
    | Some (owner, task) when owner == db && Db_worker_effect.is_pending task -> task
    | _ ->
        let task = hydrate repo ~page_uuid ~head in
        if Db_worker_effect.is_pending task then begin
          Hashtbl.replace projection_inflight key (db, task);
          Db_worker_effect.finally task (fun () ->
              (match Hashtbl.find_opt projection_inflight key with
               | Some (_, current) when current == task -> Hashtbl.remove projection_inflight key
               | _ -> ());
              Db_worker_effect.pure ())
        end else task
