(* Browser asset file store — window.pfs (lightning-fs) installed by
   Worker_client.set_worker_fs. Path convention mirrors cljs
   memory-fs + deps/db-worker/runtime/melange/asset_store.ml:
   /<graph-sans-logseq_db_>/assets/<name>. *)

open Promise_ext
type pfs = Platform.pfs

external window_pfs : pfs Js.Undefined.t = "pfs" [@@mel.scope "window"]

type pfs_stat_result = {
  type_ : string [@mel.as "type"];
}

external pfs_stat
  :  pfs
  -> string
  -> pfs_stat_result Js.Promise.t = "stat"
  [@@mel.send]

external pfs_read
  :  pfs
  -> string
  -> Js.Typed_array.Uint8Array.t Js.Promise.t = "readFile" [@@mel.send]

external pfs_unlink : pfs -> string -> unit Js.Promise.t = "unlink"
  [@@mel.send]

external pfs_readdir
  : pfs -> string -> string array Js.Promise.t = "readdir"
  [@@mel.send]

(* MagicPortal forwards LightningFS errors as "CODE: /path" strings. *)
external error_value : Js.Promise.error -> Js.Json.t = "%identity"

external crypto_subtle : Js.Json.t = "subtle" [@@mel.scope "crypto"]

external subtle_digest
  :  Js.Json.t
  -> string
  -> Js.Typed_array.ArrayBuffer.t
  -> Js.Typed_array.ArrayBuffer.t Js.Promise.t = "digest" [@@mel.send]

external u8_buffer : Js.Typed_array.Uint8Array.t -> Js.Typed_array.ArrayBuffer.t
  = "buffer" [@@mel.get]

let utf8_bytes text =
  Ui_text.of_string_lossy text |> Moji.Utf8.encode |> Bytes.unsafe_to_string
  |> Str_util.binary_to_u8

external upload_source : Js.Typed_array.Uint8Array.t -> Fetch.bufferSource
  = "%identity"

let upload_body data = Fetch.BodyInit.makeWithBufferSource (upload_source data)

type bitmap
type canvas
type canvas_context

external create_bitmap :
  Webapi.Blob.t -> Js.Json.t -> bitmap Js.Promise.t = "createImageBitmap"
external bitmap_width : bitmap -> int = "width" [@@mel.get]
external bitmap_height : bitmap -> int = "height" [@@mel.get]
external close_bitmap : bitmap -> unit = "close" [@@mel.send]
external create_canvas : string -> canvas = "createElement"
  [@@mel.scope "document"]
external set_canvas_width : canvas -> int -> unit = "width" [@@mel.set]
external set_canvas_height : canvas -> int -> unit = "height" [@@mel.set]
external canvas_context : canvas -> string -> canvas_context Js.Nullable.t = "getContext"
  [@@mel.send]
external set_smoothing_quality : canvas_context -> string -> unit = "imageSmoothingQuality"
  [@@mel.set]
external draw_bitmap : canvas_context -> bitmap -> int -> int -> int -> int -> unit
  = "drawImage" [@@mel.send]
external encode_canvas :
  canvas -> (Webapi.Blob.t Js.Nullable.t -> unit) -> string -> float -> unit = "toBlob"
  [@@mel.send]
external blob_buffer : Webapi.Blob.t -> Js.Typed_array.ArrayBuffer.t Js.Promise.t
  = "arrayBuffer" [@@mel.send]

