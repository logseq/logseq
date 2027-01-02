(* Native twin of assets/asset_dom.ml — asset blocks render through the
   "asset" logseq-* extension tag; the host side resolves the file and
   shows it. Upload flows route through the file-picker dom-event. *)

open Promise_ext

module S = Editor_state
module W = Wire

let dom = Logseq_el.el
let t = Lui_elements.spacer ~key:"asset-dom" []

(* ---------- file drop upload ---------- *)

(* Native source is real file paths (window drag & drop); bytes and the
   assets dir both live on the filesystem. Mirrors cljs
   db-based-save-assets!: write assets/<uuid>.<ext> then insert-blocks
   with the logseq.class/Asset tag. *)

let ext_of_name name =
  match String.rindex_opt name '.' with
  | Some i when i > 0 ->
      String.lowercase_ascii
        (String.sub name (i + 1) (String.length name - i - 1))
  | _ -> ""

let title_of_name name ext =
  let base = Filename.basename name in
  let n =
    if ext <> "" && String.length base > String.length ext + 1
    then String.sub base 0 (String.length base - String.length ext - 1)
    else base
  in
  if n = "image" then Printf.sprintf "%.0f" (Js.Date.now ()) else n

let asset_block_map ~block_id ~title ~ext ~size ~checksum =
  W.Map
    [ W.String "block/uuid", W.Uuid block_id
    ; W.String "block/title", W.String title
    ; W.String "logseq.property.asset/type", W.String ext
    ; W.String "logseq.property.asset/size", W.Int64 (Int64.of_int size)
    ; W.String "logseq.property.asset/checksum", W.String checksum
    ; W.String "block/tags", W.Array [ W.Keyword "logseq.class/Asset" ] ]

type prepared_asset = {
  size : int;
  checksum : string;
  stage : unit -> bool Js.Promise.t;
  write : name:string -> unit Js.Promise.t;
  repair : name:string -> bool Js.Promise.t;
  release : unit -> unit;
}

let staging_lock = Mutex.create ()
let staging_outputs = Hashtbl.create 8
let staging_stopped = ref false

let remove_staging_output path output =
  close_out_noerr output;
  try Sys.remove path with Sys_error _ -> ()

let release_staged_asset path =
  Mutex.protect staging_lock (fun () ->
    Option.iter (remove_staging_output path) (Hashtbl.find_opt staging_outputs path);
    Hashtbl.remove staging_outputs path)

let stop_staging () =
  Mutex.protect staging_lock (fun () ->
    staging_stopped := true;
    Hashtbl.iter remove_staging_output staging_outputs;
    Hashtbl.clear staging_outputs)

let () = at_exit stop_staging

let read_asset_input ?output input =
  let buffer = Bytes.create (64 * 1024) in
  let rec read size digest =
    let count = In_channel.input input buffer 0 (Bytes.length buffer) in
    if count = 0 then size, Digestif.SHA256.(to_hex (get digest))
    else (
      Option.iter (fun channel -> Out_channel.output channel buffer 0 count) output;
      read (size + count) (Digestif.SHA256.feed_bytes digest ~len:count buffer))
  in
  read 0 Digestif.SHA256.empty

let stage_asset ~repo write =
  let directory = Asset_store.asset_dir repo in
  Daemon_client.mkdir_p directory;
  let staged, output = Mutex.protect staging_lock (fun () ->
    if !staging_stopped then failwith "Asset staging has stopped";
    let path, output = Filename.open_temp_file ~temp_dir:directory
        ~mode:[Open_binary] ".asset-" ".tmp" in
    Hashtbl.add staging_outputs path output;
    path, output) in
  try
    let ready = write output in
    close_out output;
    if ready then Some staged
    else (release_staged_asset staged; None)
  with error ->
    release_staged_asset staged;
    raise error

let asset_io work =
  let promise, resolve, reject = Js.Promise.pending () in
  ignore (Thread.create (fun () ->
    let result = try Ok (work ()) with error -> Error error in
    Host.enqueue (fun () ->
      match result with Ok file -> resolve file | Error error -> reject error)) ());
  promise

let pending_uploads = Hashtbl.create 8

let with_upload_lock upload work =
  let repo = upload.Editor_actions.upload_repo in
  let directory = Filename.concat (Daemon_client.lifecycle_dir ())
      (Daemon_client.encode_graph repo) in
  let lock_path = Filename.concat directory "asset-import.lock" in
  let previous = match Hashtbl.find_opt pending_uploads lock_path with
    | Some previous -> previous
    | None -> Js.Promise.resolve () in
  let finished, signal, _ = Js.Promise.pending () in
  Hashtbl.replace pending_uploads lock_path finished;
  let finish () =
    (match Hashtbl.find_opt pending_uploads lock_path with
     | Some pending when pending == finished -> Hashtbl.remove pending_uploads lock_path
     | _ -> ());
    signal () in
  (* POSIX record locks are per process. Queue uploads within each window
     process as well as taking the shared lock across native windows. *)
  let run () =
    if not (Editor_actions.asset_upload_current upload) then Js.Promise.resolve ()
    else
      let* fd = asset_io (fun () ->
        Daemon_client.mkdir_p directory;
        let fd = Unix.openfile lock_path [Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC] 0o600 in
        try Unix.lockf fd Unix.F_LOCK 0; fd
        with error -> Unix.close fd; raise error) in
      let result = Js.Promise.then_ (fun () ->
        if Editor_actions.asset_upload_current upload then work ()
        else Js.Promise.resolve ()) (Js.Promise.resolve ()) in
      Js.Promise.chain result
        (fun () -> Unix.close fd; Js.Promise.resolve ())
        (fun error -> Unix.close fd; Js.Promise.reject error)
  in
  Js.Promise.chain (Js.Promise.then_ run previous)
    (fun () -> finish (); Js.Promise.resolve ())
    (fun error -> finish (); Js.Promise.reject error)

let matches_asset path size checksum =
  let stat = Unix.lstat path in
  stat.st_kind = Unix.S_REG && stat.st_size = size
  && In_channel.with_open_bin path (fun input -> read_asset_input input = (size, checksum))

let staged_asset ~repo ~size ~checksum prepare =
  let staged = ref None in
  let stage () =
    let* path = prepare () in
    staged := path;
    Js.Promise.resolve (Option.is_some path) in
  let release () =
    Option.iter release_staged_asset !staged;
    staged := None in
  let write ~name =
    let path = Option.get !staged in
    Mutex.protect staging_lock (fun () ->
      Unix.rename path (Asset_store.asset_path repo name);
      Hashtbl.remove staging_outputs path);
    staged := None;
    Js.Promise.resolve () in
  let repair ~name =
    let path = Option.get !staged and target = Asset_store.asset_path repo name in
    asset_io (fun () ->
      (* A database checksum can outlive a local edit. Never replace an existing file. *)
      Graph_assets.publish_staged_repair path target
        (fun () -> matches_asset target size checksum)) in
  {size; checksum; stage; write; repair; release}

let prepare_path_asset ~repo open_input =
  let read_input work =
    asset_io (fun () ->
      Option.bind (open_input ()) (fun input ->
        Fun.protect ~finally:(fun () -> close_in_noerr input)
          (fun () -> work input))) in
  let* metadata = read_input (fun input -> Some (read_asset_input input)) in
  Js.Promise.resolve (Option.map (fun ((size, checksum) as expected) ->
    staged_asset ~repo ~size ~checksum (fun () ->
      read_input (fun input ->
        stage_asset ~repo (fun output -> read_asset_input ~output input = expected)))) metadata)

let prepare_bytes ~repo read () =
  let* payload = read () in
  match payload with
  | None -> Js.Promise.resolve None
  | Some u8 ->
      let* checksum = Asset_store.sha256_hex u8 in
      Js.Promise.resolve (Some (staged_asset ~repo ~size:(Bytes.length u8) ~checksum
        (fun () -> asset_io (fun () ->
          stage_asset ~repo (fun output -> output_bytes output u8; true)))))

type pending_asset = { file : string; listeners : (unit -> unit) list }

let pending_assets : ((string * string), pending_asset) Hashtbl.t = Hashtbl.create 8

let local_asset_exists repo file =
  Sys.file_exists (Asset_store.asset_path repo file)

let on_asset_write_finish ~repo' ~asset_id =
  let key = repo', asset_id in
  let pending = Hashtbl.find_opt pending_assets key in
  Hashtbl.remove pending_assets key;
  Option.iter (fun pending -> List.iter (fun ready -> ready ()) pending.listeners) pending

