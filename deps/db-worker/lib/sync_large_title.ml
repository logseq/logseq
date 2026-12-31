(* frontend.worker.sync.large-title — offload/rehydrate of block titles
   larger than 4k to the remote asset store. *)

open Datascript
open Db_worker_effect.Infix

module Int_set = Set.Make (Int)

let large_title_asset_type = "txt"
let large_title_object_attr = Db_sync_checksum.large_title_object_attr

let large_title (v : value) : bool =
  match v with
  | String title -> Db_sync_checksum.oversized_title title
  | _ -> false

let large_title_datom (d : datom) : bool =
  d.a = "block/title" && large_title d.v

(* assoc-datom-value — tx item vector [op e a v rest...] *)
let assoc_datom_value (item : Wire.t) (new_value : Wire.t) : Wire.t =
  match item with
  | Wire.Array l | Wire.List l ->
      (match l with
       | op :: e :: a :: _v :: others ->
           Wire.Array (op :: e :: a :: new_value :: others)
       | _ -> item)
  | _ -> item

let large_title_object asset_uuid asset_type : value =
  Map
    [ Keyword "asset-uuid", String asset_uuid
    ; Keyword "asset-type", String asset_type ]

let large_title_object_wire asset_uuid asset_type : Wire.t =
  Wire.Map
    [ Wire.Keyword "asset-uuid", Wire.String asset_uuid
    ; Wire.Keyword "asset-type", Wire.String asset_type ]

let large_title_object_wire_of (v : Wire.t) : Wire.t option =
  match v with
  | Wire.Map _ ->
      (match (Wire.get "asset-uuid" v, Wire.get "asset-type" v) with
       | Some (Wire.String _), Some (Wire.String _) -> Some v
       | _ -> None)
  | _ -> None

let large_title_object_value (v : value) : bool =
  match v with
  | Map kvs ->
      let get k =
        match List.assoc_opt (Keyword k) kvs with
        | Some (String _) -> true
        | _ -> false
      in
      get "asset-uuid" && get "asset-type"
  | _ -> false

let value_attr (v : value) (a : string) : value option =
  match v with
  | Map kvs -> List.assoc_opt (Keyword a) kvs
  | _ -> None

let large_title_object_datoms (db : db) : datom Seq.t =
  datoms db Aevt ~a:large_title_object_attr ()

(* Both snapshot and incremental uploads emit an explicit empty title.
   A missing title can be a deletion whose object removal is still in flight. *)
let has_title_placeholder db eid =
  match Db_sync_checksum.first_datom_v db eid "block/title" with
  | Some (String "") -> true
  | _ -> false

(* A replacement download can be interrupted after the object datom lands.
   Its object row is then newer than the stale hydrated title row, while a
   successful hydration writes the title after the object. *)
let needs_title_download db eid object_tx =
  match find_datom db Eavt ~e:eid ~a:"block/title" () with
  | Some (title_datom : datom) ->
      (match title_datom.v with
       | String "" -> true
       | String _ as title -> large_title title && object_tx > title_datom.tx
       | _ -> false)
  | None -> false

let find_large_title_object_eid (db : db) (obj : value) : entity_id option =
  (* cljs (= obj (:v datom)) — map equality is entry-order-insensitive,
     so compare normalized values *)
  let obj' = Util.normalize_value obj in
  large_title_object_datoms db
  |> Seq.find_map (fun (d : datom) ->
         if Util.value_equal (Util.normalize_value d.v) obj' then Some d.e
         else None)

let resolve_large_title_item_eid (db : db) ~(e : Wire.t) ~(obj : value)
    : entity_id option =
  (* cljs (number? e) — ints and floats both *)
  match e with
  | Wire.Int n -> Some n
  | Wire.Int64 n -> Some (Int64.to_int n)
  | Wire.Float f -> Some (int_of_float f)
  | _ ->
      (* cljs (some-> (d/entity db e) :db/id) — d/entity resolves through
         its guarded entid: non-resolvable refs (tempids, strings) yield
         nil so resolution falls back to the object lookup; only true
         entid violations (malformed lookup-refs) propagate *)
      (match Datascript.entity db (Ds_wire.entity_ref_of_transit e) with
       | Some ent -> Some ent.id
       | None -> find_large_title_object_eid db obj)

(* asset-url — shared with sync-assets *)
let asset_url base graph_id asset_uuid asset_type =
  Printf.sprintf "%s/assets/%s/%s.%s" base graph_id asset_uuid asset_type