let publish_image_variants ~mime data =
  let blob = Web_dom.make_blob [| data |]
      (Web_dom.json_props ["type", Js.Json.string mime]) in
  let render bitmap size =
    let width = bitmap_width bitmap and height = bitmap_height bitmap in
    let scale = min 1. (float_of_int size /. float_of_int (max width height)) in
    let dimension n = max 1 (int_of_float (Float.round (float_of_int n *. scale))) in
    let width = dimension width and height = dimension height in
    let canvas = create_canvas "canvas" in
    set_canvas_width canvas width;
    set_canvas_height canvas height;
    match Js.Nullable.toOption (canvas_context canvas "2d") with
    | None -> Js.Promise.resolve None
    | Some ctx ->
        set_smoothing_quality ctx "high";
        draw_bitmap ctx bitmap 0 0 width height;
        let* blob = Js.Promise.make (fun ~resolve ~reject:_ ->
            encode_canvas canvas (fun blob -> resolve (Js.Nullable.toOption blob) [@u]) mime 0.9) in
        match blob with
        | None -> Js.Promise.resolve None
        | Some blob ->
            let* buffer = blob_buffer blob in
            Js.Promise.resolve (Some (size, width, Js.Typed_array.Uint8Array.fromBuffer buffer ()))
  in
  (let* () = Js.Promise.resolve () in
   let* bitmap = create_bitmap blob (Web_dom.json_props ["imageOrientation", Js.Json.string "from-image"]) in
   let encoded = Fun.protect ~finally:(fun () -> close_bitmap bitmap)
       (fun () -> Array.map (render bitmap) [|1024; 1600|]) in
   let* results = Js.Promise.all encoded in
   Js.Promise.resolve (List.filter_map Fun.id (Array.to_list results)))
  |> Js.Promise.catch (fun _ -> Js.Promise.resolve [])

(* Browser graphs have no local filesystem path. *)
let sdk_graph_path repo = repo
let assets_dir repo = Browser_asset_path.dir (Browser_asset_path.graph_name repo)

let paths p repo name =
  let graphs () =
    let* response = Runtime.invoke "thread-api/list-db" [] in
    Js.Promise.resolve (List.map Browser_asset_path.graph_name (Decode.repos_of_list_db response))
  in
  let exists path =
    pfs_stat p path
    |> Js.Promise.then_ (fun _ -> Js.Promise.resolve true)
    |> Js.Promise.catch (fun error ->
      match Js.Json.decodeString (error_value error) with
      | Some message when message = "ENOENT: " ^ path -> Js.Promise.resolve false
      | _ -> Js.Promise.reject (Failure "Cannot inspect graph assets"))
  in
  Browser_asset_path.paths ~graphs ~exists repo name

let resolve p repo name = Browser_asset_path.unique (paths p repo name)

let cache_key repo name = repo, name
let url_cache = Hashtbl.create 17
let media_signals = Hashtbl.create 8
let pending_reads = Hashtbl.create 8

let invalidate key =
  Hashtbl.remove pending_reads key;
  match Hashtbl.find_opt url_cache key with
  | None -> ()
  | Some url ->
      Hashtbl.remove url_cache key;
      Webapi.Url.revokeObjectURL url

let clear_url ~repo ~name =
  let key = cache_key repo name in
  Hashtbl.remove media_signals key;
  invalidate key

let clear_repo_urls ~repo =
  let clear table =
    Hashtbl.filter_map_inplace
      (fun (owner, _) value -> if owner = repo then None else Some value) table
  in
  clear media_signals;
  clear pending_reads;
  Hashtbl.filter_map_inplace
    (fun (owner, _) url ->
      if owner <> repo then Some url
      else (Webapi.Url.revokeObjectURL url; None))
    url_cache

(* rewritten files must not keep serving their stale object URL —
   write_asset is the single funnel for asset writes, so invalidation
   lives here; asset_dom registers the hook to re-resolve mounted sigs *)
let on_asset_written : (repo:string -> name:string -> unit) ref =
  ref (fun ~repo:_ ~name:_ -> ())

let write_asset ~repo ~name ~u8 =
  match Js.Undefined.toOption window_pfs with
  | None ->
      Js.Promise.reject (Failure "window.pfs is not available")
  | Some p ->
      (* parent of the full path, not just the assets root: plugin asset
         files can live in subdirectories (boards/x.ext) *)
      let* file = resolve p repo name in
      let* () = Platform.pfs_ensure_dir p (Filename.dirname file) in
      let* () = Platform.pfs_write_file p file u8 in
      invalidate (cache_key repo name);
      !on_asset_written ~repo ~name;
      Js.Promise.resolve ()

