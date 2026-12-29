(* frontend.worker.sync.assets — remote asset upload/download + the
   asset-op queue processing. Crypt fns come through Sync_deps hooks. *)

open Datascript
open Db_worker_effect.Infix

let max_asset_size = 200 * 1024 * 1024
let remote_asset_download_parallelism = 10

let repo_missing_asset_upload_files : (string, Wire.t list) Hashtbl.t =
  Hashtbl.create 7

let str_or = function Some s -> Wire.String s | None -> Wire.Nil

(* cljs distinct — first occurrence wins, order preserved *)
let distinct (l : 'a list) : 'a list =
  let seen = Hashtbl.create 8 in
  List.filter
    (fun x ->
       if Hashtbl.mem seen x then false
       else begin
         Hashtbl.add seen x ();
         true
       end)
    l

let graph_aes_key repo : Wire.t option Db_worker_effect.t =
  match Worker_state.datascript_conn repo with
  | Some conn
    when Sync_deps.require "graph_e2ee" Sync_deps.graph_e2ee (Conn.db conn) ->
      Sync_deps.require "ensure_graph_aes_key" Sync_deps.ensure_graph_aes_key repo None
      >>= fun aes_key ->
      (match aes_key with
       | Wire.Nil ->
           Sync_util.fail_fast "db-sync/missing-field"
             (Wire.Map
                [ Wire.Keyword "repo", Wire.String repo
                ; Wire.Keyword "field", Wire.Keyword "aes-key" ])
       | _ -> Db_worker_effect.pure (Some aes_key))
  | _ -> Db_worker_effect.pure None

let asset_file_name asset_uuid asset_type =
  Printf.sprintf "%s.%s" asset_uuid asset_type

let local_assets_dir = "assets"

let missing_asset_upload_file asset_id asset_type : Wire.t =
  Wire.Map
    [ Wire.Keyword "asset-id", Wire.String asset_id
    ; Wire.Keyword "asset-type", Wire.String asset_type
    ; Wire.Keyword "file"
    , Wire.String
        (Printf.sprintf "%s/%s" local_assets_dir
           (asset_file_name asset_id asset_type)) ]

let mark_missing_asset_upload_file repo asset_id asset_type =
  let files =
    Option.value
      (Hashtbl.find_opt repo_missing_asset_upload_files repo)
      ~default:[]
  in
  let entry = missing_asset_upload_file asset_id asset_type in
  let files =
    entry :: List.filter (fun f -> Wire.get "asset-id" f <> Some (Wire.String asset_id)) files
  in
  Hashtbl.replace repo_missing_asset_upload_files repo files

let clear_missing_asset_upload_file repo asset_id =
  match Hashtbl.find_opt repo_missing_asset_upload_files repo with
  | Some files ->
      let files' =
        List.filter
          (fun f -> Wire.get "asset-id" f <> Some (Wire.String asset_id))
          files
      in
      if files' = [] then
        Hashtbl.remove repo_missing_asset_upload_files repo
      else Hashtbl.replace repo_missing_asset_upload_files repo files'
  | None -> ()

let external_asset_entity ent =
  match Ldb.value ent "logseq.property.asset/external-url" with
  | Some (String url) -> url <> ""
  | Some Nil | Some (Bool false) | None -> false
  | Some _ -> true

(* get-missing-asset-upload-files — external-url assets are omitted. Rows
   for the still-current asset type also carry :block/uuid and :block/title
   so the UI can identify and remove the stale asset block. *)
let get_missing_asset_upload_files repo : Wire.t list =
  match Hashtbl.find_opt repo_missing_asset_upload_files repo with
  | None -> []
  | Some files ->
      let conn = Worker_state.datascript_conn repo in
      files
      |> List.filter_map (fun file ->
             match Wire.get "asset-id" file with
             | Some (Wire.String asset_id) ->
                 let ent =
                   Option.bind conn (fun conn ->
                       entity (Conn.db conn)
                         (Lookup_ref ("block/uuid", Uuid asset_id)))
                 in
                 (match ent with
                  | Some ent when external_asset_entity ent -> None
                  | _ ->
                      let same_type =
                        match ent, Wire.get "asset-type" file with
                        | Some ent, Some (Wire.String asset_type) ->
                            Ldb.value ent "logseq.property.asset/type"
                            = Some (String asset_type)
                        | _ -> false
                      in
                      (match file, same_type, ent with
                       | Wire.Map kvs, true, Some ent ->
                           let title =
                             match Ldb.value ent "block/title" with
                             | Some (String title) -> title
                             | _ -> ""
                           in
                           Some
                             (Wire.Map
                                (kvs
                                 @ [ Wire.Keyword "block/uuid", Wire.Uuid asset_id
                                   ; Wire.Keyword "block/title", Wire.String title ]))
                       | _ -> Some file))
             | _ -> Some file)
      |> List.sort
           (fun a b ->
             compare (Wire.get "file" a) (Wire.get "file" b))

let clear_missing_asset_upload_files repo =
  Hashtbl.remove repo_missing_asset_upload_files repo

type upload_retry =
  { failures : int
  ; last_failure : Time.monotonic_ms
  ; credential : string option
  }

(* repo, graph, asset UUID, asset type and checksum identify one payload
   revision. Editing the asset changes type/checksum and must get a fresh
   immediate upload attempt. *)
type upload_retry_key = string * string * string * string * string

let upload_retries = Hashtbl.create 16

type upload_retry_timer =
  { handle : Timers.timer
  ; client : Sync_state.client
  ; generation : int
  ; started_at : Time.monotonic_ms
  ; delay : int
  }

let upload_retry_batches = Hashtbl.create 4
let initial_asset_retry_delay_ms = 2_000.
let max_asset_retry_delay_ms = 300_000.

let asset_retry_delay failures =
  min max_asset_retry_delay_ms
    (initial_asset_retry_delay_ms
     *. (2. ** float_of_int (failures - 1)))

let upload_retry_key repo graph_id asset_uuid asset_type checksum : upload_retry_key =
  (repo, graph_id, asset_uuid, asset_type, checksum)

let retry_asset (repo, _, uuid, _, _) = repo, uuid

let remaining_ms started_at delay now =
  max 0 (int_of_float (ceil (delay -. Time.diff_monotonic_ms started_at now)))

let retry_remaining state now =
  remaining_ms state.last_failure (asset_retry_delay state.failures) now

let upload_retry_active key =
  Sync_state.with_graph_access (fun () ->
      let asset = retry_asset key in
      match Hashtbl.find_opt upload_retries asset with
      | Some (revision, state) when revision = key && state.credential = Sync_util.auth_token () ->
          retry_remaining state (Time.monotonic_now ()) > 0
      | Some _ -> Hashtbl.remove upload_retries asset; false
      | None -> false)

let next_upload_retry_delay_unlocked repo graph_id =
  let now = Time.monotonic_now () and credential = Sync_util.auth_token () in
  Hashtbl.fold
    (fun (r, _) ((_, graph, _, _, _), state) soonest ->
       if r <> repo || graph <> graph_id || state.credential <> credential then soonest
       else
         let delay = retry_remaining state now in
         Some (Option.fold ~none:delay ~some:(min delay) soonest))
    upload_retries None

let clear_upload_retry_timers repo =
  Hashtbl.filter_map_inplace
    (fun (r, _) timer ->
       if r <> repo then Some timer
       else (Timers.clear timer.handle; None))
    upload_retry_batches

let note_upload_failure key =
  Sync_state.with_graph_access (fun () ->
      let asset = retry_asset key in
      let failures =
        match Hashtbl.find_opt upload_retries asset with
        | Some (revision, state) when revision = key -> state.failures + 1
        | _ -> 1
      in
      Hashtbl.replace upload_retries asset
        (key, { failures; last_failure = Time.monotonic_now (); credential = Sync_util.auth_token () }))

let clear_upload_retries_for_asset repo asset_uuid =
  Sync_state.with_graph_access (fun () -> Hashtbl.remove upload_retries (repo, asset_uuid))

let clear_upload_retries repo =
  Sync_state.with_graph_access (fun () ->
      clear_upload_retry_timers repo;
      Hashtbl.filter_map_inplace
        (fun (r, _) state -> if r = repo then None else Some state)
        upload_retries)

let schedule_upload_retry repo graph_id (client : Sync_state.client) generation retry =
  let key = repo, graph_id in
  let previous = Hashtbl.find_opt upload_retry_batches key in
  let cancel () =
    Option.iter (fun timer -> Timers.clear timer.handle) previous;
    Hashtbl.remove upload_retry_batches key
  in
  match next_upload_retry_delay_unlocked repo graph_id with
  | None -> cancel ()
  | Some delay ->
      let delay = Option.fold ~none:delay ~some:(max delay) (Sync_auth.asset_denial_remaining_ms graph_id) in
      let started_at = Time.monotonic_now () in
      match previous with
      | Some t when t.client == client && t.generation = generation
                    && remaining_ms t.started_at (float_of_int t.delay) started_at <= delay -> ()
      | _ ->
          cancel ();
          let slot = ref None in
          let handle = Timers.set_timeout delay (fun () ->
              Sync_state.with_graph_access (fun () ->
                  match Hashtbl.find_opt upload_retry_batches key with
                  | Some timer when Option.exists (( == ) timer) !slot ->
                      Hashtbl.remove upload_retry_batches key;
                      retry ()
                  | _ -> ()))
          in
          let timer = { handle; client; generation; started_at; delay } in
          slot := Some timer;
          Hashtbl.replace upload_retry_batches key timer

let broadcast kind data =
  Broadcast.to_clients ~kind
    ~transit_payload:(Transit_codec.to_string (Wire.Array [ Wire.Keyword kind; data ]))

let notify_asset_progress repo asset_id direction loaded total =
  broadcast "rtc-asset-upload-download-progress"
    (Wire.Map
       [ Wire.Keyword "repo", Wire.String repo
       ; Wire.Keyword "asset-id", Wire.String asset_id
       ; Wire.Keyword "progress"
       , Wire.Map
           [ Wire.Keyword "direction", Wire.Keyword direction
           ; Wire.Keyword "loaded", Wire.Int loaded
           ; Wire.Keyword "total", Wire.Int total ] ])

let mark_asset_write_finish repo asset_id =
  broadcast "asset-file-write-finish"
    (Wire.Map
       [ Wire.Keyword "repo", Wire.String repo
       ; Wire.Keyword "asset-id", Wire.String asset_id
       ; Wire.Keyword "ts", Wire.Float (Sync_state.time_ms ()) ])

let read_asset_bytes repo asset_id asset_type : string Db_worker_effect.t =
  Asset_store.read_bytes ~repo ~name:(asset_file_name asset_id asset_type)

(* Only writes that passed the graph check can hold up a same-path graph
   change. HTTP and decryption never delay graph lifecycle operations. *)
let asset_writes = Hashtbl.create 4

let write_asset_bytes repo asset_id asset_type payload =
  let name = asset_file_name asset_id asset_type in
  let write = Asset_store.write_bytes_if_absent ~repo ~name payload in
  if not (Db_worker_effect.is_pending write) then write
  else begin
    let path = Asset_store.path ~repo ~name:"" in
    let writes = Option.value (Hashtbl.find_opt asset_writes path) ~default:[] in
    Hashtbl.replace asset_writes path (write :: writes);
    Db_worker_effect.finally write (fun () ->
        Sync_state.with_graph_access (fun () ->
            let writes = Option.value (Hashtbl.find_opt asset_writes path) ~default:[] in
            match List.filter (fun task -> task != write) writes with
            | [] -> Hashtbl.remove asset_writes path
            | remaining -> Hashtbl.replace asset_writes path remaining);
        Db_worker_effect.pure ())
  end

let rec after_asset_writes repo f =
  Sync_state.with_graph_access (fun () ->
      let path = Asset_store.path ~repo ~name:"" in
      let writes = Option.value (Hashtbl.find_opt asset_writes path) ~default:[] in
      match List.filter Db_worker_effect.is_pending writes with
      | [] -> f ()
      | writes ->
          Db_worker_effect.all (List.map (fun write ->
              Db_worker_effect.catch write (fun _ -> Db_worker_effect.pure false)) writes)
          >>= fun _ -> after_asset_writes repo f)

let http_base () : string option =
  Sync_auth.http_base_url (Worker_state.db_sync_config ())

let asset_url base graph_id asset_id asset_type =
  Printf.sprintf "%s/assets/%s/%s.%s" base graph_id asset_id asset_type

let err typ ?(data = []) msg : exn =
  Sync_util.ex_info msg
    ([ (Wire.Keyword "type", Wire.Keyword typ) ]
     @ (match data with [] -> [] | _ -> [ (Wire.Keyword "data", Wire.Map data) ]))

(* http seams are rebindable like the cljs js/fetch global (tests
   substitute a recorder); download-remote-asset! below is rebindable
   like the cljs var (tests with-redefs it). *)
let http_send_fn : (Http.request -> Http.response Db_worker_effect.t) ref =
  ref Http.send

let http_bytes_send_fn
    : (Http_bytes.request -> Http_bytes.response Db_worker_effect.t) ref =
  ref Http_bytes.send

let checked_upload ?allowed status =
  if (status >= 200 && status < 300) || allowed = Some status then ()
  else
    raise
      (err "rtc.exception/upload-asset-failed" "upload-asset failed"
         ~data:[ (Wire.Keyword "status", Wire.Int status) ])

let asset_auth_cooldown_error kind message status =
  err kind message
    ~data:[ Wire.Keyword "status", Wire.Int status
          ; Wire.Keyword "auth-cooldown", Wire.Bool true ]

let upload_asset_payload ~graph_id ~url ~asset_type ~checksum ~size ~payload ~text_payload =
  match Sync_auth.asset_denial_status graph_id with
  | Some status ->
      Db_worker_effect.error
        (asset_auth_cooldown_error "rtc.exception/upload-asset-failed"
           "upload-asset failed" status)
  | None ->
  let credential = Sync_util.auth_token () in
  let auth = Sync_util.auth_headers () in
  let checked status =
    Sync_auth.note_asset_status graph_id credential status;
    checked_upload status
  in
  let put url headers =
    if text_payload then
      !http_send_fn { Http.url; method_ = "PUT"; headers; body = Some payload }
      >>= fun (response : Http.response) -> Db_worker_effect.pure response.status
    else
      !http_bytes_send_fn { Http_bytes.url; method_ = "PUT"; headers; body = Some payload }
      >>= fun (response : Http_bytes.response) -> Db_worker_effect.pure response.status
  in
  let proxy () =
    put url (auth @ [ "x-amz-meta-checksum", checksum; "x-amz-meta-type", asset_type ])
    >>= fun status -> Db_worker_effect.pure (checked status)
  in
  let control action =
    let body =
      Json_codec.encode
        (Wire.Map [ Wire.String "action", Wire.String action
                  ; Wire.String "size", Wire.Int size
                  ; Wire.String "checksum", Wire.String checksum ])
    in
    !http_send_fn
      { Http.url; method_ = "POST"
      ; headers = ("content-type", "application/json") :: auth; body = Some body }
    >>= fun response ->
    checked response.status;
    Db_worker_effect.pure response.body
  in
  let complete () = control "complete" >>= fun _ -> Db_worker_effect.pure () in
  control "prepare" >>= fun body ->
    let plan = Json_codec.parse body in
    match Wire.get "mode" plan with
    | Some (Wire.String "proxy") -> proxy ()
    | Some (Wire.String "present") -> complete ()
    | Some (Wire.String "direct") ->
        (match Wire.get "url" plan, Wire.get "headers" plan with
         | Some (Wire.String target), Some (Wire.Map headers) ->
             let headers = List.map (function
               | Wire.Keyword key, Wire.String value -> key, value
               | _ -> invalid_arg "invalid asset upload headers") headers in
             put target headers >>= fun status ->
             checked_upload ~allowed:412 status;
             complete ()
         | _ -> invalid_arg "invalid direct asset upload plan")
    | _ -> invalid_arg "invalid asset upload plan"

let asset_checksum_attr = "logseq.property.asset/checksum"

type checksum_donor_candidates = db -> string -> entity_id list

(* The built-in checksum attribute has no value index. Share one lazy
   attribute scan across all missing files in this batch. *)
let make_checksum_donor_candidates () : checksum_donor_candidates =
  let by_checksum = ref None in
  fun db checksum ->
    if Schema.schema_attr_is_avet_accessible db.schema asset_checksum_attr then
      datoms db Avet ~a:asset_checksum_attr ~v:(String checksum) ()
      |> Seq.fold_left (fun eids (d : datom) -> d.e :: eids) []
      |> List.rev
    else
      let table =
        match !by_checksum with
        | Some table -> table
        | None ->
            let scanned = Hashtbl.create 64 in
            Seq.iter
              (fun (d : datom) ->
                 match d.v with
                 | String checksum ->
                     let eids =
                       Option.value (Hashtbl.find_opt scanned checksum) ~default:[]
                     in
                     Hashtbl.replace scanned checksum (d.e :: eids)
                 | _ -> ())
              (datoms db Aevt ~a:asset_checksum_attr ());
            Hashtbl.filter_map_inplace (fun _ eids -> Some (List.rev eids)) scanned;
            by_checksum := Some scanned;
            scanned
      in
      Option.value (Hashtbl.find_opt table checksum) ~default:[]

(* Assets are content-addressed by their SHA-256 checksum even though their
   local file names use the asset UUID. A cut/pasted asset can therefore use
   payload bytes from any other local asset carrying the same verified
   checksum. This recovery is cheaper than a remote round trip and also works
   when the pasted UUID was never published. The bytes are only an upload
   source: writing them to the target file here could overwrite a concurrent
   save that legitimately recreated that file. *)
let recover_asset_payload_from_checksum ~checksum_donor_candidates repo asset_uuid checksum =
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure None
  | Some conn -> (
      let db = Conn.db conn in
      match Datascript.entity db (Ident "logseq.class/Asset") with
      | None -> Db_worker_effect.pure None
      | Some asset_class ->
          let datom_value eid attr =
            match find_datom db Eavt ~e:eid ~a:attr () with
            | Some d -> Some d.v
            | None -> None
          in
          let donors =
            checksum_donor_candidates db checksum
            |> List.filter_map (fun eid ->
                   let has_checksum =
                     match find_datom db Eavt ~e:eid
                             ~a:asset_checksum_attr
                             ~v:(String checksum) ()
                     with
                     | Some _ -> true
                     | None -> false
                   in
                   let is_asset =
                     match find_datom db Eavt ~e:eid
                             ~a:"block/tags" ~v:(Ref asset_class.id) ()
                     with
                     | Some _ -> true
                     | None -> false
                   in
                   if not (has_checksum && is_asset) then None
                   else
                     match
                       ( datom_value eid "block/uuid"
                       , datom_value eid "logseq.property.asset/type" )
                     with
                     | ( Some ((Uuid donor_uuid | String donor_uuid))
                       , Some (String donor_type) )
                       when donor_uuid <> asset_uuid && donor_type <> "" ->
                         Some (donor_uuid, donor_type)
                     | _ -> None)
          in
          let rec try_donor = function
            | [] -> Db_worker_effect.pure None
            | (donor_uuid, donor_type) :: rest ->
                Db_worker_effect.catch
                  (read_asset_bytes repo donor_uuid donor_type >>= fun payload ->
                   Crypto.sha256_hex payload >>= fun digest ->
                   if digest <> checksum then try_donor rest
                   else begin
                     Worker_log.info "db-sync/asset-upload-recovered-from-checksum-donor"
                       [ ("repo", repo); ("asset-uuid", asset_uuid)
                       ; ("donor-asset-uuid", donor_uuid) ];
                     Db_worker_effect.pure (Some payload)
                   end)
                  (fun _ -> try_donor rest)
          in
          try_donor donors)

(* upload-remote-asset! *)
let upload_remote_asset ?(checksum_donor_candidates = make_checksum_donor_candidates ()) repo graph_id asset_uuid asset_type checksum
    : unit Db_worker_effect.t =
  match (http_base (), graph_id, asset_type, checksum) with
  | Some base, Some gid, Some at, Some cs
    when base <> "" && gid <> "" && at <> "" && cs <> "" ->
      Db_worker_effect.catch
        (graph_aes_key repo >>= fun aes_key ->
         let asset_id = asset_uuid in
         let put_url = asset_url base gid asset_id at in
         (* cljs: (log/error :read-asset-failed e) + mark-missing +
            (throw (ex-info "read-asset failed" {:type ...} e)) *)
         Db_worker_effect.catch
           (read_asset_bytes repo asset_id at)
           (fun e ->
              recover_asset_payload_from_checksum ~checksum_donor_candidates repo asset_id cs
              >>= function
              | Some payload -> Db_worker_effect.pure payload
              | None ->
                  Worker_log.error "read-asset-failed"
                    [ ("repo", repo); ("asset-id", asset_id)
                    ; ("error", Printexc.to_string e) ];
                  mark_missing_asset_upload_file repo asset_id at;
                  raise
                    (err "rtc.exception/read-asset-failed" "read-asset failed"))
         >>= fun asset_bytes ->
         clear_missing_asset_upload_file repo asset_id;
         Crypto.sha256_hex asset_bytes >>= fun actual_checksum ->
         (if actual_checksum = cs then Db_worker_effect.pure ()
          else begin
            Worker_log.warn "db-sync/asset-upload-checksum-mismatch"
              [ "repo", repo; "asset-uuid", asset_id ];
            Db_worker_effect.error
              (err "rtc.exception/upload-asset-failed" "asset bytes do not match the queued checksum")
          end)
         >>= fun () ->
         let size = String.length asset_bytes in
         (match aes_key with
          | None -> Db_worker_effect.pure (asset_bytes, false)
          | Some key ->
              Sync_deps.require "encrypt_bytes" Sync_deps.encrypt_bytes key asset_bytes
              >>= fun encrypted ->
              Db_worker_effect.pure
                (Transit_codec.to_string encrypted, true))
         >>= fun (payload, text_payload) ->
         (* cljs payload-size: (count s) for strings = UTF-16 code
            units; .-byteLength for bytes. e2ee payload is transit text,
            raw payload is opaque bytes *)
         let total =
           if text_payload then Search_fuzzy.utf16_length payload
           else String.length payload
         in
         notify_asset_progress repo asset_id "upload" 0 total;
         (* Transit ciphertext is Unicode text. Raw asset bytes stay on
            the byte transport so values above 127 are not UTF-8-encoded. *)
         Db_worker_effect.finally
           (upload_asset_payload ~graph_id:gid ~url:put_url ~asset_type:at ~checksum:cs ~size ~payload ~text_payload)
           (fun () ->
             notify_asset_progress repo asset_id "upload" 0 0;
             Db_worker_effect.pure ()))
        (fun e ->
           match e with
           | Dispatcher.Exn_info (_, kvs)
             when (match Wire.get "type" (Wire.Map kvs) with
                   | Some (Wire.Keyword ("rtc.exception/read-asset-failed"
                                        | "rtc.exception/upload-asset-failed")) ->
                       true
                   | _ -> false) ->
               raise e
           | _ ->
               raise (err "rtc.exception/upload-asset-failed" "upload-asset failed"))
  | _ ->
      (* cljs ex-data: {:repo :asset-uuid :asset-type :checksum :base
         :graph-id} *)
      Db_worker_effect.error
        (Sync_util.ex_info "missing asset upload info"
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "asset-uuid", Wire.String asset_uuid
           ; Wire.Keyword "asset-type", str_or asset_type
           ; Wire.Keyword "checksum", str_or checksum
           ; Wire.Keyword "base", str_or (http_base ())
           ; Wire.Keyword "graph-id", str_or graph_id ])