let repair_duplicate upload asset uuid ext =
  let repo = upload.Editor_actions.upload_repo in
  let name = uuid ^ "." ^ ext in
  let target = Asset_store.asset_path repo name in
  let reuse matches =
    if matches then (
      Editor_actions.retry_asset_upload upload uuid;
      on_asset_write_finish ~repo':repo ~asset_id:uuid);
    Js.Promise.resolve true in
  let* existing = asset_io (fun () ->
      try Some (matches_asset target asset.size asset.checksum)
      with Unix.Unix_error (Unix.ENOENT, _, _) -> None) in
  match existing with
  | Some matches -> reuse matches
  | None ->
      Editor_actions.check_asset_upload upload;
      let* ready = asset.stage () in
      Editor_actions.check_asset_upload upload;
      if not ready then Js.Promise.resolve false
      else
        let* repaired = asset.repair ~name in
        asset.release ();
        reuse repaired

let prepare_asset_source ~upload ~seen ~retain (name, prepare) =
  Editor_actions.check_asset_upload upload;
  let repo = upload.Editor_actions.upload_repo in
  let ext = ext_of_name name in
  let title = title_of_name name ext in
  if ext = "" then begin
    Toast.error (I18n.tf "asset/invalid-ext-error" [ name ]);
    Js.Promise.resolve None
  end
  else
    let* prepared = prepare ~repo () in
    match prepared with
    | None -> Js.Promise.resolve None
    | Some asset ->
        retain asset;
        Editor_actions.check_asset_upload upload;
        let checksum = asset.checksum in
        if Hashtbl.mem seen checksum then Js.Promise.resolve (Some (`Duplicate checksum))
        else
          let* existing = Editor_actions.find_asset_by_checksum upload checksum in
          Editor_actions.check_asset_upload upload;
          match existing with
          | None ->
              let* ready = asset.stage () in
              Editor_actions.check_asset_upload upload;
              if not ready then Js.Promise.resolve None
              else (
                Hashtbl.add seen checksum ();
                Js.Promise.resolve (Some (`Asset (title, ext, asset))))
          | Some (uuid, previous_title, asset_type) ->
              let* reuse = match asset_type with
                | None | Some "" -> Js.Promise.resolve true
                | Some ext -> repair_duplicate upload asset uuid ext in
              Editor_actions.check_asset_upload upload;
              if not reuse then Js.Promise.resolve None
              else if Option.is_some upload.upload_property then
                Js.Promise.resolve (Some (`Existing uuid))
              else (
                Toast.warning (I18n.asset_already_exists previous_title uuid);
                Js.Promise.resolve None)

(* cljs db-based-save-assets! — target = edit block when it exists, else
   current page, else today's journal *)
let upload_sources ?upload sources =
  let upload = match upload with Some upload -> Some upload
    | None -> Editor_actions.capture_asset_upload () in
  match upload with
  | Some upload when sources <> [] && Editor_actions.asset_upload_current upload ->
    let seen = Hashtbl.create 8 in
    let releases = ref [] in
    let retain asset = releases := asset.release :: !releases in
    let release () = List.iter (fun cleanup -> cleanup ()) !releases in
    let rec prepare acc = function
      | [] -> Js.Promise.resolve (List.rev acc)
      | source :: tl ->
          let* candidate = prepare_asset_source ~upload ~seen ~retain source in
          let acc = match candidate with Some asset -> asset :: acc | None -> acc in
          prepare acc tl
    in
    let write candidates refreshed =
      let written = Hashtbl.create (Hashtbl.length seen) in
      let rec loop acc = function
        | [] -> Js.Promise.resolve (List.rev acc)
        | `Existing uuid :: rest -> loop (W.Uuid uuid :: acc) rest
        | `Duplicate checksum :: rest ->
            let uuid, title = Hashtbl.find written checksum in
            Toast.warning (I18n.asset_already_exists title uuid);
            loop acc rest
        | `Asset (title, ext, asset) :: rest ->
            let checksum = asset.checksum in
            let block_id =
              if acc = [] && refreshed.Editor_actions.upload_empty
              then refreshed.upload_target else Platform.random_uuid () in
            let* () = asset.write ~name:(block_id ^ "." ^ ext) in
            Hashtbl.add written checksum (block_id, title);
            let block = asset_block_map ~block_id ~title ~ext ~size:asset.size ~checksum in
            loop (block :: acc) rest
      in
      loop [] candidates
    in
    let imported = with_upload_lock upload (fun () ->
      let prepared = Js.Promise.then_ (fun () ->
        let* candidates = prepare [] sources in
        match candidates with
        | [] -> Js.Promise.resolve ()
        | _ -> Editor_actions.commit_prepared_asset_upload upload (write candidates))
        (Js.Promise.resolve ()) in
      Js.Promise.chain prepared
        (fun () -> release (); Js.Promise.resolve ())
        (fun error -> release (); Js.Promise.reject error)) in
    Js.Promise.catch
      (fun error ->
        Ui_services.log_error ("Asset upload failed", error);
        if Editor_actions.asset_upload_current upload then
          Toast.error (I18n.t1 "ui/error-boundary-error" "asset-upload:failed");
        Js.Promise.resolve ())
      imported
    |> Editor_actions.track_asset_upload upload
    |> ignore
  | _ -> ()

let upload_png ~upload bytes =
  let read () = Js.Promise.resolve (Some (Bytes.of_string bytes)) in
  upload_sources ~upload ["image.png", prepare_bytes read]

let open_regular_file path =
  try
    if (Unix.stat path).st_kind <> Unix.S_REG then None
    else
      let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_NONBLOCK; Unix.O_CLOEXEC] 0 in
      (match Unix.fstat fd with
       | { Unix.st_kind = Unix.S_REG; _ } -> Some fd
       | _ -> Unix.close fd; None
       | exception error -> Unix.close fd; raise error)
  with Unix.Unix_error _ -> None

let open_upload_file = ref open_regular_file

let install_upload_file_opener open_file = open_upload_file := open_file

let upload_file_snapshots files =
  let read file () =
    let* payload = Subs_state.promise_of_task (file.Ui_services.file_binary ()) in
    Js.Promise.resolve (Some (Bytes.unsafe_of_string payload)) in
  upload_sources (List.map (fun file ->
    file.Ui_services.file_name, (fun ~repo -> prepare_bytes ~repo (read file))) files)

let display_clipboard_path path =
  let buffer = Buffer.create (String.length path + 2) in
  Buffer.add_char buffer '"';
  let rec add_from offset =
    if offset < String.length path then begin
      let decoded = String.get_utf_8_uchar path offset in
      let length = Uchar.utf_decode_length decoded in
      let code = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      (* Keep readable Unicode while making line breaks and direction changes
         visible in the confirmation prompt. *)
      if not (Uchar.utf_decode_is_valid decoded) then
        for i = offset to offset + length - 1 do
          Printf.bprintf buffer "\\x%02X" (Char.code path.[i])
        done
      else if code = 0x22 || code = 0x5c then begin
        Buffer.add_char buffer '\\';
        Buffer.add_char buffer path.[offset]
      end
      else if code < 0x20 || (code >= 0x7f && code <= 0x9f)
           || code = 0x061c || code = 0x200e || code = 0x200f
           || (code >= 0x2028 && code <= 0x202e)
           || (code >= 0x2066 && code <= 0x206f) then
        Printf.bprintf buffer "\\u%04X" code
      else Buffer.add_substring buffer path offset length;
      add_from (offset + length)
    end
  in
  add_from 0;
  Buffer.add_char buffer '"';
  Buffer.contents buffer

let upload_path_sources ~upload ~prepare paths =
  upload_sources ~upload (List.map (fun path ->
    Filename.basename path, (fun ~repo () ->
      let warn () =
        if Editor_actions.asset_upload_current upload then
          Toast.warning (I18n.t1 "asset/import-file-warning" (display_clipboard_path path)) in
      let* candidate = prepare ~repo path in
      match candidate with
      | None -> warn (); Js.Promise.resolve None
      | Some asset ->
          let stage () =
            let* ready = asset.stage () in
            if not ready then warn ();
            Js.Promise.resolve ready in
          Js.Promise.resolve (Some { asset with stage }))) paths)

let confirm_clipboard_paths ~upload ~prepare paths =
  if Editor_actions.asset_upload_current upload then
    let upload = { upload with Editor_actions.upload_confirmed = true } in
    Dialogs_state.ask
      ~title:(I18n.t "asset/paste-files-confirm-title")
      ~desc:(I18n.t "asset/paste-files-confirm-description")
      ~details:(String.concat "\n" (List.map display_clipboard_path paths))
      ~destructive:false ~autofocus_confirm:false
      ~on_confirm:(fun () -> upload_path_sources ~upload ~prepare paths) ()

let upload_paths ?upload paths =
  let upload = match upload with Some _ -> upload
    | None -> Editor_actions.capture_asset_upload () in
  let prepare ~repo path =
    prepare_path_asset ~repo (fun () ->
      Option.map Unix.in_channel_of_descr (!open_upload_file path)) in
  Option.iter (fun upload -> upload_path_sources ~upload ~prepare paths) upload

(* The file picker is imperative — the "upload" editor command calls
   Browser_ui.open_file_picker (host NSOpenPanel) and feeds the picked
   file snapshots through upload_paths. No hidden input node. *)
let upload_files ?upload files =
  let file_path (f : Js.Json.t) : string option =
    match f with
    | Js.Json.JObject kvs -> (
        match List.assoc_opt "path" kvs with
        | Some v -> Js.Json.decodeString v
        | None -> None)
    | _ -> None
  in
  let paths = List.filter_map file_path (Array.to_list files) in
  if List.length paths <> Array.length files then
    Toast.error (I18n.t1 "ui/error-boundary-error" "asset-upload:path-required")
  else upload_paths ?upload paths

let pick_property_files ~multiple upload =
  Browser_ui.open_file_picker ~multiple (fun files ->
    if Editor_actions.asset_upload_current upload then upload_files ~upload files)

let pick_files () =
  Option.iter (fun upload -> Browser_ui.open_file_picker (fun files ->
    if Editor_actions.asset_upload_current upload then upload_files ~upload files))
    (Editor_actions.capture_asset_upload ())

let request_asset_download repo uuid =
  ignore
    (Runtime.invoke2 "thread-api/db-sync-request-asset-download"
       (Wire.String repo) (Wire.String uuid)
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("Could not request asset download", error);
          Js.Promise.resolve Wire.Nil))

let retry_pending () =
  let repo = Runtime.repo () in
  let current_assets = Hashtbl.to_seq pending_assets |> Seq.filter_map
      (fun ((owner, uuid), pending) ->
        if owner = repo then Some (uuid, pending.file) else None)
      |> List.of_seq in
  List.iter (fun (uuid, file) ->
    if local_asset_exists repo file then on_asset_write_finish ~repo':repo ~asset_id:uuid
    else request_asset_download repo uuid) current_assets

let asset_source file =
  Platform.resource_url (Asset_store.asset_path (Runtime.repo ()) file)

let is_image ext =
  List.mem (String.lowercase_ascii ext)
    [ "gif"; "svg"; "jpeg"; "jpe"; "jfif"; "ico"; "png"; "jpg"; "bmp"; "webp"; "avif";
      "cr2"; "jxl"; "heic"; "heif" ]

let image_height (b : Model.block) width =
  max 1 (match b.block_asset_width, b.block_asset_height with
    | Some w, Some h when w > 0 && h > 0 -> width * h / w
    | _ -> width * 3 / 4)

let image_block_dimensions (b : Model.block) =
  let natural_width = Option.value b.block_asset_width ~default:250 in
  let width = max 1 (Option.value b.block_asset_resize ~default:(min 250 natural_width)) in
  width, image_height b width

type asset_measurement =
  { measure_node : int
  ; measure_uuid : string
  ; measure_url : string }

(* Image nodes do not expose their decoded pixels to the view layer. Keep
   one pending measurement per mounted asset image until the host reports
   the decoded natural size. *)
let asset_measurements : (int, asset_measurement) Hashtbl.t = Hashtbl.create 8

let measure_asset_image measurement =
  let el =
    Js.Json.JObject
      [ "node-id", Js.Json.JNumber (float_of_int measurement.measure_node) ]
  in
  let width = Dom_ext.natural_size_fetch ~url:measurement.measure_url el "width" in
  let height = Dom_ext.natural_size_fetch ~url:measurement.measure_url el "height" in
  if width > 0. && height > 0. then begin
    ignore
      (Outliner_ops.apply_maintenance
         ~options:
           (W.Map
              [ W.Keyword "db-sync/history-transparent?", W.Bool true ])
         [ Outliner_ops.set_block_property measurement.measure_uuid
             "logseq.property.asset/width" (W.Int (int_of_float width))
         ; Outliner_ops.set_block_property measurement.measure_uuid
             "logseq.property.asset/height" (W.Int (int_of_float height)) ]);
    true
  end
  else false

let finish_asset_measurement node =
  Hashtbl.remove asset_measurements node

let register_asset_measurement node uuid source =
  Hashtbl.replace asset_measurements node
    { measure_node = node; measure_uuid = uuid; measure_url = source }

let flush_asset_measurements () =
  let pending =
    Hashtbl.fold
      (fun node measurement acc -> (node, measurement) :: acc)
      asset_measurements []
  in
  List.iter
    (fun (node, measurement) ->
      if measure_asset_image measurement then finish_asset_measurement node)
    pending

let audio_extension ext =
  List.mem (String.lowercase_ascii ext)
    [ "mp3"; "ogg"; "mpeg"; "wav"; "m4a"; "flac"; "wma"; "aac" ]

let macos_http_media source =
  Platform.is_mac () && String.length source > 7
  && Str_util.starts_with_ci source "http://"

let cleartext_macos_audio = macos_http_media

let http_media_url source =
  (String.length source > 8 && Str_util.starts_with_ci source "https://")
  || (String.length source > 7 && Str_util.starts_with_ci source "http://")

let macos_webview_media ~is_video source =
  Platform.is_mac () && http_media_url source
  && (is_video || not (cleartext_macos_audio source))