let desktop_assets repo args =
  let request = Transit.to_string (Wire.Array (Wire.String repo :: args)) in
  let* result = Lui_web_desktop.invoke Desktop_commands.assets request in
  match result with
  | Ok response -> Js.Promise.resolve (Transit.of_string response)
  | Error error -> Js.Promise.reject (Failure error.Lui_command.message)

let validate_restore_paths ~repo paths =
  if paths <> [] && Lui_web_desktop.available () then
    let* _ = desktop_assets repo [Wire.Array (List.map (fun path -> Wire.String path) paths)] in
    Js.Promise.resolve ()
  else Js.Promise.resolve ()

let write_asset_path ~repo ~path ~u8 =
  if not (Str_util.valid_relative_path path) then
    Js.Promise.reject (Invalid_argument "Invalid graph asset path")
  else if Lui_web_desktop.available () then
    let* _ = desktop_assets repo
        [Wire.String path; Wire.Binary (Bytes.to_string (Web_dom.u8_to_bytes u8))] in
    Js.Promise.resolve ()
  else write_asset ~repo ~name:path ~u8

(* directory listing inside the assets tree; [path] is assets-relative,
   "" lists the assets root. Rejects when the directory does not exist —
   callers treating absence as empty catch at the promise boundary *)
let list_assets ~repo ~path =
  match Js.Undefined.toOption window_pfs with
  | None -> Js.Promise.reject (Failure "window.pfs is not available")
  | Some p ->
      let* dirs = paths p repo path in
      let* entries = Js.Promise.all (Array.of_list (List.map (pfs_readdir p) dirs)) in
      Js.Promise.resolve (Array.to_list entries |> List.concat_map Array.to_list
                          |> List.sort_uniq String.compare |> Array.of_list)

let read_asset ~repo ~name =
  if Lui_web_desktop.available () then
    let* result = desktop_assets repo [Wire.String name] in
    match result with
    | Wire.Binary data -> Js.Promise.resolve (Str_util.binary_to_u8 data)
    | _ -> failwith "Invalid native asset"
  else match Js.Undefined.toOption window_pfs with
  | None -> Js.Promise.reject (Failure "window.pfs is not available")
  | Some p -> let* file = resolve p repo name in pfs_read p file

let backup_entries ~repo ~include_file =
  if Lui_web_desktop.available () then
    let* result = desktop_assets repo [] in
    match result with
    | Wire.Array entries ->
        Js.Promise.resolve (List.map (function
          | Wire.Array [Wire.String name; Wire.Binary data] -> name, data
          | _ -> failwith "Invalid native asset entry") entries
          |> List.filter (fun (name, _) -> include_file name))
    | _ -> failwith "Invalid native assets"
  else match Js.Undefined.toOption window_pfs with
  | None -> Js.Promise.reject (Failure "window.pfs is not available")
  | Some p ->
      let* dirs = paths p repo "" in
      let read_dir dir =
        let* missing =
          (let* stat = pfs_stat p dir in
           if stat.type_ = "dir" then Js.Promise.resolve false
           else Js.Promise.reject (Failure "Graph assets path is not a directory"))
          |> Js.Promise.catch (fun error ->
            match Js.Json.decodeString (error_value error) with
            | Some message when message = "ENOENT: " ^ dir -> Js.Promise.resolve true
            | _ ->
                Ui_services.log_error ("Could not inspect graph assets", error);
                Js.Promise.reject (Failure "Could not inspect graph assets"))
        in
        if missing then Js.Promise.resolve []
        else
          (* recursive walk: plugin asset files can live in subdirectories
             (whiteboards/x.excalidraw) and must be included in backups *)
          let rec collect rel =
            let full = if rel = "" then dir else dir ^ "/" ^ rel in
            let* names = pfs_readdir p full in
            Array.sort String.compare names;
            let* entries = Js.Promise.all (Array.map (fun name ->
                let child_rel = if rel = "" then name else rel ^ "/" ^ name in
                let* stat = pfs_stat p (dir ^ "/" ^ child_rel) in
                if stat.type_ = "file" && include_file ("assets/" ^ child_rel) then
                  let* data = pfs_read p (dir ^ "/" ^ child_rel) in
                  let payload = String.init (Js.Typed_array.Uint8Array.length data)
                      (fun i -> Char.chr (Js.Typed_array.Uint8Array.unsafe_get data i)) in
                  Js.Promise.resolve ["assets/" ^ child_rel, payload]
                else if stat.type_ = "dir" then collect child_rel
                else Js.Promise.resolve []) names)
            in
            Js.Promise.resolve (List.concat (Array.to_list entries))
          in
          collect ""
      in
      let* entries = Js.Promise.all (Array.of_list (List.map read_dir dirs)) in
      let entries = List.concat (Array.to_list entries) in
      let names = List.map fst entries in
      if List.length names <> List.length (List.sort_uniq String.compare names)
      then Js.Promise.reject (Failure "Conflicting backup asset paths")
      else Js.Promise.resolve entries