let check_asset_access repo graph_id =
  match Sync_auth.asset_denial_status graph_id with
  | None -> Db_worker_effect.pure ()
  | Some status ->
      Db_worker_effect.error (Sync_util.ex_info "Asset transfer paused"
        [ Wire.Keyword "repo", Wire.String repo; Wire.Keyword "status", Wire.Int status ])

(* upload-large-title! — PUT text/plain; returns the object map *)
let upload_large_title ~repo ~graph_id ~title ~(aes_key : Wire.t)
    ~(http_base : string)
    ~(auth_headers : (string * string) list) : Wire.t Db_worker_effect.t =
  if http_base = "" then
    Sync_util.fail_fast "db-sync/missing-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "http-base" ]);
  if graph_id = "" then
    Sync_util.fail_fast "db-sync/missing-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "graph-id" ]);
  check_asset_access repo graph_id >>= fun () ->
  let credential = Sync_util.auth_token () in
  let asset_uuid = Uuid_gen.uuid () in
  let url = asset_url http_base graph_id asset_uuid large_title_asset_type in
  (match aes_key with
   | Wire.Nil -> Db_worker_effect.pure title
   | _ ->
       Sync_deps.require "encrypt_text_value" Sync_deps.encrypt_text_value
         aes_key title)
  >>= fun payload ->
  Http.send
    { Http.url
    ; method_ = "PUT"
    ; headers =
        ("content-type", "text/plain; charset=utf-8")
        :: ("x-amz-meta-type", large_title_asset_type)
           :: auth_headers
    ; body = Some payload }
  >>= fun (resp : Http.response) ->
  Sync_auth.note_asset_status graph_id credential resp.status;
  if resp.status >= 200 && resp.status < 300 then
    let object_ref = large_title_object_wire asset_uuid large_title_asset_type in
    let object_ref =
      if aes_key = Wire.Nil then
        Wire.Map
          ((Wire.Keyword "title-checksum", Wire.String (Db_sync_checksum.title_checksum title))
           :: Wire.as_map object_ref)
      else object_ref
    in
    Db_worker_effect.pure object_ref
  else
    Sync_util.fail_fast "db-sync/large-title-upload-failed"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "status", Wire.Int resp.status ])

(* download-large-title! — GET; returns the plain-text title *)
let download_large_title ~repo ~graph_id ~(obj : Wire.t)
    ~(aes_key : Wire.t) ~(http_base : string)
    ~(auth_headers : (string * string) list) : string Db_worker_effect.t =
  if http_base = "" then
    Sync_util.fail_fast "db-sync/missing-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "http-base" ]);
  if graph_id = "" then
    Sync_util.fail_fast "db-sync/missing-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "graph-id" ]);
  check_asset_access repo graph_id >>= fun () ->
  let credential = Sync_util.auth_token () in
  let asset_uuid =
    match Wire.get "asset-uuid" obj with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  let asset_type =
    match Wire.get "asset-type" obj with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  let url = asset_url http_base graph_id asset_uuid asset_type in
  let status_failed status =
    status < 200 || status >= 300
  in
  let download_failed status =
    Sync_util.fail_fast "db-sync/large-title-download-failed"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "status", Wire.Int status ])
  in
  (match aes_key with
   | Wire.Nil ->
       (* Plain-text title: fetch decodes the utf-8 body to text. *)
       Http.send
         { Http.url; method_ = "GET"; headers = auth_headers; body = None }
       >>= fun (resp : Http.response) ->
       Sync_auth.note_asset_status graph_id credential resp.status;
       if status_failed resp.status then download_failed resp.status
       else Db_worker_effect.pure resp.body
   | _ ->
       (* Encrypted payload must stay raw bytes for decryption. *)
       Http_bytes.send
         { Http_bytes.url
         ; method_ = "GET"
         ; headers = auth_headers
         ; body = None }
       >>= fun (resp : Http_bytes.response) ->
       Sync_auth.note_asset_status graph_id credential resp.status;
       if status_failed resp.status then download_failed resp.status
       else
         let payload_str = resp.body in
         Db_worker_effect.catch
           (Sync_deps.require "decrypt_text_value"
              Sync_deps.decrypt_text_value aes_key payload_str)
           (fun _ -> Db_worker_effect.pure payload_str))