let local_media_source source =
  (String.length source > 7 && String.starts_with ~prefix:"file://" source)
  || String.starts_with ~prefix:"/" source
  || not (String.contains source ':')

let local_video_path ~extension source =
  if not (Platform.is_mac () && Str_util.starts_with_ci source "file://") then None
  else
    let uri = Uri.of_string source in
    match Uri.host uri with
    | None | Some ("" | "localhost")
      when Uri.userinfo uri = None && Uri.port uri = None
           && Uri.query uri = [] && Uri.fragment uri = None ->
        let path = Platform_native.file_uri_path uri in
        if String.starts_with ~prefix:"/" path && not (String.contains path '\000')
               && Filename.check_suffix (String.lowercase_ascii path) extension then Some path
        else None
    | _ -> None

let local_webm_path = local_video_path ~extension:".webm"
let local_mp4_path = local_video_path ~extension:".mp4"

let video_uses_webview source =
  http_media_url source || Option.is_some (local_webm_path source)

let macos_webview_audio ~http_webm_audio source =
  macos_webview_media ~is_video:false source || Option.is_some (local_webm_path source)
  || (http_webm_audio && macos_http_media source)

let audio_uses_webview ~http_webm_audio source =
  macos_webview_audio ~http_webm_audio source || (Sys.win32 && http_media_url source)

let windows_media_path source =
  if String.length source >= 3 && source.[1] = ':'
     && (source.[2] = '\\' || source.[2] = '/') then Some source
  else
    let uri = Uri.of_string source in
    match Uri.scheme uri, Uri.host uri with
    | Some "file", (None | Some "" | Some "localhost") ->
      Some (Platform_native.file_uri_path uri)
    | None, None -> Some source
    | _ -> None

let local_desktop_media_source source =
  if Sys.win32 then Option.is_some (windows_media_path source)
  else local_media_source source

let on_native_media_control = ref (fun (_ : int) (_ : [ `Toggle | `Navigate of Lui_elements.navigation ]) -> ())

let local_media_failed = ref (fun (_ : int) (_ : string) -> false)
let local_media_failure_targets = Hashtbl.create 8

let notify_local_media_failure id source =
  Hashtbl.to_seq_values local_media_failure_targets
  |> Seq.exists (fun disable -> disable id source)
  |> ignore

let video_fallback_targets = Hashtbl.create 8

let activate_video_fallback id source =
  Hashtbl.to_seq_values video_fallback_targets
  |> Seq.exists (fun activate -> activate id source)

let on_native_media_mute =
  ref (fun ~webkit:(_ : bool) (_ : int) (_ : string)
    (_ : [ `Read | `Toggle ]) (_ : bool -> unit) -> ())

let on_native_video_rate =
  ref (fun (_ : int) (_ : string) (_ : [ `Read | `Set of float ]) -> (None : float option))

type video_volume_action = [ `Read | `Toggle | `Set of float | `Adjust of float ]

let on_native_video_volume =
  ref (fun (_ : int) (_ : string) (_ : video_volume_action) ->
    (None : (float * bool) option))

let webkit_video_mute_targets : (int, string * (bool -> unit)) Hashtbl.t =
  Hashtbl.create 8

let notify_webkit_video_mute id source muted =
  match Hashtbl.find_opt webkit_video_mute_targets id with
  | Some (expected_source, update) when source = expected_source -> update muted
  | _ -> ()

let video_extension ext =
  List.mem (String.lowercase_ascii ext)
    [ "mp4"; "webm"; "mov"; "flv"; "avi"; "mkv" ]

let is_media ext =
  is_image ext || audio_extension ext || video_extension ext

(* shared tree.ml routes whiteboard asset blocks like media; the native
   host has no webview island runtime yet, so nothing owns an asset type
   and they render as plain file blocks — the predicate only affects
   routing. When a native island lands it installs its own
   manifest-driven lookup, like the web layer does *)
let whiteboard_plugin_lookup : (string -> string option) ref = ref (fun _ -> None)
let whiteboard_plugin ext = !whiteboard_plugin_lookup ext

let media_width (b : Model.block) video =
  Option.value b.Model.block_asset_resize ~default:(if video then 480 else 320)

let media_dimensions (b : Model.block) video =
  let width = media_width b video in
  let height =
    if video then
      match b.Model.block_asset_width, b.Model.block_asset_height with
      | Some asset_width, Some asset_height when asset_width > 0 ->
        width * asset_height / asset_width
      | _ -> width * 9 / 16
    else 40
  in
  (width, height)

let preview_dimensions (b : Model.block) =
  match b.block_asset_type with
  | Some ext when is_image ext -> Some (image_block_dimensions b)
  | Some ext when video_extension ext || audio_extension ext ->
      let audio = ext = "webm" && Str_util.starts_with b.block_title "Audio-" && Platform.is_mac () in
      Some (media_dimensions b (video_extension ext && not audio))
  | _ -> None

let media_size_props ~width ~height =
  [ "width", Lui_protocol.StringValue (Printf.sprintf "%dpx" width)
  ; "height", Lui_protocol.StringValue (Printf.sprintf "%dpx" height) ]


(* The native host positions modal surfaces. Width and height viewport
   properties size a dialog while preserving that placement. *)
let viewport_modal_cover (elem : Lui_elements.t) : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let node = Lui_elements.mount context ?parent elem in
  Lui_ui.width_viewport context node 1.;
  Lui_ui.height_viewport context node 1.;
  node)

let video_fullscreen_key = "native-video-fullscreen"
let video_fullscreen_surface = "native-video-fullscreen-surface"

let close_video_fullscreen () =
  Properties_state.remove_view_overlay video_fullscreen_key

let on_video_fullscreen context node toggle =
  Lui_ui.on_event context node (function
    | Lui_protocol.ExtensionEvent (_, _, name, _)
      when name = Logseq_el.video_fullscreen_event -> toggle ()
    | _ -> ())

let media_transport_button ~key ~label ?disabled_signal ?autofocus ?adjust_volume control media =
  Lui_elements.button ~key ~variant:`ghost ~padding:0 ~text:"" ~label
    (* The player paints its error message inside the transport. *)
    ~style:(Lui_elements.Slot_style.make ~disabled_opacity:1. ())
    ?disabled_signal ?autofocus
    ~on_press:(fun () -> control `Toggle)
    ~on_navigate:(fun navigation ->
      match navigation, adjust_volume with
      | Lui_elements.Key { key = "ArrowUp"; _ }, Some adjust -> adjust 0.05
      | Lui_elements.Key { key = "ArrowDown"; _ }, Some adjust -> adjust (-0.05)
      | _ -> control (`Navigate navigation))
    [ media ]

let native_media_controls ?width base controls =
  Lui_elements.overlay ?width
    [ Lui_elements.box ~key:"player" [ base ]
    ; Lui_elements.align `bottom_trailing controls ]

module Media_bar = struct
  let height = 36
  let play_inset = 6
  let play_button_padding = 8
  let seek_gap = 12
  let mute_reserve = 40
  let fullscreen_reserve = 38
  let speed_reserve = 36
  let end_inset = 10
  let clock_width = 78
  let min_seek_width = 32

  let controls_gap = 4
  let volume_slider_width = 64
  let volume_reserve = volume_slider_width + controls_gap

  let controls_row controls =
    Lui_elements.row ~height ~gap:controls_gap ~cross:`center controls

  let volume_fits ~has_speed width =
    width >= play_inset + (height - play_button_padding) + seek_gap
             + mute_reserve + fullscreen_reserve + volume_reserve
             + (if has_speed then speed_reserve else 0)
             + end_inset + clock_width + min_seek_width
end

let video_volume_slider_id = "native-video-volume"

let video_volume_slider ~disabled_signal ~level ~set_volume =
  Lui_elements.slider ~key:"video-volume"
    ~accessibility_identifier:video_volume_slider_id
    ~width:Media_bar.volume_slider_width ~height:28 ~corner_radius:4
    ~background:"rgba(255,255,255,0.14)" ~border_color:"#666" ~foreground:"#fff"
    ~label:(I18n.t "asset/video-volume") ~disabled_signal
    ~value:(reactive (fun (volume, muted) -> if muted then 0. else volume) level)
    ~on_change:set_volume []

let video_fullscreen_button ?disabled_signal ~exit on_press =
  let label =
    if exit then I18n.t "asset/exit-fullscreen" else I18n.t "asset/enter-fullscreen"
  in
  Lui_elements.icon_button ~key:"fullscreen" ~variant:`ghost ~size:`icon
    ~width:28 ~height:28 ~padding:0 ~margin_right:6
    ~label ~tooltip:label ?disabled_signal
    ~foreground:"#fff" ~background:"rgba(255,255,255,0.14)"
    ~icon:(`app (if exit then "minimize" else "maximize")) ~on_press []

let video_speed_button ~disabled_signal ~rate ~set_rate =
  let rates = [0.25; 0.5; 0.75; 1.; 1.25; 1.5; 1.75; 2.] in
  let items =
    List.map (fun value ->
      let label = Printf.sprintf "%g×" value in
      Ui_components.dropdown_menu_item ~key:label ~text:label
        ~checked:(reactive ((=) value) rate) ~selection_placement:`leading
        ~on_press:(fun _ -> set_rate value) []) rates
  in
  Lui_elements.box ~width:32 ~height:32
    ~corner_radius:4 ~background:"rgba(255,255,255,0.14)"
    [ Lui_elements.menu_trigger ~key:"playback-speed"
       ~label:(I18n.t "asset/playback-speed") ~foreground:"#fff"
       ~icon:(`app "gauge") ~disabled_signal
       (Ui_components.dropdown_menu ~min_width:88
          ~foreground:"hsl(var(--popover-foreground))" items) ]

let open_video_fullscreen ~id ~source ~label ~controls ~has_speed ~adjust_volume =
  let video = Lui_elements.custom (fun context parent ->
    let node =
      Lui_elements.mount context ?parent
        (Logseq_el.el ~key:"fullscreen-video" ~tag:"video"
          ~ext_props:
            [ "presentation-source-id", Lui_protocol.IntValue id
            ; "presentation-source", Lui_protocol.StringValue source
            ; "mute-control", Lui_protocol.BoolValue true
            ; "fullscreen-control", Lui_protocol.BoolValue true
            ; "speed-control", Lui_protocol.BoolValue has_speed
            ; "volume-slider", Lui_protocol.BoolValue true
            ; "volume-slider-in-bar", Lui_protocol.BoolValue true
            ; "width-viewport", Lui_protocol.FloatValue 1.
            ; "height-viewport", Lui_protocol.FloatValue 1. ] [])
    in
    on_video_fullscreen context node close_video_fullscreen;
    node)
  in
  let surface =
    Lui_elements.box ~accessibility_identifier:video_fullscreen_surface
      [ video ]
  in
  let control action = !on_native_media_control id action in
  let base = media_transport_button ~key:"fullscreen-transport" ~label
      ~autofocus:true ~adjust_volume control surface in
  let view = Lui_elements.custom (fun context parent ->
    let dialog = Lui_elements.mount context ?parent
      (viewport_modal_cover
         (Lui_elements.dialog ~key:video_fullscreen_key
            ~background:"#000" ~border_width:0 ~corner_radius:0 ~padding:0
            ~on_dismiss:(fun _ -> close_video_fullscreen ())
            [ native_media_controls base
                (Media_bar.controls_row
                   (controls @ [video_fullscreen_button ~exit:true close_video_fullscreen])) ]))
    in
    (* Centered dialogs normally leave a horizontal viewport gutter. *)
    Lui_ui.min_width_viewport context dialog 1.;
    dialog)
  in
  ignore (Properties_state.push_view_overlay_ctxfree ~transient:false ~key:video_fullscreen_key
            ~view ~on_escape:(fun () -> ()))