let upload_remote_asset_fn =
  ref (fun candidates -> upload_remote_asset ~checksum_donor_candidates:candidates)

let header_opt name (headers : (string * string) list) =
  let name = Unicode.lowercase name in
  match
    List.find_opt
      (fun (k, _) -> Unicode.lowercase k = name)
      headers
  with
  | Some (_, v) -> Some v
  | None -> None

let current_asset_checksum db asset_uuid asset_type =
  Option.bind (Db_view.uuid_to_eid db asset_uuid) (fun eid ->
      if Db_sync_checksum.first_datom_v db eid "logseq.property.asset/type" <> Some (String asset_type)
      then None
      else
        match Db_sync_checksum.first_datom_v db eid "logseq.property.asset/checksum" with
        | Some (String checksum) when checksum <> "" -> Some checksum
        | _ ->
            Option.bind (Db_sync_checksum.first_datom_v db eid "logseq.property.asset/remote-metadata")
              (fun metadata ->
                 match Wire.get "checksum" (Ds_wire.transit_of_value metadata) with
                 | Some (Wire.String checksum) when checksum <> "" -> Some checksum
                 | _ -> None))

let download_source_is_current repo source =
  Option.equal ( == ) source (Worker_state.datascript_conn repo)

let download_target_changed () =
  err "rtc.exception/download-asset-failed" "The graph changed during asset download"
    ~data:[ Wire.Keyword "graph-changed", Wire.Bool true ]