(* (repo,name) -> object URL, cached so re-renders reuse it; revoked when
   the rendered asset is invalidated or its file is deleted. *)

external finally : 'a Js.Promise.t -> (unit -> unit [@u]) -> 'a Js.Promise.t
  = "finally" [@@mel.send]

external make_url : Webapi.Blob.t -> string = "createObjectURL"
  [@@mel.scope "URL"]

let delete_asset ~repo ~name =
  match Js.Undefined.toOption window_pfs with
  | None -> Js.Promise.resolve ()
  | Some p ->
      clear_url ~repo ~name;
      let* file = resolve p repo name in
      pfs_unlink p file
      |> Js.Promise.catch (fun e ->
             Ui_services.log_error
               ("asset delete failed", file, e);
             Js.Promise.resolve ())

external response_buffer : Fetch.Response.t -> Js.arrayBuffer Js.Promise.t
  = "arrayBuffer" [@@mel.send]

let response_binary response =
  let* buffer = response_buffer response in
  Js.Promise.resolve (Web_dom.u8_of_buffer buffer)

let sha256_hex (u8 : Js.Typed_array.Uint8Array.t) : string Js.Promise.t =
  let* dig = subtle_digest crypto_subtle "SHA-256" (u8_buffer u8) in
  let d = Js.Typed_array.Uint8Array.fromBuffer dig () in
  let n = Js.Typed_array.Uint8Array.length d in
  let b = Buffer.create (n * 2) in
  for i = 0 to n - 1 do
    Printf.bprintf b "%02x"
      (Js.Typed_array.Uint8Array.unsafe_get d i)
  done;
  Js.Promise.resolve (Buffer.contents b)

(* resolved object URL for assets/<uuid>.<ext>; extension drives the Blob
   MIME so <img> can decode it *)
let object_url ~repo ~name ~mime : string Js.Promise.t =
  if Ui_services.env_publishing () then (
    let url = "assets/" ^ Ui_services.uri_encode_component name in
    Hashtbl.replace url_cache (cache_key repo name) url;
    Js.Promise.resolve url)
  else
  let k = cache_key repo name in
  match Hashtbl.find_opt url_cache k with
  | Some url -> Js.Promise.resolve url
  | None ->
      match Hashtbl.find_opt pending_reads k with
      | Some (_, pending) -> pending
      | None ->
          (* A late read must not repopulate a deleted or rewritten file. *)
          let token = ref () in
          let current () =
            match Hashtbl.find_opt pending_reads k with
            | Some (id, _) -> id == token
            | None -> false
          in
          let pending =
            finally (let* u8 = read_asset ~repo ~name in
             if not (current ()) then failwith "Asset read invalidated";
             let blob = Web_dom.make_blob [| u8 |]
                 (Web_dom.json_props [ "type", Js.Json.string mime ]) in
             let url = make_url blob in
             Hashtbl.replace url_cache k url;
             Js.Promise.resolve url)
              (fun [@u] () -> if current () then Hashtbl.remove pending_reads k)
          in
          Hashtbl.replace pending_reads k (token, pending);
          pending