let render_media_player ~uuid ~source ~label ~is_video ~audio_webm ~width ~height ~plugin_media mode using_fallback
    : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let local_webm = Option.is_some (local_webm_path source) in
  let http_webm_audio = audio_webm && macos_http_media source in
  let webkit_audio = not is_video && macos_webview_audio ~http_webm_audio source in
  let webkit_video = is_video && macos_webview_media ~is_video:true source in
  let uses_webview =
    if is_video then video_uses_webview source else audio_uses_webview ~http_webm_audio source
  in
  let using_local_webview =
    using_fallback && Option.is_some (local_mp4_path source)
  in
  let is_macos = Platform.is_mac () in
  let posix_desktop = is_macos || context.Lui_ui.ui_profile.profile_os = LinuxOS in
  let has_native_controls =
    not using_local_webview
    && (using_fallback
        || (posix_desktop && not uses_webview)
        || (Sys.win32 && Option.is_some (windows_media_path source)))
  in
  let has_fullscreen =
    is_video && has_native_controls && local_desktop_media_source source
  in
  let has_video_speed = has_fullscreen && (is_macos || Sys.win32) in
  let volume_in_bar =
    has_fullscreen && Media_bar.volume_fits ~has_speed:has_video_speed width
  in
  let local_webview = using_local_webview || local_webm in
  let webkit_controls = webkit_audio || webkit_video in
  let webkit_video_mute = webkit_video && not using_fallback in
  let webkit_mute = webkit_audio || webkit_video_mute in
  let local_controls = local_webview || (has_native_controls && not (macos_http_media source)) in
  let controls_disabled = Signal.state context.Lui_ui.ui_scheduler false in
  let media_node = ref 0 in
  let live_media_node () =
    Lui_runtime.canonical_node context.Lui_ui.ui_application !media_node
  in
  let tag, key, style_class =
    if is_video then "video", "vd-", "asset-video" else "audio", "au-", ""
  in
  let media ?toggle_fullscreen () = Lui_elements.custom (fun view_context view_parent ->
    let fallback =
      match mode with
      | Some (prop, _) ->
        [ prop, Lui_protocol.StringValue (if using_fallback then "active" else "available") ]
      | None -> []
    in
    let plugin_props =
      if plugin_media then [ "plugin-media", Lui_protocol.BoolValue true ] else []
    in
    let id =
      Lui_elements.mount view_context ?parent:view_parent (Logseq_el.el ~key:(key ^ uuid) ~tag ~style_class
        ~ext_props:([ "src", Lui_protocol.StringValue source
                    ; "http-webm-audio", Lui_protocol.BoolValue http_webm_audio
                    ; "mute-control", Lui_protocol.BoolValue has_native_controls
                    ; "fullscreen-control", Lui_protocol.BoolValue has_fullscreen
                    ; "speed-control", Lui_protocol.BoolValue has_video_speed
                    ; "volume-slider", Lui_protocol.BoolValue has_fullscreen
                    ; "volume-slider-in-bar", Lui_protocol.BoolValue volume_in_bar
                    ] @ plugin_props @ fallback @ media_size_props ~width ~height)
        [])
    in
    media_node := id;
    Option.iter (on_video_fullscreen view_context id) toggle_fullscreen;
    if local_controls then begin
      let scope = view_context.Lui_ui.ui_scope in
      let disable target expected_source =
        if expected_source = source && not (Signal.scope_is_disposed scope)
           && target = live_media_node () then begin
          Runtime.signal_set controls_disabled true;
          true
        end else false
      in
      Hashtbl.replace local_media_failure_targets id disable;
      Signal.on_dispose scope (fun () ->
        match Hashtbl.find_opt local_media_failure_targets id with
        | Some current when current == disable -> Hashtbl.remove local_media_failure_targets id
        | _ -> ());
      (* The runtime resolves the live ID after reconciliation. *)
      Signal.enqueue_effect view_context.Lui_ui.ui_scheduler (fun () ->
        if not (Signal.scope_is_disposed scope) && !local_media_failed (live_media_node ()) source then
          Signal.set controls_disabled true)
    end;
    (match mode with
     | Some (_, mode) when not using_fallback ->
      let scope = view_context.Lui_ui.ui_scope in
      let activate target expected_source =
        if expected_source = source && not (Signal.scope_is_disposed scope)
           && target = Lui_runtime.canonical_node context.Lui_ui.ui_application id then begin
          Runtime.signal_set mode true;
          true
        end else false
      in
      Hashtbl.replace video_fallback_targets id activate;
      Signal.on_dispose scope (fun () ->
        match Hashtbl.find_opt video_fallback_targets id with
        | Some current when current == activate -> Hashtbl.remove video_fallback_targets id
        | _ -> ())
     | _ -> ());
    id)
  in
  let base ?toggle_fullscreen ?adjust_volume () =
    let media = media ?toggle_fullscreen () in
    if has_native_controls || local_webview || webkit_controls then
      let control action = !on_native_media_control (live_media_node ()) action in
      let controls_key = if is_video then "vd-controls-" else "au-controls-" in
      media_transport_button ~key:(controls_key ^ uuid) ~label
        ~disabled_signal:(Signal.value controls_disabled) ?adjust_volume
        control media
    else media
  in
  if has_native_controls || webkit_mute then
    let level = Signal.state context.Lui_ui.ui_scheduler (1., false) in
    let scope = context.Lui_ui.ui_scope in
    let request = ref 0 in
    let video_volume action update =
      Option.iter (update level) (!on_native_video_volume (live_media_node ()) source action)
    in
    let mute (action : [ `Read | `Toggle ]) update =
      if has_fullscreen then
        video_volume (action :> video_volume_action) update
      else begin
        incr request;
        let current = !request in
        !on_native_media_mute ~webkit:webkit_mute (live_media_node ()) source action (fun value ->
          if current = !request && not (Signal.scope_is_disposed scope) then
            update level (1., value))
      end
    in
    (* Reconciliation may retain the live player while rebuilding its controls.
       Read its state after the runtime maps this mount's IDs to the live IDs. *)
    Signal.enqueue_effect context.Lui_ui.ui_scheduler (fun () ->
      if not (Signal.scope_is_disposed scope) then begin
        if webkit_video_mute then begin
          let id = live_media_node () in
          let target = source, (fun value ->
            incr request;
            Runtime.signal_set level (1., value)) in
          Hashtbl.replace webkit_video_mute_targets id target;
          Signal.on_dispose scope (fun () ->
            match Hashtbl.find_opt webkit_video_mute_targets id with
            | Some current when current == target -> Hashtbl.remove webkit_video_mute_targets id
            | _ -> ())
        end;
        mute `Read (if webkit_mute then Runtime.signal_set else Signal.set)
      end);
    let mute_label (_, muted) =
      I18n.t (if muted then "asset/unmute" else "asset/mute")
    in
    let button =
      Ui_parts.string_prop Lui_protocol.AccessibilityLabel
        ~value:(reactive mute_label (Signal.value level))
        (Lui_elements.icon_button ~key:"mute" ~variant:`ghost ~size:`icon
        ~width:28 ~height:28 ~padding:0
        ?margin_right:(if webkit_mute then None else Some 6)
        ?margin_bottom:(if webkit_mute || has_fullscreen then None else Some 4)
        ~label:(mute_label (1., false))
        ~disabled_signal:(Signal.value controls_disabled)
        ~tooltip:(reactive mute_label (Signal.value level))
        ?foreground:(if webkit_mute then None else Some "#fff")
        ?background:(if webkit_mute then None else Some "rgba(255,255,255,0.14)")
        ~icon:(reactive
                 (fun (volume, muted) -> `app (if muted || volume = 0. then "volume-off" else "volume"))
                 (Signal.value level))
        ~on_press:(fun () -> mute `Toggle Runtime.signal_set)
        [])
    in
    let controls =
      if webkit_mute then
        Lui_elements.row ~cross:`center ~gap:6 ~flex_wrap:`wrap [ base (); button ]
      else if has_fullscreen then
        let speed_controls =
          if has_video_speed then begin
            let rate = Signal.state context.Lui_ui.ui_scheduler 1. in
            let rate_action action update =
              Option.iter (update rate) (!on_native_video_rate (live_media_node ()) source action)
            in
            Signal.enqueue_effect context.Lui_ui.ui_scheduler (fun () ->
              if not (Signal.scope_is_disposed scope) then rate_action `Read Signal.set);
            [video_speed_button ~disabled_signal:(Signal.value controls_disabled)
                ~rate:(Signal.value rate) ~set_rate:(fun value ->
                  rate_action (`Set value) Runtime.signal_set)]
          end else []
        in
        let volume =
          video_volume_slider ~disabled_signal:(Signal.value controls_disabled)
            ~level:(Signal.value level) ~set_volume:(fun value ->
              video_volume (`Set value) Runtime.signal_set)
        in
        let fullscreen_controls = button :: volume :: speed_controls in
        let inline_controls, raised_volume =
          if volume_in_bar then fullscreen_controls, None
          else button :: speed_controls, Some volume
        in
        let adjust_volume delta = video_volume (`Adjust delta) Runtime.signal_set in
        let enter_fullscreen () =
          open_video_fullscreen ~id:(live_media_node ()) ~source ~label
            ~controls:fullscreen_controls ~has_speed:has_video_speed ~adjust_volume
        in
        let fullscreen =
          video_fullscreen_button ~exit:false
            ~disabled_signal:(Signal.value controls_disabled)
            enter_fullscreen
        in
        let controls_row = Media_bar.controls_row (inline_controls @ [fullscreen]) in
        native_media_controls ~width
          (base ~toggle_fullscreen:enter_fullscreen ~adjust_volume ()) (match raised_volume with
            | Some slider ->
                Lui_elements.column ~cross:`end_ ~gap:Media_bar.controls_gap [slider; controls_row]
            | None -> controls_row)
      else native_media_controls (base ()) button
    in
    Lui_elements.mount context ?parent controls
  else Lui_elements.mount context ?parent (base ()))

let media_url_ascii_whitespace = Str.regexp "[\t\r\n]"

let media_playback_source source =
  if not (Platform.is_mac ()) then source
  else
    (* Web's URL parser removes embedded tabs and newlines and accepts a
       missing authority slash. Keep the path and encoded query intact. *)
    let url = Str.global_replace media_url_ascii_whitespace "" (String.trim source) in
    match String.index_opt url ':' with
    | None -> source
    | Some colon ->
      match String.lowercase_ascii (String.sub url 0 colon) with
      | ("http" | "https") as scheme ->
        let length = String.length url in
        let rec skip_slashes i =
          if i < length && url.[i] = '/' then skip_slashes (i + 1) else i
        in
        let start = skip_slashes (colon + 1) in
        if start = length || url.[start] = '?' || url.[start] = '#' then source
        else scheme ^ "://" ^ String.sub url start (length - start)
      | _ -> source