(* download-remote-asset! *)
(* The UI has one progress entry per asset. Only the request that last
   published progress may clear it, even after its metadata is removed. *)
let pending_downloads = Hashtbl.create 16
let download_progress_owners = Hashtbl.create 16

let download_progress ~repo ~asset_uuid ~current ~emit =
  let key = repo, asset_uuid and owner = ref () in
  fun loaded total ->
    Sync_state.with_graph_access (fun () ->
        if loaded = total then begin
          if Option.exists (( == ) owner) (Hashtbl.find_opt download_progress_owners key) then begin
            Hashtbl.remove download_progress_owners key;
            emit loaded total
          end
        end else if current () then begin
          Hashtbl.replace download_progress_owners key owner;
          emit loaded total
        end)

let download_remote_asset_impl repo graph_id asset_uuid asset_type
    : bool Db_worker_effect.t =
  let source = Sync_state.with_graph_access (fun () -> Worker_state.datascript_conn repo) in
  match http_base (), graph_id, asset_type, source with
  | Some base, Some gid, Some at, Some conn
    when base <> "" && gid <> "" && at <> "" ->
      (match Sync_auth.asset_denial_status gid with
       | Some status ->
           Db_worker_effect.error
             (asset_auth_cooldown_error "rtc.exception/download-asset-failed"
                "download asset failed" status)
       | None ->
      let is_current () =
        download_source_is_current repo source && Sync_util.get_graph_id repo = Some gid
      in
      let key = repo, gid, asset_uuid, at in
      let reservation = Sync_state.with_graph_access (fun () ->
          Hashtbl.find_opt pending_downloads key) in
      let notify = download_progress ~repo ~asset_uuid
          ~current:(fun () -> is_current () &&
              Option.equal ( == ) reservation (Hashtbl.find_opt pending_downloads key))
          ~emit:(notify_asset_progress repo asset_uuid "download") in
      (* Some encrypted graphs also have raw attachments. The graph stores
         the plaintext digest, so even a JSON file needs no format guess. *)
      let rec verify_and_write key payload =
        Crypto.sha256_hex payload >>= fun digest ->
        let write = Sync_state.with_graph_access (fun () ->
            if not (is_current ()) then raise (download_target_changed ());
            match current_asset_checksum (Conn.db conn) asset_uuid at with
            | None ->
                raise (err "rtc.exception/download-asset-failed"
                         "asset no longer has a verifiable remote file")
            | Some expected when expected = digest ->
                Some (write_asset_bytes repo asset_uuid at payload)
            | Some _ -> None)
        in
        match write, key with
        | Some result, _ -> result
        | None, None ->
            Db_worker_effect.error (err "rtc.exception/download-asset-failed"
              "asset bytes do not match the current checksum")
        | None, Some aes_key ->
            let encrypted =
              match Transit_codec.of_string (Worker_text.decode_utf8 payload) with
              | value -> value
              | exception _ ->
                  (* Parser errors can include bytes from the attachment. *)
                  raise (err "rtc.exception/download-asset-failed"
                           "asset checksum mismatch and invalid encrypted payload")
            in
            Sync_deps.require "decrypt_bytes" Sync_deps.decrypt_bytes aes_key encrypted
            >>= verify_and_write None
      in
      Db_worker_effect.catch
        (Sync_state.with_graph_access (fun () ->
             if is_current () then graph_aes_key repo
             else Db_worker_effect.error (download_target_changed ()))
         >>= fun aes_key ->
         let asset_id = asset_uuid in
         let get_url = asset_url base gid asset_id at in
         let credential = Sync_util.auth_token () in
         let auth_headers = Sync_util.auth_headers () in
         Db_worker_effect.finally
           (Http_bytes.send_stream
              { Http_bytes.url = get_url
              ; method_ = "GET"
              ; headers = auth_headers
              ; body = None }
              (fun status headers read ->
                Sync_auth.note_asset_status gid credential status;
                if status < 200 || status >= 300 then
                  raise
                    (err "rtc.exception/download-asset-failed" "download asset failed"
                       ~data:[ Wire.Keyword "status", Wire.Int status ]);
                let total =
                  match header_opt "content-encoding" headers, header_opt "content-length" headers with
                  | (None | Some "identity"), Some length ->
                      Option.value (int_of_string_opt (Unicode.trim length)) ~default:0
                  | _ -> 0
                in
                let body = Buffer.create 16384 in
                let last_percent = ref 0 in
                notify 0 (if total > 0 then total else -1);
                let rec collect () =
                  read () >>= function
                  | None ->
                      if total > 0 && Buffer.length body <> total then
                        Db_worker_effect.error (Failure "Incomplete asset download")
                      else Db_worker_effect.pure (Buffer.contents body)
                  | Some chunk ->
                      Buffer.add_string body chunk;
                      let loaded = Buffer.length body in
                      if total > 0 then begin
                        let percent = int_of_float (100. *. float_of_int loaded /. float_of_int total) in
                        if percent > !last_percent && loaded < total then begin
                          last_percent := percent;
                          notify loaded total
                        end
                      end;
                      collect ()
                in
                collect ())
            >>= verify_and_write aes_key
            >>= fun written ->
            Sync_state.with_graph_access (fun () ->
                if is_current () then begin
                  if written then mark_asset_write_finish repo asset_id;
                  Db_worker_effect.pure written
                end else Db_worker_effect.error (download_target_changed ())))
           (fun () ->
             notify 0 0;
             Db_worker_effect.pure ()))
        (fun e ->
           match e with
           | Dispatcher.Exn_info (_, kvs)
             when (match Wire.get "type" (Wire.Map kvs) with
                   | Some (Wire.Keyword "rtc.exception/download-asset-failed") ->
                       true
                   | _ -> false) ->
               raise e
           | _ ->
               raise
                 (err "rtc.exception/download-asset-failed"
                    "download asset failed"
                    ~data:[Wire.Keyword "cause", Wire.String (Printexc.to_string e)])))
  | _ ->
      Db_worker_effect.error
        (Sync_util.ex_info "missing asset download info"
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "asset-uuid", Wire.String asset_uuid
           ; Wire.Keyword "graph-id", str_or graph_id ])