(* offload-large-titles — tx item vectors in; placeholder + object datom out *)
let offload_large_titles (tx_data : Wire.t list)
    ~(upload_fn : string -> Wire.t Db_worker_effect.t) : Wire.t list Db_worker_effect.t =
  let rec loop acc remaining : Wire.t list Db_worker_effect.t =
    match remaining with
    | [] -> Db_worker_effect.pure (List.rev acc)
    | item :: rest -> (
        match item with
        | Wire.Array l | Wire.List l -> (
            match l with
            | op :: e :: a :: (Wire.String title as v) :: _
              when op = Wire.Keyword "db/add"
                   && a = Wire.Keyword "block/title"
                   && Db_sync_checksum.oversized_title title ->
                ignore v;
                upload_fn title >>= fun obj ->
                let placeholder = assoc_datom_value item (Wire.String "") in
                let obj_datom =
                  Wire.Array
                    [ Wire.Keyword "db/add"; e
                    ; Wire.Keyword large_title_object_attr; obj ]
                in
                loop (obj_datom :: placeholder :: acc) rest
            | _ -> loop (item :: acc) rest)
        | _ -> loop (item :: acc) rest)
  in
  loop [] tx_data

(* Do not dispatch an entire graph's titles before the first response. *)
let download_title_batches ~graph_id ~is_current download items =
  (* Finish unrelated titles even if one file is missing. *)
  let attempt item =
    Db_worker_effect.catch
      (Db_worker_effect.map (fun () -> None) (download item))
      (fun error ->
         if Option.is_some (Sync_auth.asset_denial_status graph_id) then
           Db_worker_effect.error error
         else Db_worker_effect.pure (Some error))
  in
  let rec loop failure remaining =
    Sync_state.with_graph_access (fun () ->
        if remaining = [] || not (is_current ()) then
          match failure with
          | None -> Db_worker_effect.pure ()
          | Some error -> Db_worker_effect.error error
        else
          Db_worker_effect.all (List.map attempt (List.take 10 remaining))
          >>= fun errors ->
          let failure = match failure with
            | Some _ -> failure
            | None -> List.find_map Fun.id errors in
          loop failure (List.drop 10 remaining))
  in
  loop None items

(* rehydrate-large-titles! *)
let rehydrate_large_titles ?(is_current = fun () -> true) repo ~(graph_id : string option)
    ~(tx_data : Wire.t list option)
    ~(download_fn : repo:string -> graph_id:string -> obj:Wire.t ->
       aes_key:Wire.t -> string Db_worker_effect.t)
    ~(graph_e2ee : unit -> bool)
    ~(ensure_graph_aes_key : graph_id:string -> Wire.t Db_worker_effect.t)
    ~(conn : conn option)
    : unit Db_worker_effect.t =
  match conn with
  | None -> Db_worker_effect.pure ()
  | Some conn -> (
      let graph_id =
        match graph_id with
        | Some g -> g
        | None -> Option.value (Sync_util.get_graph_id repo) ~default:""
      in
      let items =
        match tx_data with
        | Some txs ->
            List.filter_map
              (fun item ->
                 match item with
                 | Wire.Array (op :: e :: a :: obj :: _)
                 | Wire.List (op :: e :: a :: obj :: _)
                   when op = Wire.Keyword "db/add"
                        && a = Wire.Keyword large_title_object_attr -> (
                     match large_title_object_wire_of obj with
                     | Some _ -> Some (e, obj)
                     | None -> None)
                 | _ -> None)
              txs
            (* cljs distinct — first-occurrence order *)
            |> Sync_state.distinct_by Fun.id
        | None ->
            let confirmed = Option.value (Sync_state.confirmed_conn repo) ~default:conn in
            let confirmed_db = Conn.db confirmed in
            large_title_object_datoms confirmed_db
            |> Seq.filter (fun (d : datom) -> needs_title_download confirmed_db d.e d.tx)
            |> Seq.filter_map (fun (d : datom) ->
                   let obj_wire = Ds_wire.transit_of_value d.v in
                   match large_title_object_wire_of obj_wire with
                   | Some _ -> Some (Wire.Int d.e, obj_wire)
                   | None -> None)
            |> List.of_seq |> Sync_state.distinct_by Fun.id
      in
      match items with
      | [] -> Db_worker_effect.pure ()
      | _ ->
          (if graph_e2ee () then
             ensure_graph_aes_key ~graph_id >>= fun k ->
             (match k with
              | Wire.Nil ->
                  Sync_util.fail_fast "db-sync/missing-field"
                    (Wire.Map
                       [ Wire.Keyword "repo", Wire.String repo
                       ; Wire.Keyword "field", Wire.Keyword "aes-key" ])
              | _ -> Db_worker_effect.pure k)
           else Db_worker_effect.pure Wire.Nil)
          >>= fun aes_key ->
          download_title_batches ~graph_id ~is_current
               (fun (e, obj_wire) ->
                  let obj_value = Util.normalize_value (Ds_wire.value_of_transit obj_wire) in
                  (* eids must resolve on the conn the title lands on: a
                     pending-created entity's display eid is unallocated
                     on the server conn — writing there would
                     materialize a phantom entity (or, worse, hit an
                     eid a server entity took later). *)
                  let confirmed_db =
                    match Sync_state.confirmed_conn repo with
                    | Some c -> Conn.db c
                    | None -> Conn.db conn
                  in
                  let resolve_on (d : db) : int option =
                    match e with
                    | Wire.Int n -> (
                        match Datascript.entity d (Entity_id n) with
                        | Some _ -> Some n
                        | None -> None)
                    | _ ->
                        resolve_large_title_item_eid d ~e ~obj:obj_value
                  in
                  let eid, server_writes =
                    match resolve_on confirmed_db with
                    | Some eid -> (Some eid, true)
                    | None ->
                        (* display-only entity — the rehydrate belongs
                           to the projection alone *)
                        (resolve_on (Conn.db conn), false)
                  in
                  match eid with
                  | None ->
                      (* Journal rows commit before enrichment; a delete can
                         remove the entity before its download starts. *)
                      Db_worker_effect.pure ()
                  | Some _ ->
                      let targets =
                        match server_writes, Sync_state.server_conn repo with
                        | true, Some confirmed -> [ confirmed, true; conn, false ]
                        | _ -> [ conn, false ]
                      in
                      let title_string db eid =
                        match Db_sync_checksum.first_datom_v db eid "block/title" with
                        | Some (String title) -> Some title
                        | _ -> None
                      in
                      (* A replacement object can arrive while the confirmed
                         conn still holds the previous hydrated title. That
                         value is stale server state, not a local edit. The
                         confirmed conn is eligible while it still has the
                         placeholder or another oversized title; a small
                         inline title is newer authoritative content whose
                         object removal can arrive in a later journal chunk.
                         The display projection only inherits the download
                         when it still has the same pre-download server
                         value; a different value may be an unsynced local
                         edit. *)
                      let previous_large_title =
                        List.find_map
                          (fun (target, is_server) ->
                             if not is_server then None
                             else
                               let db = Conn.db target in
                               match Option.bind (resolve_on db) (title_string db) with
                               | Some title when Db_sync_checksum.oversized_title title -> Some title
                               | _ -> None)
                          targets
                      in
                      let rehydratable (target, is_server) =
                        let db = Conn.db target in
                        Option.bind (resolve_on db) (fun eid ->
                            let object_matches =
                              Option.exists
                                (fun current -> Util.value_equal (Util.normalize_value current) obj_value)
                                (Db_sync_checksum.first_datom_v db eid large_title_object_attr)
                            in
                            let display_matches_server =
                              not is_server &&
                              match previous_large_title, title_string db eid with
                              | Some before, Some current -> before = current
                              | _ -> false
                            in
                            let server_has_large_title =
                              is_server
                              &&
                              match title_string db eid with
                              | Some title -> Db_sync_checksum.oversized_title title
                              | None -> false
                            in
                            if object_matches
                               && (has_title_placeholder db eid
                                   || display_matches_server
                                   || server_has_large_title)
                            then Some eid
                            else None)
                      in
                      if not (List.exists (fun target -> Option.is_some (rehydratable target)) targets)
                      then Db_worker_effect.pure ()
                      else
                        download_fn ~repo ~graph_id ~obj:obj_wire ~aes_key
                        >>= fun title ->
                        Sync_state.with_graph_access (fun () ->
                            if is_current () then begin
                              (match value_attr obj_value "title-checksum" with
                               | Some (String expected) when Db_sync_checksum.title_checksum title <> expected ->
                                   Sync_util.fail_fast "db-sync/large-title-checksum-mismatch"
                                     (Wire.kw_map [ "repo", Wire.String repo; "obj", obj_wire ])
                               | _ -> ());
                              (* Recheck eligibility after the network request. *)
                              List.iter (fun target ->
                                  Option.iter (fun eid ->
                                      ignore (Db_transact.transact (fst target)
                                        [ Wire.Array [ Wire.Keyword "db/add"; Wire.Int eid
                                                     ; Wire.Keyword "block/title"; Wire.String title ] ]
                                        [ "rtc-tx?", Bool true; "persist-op?", Bool false
                                        ; "op", Keyword "large-title-rehydrate" ]))
                                    (rehydratable target))
                                targets
                            end);
                        Db_worker_effect.pure ())
               items)

(* offload-large-titles-in-datoms-batch — datoms -> datoms; cljs derives
   offloaded-title-eids from the large-title datoms when not supplied *)
let offload_large_titles_in_datoms_batch repo graph_id
    (datoms : datom list) ~(aes_key : Wire.t)
    ~(upload_fn : repo:string -> graph_id:string -> title:string ->
       aes_key:Wire.t -> Wire.t Db_worker_effect.t)
    ?(offloaded_title_eids : int list option) () :
    datom list Db_worker_effect.t =
  let offloaded_title_eids =
    match offloaded_title_eids with
    | Some ids -> ids
    | None ->
        List.filter_map
          (fun (d : datom) -> if large_title_datom d then Some d.e else None)
          datoms
  in
  let eid_set =
    List.fold_left (fun s e -> Int_set.add e s) Int_set.empty
      offloaded_title_eids
  in
  let upload title : Wire.t Db_worker_effect.t =
    upload_fn ~repo ~graph_id ~title ~aes_key
  in
  let rec loop acc remaining : datom list Db_worker_effect.t =
    match remaining with
    | [] -> Db_worker_effect.pure (List.rev acc)
    | (d : datom) :: rest -> (
        if large_title_datom d then
          (match d.v with
           | String title ->
               upload title >>= fun obj ->
               let obj_v = Ds_wire.value_of_transit obj in
               let placeholder = { d with v = String "" } in
               let obj_datom =
                 { d with a = large_title_object_attr; v = obj_v }
               in
               loop (obj_datom :: placeholder :: acc) rest
           | _ -> loop (d :: acc) rest)
        else if d.a = large_title_object_attr
                && Int_set.mem d.e eid_set then
          loop acc rest
        else loop (d :: acc) rest)
  in
  loop [] datoms

(* process-upload-datoms-in-batches! — streams the seq so the whole
   index never materializes as one list *)
let process_upload_datoms_in_batches (datoms : 'a Seq.t) ~total
    ~batch_size ~(process_batch : 'a list -> unit Db_worker_effect.t)
    ~(progress : int -> int -> unit) : unit Db_worker_effect.t =
  let remaining = ref datoms in
  let processed = ref 0 in
  let done_task, done_resolver = Db_worker_effect.wait () in
  (* flat step driver — see stream_snapshot_row_batches *)
  let rec step () : unit =
    let rec take acc s n =
      if n >= batch_size then (List.rev acc, s)
      else
        match s () with
        | Seq.Nil -> (List.rev acc, Seq.empty)
        | Seq.Cons (x, s') -> take (x :: acc) s' (n + 1)
    in
    match take [] !remaining 0 with
    | [], _ -> Db_worker_effect.wakeup done_resolver ()
    | batch, rest ->
        remaining := rest;
        processed := !processed + List.length batch;
        Db_worker_effect.on_any
          (process_batch batch
           >>= fun () ->
           progress !processed total;
           Db_worker_effect.sleep 0.)
          (fun () -> step ())
          (fun e -> Db_worker_effect.reject done_resolver e)
  in
  step ();
  done_task

(* rehydrate-large-titles-from-db! *)
let rehydrate_large_titles_from_db repo graph_id
    ~(rehydrate : tx_data:Wire.t list -> graph_id:string ->
        unit Db_worker_effect.t) : unit Db_worker_effect.t =
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure ()
  | Some conn ->
      let tx_data =
        large_title_object_datoms (Conn.db conn)
        |> Seq.map (fun (d : datom) ->
               Wire.Array
                 [ Wire.Keyword "db/add"; Wire.Int d.e
                 ; Wire.Keyword large_title_object_attr
                 ; Ds_wire.transit_of_value d.v ])
        |> List.of_seq
      in
      (match tx_data with
       | [] -> Db_worker_effect.pure ()
       | _ -> rehydrate ~tx_data ~graph_id)