(* Media playback chrome is media-shaped, not asset-shaped: asset blocks and
   plugin declarative media share the one host player so transport keyboard
   access, mute control and the cleartext WebKit fallback behave identically
   regardless of which surface declared the media. *)
let media_player_sized ~uuid ~source ~label ~is_video ~audio_webm ~ext ~width ~height
    ?(plugin_media = false) () : Lui_elements.t =
  let fallback_prop =
    if not is_video then None
    else if Option.is_some (local_mp4_path source) then Some "local-video-fallback"
    else if macos_http_media source
            && Option.exists
              (fun ext -> List.mem (String.lowercase_ascii ext) [ "mp4"; "mov" ])
              ext then Some "http-video-fallback"
    else None
  in
  let render = render_media_player ~uuid ~source ~label ~is_video ~audio_webm ~width ~height ~plugin_media in
  match fallback_prop with
  | Some prop ->
    Lui_elements.scoped (fun context ->
      let mode = Signal.state context.Lui_ui.ui_scheduler false in
      (reactive (render (Some (prop, mode))) (Signal.value mode)))
  | None -> render None false

let media_player ~uuid ~source ~label ~is_video ~audio_webm b : Lui_elements.t =
  let width, height = media_dimensions b is_video in
  media_player_sized ~uuid ~source ~label ~is_video ~audio_webm
    ~ext:b.Model.block_asset_type ~width ~height ()

(* File extension of a remote media URL path, without the dot. Query and
   fragment never reach the player as part of the extension. *)
let media_url_extension source =
  let path_end =
    match String.index_opt source '?', String.index_opt source '#' with
    | Some q, Some f -> min q f
    | Some q, None -> q
    | None, Some f -> f
    | None, None -> String.length source
  in
  let path = String.sub source 0 path_end in
  match String.rindex_opt path '/' with
  | Some slash -> (
      let name_start = slash + 1 in
      match String.rindex_opt path '.' with
      | Some dot when dot > name_start && dot + 1 < path_end ->
          Some (String.sub path (dot + 1) (path_end - dot - 1))
      | Some _ | None -> None)
  | None -> None

(* Accessibility label for plugin-declared media: the file name when the URL
   carries one, the bare kind otherwise. *)
let media_url_label ~is_video source =
  let path_end =
    match String.index_opt source '?', String.index_opt source '#' with
    | Some q, Some f -> min q f
    | Some q, None -> q
    | None, Some f -> f
    | None, None -> String.length source
  in
  let name =
    match String.rindex_opt source '/' with
    | Some slash when slash + 1 < path_end ->
        String.sub source (slash + 1) (path_end - slash - 1)
    | Some _ | None -> ""
  in
  if name <> "" then name
  else if is_video then "video"
  else "audio"

let plugin_media_element ~is_video ~source ~width ~height : Lui_elements.t =
  let source = media_playback_source source in
  let ext = media_url_extension source in
  let audio_webm =
    (not is_video) && ext = Some "webm" && Platform.is_mac ()
    && (http_media_url source || Option.is_some (local_webm_path source))
  in
  media_player_sized ~uuid:("plugin-" ^ source) ~source
    ~label:(media_url_label ~is_video source) ~is_video ~audio_webm ~ext ~width ~height
    ~plugin_media:true ()

let pdf_requires_browser uuid url =
  http_media_url url && not (Pdf_assets.matches_web_pdf uuid url)

let open_pdf_asset ?(shift = false) ~uuid ~ext ~(b : Model.block) mod_click =
  match b.block_asset_url with
  | Some url when pdf_requires_browser uuid url -> Plugin_slots.open_link ~shift url
  | Some url when shift && mod_click && http_media_url url
                  && not (local_asset_exists (Runtime.repo ()) (uuid ^ "." ^ ext)) ->
      Pdf_assets.open_pdf_file ~shift ~uuid ~ext ~b
  | _ when mod_click -> Pdf_assets.open_pdf_file_in_new_window ~uuid ~ext ~b
  | _ -> Pdf_assets.open_pdf_file ~shift ~uuid ~ext ~b

let gallery_media_dimensions ~width ~height (block : Model.block) is_video =
  if not is_video then min width (media_width block false), min height 40
  else
    match block.Model.block_asset_width, block.Model.block_asset_height with
    | Some natural_width, Some natural_height when natural_width > 0 && natural_height > 0 ->
        let scale =
          min 1.
            (min
               (float_of_int width /. float_of_int natural_width)
               (float_of_int height /. float_of_int natural_height))
        in
        ( max 1 (int_of_float (float_of_int natural_width *. scale))
        , max 1 (int_of_float (float_of_int natural_height *. scale)) )
    | _ ->
        let width = min width 480 in
        width, min height (width * 9 / 16)

(* web opens PhotoSwipe on pdf preview thumbs; native shows previews
   inline via the asset extension tag — nothing to lightbox *)
let preview_images (_items : Wire.t list) : unit = ()

let lightbox_key = "native-asset-lightbox"
let lightbox_image_id = "native-lightbox-image"
let lightbox_zoomed_image_id = "native-lightbox-zoomed-image"
let lightbox_scroll_id = "native-lightbox-scroll"

let lightbox_pinch_handler = ref None
let lightbox_wheel_handler = ref None
let lightbox_natural_size_handler = ref None
let lightbox_zoom_anchor = ref None

let apply_lightbox_zoom_anchor () =
  let anchor = !lightbox_zoom_anchor in
  lightbox_zoom_anchor := None;
  Option.iter (fun apply -> apply ()) anchor

let clear_lightbox_handlers () =
  lightbox_pinch_handler := None;
  lightbox_wheel_handler := None;
  lightbox_natural_size_handler := None;
  lightbox_zoom_anchor := None

let close_image_lightbox () =
  clear_lightbox_handlers ();
  Properties_state.remove_view_overlay lightbox_key

let pinch_lightbox ~capture_anchor ~phase ~scale =
  match !lightbox_pinch_handler with
  | Some pinch -> pinch ~capture_anchor ~phase ~scale; true
  | None -> false

let zoom_lightbox_by_wheel ~momentum ~capture_anchor delta =
  match !lightbox_wheel_handler with
  | Some zoom when delta <> 0. ->
      if not momentum then zoom ~capture_anchor delta;
      true
  | _ -> false

(* The native DOM snapshot exposes each mounted image and its source. *)
let lightbox_images selector =
  Dom_ext.doc_query_selector_all selector
  |> List.filter_map (fun el ->
      Option.map (fun src -> Dom_ext.node_id_of el, src)
        (Dom_ext.get_attribute el "src"))
  |> Array.of_list

(* Native retained-overlay approximation of the web PhotoSwipe surface.
   Multi-image navigation follows the web semantics: the lightbox opens
   on the clicked asset and previous/next step through the document's
   images with wrap-around. Double-clicking or pressing the zoom control
   switches into a scrollable 2x view; host pinch gestures continuously
   adjust zoom between 1x and 4x about the gesture center. Sharing
   chrome remains a documented non-gap because web disables it. *)