(* cljs tests with-redefs download-remote-asset!; every caller goes
   through this ref so a substitute sees the same call sites. *)
let download_remote_asset_fn = ref download_remote_asset_impl

let download_remote_asset repo graph_id asset_uuid asset_type =
  !download_remote_asset_fn repo graph_id asset_uuid asset_type

let exn_data_field name e =
  match e with
  | Dispatcher.Exn_info (_, fields) ->
      Option.bind (Wire.get "data" (Wire.Map fields)) (Wire.get name)
  | _ -> None

type download_retry =
  { checksum : string option
  ; failures : int
  ; last_failure : Time.monotonic_ms
  }

type download_timer =
  { handle : Timers.timer
  ; started_at : Time.monotonic_ms
  ; delay : int
  }

type download_retry_batch =
  { mutable timer : download_timer option
  ; mutable running : bool
  }

let download_retries = Hashtbl.create 16
let download_retry_batches = Hashtbl.create 4

let download_checksum source asset_uuid asset_type =
  Option.bind source (fun conn -> current_asset_checksum (Conn.db conn) asset_uuid asset_type)

let download_retry_remaining_unlocked ((repo, _, asset_uuid, asset_type) as key) =
  match Hashtbl.find_opt download_retries key with
  | Some state when state.checksum =
      download_checksum (Worker_state.datascript_conn repo) asset_uuid asset_type ->
      let delay = remaining_ms state.last_failure (asset_retry_delay state.failures)
          (Time.monotonic_now ()) in
      if delay > 0 then Some delay else None
  | _ -> None

let download_retry_batch_state_unlocked repo graph_id =
  let key = repo, graph_id in
  match Hashtbl.find_opt download_retry_batches key with
  | Some state -> state
  | None ->
      let state = { timer = None; running = false } in
      Hashtbl.replace download_retry_batches key state;
      state

let graph_has_download_retries_unlocked repo graph_id =
  Hashtbl.fold
    (fun (retry_repo, retry_graph_id, _, _) _ found ->
       found || (retry_repo = repo && retry_graph_id = graph_id))
    download_retries false

let clear_download_retry key =
  Sync_state.with_graph_access (fun () ->
      let repo, graph_id, _, _ = key in
      Hashtbl.remove download_retries key;
      if not (graph_has_download_retries_unlocked repo graph_id) then
        match Hashtbl.find_opt download_retry_batches (repo, graph_id) with
        | Some ({ timer = Some timer; _ } as state) ->
            Timers.clear timer.handle;
            state.timer <- None
        | _ -> ())

let note_download_failure key checksum =
  let failures =
    match Hashtbl.find_opt download_retries key with
    | Some state when state.checksum = checksum -> state.failures + 1
    | _ -> 1
  in
  Hashtbl.replace download_retries key
    { checksum; failures; last_failure = Time.monotonic_now () }

let download_retry_cooldown_error () =
  err "rtc.exception/download-asset-failed" "download asset failed"
    ~data:[ Wire.Keyword "retry-cooldown", Wire.Bool true ]

let asset_download_metadata_matches_unlocked repo asset_uuid asset_type =
  match Worker_state.datascript_conn repo with
  | Some conn ->
      (match entity (Conn.db conn) (Lookup_ref ("block/uuid", Uuid asset_uuid)) with
       | Some ent ->
           Ldb.value ent "logseq.property.asset/type" = Some (String asset_type)
           && Ldb.value ent "logseq.property.asset/remote-metadata" <> None
       | None -> false)
  | None -> false

let download_retry_sync_active_unlocked repo graph_id =
  match !(Sync_state.db_sync_client) with
  | Some client ->
      Graph_dir.same_repo client.Sync_state.repo repo
      && client.Sync_state.graph_id = Some graph_id
  | None -> false

let download_retry_sync_active repo graph_id =
  Sync_state.with_graph_access (fun () ->
      download_retry_sync_active_unlocked repo graph_id)

let next_download_retry_delay_unlocked repo graph_id =
  Hashtbl.fold
    (fun ((retry_repo, retry_graph_id, _, _) as key) _ soonest ->
       if retry_repo <> repo || retry_graph_id <> graph_id then soonest
       else
         match download_retry_remaining_unlocked key with
         | Some delay ->
             (match soonest with
              | Some current -> Some (min current delay)
              | None -> Some delay)
         | None -> Some 0)
    download_retries None

let stop_download_retries repo =
  Sync_state.with_graph_access (fun () ->
      Hashtbl.iter
        (fun (batch_repo, _) state ->
           if Graph_dir.same_repo batch_repo repo then
             match state.timer with
             | Some timer ->
                 Timers.clear timer.handle;
                 state.timer <- None
             | None -> ())
        download_retry_batches)

(* A view request can race the download initiated by RTC replay. Reserve
   the download before checking storage so both callers share one result. *)
let rec ensure_download_retry_batch ?changed repo graph_id =
  Sync_state.with_graph_access (fun () ->
      if download_retry_sync_active_unlocked repo graph_id then
        let state = download_retry_batch_state_unlocked repo graph_id in
        if not state.running then
          let next =
            match changed, state.timer with
            | Some key, Some _ when Hashtbl.mem download_retries key ->
                Some (Option.value ~default:0 (download_retry_remaining_unlocked key))
            | _ -> next_download_retry_delay_unlocked repo graph_id
          in
          match next with
          | Some retry_delay_ms ->
              let delay_ms =
                match Sync_auth.asset_denial_remaining_ms graph_id with
                | Some auth_delay_ms -> max retry_delay_ms auth_delay_ms
                | None -> retry_delay_ms
              in
              let started_at = Time.monotonic_now () in
              (match state.timer with
               | Some t when remaining_ms t.started_at (float_of_int t.delay) started_at <= delay_ms -> ()
               | previous ->
                   Option.iter (fun t -> Timers.clear t.handle) previous;
                   let slot = ref None in
                   let handle = Timers.set_timeout delay_ms (fun () ->
                       let active = Sync_state.with_graph_access (fun () ->
                           match state.timer with
                           | Some t when Option.exists (( == ) t) !slot ->
                               state.timer <- None;
                               true
                           | _ -> false)
                       in
                       if active then start_download_retry_batch repo graph_id)
                   in
                   let timer = { handle; started_at; delay = delay_ms } in
                   slot := Some timer;
                   state.timer <- Some timer)
          | None -> ())

and start_download_retry_batch repo graph_id =
  if not (download_retry_sync_active repo graph_id) then ()
  else
    let due, state =
      Sync_state.with_graph_access (fun () ->
          let state = download_retry_batch_state_unlocked repo graph_id in
          if state.running then [], state
          else begin
            let due, stale =
              Hashtbl.fold
                (fun ((retry_repo, retry_graph_id, asset_uuid, asset_type) as key) _
                     (due, stale) ->
                   if retry_repo <> repo || retry_graph_id <> graph_id then due, stale
                   else if not (asset_download_metadata_matches_unlocked repo asset_uuid asset_type)
                   then due, key :: stale
                   else if download_retry_remaining_unlocked key = None
                   then (asset_uuid, asset_type) :: due, stale
                   else due, stale)
                download_retries ([], [])
            in
            List.iter (Hashtbl.remove download_retries) stale;
            if due <> [] then state.running <- true;
            due, state
          end)
    in
    if due = [] then ensure_download_retry_batch repo graph_id
    else
      Db_worker_effect.async (fun () ->
          let queue = ref due in
          let pop () =
            Sync_state.with_graph_access (fun () ->
                if not (download_retry_sync_active_unlocked repo graph_id)
                   || Option.is_some (Sync_auth.asset_denial_status graph_id)
                then None
                else
                  match !queue with
                  | [] -> None
                  | key :: rest ->
                      queue := rest;
                      Some key)
          in
          let rec worker () =
            match pop () with
            | None -> Db_worker_effect.pure ()
            | Some (asset_uuid, asset_type) ->
                Db_worker_effect.catch
                  (download_remote_asset_if_missing repo graph_id asset_uuid asset_type
                   >>= fun _ -> Db_worker_effect.pure ())
                  (fun _ -> Db_worker_effect.pure ())
                >>= worker
          in
          Db_worker_effect.all
            (List.init (min 4 (List.length due)) (fun _ -> worker ()))
          >>= fun _ ->
          Sync_state.with_graph_access (fun () -> state.running <- false);
          ensure_download_retry_batch repo graph_id;
          Db_worker_effect.pure ())