let image_lightbox_view ~sources ~start ~alt : Lui_elements.t =
 Lui_elements.scoped (fun context ->
  let count = Array.length sources in
  let index = Signal.state context.Lui_ui.ui_scheduler start in
  let zoomed = Signal.state context.Lui_ui.ui_scheduler false in
  let zoom_scale = Signal.state context.Lui_ui.ui_scheduler 1. in
  let natural_width = Signal.state context.Lui_ui.ui_scheduler 0. in
  let natural_height = Signal.state context.Lui_ui.ui_scheduler 0. in
  let set_zoom ?(capture_anchor = fun () -> None) scale =
    let scale = Float.max 1. (Float.min 4. scale) in
    if scale <> Runtime.signal_get zoom_scale then begin
      let is_zoomed = scale > 1.01 in
      lightbox_zoom_anchor := (if is_zoomed then capture_anchor () else None);
      Runtime.signal_set zoom_scale scale;
      Runtime.signal_set zoomed is_zoomed
    end
  in
  let close () = close_image_lightbox () in
  let step d =
    if count > 0 then begin
      let i = Runtime.signal_get index in
      Runtime.signal_set index ((i + d + count) mod count);
      if count > 1 then begin
        set_zoom 1.;
        Runtime.signal_set natural_width 0.;
        Runtime.signal_set natural_height 0.
      end
    end
  in
  let toggle_zoom () =
    set_zoom (if Runtime.signal_get zoomed then 1. else 2.)
  in
  let zoom_label zoomed =
    I18n.t (if zoomed then "pdf/zoom-out" else "pdf/zoom-in")
  in
  (* A single click on the image is inert (it only prevents backdrop
     dismissal), so detect PhotoSwipe's double-click zoom with the typed
     Press channel. Generic containers cannot use ListItem's
     DoublePressEnabled property. *)
  let last_image_press = ref 0. in
  let press_image () =
    let now = Js.Date.now () in
    if now -. !last_image_press <= 350. then begin
      last_image_press := 0.;
      toggle_zoom ()
    end
    else last_image_press := now
  in
  (* prev/next flank the image inside the centered backdrop row. Each
     control is wrapped in a no-op pressable so its press does not bubble
     to the backdrop close — the same swallowing the image box uses. *)
  let nav key icon_label icon_name d =
    if count <= 1 then Lui_elements.spacer ~key []
    else
      Ui_parts.pressable ~on_press:(fun _ -> ())
        (Lui_elements.box ~key ~padding:16
           [ Lui_elements.icon_button ~variant:`ghost ~size:`icon
               ~icon:(`app icon_name) ~label:icon_label
               ~foreground:"#fff" ~background:"rgba(0,0,0,0.35)"
               ~on_press:(fun _ -> step d) [] ])
  in
  let viewport_width =
    Ui_services.viewport_width_signal ~scheduler:context.Lui_ui.ui_scheduler
      ~scope:context.Lui_ui.ui_scope
  in
  let viewport_height =
    Ui_services.viewport_height_signal ~scheduler:context.Lui_ui.ui_scheduler
      ~scope:context.Lui_ui.ui_scope
  in
  let zoom_viewport_width w =
    let inset = if count > 1 then 176. else 64. in
    max 320 (int_of_float (w -. inset))
  in
  let zoom_viewport_height h = max 240 (int_of_float (h -. 64.)) in
  let rec measure_natural_size identifier attempts =
    let retry () =
      if attempts > 1 then
        Dom_ext.set_timeout
          (fun () -> measure_natural_size identifier (attempts - 1))
          16
    in
    match Dom_ext.doc_query_selector ("#" ^ identifier) with
    | Some el ->
      let url =
        if count = 0 then "" else sources.(Runtime.signal_get index)
      in
      let width = Dom_ext.natural_size_fetch ~url el "width" in
      let height = Dom_ext.natural_size_fetch ~url el "height" in
      if width > 0. && height > 0. then begin
        Runtime.signal_set natural_width width;
        Runtime.signal_set natural_height height
      end
      else retry ()
    | None -> retry ()
  in
  let current_image key identifier =
    Lui_elements.image ~key ~accessibility_identifier:identifier
      ~url:(reactive
            (fun i -> if count = 0 then "" else sources.(i))
            (Signal.value index))
      ~on_appear:(fun _ -> measure_natural_size identifier 20)
      ~on_load:(fun _ -> measure_natural_size identifier 20)
      ~alt []
  in
  let unzoomed_image () =
    Ui_parts.pressable ~on_press:(fun _ -> press_image ())
      (Lui_elements.box ~key:"lb-image-box"
         [ current_image "lb-image" lightbox_image_id ])
  in
  let zoom_image_width w h natural_w natural_h scale =
    let available_w = float (zoom_viewport_width w) in
    let available_h = float (zoom_viewport_height h) in
    let fitted =
      if natural_w > 0. && natural_h > 0. then
        natural_w *. Float.min 1.
          (Float.min (available_w /. natural_w) (available_h /. natural_h))
      else available_w in
    int_of_float (fitted *. scale)
  in
  let zoomed_image () =
    Ui_parts.pressable ~on_press:(fun _ -> press_image ())
      (Lui_elements.column ~key:"lb-zoom-hit-column"
         [ Ui_parts.int_prop Lui_protocol.WidthValue
             ~value_signal:(reactive zoom_viewport_width viewport_width)
             (Ui_parts.int_prop Lui_protocol.HeightValue
                ~value_signal:(reactive zoom_viewport_height viewport_height)
                (Lui_elements.scroll ~key:"lb-zoom-scroll"
                   ~accessibility_identifier:lightbox_scroll_id
                   (* Center only within content at least as wide as the
                      image, so overflow starts at the reachable left edge. *)
                   [ Ui_parts.int_prop Lui_protocol.MinHeight
                       ~value_signal:(reactive zoom_viewport_height viewport_height)
                       (Lui_elements.column ~key:"lb-zoom-content" ~main:`center
                          ~cross:`center
                          ~min_width:(reactive zoom_image_width viewport_width viewport_height
                                        (Signal.value natural_width) (Signal.value natural_height)
                                        (Signal.value zoom_scale))
                          [ Ui_parts.int_prop Lui_protocol.WidthValue
                              ~value_signal:(reactive zoom_image_width viewport_width viewport_height
                                               (Signal.value natural_width) (Signal.value natural_height)
                                               (Signal.value zoom_scale))
                              (current_image "lb-zoomed-image" lightbox_zoomed_image_id) ]) ])) ])
  in
  lightbox_pinch_handler := Some (fun ~capture_anchor ~phase ~scale ->
    match phase with
    | `Begin -> ignore (capture_anchor ())
    | `Update when scale > 0. -> set_zoom ~capture_anchor (Runtime.signal_get zoom_scale *. scale)
    | `End when Runtime.signal_get zoom_scale < 1.05 -> set_zoom 1.
    | _ -> ());
  let wheel_handler = Some (fun ~capture_anchor delta ->
    (* SDL wheel units are lines, with positive values scrolling up. *)
    set_zoom ~capture_anchor (Runtime.signal_get zoom_scale *. (2. ** (delta *. 0.05)))) in
  lightbox_wheel_handler := wheel_handler;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    if !lightbox_wheel_handler == wheel_handler then clear_lightbox_handlers ());
  lightbox_natural_size_handler := Some (fun () ->
    measure_natural_size
      (if Runtime.signal_get zoomed then lightbox_zoomed_image_id
       else lightbox_image_id)
      1);
  (* web parity: PhotoSwipe steps slides on ArrowLeft/ArrowRight.
     Native keydown bubbles up the node ancestor chain, so a listener on
     the lightbox container sees keys from whatever control inside holds
     focus without touching editor/input ownership — outside the lightbox
     nothing is registered and arrows keep their usual meaning *)
  let on_keydown _name payload =
    let event =
      match payload with
      | Some event -> Js.Json.parseExn event
      | None -> Js.Json.null
    in
    (* PhotoSwipe only steps on unmodified arrows — shifted or chorded
       combinations keep their host/app meaning *)
    let modified =
      Ui_dom_native.jbool "shiftKey" event
      || Ui_dom_native.jbool "ctrlKey" event
      || Ui_dom_native.jbool "altKey" event
      || Ui_dom_native.jbool "metaKey" event
    in
    if not modified then
      match Ui_dom_native.jstr "key" event with
      | Some "ArrowLeft" -> step (-1)
      | Some "ArrowRight" -> step 1
      | _ -> ()
  in
  (viewport_modal_cover
    (Lui_elements.dialog ~key:lightbox_key
       ~style_class:"pswp native-asset-lightbox"
       ~background:"rgba(0,0,0,0.92)" ~border_width:0 ~corner_radius:0
       ~padding:0
       ~on_dismiss:(fun _ -> close ())
       [ Logseq_el.el ~key:"lb-keys" ~tag:"div" ~events:"keydown"
           ~style_class:"asset-lightbox-keys"
           ~on_dom_event:on_keydown
           [ Lui_elements.stack ~key:"lb-stack" ~container_relative_frame:`both
           [ Ui_parts.pressable ~on_press:(fun _ -> close ())
               (Lui_elements.column ~key:"lb-backdrop"
                  ~container_relative_frame:`both ~main:`center ~cross:`center
                  ~padding:32
                  [ Lui_elements.row ~key:"lb-image-row" ~main:`center
                      ~cross:`center
                      [ nav "lb-prev" (I18n.t "ui/previous") "chevron-left" (-1)
                      ; reactive
                          (fun z ->
                            if z then zoomed_image () else unzoomed_image ())
                          (Signal.value zoomed)
                      ; nav "lb-next" (I18n.t "ui/next") "chevron-right" 1 ] ])
           ; Lui_elements.overlay ~key:"lb-chrome" ~alignment:`top_trailing
               ~padding:16
               [ Lui_elements.row ~key:"lb-toolbar" ~gap:4 ~padding:4 ~cross:`center
                   ~corner_radius:10 ~background:"rgba(0,0,0,0.76)"
                   ((if count <= 1 then [] else
                       [ Lui_elements.text ~key:"lb-counter-text" ~foreground:"#fff"
                           ~padding_horizontal:8 ~font_size:"13px"
                           ~value:(reactive (fun i -> Printf.sprintf "%d / %d" (i + 1) count)
                                     (Signal.value index)) [] ])
                    @ [ Ui_parts.string_prop Lui_protocol.AccessibilityLabel
                       ~value:(reactive zoom_label (Signal.value zoomed))
                       (Lui_elements.icon_button ~key:"lb-zoom" ~variant:`ghost ~size:`icon
                          ~style:(Lui_elements.Slot_style.make
                                    ~focus_shadow:"inset 0 0 0 2px #fff" ())
                          ~icon:(reactive
                                 (fun z ->
                                   if z then `app "zoom-out" else `app "zoom-in")
                                 (Signal.value zoomed))
                          ~label:(zoom_label false)
                          ~foreground:"#fff"
                          ~on_press:(fun _ -> toggle_zoom ()) [])
                   ; Lui_elements.icon_button ~key:"lb-close" ~variant:`ghost
                       ~size:`icon ~icon:(`app "x") ~label:(I18n.t "ui/close")
                       ~autofocus:true ~foreground:"#fff"
                       ~on_press:(fun _ -> close ()) [] ]) ] ] ] ])))

let show_image_lightbox ~sources ~start ~alt =
  ignore
    (Properties_state.push_view_overlay_ctxfree ~transient:false ~key:lightbox_key
       ~view:(image_lightbox_view ~sources ~start ~alt)
       ~on_escape:clear_lightbox_handlers)

let open_image_lightbox ~numbering ~selector ~clicked ~source ~alt =
  let images = lightbox_images selector in
  let clicked_index =
    Option.bind clicked (fun clicked ->
        Array.find_index (fun (id, _) -> id = Some clicked) images)
  in
  match clicked_index, numbering with
  | Some start, `Document_order ->
      show_image_lightbox ~sources:(Array.map snd images) ~start ~alt
  | Some first, `From_clicked ->
      let count = Array.length images in
      let sources =
        Array.init count (fun offset -> snd images.((first + offset) mod count))
      in
      show_image_lightbox ~sources ~start:0 ~alt
  | None, _ -> show_image_lightbox ~sources:[| source |] ~start:0 ~alt

let with_asset_file uuid (b : Model.block) ~pending content =
  match b.block_asset_type, b.block_asset_url with
  | Some ext, (None | Some "") when ext <> "" ->
      Lui_elements.scoped (fun ctx ->
        let repo = Runtime.repo () in
        let file = uuid ^ "." ^ ext in
        if repo = "" || local_asset_exists repo file
        then content
        else
          let ready = Signal.state ctx.ui_scheduler false in
          let listener () = Runtime.signal_set ready true in
          let key = repo, uuid in
          let existing = Hashtbl.find_opt pending_assets key in
          let listeners = match existing with Some p -> p.listeners | None -> [] in
          Hashtbl.replace pending_assets key { file; listeners = listener :: listeners };
          Signal.on_dispose ctx.ui_scope (fun () ->
            match Hashtbl.find_opt pending_assets key with
            | None -> ()
            | Some pending ->
                match List.filter (fun f -> f != listener) pending.listeners with
                | [] -> Hashtbl.remove pending_assets key
                | listeners -> Hashtbl.replace pending_assets key { pending with listeners });
          if Option.is_none existing then request_asset_download repo uuid;
          reactive
            (fun ready ->
              if ready then content else pending ext file)
            (Signal.value ready))
  | _ -> content

let file_link ?(gallery = false) ~source ~label (block : Model.block) =
  let white_space = if gallery then Some `nowrap else None in
  match block.block_asset_url with
  | Some url when url <> "" && not (http_media_url url) ->
      Lui_elements.text ~value:label ?white_space []
  | _ ->
      let foreground = "var(--lx-accent-11, var(--ls-link-text-color))" in
      let on_press () = Platform.open_url source in
      Ui_components.with_props Render_inline.reference_hover @@
      if gallery then Lui_elements.text ~value:label ?white_space ~foreground ~on_press []
      else Lui_elements.link ~url:source ~style_class:"asset-container"
          ~text:label ~foreground ~on_press []

let open_table_file ~uuid ~ext ~label:_ ~shift ~new_window value =
  let b = Decode.block_of_wire value in
  let open_file () =
    if ext = "pdf" then open_pdf_asset ~shift ~uuid ~ext ~b new_window
    else Platform.open_url (asset_source (uuid ^ "." ^ ext)) in
  match b.Model.block_asset_url with
  | Some url when url <> "" ->
      if ext = "pdf" && (http_media_url url || Option.is_some (Pdf_assets.external_pdf_path url))
      then open_file ()
      else if http_media_url url then Plugin_slots.open_link ~shift url
  | _ ->
      if local_asset_exists (Runtime.repo ()) (uuid ^ "." ^ ext) then open_file ()
      else request_asset_download (Runtime.repo ()) uuid

let gallery_cover ?(captioned = false) ?(preview_image = true) ~width ~height (value : W.t) : Lui_elements.t =
  let block = Decode.block_of_wire value in
  match block.Model.block_uuid, block.Model.block_asset_type with
  | Some uuid, Some ext when ext <> "" ->
      let file = uuid ^ "." ^ ext in
      let source = match block.Model.block_asset_url with
        | Some url when url <> "" -> url
        | _ -> asset_source file in
      let content =
        if is_image ext then
          let thumbnail = Lui_elements.row ~width ~height ~style_class:"asset-container"
            [Ui_components.with_props [Ui_components.Prop.image_fit `fit; Ui_components.Prop.accessibility_label block.Model.block_title]
               (Lui_elements.image ~url:source ~alt:"" ~width ~height ~loading:`lazy_ [])] in
          if not preview_image then thumbnail else
          Ui_parts.pressable
            ~on_press:(fun _ ->
              show_image_lightbox ~sources:[|source|] ~start:0 ~alt:block.Model.block_title)
            thumbnail
        else if audio_extension ext || video_extension ext then
          let source = media_playback_source source in
          let audio_webm =
            ext = "webm" && Str_util.starts_with block.Model.block_title "Audio-"
            && Platform.is_mac ()
            && (http_media_url source || Option.is_some (local_webm_path source))
          in
          let is_video = video_extension ext && not audio_webm in
          let label = if is_video || block.Model.block_title = "" then file else block.Model.block_title in
          let width, height = gallery_media_dimensions ~width ~height block is_video in
          media_player_sized ~uuid ~source ~label ~is_video ~audio_webm
            ~ext:(Some ext) ~width ~height ()
        else
          let label = if captioned then String.uppercase_ascii ext
            else Views_wire.asset_file_label ~title:block.Model.block_title ~uuid ~ext in
          let truncate = Ui_components.with_props
            [ Ui_components.Prop.overflow `hidden
            ; Ui_components.Prop.text_overflow `ellipsis ] in
          if ext = "pdf" then
            truncate (Lui_elements.text ~value:label ~white_space:`nowrap
                ~data_attrs:[ "data-lp-ref", uuid ]
                ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))"
                ~on_press_detail:(fun detail ->
                  if detail.Lui_protocol.button = 0 then
                    let mod_click =
                      if Ui_services.env_is_mac () then detail.Lui_protocol.modifiers land 4 <> 0
                      else detail.Lui_protocol.modifiers land 1 <> 0
                    in
                    open_pdf_asset ~shift:(detail.modifiers land 2 <> 0) ~uuid ~ext ~b:block mod_click)
                [])
          else with_asset_file uuid block
            ~pending:(fun _ _ -> truncate (Lui_elements.text ~value:label ~white_space:`nowrap []))
            (truncate (file_link ~gallery:true ~source ~label block))
      in
      if is_image ext then content
      else Lui_elements.column ~width ~height ~main:`end_ ~cross:`center [ content ]
  | _ -> Lui_elements.spacer []

let delete_asset uuid =
  (* Leave file lifetime to graph cleanup so undo can restore the image. *)
  ignore (Outliner_ops.apply_and_refresh [Outliner_ops.delete_blocks [uuid]])

let image_png : (int -> (unit -> string) option) ref = ref (fun _ -> None)

let copy_image node source =
  let missing () = Toast.warning (I18n.t1 "asset/missing-file" source) in
  match Option.bind node !image_png with
  | None -> missing ()
  | Some encode ->
      let copy =
        let* payload = asset_io encode in
        let* () = Subs_state.promise_of_task
          (Platform.clipboard_write_image_png (Bytes.unsafe_of_string payload)) in
        Toast.success (I18n.t "notification/copied");
        Js.Promise.resolve () in
      ignore (Js.Promise.catch (fun error ->
        Ui_services.log_error ("Image copy failed", error);
        missing ();
        Js.Promise.resolve ()) copy)

let show_image_file path =
  if not (Sys.file_exists path) then Toast.warning (I18n.t1 "asset/missing-file" path)
  else if not (Sys.win32 || Platform.is_mac ()) then
    Platform.open_url (Platform.resource_url (Filename.dirname path))
  else
    let reveal = asset_io (fun () ->
      if Sys.win32 then Platform_native.reveal_in_explorer path
      else let pid = Unix.create_process "/usr/bin/open" [|"open"; "-R"; path|]
          Unix.stdin Unix.stdout Unix.stderr in
      if snd (Unix.waitpid [] pid) <> Unix.WEXITED 0 then failwith "Finder reveal failed") in
    ignore (Js.Promise.catch (fun error ->
      Ui_services.log_error ("File reveal failed", error);
      Toast.warning (I18n.t1 "asset/missing-file" path);
      Js.Promise.resolve ()) reveal)

let show_asset_in_folder uuid =
  Option.bind (Editor_state.find uuid) (Editor_state.local_asset_file uuid)
  |> Option.iter (fun file -> show_image_file (Asset_store.asset_path (Runtime.repo ()) file))

let image_menu ~allow_delete uuid (b : Model.block) ~source ~file ~image_node =
  let repo = Runtime.repo () in
  let item ?variant icon key action =
    Ui_components.dropdown_menu_item ~key ~icon:(`app icon) ~text:(I18n.t key) ?variant
      ~on_press:(fun _ -> action ()) [] in
  let align value =
    Ui_components.dropdown_menu_item ~key:value ~icon:(`app ("layout-align-" ^ value)) ~text:(I18n.t ("asset/align-" ^ value))
      ~checked:(Option.value b.block_asset_align ~default:"left" = value)
      ~selection_placement:`trailing ~on_press:(fun _ ->
        ignore (Outliner_ops.apply_and_refresh
          ~opts:(Outliner_ops.op_opts "set-block-property")
          [Outliner_ops.set_block_property uuid "logseq.property.asset/align" (W.Keyword value)])) [] in
  let open_source = match b.block_asset_url with
    | None | Some "" ->
        [item "folder-pin" "asset/show-file-in-folder" (fun () -> show_image_file (Asset_store.asset_path repo file))]
    | Some url when http_media_url url -> [item "external-link" "asset/open-in-browser" (fun () -> Platform.open_url url)]
    | Some _ -> [] in
  let confirm_delete () =
    Dialogs_state.ask ~title:(I18n.t "asset/confirm-delete-image")
      ~desc:(I18n.t "asset/confirm-delete-image-desc")
      ~destructive:true ~confirm_label:(I18n.t "asset/delete")
      ~on_confirm:(fun () -> if Runtime.repo () = repo then delete_asset uuid) () in
  Lui_elements.menu_trigger ~accessibility_identifier:("asset-menu-btn-" ^ uuid)
    ~label:(I18n.t "ui/show-more") ~icon:(`app "dots-vertical")
    (Ui_components.dropdown_menu ~min_width:192
      ([Ui_components.submenu ~icon:(`app "layout-align-left") ~text:(I18n.t "asset/align") (List.map align ["left"; "center"; "right"]);
        item "copy" "asset/copy" (fun () -> copy_image (image_node ()) source)]
       @ open_source
       @ if allow_delete then
           [ Menu_item.separator ~key:"separator" ()
           ; item ~variant:`destructive "trash" "asset/delete" confirm_delete ]
         else []))

let image_alignment (b : Model.block) =
  match b.block_asset_align with
  | Some "center" -> `center | Some "right" -> `end_ | _ -> `start

let resizable_image context uuid b ~width_state ~drag ~trigger ~action_menu =
  let open Lui_elements in
  let hovered = Signal.state context.Lui_ui.ui_scheduler false in
  let width_s = Signal.value width_state in
  let width = Runtime.signal_get width_state in
  let grip_width = if width < 48 then 10 else 16 in
  let main = image_alignment b in
  (* When the user drags the aligned edge, hold the opposite edge still
     until release. Centered images instead expand equally on both sides. *)
  let offset active w =
    match active, main with
    | Some (_, `Left, _, start_width), `start -> float_of_int (start_width - w)
    | Some (_, `Right, _, start_width), `end_ -> float_of_int (w - start_width)
    | _ -> 0. in
  let frame_width active w =
    match active with
    | Some (_, _, _, start_width) -> w + max 0 (32 - start_width)
    | None -> max 32 w in
  let grip_height w = max 30 (image_height b w * 15 / 100) in
  let grip_y w = float_of_int ((max 32 (image_height b w) - grip_height w) / 2) in
  let cancel _ =
    Option.iter (fun (_, _, _, width) -> Runtime.signal_set width_state width)
      (Runtime.signal_get drag);
    Runtime.signal_set drag None in
  let save width =
    ignore (Outliner_ops.apply_and_refresh
      ~opts:(Outliner_ops.op_opts "set-block-property")
      [ Outliner_ops.set_block_property uuid "logseq.property.asset/resize-metadata"
          (W.Map [W.Keyword "width", W.Int width]) ]) in
  let update finish (detail : Lui_protocol.pointer_detail) =
    match Runtime.signal_get drag with
    | None -> ()
    | Some (origin, side, start_x, start_width) ->
        if not (Runtime.reload_origin_current origin) || Ui_services.env_publishing () then cancel detail
        else begin
          let dx = int_of_float ((detail.x -. start_x) *. (if main = `center then 2. else 1.)) in
          let minimum = min 60 start_width in
          let width = max minimum (start_width + (if side = `Left then -dx else dx)) in
          Runtime.signal_set width_state width;
          if finish then begin
            Runtime.signal_set drag None;
            if width <> start_width then save width
          end
        end in
  let handle side =
    let name = if side = `Left then "left" else "right" in
    let grip_x active w =
      if side = `Left then 0. else float_of_int (frame_width active w - grip_width) in
    let grip = box ~accessibility_identifier:("asset-resize-" ^ name ^ "-" ^ uuid)
      ~style_class:"image-resize" ~width:grip_width ~padding_horizontal:((grip_width - 6) / 2)
      ~opacity:(reactive (fun hover active -> if hover || Option.is_some active then 1. else 0.)
        (Signal.value hovered) (Signal.value drag))
      ~pointer_capture:true ~data_attrs:["data-no-dnd", "true"]
      ~on_pointer_down:(fun detail ->
        if detail.Lui_protocol.button = 0 then
          Option.iter (fun origin -> Runtime.signal_set drag
            (Some (origin, side, detail.x, Runtime.signal_get width_state))) (Runtime.capture_reload_origin ()))
      ~on_pointer_move:(update false) ~on_pointer_up:(update true)
      ~on_pointer_cancel:cancel
      [ Ui_parts.int_prop Lui_protocol.HeightValue
          ~value:(reactive grip_height width_s)
          (box ~width:6 ~inert:true ~background:"rgba(0,0,0,0.3)"
             ~border_color:"#e5e7eb" ~border_width:1 ~corner_radius:3 []) ] in
    overlay_child ~x:(reactive grip_x (Signal.value drag) width_s) ~y:(reactive grip_y width_s) grip in
  let preview = Ui_parts.int_prop Lui_protocol.WidthValue ~value:(reactive frame_width (Signal.value drag) width_s)
    (overlay [trigger; handle `Left; handle `Right]) in
  let size = 24 in
  let menu =
    (* The native icon trigger has an intrinsic width of 32. Center its
       glyph and clip both paint and hit testing to the compact frame. *)
    let surface = "var(--ls-primary-background-color)" in
    (* The native menu trigger reveals its icon on keyboard focus. *)
    let icon = Ui_parts.float_prop Lui_protocol.IconOpacity
      ~value:(reactive (fun hover -> if hover then 1. else 0.) (Signal.value hovered))
      (Ui_components.with_props [Ui_components.Prop.background "transparent"] action_menu) in
    Ui_components.with_props [Ui_components.Prop.overflow `hidden] @@
    column ~main:`center ~cross:`center ~width:size ~height:size ~corner_radius:5
      ~background:(reactive (fun hover -> if hover then surface else "transparent")
        (Signal.value hovered))
      [icon] in
  let children =
    if width < 64 || image_height b width < 48 then [preview; menu]
    else [preview; Ui_components.with_props
      [Ui_components.Prop.position `absolute; Ui_components.Prop.inset_top 4.;
       Ui_components.Prop.inset_right 4.] menu] in
  let asset = Ui_components.with_props [Ui_components.Prop.position `relative] @@
    row ~cross:`center ~gap:4
      ~on_pointer_enter:(fun () -> Runtime.signal_set hovered true)
      ~on_pointer_leave:(fun () -> Runtime.signal_set hovered false)
      children in
  Ui_parts.float_prop Lui_protocol.InsetLeft
    ~value:(reactive offset (Signal.value drag) width_s)
    (Ui_components.with_props [Ui_components.Prop.position `relative] @@
     row ~main ~cross:`center [asset])

let block_view_content ~image_mode uuid (b : Model.block) : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  let ext = Option.value b.Model.block_asset_type ~default:"" in
  let is_pdf = ext = "pdf" in
  let file_title = not (is_pdf || is_media ext) in
  let filename_attr = "data-pdf-asset-filename" in
  let open_pdf = open_pdf_asset ~uuid ~ext ~b in
  (* TODO(component): the logseq-div extension element + its
     click event carry the native asset-resolution contract — the
     attrs could ride ~data_attrs but the extension tag itself has no
     kind equivalent *)
  (* Title flow hit-tests wrapped links one line at a time. *)
  Lui_elements.mount context ?parent (Logseq_el.el ~tag:(if file_title then "span" else "div")
    ~style_class:(if file_title then "block-title-wrap" else "asset-container")
    ~attrs:
      ([ ("data-asset-uuid", uuid); ("data-asset-type", ext) ]
       @ if is_pdf then [ ("data-keep-selection", "true") ] else [])
    ~events:(if is_pdf then "click auxclick" else "")
    ~on_dom_event:(fun name payload ->
      if is_pdf then
        let event = Option.fold ~none:Js.Json.null ~some:Js.Json.parseExn payload in
        let filename_target =
          Option.is_some
            (Option.bind (Ui_dom_native.jfield "target" event) (fun target ->
               Platform.get_attribute target filename_attr))
        in
        match name with
        | "click" ->
            (* The native host also emits a DOM click after the filename press. *)
            let filename_press =
              Ui_dom_native.jnum "detail" event > 0. && filename_target
            in
            if not filename_press then
              let modifier = if Ui_services.env_is_mac () then "metaKey" else "ctrlKey" in
              open_pdf ~shift:(Ui_dom_native.jbool "shiftKey" event) (Ui_dom_native.jbool modifier event)
        | "auxclick" when Ui_dom_native.jnum "button" event = 1. && filename_target ->
            Platform.request_prevent ();
            Platform.request_stop ();
            (match b.block_asset_url with
             | Some url when pdf_requires_browser uuid url -> Platform.open_url url
             | _ -> !Pdf_state.open_tab uuid)
        | _ -> ())
    [ (if is_pdf then
         let is_open = function
           | Some asset -> asset.Model.pdf_block_uuid = Some uuid
           | None -> false
         in
         Ui_components.with_props (Ui_components.Prop.cursor `pointer :: Render_inline.reference_hover) @@
         Lui_elements.text ~value:b.block_title
           ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))"
           ~background:(reactive (fun asset ->
             if is_open asset then "var(--lx-accent-04, var(--rx-accent-04))"
             else "transparent") (Pdf_assets.current_asset_signal context))
           ~corner_radius:4 ~padding_horizontal:3
           ~data_attrs:[ filename_attr, "true"; "data-lp-ref", uuid ]
           ~on_press_detail:(fun detail ->
             if detail.Lui_protocol.button = 0 then
               let mod_click =
                 if Ui_services.env_is_mac () then detail.Lui_protocol.modifiers land 4 <> 0
                 else detail.Lui_protocol.modifiers land 1 <> 0
               in
               open_pdf ~shift:(detail.modifiers land 2 <> 0) mod_click)
           []
       else
         let file = uuid ^ "." ^ ext in
         let source =
           match b.Model.block_asset_url with
           | Some url when url <> "" -> url
           | _ -> asset_source file
         in
         if is_image ext then begin
           let clicked = ref None in
           (* Reconciliation can retain the previous image instead of the
              node allocated when its dimensions were updated. *)
           let mounted_image () =
             Option.map (Lui_runtime.canonical_node context.Lui_ui.ui_application) !clicked
           in
           let open_ () =
             open_image_lightbox ~numbering:`From_clicked
               ~selector:".asset-container img"
               ~clicked:(mounted_image ()) ~source ~alt:file in
           let width, height = image_block_dimensions b in
           let width_state = Signal.state context.ui_scheduler width in
           let drag = Signal.state context.ui_scheduler None in
           let image_node =
             Lui_elements.custom (fun context parent ->
               let node =
                 Lui_elements.mount context ?parent
                   (Ui_components.with_props
                      [ Ui_components.Prop.image_fit `fit
                      ; Ui_components.Prop.accessibility_label
                          (if b.block_title = "" then file else b.block_title) ] @@
                    Ui_parts.int_prop Lui_protocol.WidthValue ~value_signal:(Signal.value width_state)
                    (Ui_parts.int_prop Lui_protocol.HeightValue
                      ~value:(reactive (image_height b) (Signal.value width_state))
                    (Lui_elements.image ~url:source
                      ~data_attrs:(reactive (function
                        | None -> [] | Some _ -> ["data-asset-resizing", "true"]) (Signal.value drag))
                      ~accessibility_identifier:("asset-img-" ^ uuid)
                      ~corner_radius:4 ~background:Render_inline.image_backdrop
                      ~alt:"" ~loading:`lazy_ [])))
               in
               (match b.Model.block_asset_width, b.Model.block_asset_height with
                | None, _ | _, None ->
                    register_asset_measurement node uuid source;
                    Signal.on_dispose context.Lui_ui.ui_scope
                      (fun () -> finish_asset_measurement node)
                | _ -> ());
               clicked := Some node;
               node)
           in
           let open_key nav =
             match nav.Lui_elements.key with
             | "Enter" | " " -> open_ ()
             | _ -> ()
           in
           let tiny = width < 32 || height < 32 in
           let container =
             if tiny then
               Lui_elements.row ~key:("asset-lb-open-" ^ uuid)
                 ~min_height:32 ~cross:`center ~gap:8
                 ~on_navigation_key:open_key
                 [ Lui_elements.row ~key:("asset-lb-frame-" ^ uuid)
                     ~min_width:32 ~min_height:32 ~main:`center ~cross:`center
                     ~background:"var(--lx-gray-02, var(--rx-gray-02))"
                     ~border_width:1
                     ~border_color:"var(--lx-gray-06, var(--rx-gray-06))"
                     ~corner_radius:6
                     [ image_node ] ]
             else
               Lui_elements.row ~key:("asset-lb-open-" ^ uuid)
                 ~on_navigation_key:open_key
                 [ image_node ]
           in
           let lightbox_target child = Ui_parts.pressable ~on_press:(fun _ -> open_ ()) child in
           let preview = lightbox_target container in
           if image_mode = `Read_only || image_mode = `Reference Render_inline.Preview then preview else
           let menu = image_menu ~allow_delete:(image_mode = `Editable) uuid b ~source ~file ~image_node:mounted_image in
           resizable_image context uuid b ~width_state ~drag ~trigger:preview ~action_menu:menu
         end
         else if audio_extension ext || video_extension ext then
           let source = media_playback_source source in
           let audio_webm =
             ext = "webm" && Str_util.starts_with b.Model.block_title "Audio-"
             && Platform.is_mac ()
             && (http_media_url source || Option.is_some (local_webm_path source))
           in
           let is_video = video_extension ext && not audio_webm in
           let label = if is_video || b.Model.block_title = "" then file else b.Model.block_title in
           media_player ~uuid ~source ~label ~is_video ~audio_webm b
         else
           let label = Views_wire.asset_file_label ~title:b.block_title ~uuid ~ext in
           file_link ~source ~label b) ]))

let asset_view ~image_mode uuid (b : Model.block) : Lui_elements.t =
  let pending ext file =
    let missing = I18n.t1 "asset/missing-file" ("assets/" ^ file) in
    match preview_dimensions b with
    | Some (width, height) when is_image ext ->
        Lui_elements.row ~width:(max 32 width) ~height:(max 32 height)
          ~background:Render_inline.image_backdrop ~corner_radius:4
          ~main:`center ~cross:`center
          [ Lui_elements.icon ~name:(`app "photo") ~point_size:16
              ~foreground:"var(--ls-secondary-text-color)" ~tooltip:missing [] ]
    | Some (width, height) ->
        (* A wrapped filename can be taller than the reserved media slot. *)
        Lui_elements.column ~width ~min_height:height [Lui_elements.text ~value:missing []]
    | None -> Lui_elements.text ~value:missing []
  in
  let content = block_view_content ~image_mode uuid b in
  (* Keep the edit-excluded asset container as narrow as the filename. *)
  let content = match b.block_asset_type with
    | Some ext when not (is_media ext) -> Lui_elements.column ~cross:`start [content]
    | _ -> content
  in
  with_asset_file uuid b ~pending content

let block_view = asset_view ~image_mode:`Editable
let content_view = asset_view ~image_mode:`Read_only

let reference_view kind uuid (b : Model.block) =
  let preview = asset_view ~image_mode:(`Reference kind) uuid b in
  match kind, b.block_asset_type with
  | Render_inline.Editor_reference, Some ext when is_image ext ->
      let title = if String.trim b.block_title = "" then uuid ^ "." ^ ext else b.block_title in
      Lui_elements.text ~value:("[[" ^ title ^ "]]") []
  | (Standalone_reference | Inline_reference), Some ext when is_image ext ->
      (* Keep the image hit target tight and leave space to edit the block,
         even when the image fills the available width. *)
      Ui_components.with_props [Ui_components.Prop.padding_bottom 8] @@
      Lui_elements.column ~container_relative_frame:`horizontal ~cross:(image_alignment b) [preview]
  | _ -> preview

let installed = ref false

let install () =
  if not !installed then begin
    installed := true;
    Render_inline.inline_asset_renderer := Some reference_view;
    Editor_actions.upload_file_snapshots := upload_file_snapshots;
    (* "upload" is dispatched by the shared editor command dispatcher —
       Editor_cmds calls pick_files through the installed host *)
    (* window-level file drop — the native host posts
       platform_event "file-drop" {"paths": [...]} when files are dropped
       on the window *)
    Dom_ext.add_natural_size_observer (fun () ->
        flush_asset_measurements ();
        match !lightbox_natural_size_handler with
        | Some handler -> handler ()
        | None -> ());
    Platform.add_event_listener "file-drop" (fun payload ->
        match payload with
        | Js.Json.JObject kvs -> (
            match List.assoc_opt "paths" kvs with
            | Some (Js.Json.JArray items) ->
                upload_paths
                  (List.filter_map Js.Json.decodeString
                     (Array.to_list items))
            | _ -> ())
        | _ -> ())
  end