and download_remote_asset_if_missing repo graph_id asset_uuid asset_type =
  let key = repo, graph_id, asset_uuid, asset_type in
  let task, start =
    Sync_state.with_graph_access (fun () ->
        let source = Worker_state.datascript_conn repo in
        let checksum = download_checksum source asset_uuid asset_type in
        match Hashtbl.find_opt pending_downloads key with
        | Some (existing, revision, task)
          when Option.equal ( == ) source existing && revision = checksum -> task, None
        | _ when Option.is_some (download_retry_remaining_unlocked key) ->
            ensure_download_retry_batch ~changed:key repo graph_id;
            Db_worker_effect.error (download_retry_cooldown_error ()), None
        | _ ->
            let task, resolver = Db_worker_effect.wait () in
            Hashtbl.replace pending_downloads key (source, checksum, task);
            task, Some (source, checksum, resolver))
  in
  Option.iter (fun (source, checksum, resolver) ->
    let owns_request () =
      match Hashtbl.find_opt pending_downloads key with
      | Some (_, _, active) when active == task -> download_source_is_current repo source
      | _ -> false
    in
    let current () =
      owns_request () && download_checksum source asset_uuid asset_type = checksum
    in
    let schedule_retry () =
      if owns_request () then begin
        (* Charge only the attempted revision. A replacement is due now,
           even when browser replay never starts a second request. *)
        note_download_failure key checksum;
        ensure_download_retry_batch ~changed:key repo graph_id
      end
    in
    let download =
      Db_worker_effect.pure () >>= fun () ->
      Asset_store.exists ~repo ~name:(asset_file_name asset_uuid asset_type)
      >>= fun exists ->
      Sync_state.with_graph_access (fun () ->
          if not (current ()) then begin
            schedule_retry ();
            Db_worker_effect.error (download_target_changed ())
          end
          else if exists then begin
            clear_download_retry key;
            Db_worker_effect.pure false
          end else
            Db_worker_effect.catch
              (download_remote_asset repo (Some graph_id) asset_uuid (Some asset_type)
               >>= fun written ->
               Sync_state.with_graph_access (fun () -> if current () then clear_download_retry key);
               Db_worker_effect.pure written)
              (fun e ->
                 (match exn_data_field "status" e, exn_data_field "graph-changed" e with
                  | Some (Wire.Int (401 | 403)), _ | _, Some (Wire.Bool true) -> ()
                  | _ ->
                      Sync_state.with_graph_access schedule_retry);
                 Db_worker_effect.error e))
    in
    let download =
      Db_worker_effect.finally download (fun () ->
          Sync_state.with_graph_access (fun () ->
              match Hashtbl.find_opt pending_downloads key with
              | Some (_, _, current) when current == task -> Hashtbl.remove pending_downloads key
              | _ -> ());
          Db_worker_effect.pure ())
    in
    Db_worker_effect.on_any download
      (Db_worker_effect.wakeup resolver) (Db_worker_effect.reject resolver))
    start;
  task

let process_asset_op repo graph_id db (asset_op : Sync_client_op.queued_asset_op)
    ~checksum_donor_candidates ~current_client ~broadcast_rtc_state : unit Db_worker_effect.t =
  let asset_uuid = asset_op.uuid in
  let is_pending () =
    Option.exists (( == ) db) (Sync_state.client_ops_conn_opt repo)
    && Sync_client_op.asset_op_is_pending db asset_op
  in
  let complete () =
    clear_upload_retries_for_asset repo asset_uuid;
    clear_missing_asset_upload_file repo asset_uuid;
    Sync_client_op.complete_asset_op db asset_op;
    Option.iter broadcast_rtc_state (current_client repo);
    Db_worker_effect.pure ()
  in
  let drop reason =
    Worker_log.warn "db-sync/drop-asset-op"
      [ "repo", repo; "asset-uuid", asset_uuid; "reason", reason ];
    complete ()
  in
  if not (is_pending ()) then Db_worker_effect.pure ()
  else match asset_op.kind with
  | Remove_asset -> complete ()
  | Update_asset when Option.is_some (Sync_auth.asset_denial_status graph_id) -> Db_worker_effect.pure ()
  | Update_asset ->
    match Worker_state.datascript_conn repo with
    | None ->
        Sync_util.fail_fast "db-sync/missing-db"
          (Wire.Map
             [ Wire.Keyword "repo", Wire.String repo
             ; Wire.Keyword "op", Wire.Keyword "process-asset-op" ])
    | Some conn ->
        let db = Conn.db conn in
        let ent = entity db (Lookup_ref ("block/uuid", Uuid asset_uuid)) in
        let get a =
          match ent with
          | Some e -> Ldb.value e a
          | None -> None
        in
        let asset_type =
          match get "logseq.property.asset/type" with
          | Some (String s) -> Some s
          | _ -> None
        in
        let checksum =
          match get "logseq.property.asset/checksum" with
          | Some (String s) -> Some s
          | _ -> None
        in
        let size =
          match get "logseq.property.asset/size" with
          | Some (Int64 n) -> Datascript.Util.int64_to_int_exn "asset size" n
          | Some (Float f) -> int_of_float f
          | _ -> 0
        in
        (match (ent, asset_type, checksum) with
         | Some ent, _, _ when external_asset_entity ent ->
             complete ()
         | None, _, _ ->
             drop "missing-asset-entity"
         | _, None, _ | _, Some "", _ ->
             drop "missing-asset-type"
         | _, _, None | _, _, Some "" ->
             drop "missing-checksum"
         | _, _, _ when size > max_asset_size ->
             Worker_log.info "db-sync/asset-too-large"
               [ ("repo", repo); ("asset-uuid", asset_uuid)
               ; ("size", string_of_int size) ];
             complete ()
         | Some _, Some at, Some cs ->
             let retry_key = upload_retry_key repo graph_id asset_uuid at cs in
             let matching_asset () =
               if not (is_pending ()) then None
               else
                 Option.bind (Worker_state.datascript_conn repo) (fun current ->
                   match entity (Conn.db current) (Lookup_ref ("block/uuid", Uuid asset_uuid)) with
                   | Some asset
                     when Ldb.string_value asset "logseq.property.asset/type" = Some at
                          && Ldb.string_value asset "logseq.property.asset/checksum" = Some cs ->
                       Some (current, asset)
                   | _ -> None)
             in
             let published () =
               match matching_asset () with
               | None -> false
               | Some (_, asset) ->
                   Option.exists (fun metadata ->
                     let remote = Ds_wire.transit_of_value metadata in
                     Wire.get "checksum" remote = Some (Wire.String cs)
                     && Wire.get "type" remote = Some (Wire.String at))
                     (Ldb.value asset "logseq.property.asset/remote-metadata")
             in
             let acknowledge_upload () =
               Sync_state.with_graph_access (fun () ->
                   match matching_asset () with
                   | None -> Db_worker_effect.pure false
                   | Some (current, _) ->
                       ignore
                         (!Db_transact.transact_fn current
                            [ Wire.Map
                                [ Wire.Keyword "block/uuid", Wire.Uuid asset_uuid
                                ; Wire.Keyword "logseq.property.asset/remote-metadata"
                                , Wire.Map
                                    [ Wire.Keyword "checksum", Wire.String cs
                                    ; Wire.Keyword "type", Wire.String at ] ] ]
                            [ ("persist-op?", Bool true) ]);
                       complete () >>= fun () -> Db_worker_effect.pure true)
             in
             let restore_uploaded_asset acknowledged =
               if not acknowledged then Db_worker_effect.pure ()
               else
                 Asset_store.exists ~repo ~name:(asset_file_name asset_uuid at)
                 >>= fun exists ->
                 if exists then Db_worker_effect.pure ()
                 else
                   Db_worker_effect.catch
                     (download_remote_asset_if_missing repo graph_id asset_uuid at
                      >>= fun _ -> Db_worker_effect.pure ())
                     (fun download_error ->
                        Worker_log.warn "db-sync/asset-download-after-upload-failed"
                          [ ("repo", repo); ("asset-uuid", asset_uuid)
                          ; ("error", Printexc.to_string download_error) ];
                        Db_worker_effect.pure ())
             in
             if upload_retry_active retry_key then Db_worker_effect.pure ()
             else
             Db_worker_effect.catch
               (!upload_remote_asset_fn checksum_donor_candidates repo (Some graph_id) asset_uuid (Some at) (Some cs)
                >>= acknowledge_upload
                >>= restore_uploaded_asset)
               (fun e ->
                  Sync_state.with_graph_access (fun () ->
                      if Option.is_some (matching_asset ()) then note_upload_failure retry_key);
                  match e with
                  | Dispatcher.Exn_info (_, kvs) ->
                      (match Wire.get "type" (Wire.Map kvs) with
                       | Some (Wire.Keyword "rtc.exception/read-asset-failed") ->
                           let keep_missing () =
                             (match current_client repo with
                              | Some client -> broadcast_rtc_state client
                              | None -> ());
                             Db_worker_effect.pure ()
                           in
                           if not (Sync_state.with_graph_access published) then keep_missing ()
                           else
                             Db_worker_effect.catch
                               (download_remote_asset_if_missing repo graph_id asset_uuid at)
                               (fun download_error ->
                                  Worker_log.warn "db-sync/asset-download-recovery-failed"
                                    [ ("repo", repo); ("asset-uuid", asset_uuid)
                                    ; ("error", Printexc.to_string download_error) ];
                                  Db_worker_effect.pure false)
                             >>= fun restored ->
                             Sync_state.with_graph_access (fun () ->
                               (* The verified download already has matching metadata.
                                  A rebase can change the revision without replacing the queue row. *)
                               if restored && published () then complete () else keep_missing ())
                       | Some (Wire.Keyword "rtc.exception/upload-asset-failed") ->
                           Db_worker_effect.pure ()
                       | _ ->
                           Worker_log.error "db-sync/asset-upload-failed"
                             [ ("repo", repo); ("asset-uuid", asset_uuid)
                             ; ("error", Printexc.to_string e) ];
                           Db_worker_effect.pure ())
                  | _ ->
                      Worker_log.error "db-sync/asset-upload-failed"
                        [ ("repo", repo); ("asset-uuid", asset_uuid)
                        ; ("error", Printexc.to_string e) ];
                      Db_worker_effect.pure ()))
(* process-asset-ops! — pop-queue + 10 workers *)
let rec process_asset_ops repo (client : Sync_state.client)
    ~current_client ~broadcast_rtc_state : unit Db_worker_effect.t =
  let db = Sync_client_op.store repo in
  let asset_ops = Sync_client_op.queued_asset_ops db in
  match (client.Sync_state.graph_id, asset_ops) with
  | Some graph_id, _ :: _ ->
      let checksum_donor_candidates = make_checksum_donor_candidates () in
      let generation = !(client.conn_gen) in
      let queue = ref asset_ops in
      let rec worker () : unit Db_worker_effect.t =
        let next =
          Sync_state.with_graph_access (fun () ->
              match !queue with
              | asset_op :: rest when Option.exists (( == ) db) (Sync_state.client_ops_conn_opt repo) ->
                  queue := rest;
                  Some (process_asset_op repo graph_id db asset_op ~checksum_donor_candidates ~current_client ~broadcast_rtc_state)
              | _ -> None)
        in
        match next with
        | None -> Db_worker_effect.pure ()
        | Some upload ->
            Db_worker_effect.catch (upload >>= worker) (fun e ->
                Worker_log.error "db-sync/process-asset-op-loop-failed"
                  [ "repo", repo; "error", Printexc.to_string e ];
                Db_worker_effect.pure ())
      in
      let n = min 10 (List.length asset_ops) in
      Db_worker_effect.all (List.init n (fun _ -> worker ())) >>= fun _ ->
      let current () =
        !(client.conn_gen) = generation && Option.exists (( == ) client) (current_client repo)
      in
      Sync_state.with_graph_access (fun () ->
          if current () then
            schedule_upload_retry repo graph_id client generation (fun () ->
                if current () then
                  Sync_state.enqueue client.Sync_state.asset_queue (fun () ->
                      Sync_state.with_graph_access (fun () ->
                          if current () then
                            process_asset_ops repo client ~current_client ~broadcast_rtc_state
                          else Db_worker_effect.pure ()))));
      Db_worker_effect.pure ()
  | _ -> Db_worker_effect.pure ()

(* cljs enqueue-asset-task! — the single shared implementation;
   Sync_state.enqueue catches the previous tail so one failed task
   doesn't stall later enqueues. *)
let enqueue_asset_task (client : Sync_state.client)
    (task : unit -> unit Db_worker_effect.t) : unit =
  Sync_state.enqueue client.Sync_state.asset_queue task

let enqueue_asset_sync_impl repo (client : Sync_state.client) ~enqueue_asset_task
    ~current_client ~broadcast_rtc_state =
  let generation = !(client.conn_gen) in
  enqueue_asset_task client (fun () ->
      Sync_state.with_graph_access (fun () ->
          if !(client.conn_gen) = generation then
            process_asset_ops repo client ~current_client ~broadcast_rtc_state
          else Db_worker_effect.pure ()))

(* test hook — cljs tests rebind enqueue-asset-sync! (same convention as
   download_remote_asset_fn). *)
let enqueue_asset_sync_fn :
    (string -> Sync_state.client ->
     enqueue_asset_task:(Sync_state.client ->
                         (unit -> unit Db_worker_effect.t) -> unit) ->
     current_client:(string -> Sync_state.client option) ->
     broadcast_rtc_state:(Sync_state.client -> unit) -> unit) ref =
  ref enqueue_asset_sync_impl

let enqueue_asset_sync repo client ~enqueue_asset_task ~current_client
    ~broadcast_rtc_state =
  ignore
    (!enqueue_asset_sync_fn repo client ~enqueue_asset_task ~current_client
       ~broadcast_rtc_state
     : unit)

let auth_denied_error e =
  match exn_data_field "status" e with
  | Some (Wire.Int (401 | 403)) -> true
  | _ -> false

let download_retry_cooldown e =
  exn_data_field "retry-cooldown" e = Some (Wire.Bool true)

let log_request_asset_download_failed repo asset_uuid e =
  if not (auth_denied_error e) && not (download_retry_cooldown e) then
    Worker_log.error "db-sync/request-asset-download-failed"
    ([ ("repo", repo); ("asset-uuid", asset_uuid)
     ; ("error", Printexc.to_string e)
     ; ("cause", match exn_data_field "cause" e with
         | Some (Wire.String cause) -> cause | _ -> "") ]
     @ match exn_data_field "status" e with
       | Some (Wire.Int status) -> [ "status", string_of_int status ]
       | _ -> [])

let eager_remote_asset_download_owner () : bool =
  Sync_util.cli_node_owner () || Runtime_env.electron_owner ()

(* request-asset-download! *)
let request_asset_download repo asset_uuid ~current_client ~enqueue_asset_task
    ~broadcast_rtc_state =
  match current_client repo with
  | Some client ->
      (match client.Sync_state.graph_id with
       | Some graph_id ->
           let source = Worker_state.datascript_conn repo in
           enqueue_asset_task client (fun () ->
               Sync_state.with_graph_access (fun () ->
                 match source with
                 | Some conn when download_source_is_current repo source
                                  && Option.is_none (Sync_auth.asset_denial_status graph_id) ->
                     (match
                        entity (Conn.db conn)
                          (Lookup_ref ("block/uuid", Uuid asset_uuid))
                      with
                      | Some ent ->
                          let asset_type =
                            match Ldb.value ent "logseq.property.asset/type" with
                            | Some (String s) -> Some s
                            | _ -> None
                          in
                          (match asset_type with
                           | Some asset_type when asset_type <> ""
                               && Ldb.value ent "logseq.property.asset/remote-metadata" <> None ->
                               Db_worker_effect.catch
                                 (download_remote_asset_if_missing repo graph_id asset_uuid asset_type
                                  >>= fun downloaded ->
                                  Sync_state.with_graph_access (fun () ->
                                      if downloaded && download_source_is_current repo source then
                                        Option.iter broadcast_rtc_state (current_client repo));
                                  Db_worker_effect.pure ())
                                 (fun e ->
                                    log_request_asset_download_failed repo asset_uuid e;
                                    Db_worker_effect.error e)
                           | _ -> Db_worker_effect.pure ())
                      | None -> Db_worker_effect.pure ())
                 | _ -> Db_worker_effect.pure ()))
       | None -> ())
  | None -> ()

(* remote-asset-download-candidates — q query over the db *)
let remote_asset_download_candidates_q =
  "[:find ?e ?asset-uuid ?asset-type \
   :where \
   [?asset-class :db/ident :logseq.class/Asset] \
   [?e :block/tags ?asset-class] \
   [?e :block/uuid ?asset-uuid] \
   [?e :logseq.property.asset/type ?asset-type] \
   [?e :logseq.property.asset/remote-metadata]]"

let remote_asset_download_candidates db : (string * string) list =
  Ds_timed.q_string ~caller:__FUNCTION__ db remote_asset_download_candidates_q
  |> List.filter_map (fun row ->
         let eid =
           match List.hd row with
           | Result_entity eid -> Some eid
           | Result_value (Int64 eid) -> Datascript.Util.int64_to_int eid
           | _ -> None
         in
         match row, eid with
         | ( [ _; Result_value (Uuid asset_uuid)
             ; Result_value (String asset_type) ]
           , Some eid ) ->
             let external_url =
               datoms db Eavt ~e:eid ~a:"logseq.property.asset/external-url" ()
               |> Seq.exists (fun datom -> match datom.v with
                    | String url -> url <> ""
                    | _ -> false)
             in
             if external_url then None else Some (asset_uuid, asset_type)
         | _ -> None)
  |> List.sort (fun (a, _) (b, _) -> compare a b)

(* download-remote-assets-if-missing! *)
let download_asset_batch ~parallelism repo graph_id candidates :
    Wire.t Db_worker_effect.t =
  (* cljs: filter -> distinct -> (sort-by (juxt uuid type)) —
     distinct preserves first-occurrence order, sort is stable *)
  let candidates =
    List.filter (fun (_, t) -> t <> "") candidates
    |> distinct |> List.sort compare
  in
  let queue = ref candidates in
  let pop () =
    match !queue with
    | [] -> None
    | _ when Option.is_some (Sync_auth.asset_denial_status graph_id) -> None
    | x :: rest -> queue := rest; Some x
  in
  let total = List.length candidates in
  let downloaded = ref 0 in
  let skipped_existing = ref 0 in
  let failed = ref 0 in
  let auth_denied = ref false in
  let source = Worker_state.datascript_conn repo in
  let rec worker () : unit Db_worker_effect.t =
    match pop () with
    | Some (asset_uuid, asset_type) ->
        Db_worker_effect.catch
          (Sync_state.with_graph_access (fun () ->
               if download_source_is_current repo source then
                 download_remote_asset_if_missing repo graph_id asset_uuid asset_type
               else Db_worker_effect.error (download_target_changed ()))
           >>= fun did_download ->
           if did_download then incr downloaded else incr skipped_existing;
           Db_worker_effect.pure ())
          (fun e ->
             incr failed;
             if auth_denied_error e then auth_denied := true;
             log_request_asset_download_failed repo asset_uuid e;
             Db_worker_effect.pure ())
        >>= worker
    | None -> Db_worker_effect.pure ()
  in
  let n = min parallelism total in
  Db_worker_effect.all (List.init n (fun _ -> worker ())) >>= fun _ ->
  let unattempted = List.length !queue in
  (* The journal cursor has advanced. Reuse the durable missing-file scan
     so a later hello can finish the batch without replaying transactions. *)
  if !auth_denied || unattempted > 0 then
    Sync_state.with_graph_access (fun () ->
        if eager_remote_asset_download_owner ()
           && download_source_is_current repo source
           && Sync_state.has_client_ops_conn repo
           && Sync_util.get_graph_id repo = Some graph_id
        then Sync_client_op.mark_snapshot_assets_pending repo graph_id);
  Db_worker_effect.pure
    (Wire.Map
       [ Wire.Keyword "total", Wire.Int total
       ; Wire.Keyword "downloaded", Wire.Int !downloaded
       ; Wire.Keyword "skipped-existing", Wire.Int !skipped_existing
       ; Wire.Keyword "failed", Wire.Int (!failed + unattempted) ])

let download_remote_assets_if_missing_impl repo graph_id candidates =
  download_asset_batch ~parallelism:remote_asset_download_parallelism
    repo graph_id candidates

let remote_asset_download_candidates_for_eids db eids =
  List.filter_map
    (fun eid ->
       Option.bind (entity db (Entity_id eid)) (fun asset ->
           match Ldb.value asset "block/uuid", Ldb.value asset "logseq.property.asset/type" with
           | Some (Uuid uuid), Some (String typ) -> Some (uuid, typ)
           | _ -> None))
    eids
  |> distinct

(* remote-asset-download-candidates-in-tx *)
let remote_asset_download_candidates_in_tx db (tx_data : datom list)
    : (string * string) list =
  List.filter_map
    (fun (d : datom) ->
       if d.a = "logseq.property.asset/remote-metadata" && d.added then Some d.e
       else None)
    tx_data
  |> remote_asset_download_candidates_for_eids db

(* download-remote-assets-if-missing! — rebindable like
   download_remote_asset_fn so tests can stub the download path. *)
let download_remote_assets_if_missing_fn =
  ref download_remote_assets_if_missing_impl

let download_remote_assets_if_missing repo graph_id candidates =
  !download_remote_assets_if_missing_fn repo graph_id candidates

(* download-missing-remote-assets! *)
let download_missing_remote_assets_impl repo graph_id : Wire.t Db_worker_effect.t =
  let candidates = Sync_state.with_graph_access (fun () ->
      Option.map (fun conn -> remote_asset_download_candidates (Conn.db conn))
        (Worker_state.datascript_conn repo)) in
  match candidates with
  | Some candidates -> download_asset_batch ~parallelism:4 repo graph_id candidates
  | None ->
      Db_worker_effect.error
        (Sync_util.ex_info "datascript connection not found"
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "graph-id", Wire.String graph_id ])

let download_missing_remote_assets_fn =
  ref download_missing_remote_assets_impl

let download_missing_remote_assets repo graph_id =
  !download_missing_remote_assets_fn repo graph_id

let snapshot_asset_downloads = Hashtbl.create 4

let resume_pending_snapshot_assets repo graph_id =
  let key = repo, graph_id in
  let reserved = Sync_state.with_graph_access (fun () ->
      if not (eager_remote_asset_download_owner ()) || graph_id = ""
         || not (Sync_state.has_client_ops_conn repo)
         || Option.is_some (Sync_auth.asset_denial_status graph_id)
         || Hashtbl.mem snapshot_asset_downloads key
         || Sync_client_op.pending_snapshot_assets repo <> Some graph_id
      then false
      else (Hashtbl.add snapshot_asset_downloads key (); true))
  in
  if reserved then
    ignore (Timers.set_timeout 0 (fun () ->
        Db_worker_effect.async (fun () ->
            let download =
              Db_worker_effect.pure () >>= fun () ->
              download_missing_remote_assets repo graph_id >>= fun result ->
              Sync_state.with_graph_access (fun () ->
                  if Wire.get "failed" result = Some (Wire.Int 0)
                     && Sync_state.has_client_ops_conn repo
                  then Sync_client_op.clear_pending_snapshot_assets repo graph_id);
              Db_worker_effect.pure ()
            in
            Db_worker_effect.finally
              (Db_worker_effect.catch download (fun error ->
                   Worker_log.warn "db-sync/background-asset-download-failed"
                     [ "repo", repo; "error", Printexc.to_string error ];
                   Db_worker_effect.pure ()))
              (fun () ->
                 Sync_state.with_graph_access (fun () ->
                     Hashtbl.remove snapshot_asset_downloads key);
                 Db_worker_effect.pure ()))))
