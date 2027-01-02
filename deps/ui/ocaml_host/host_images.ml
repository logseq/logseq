module Resource=Lui_resource
module Loaders=Lui_resource_loaders

type next_frame = Idle | Loading | Buffered of Host_image.frame | Stopped

type playback =
  { decoder : Host_image.animation
  ; image : Lui_scene.image
  ; frames : int
  ; mutable plays : int
  ; mutable index : int
  ; mutable remaining : float
  ; mutable deadline : float option
  ; mutable next : next_frame
  ; mutable owner_ids : int list
  }

type local_file = { path : string; device : int; inode : int; size : int; mtime : float; ctime : float }

type decoded =
  | Still of { image : Lui_scene.image; size : int * int; original : (unit -> bytes) option;
               file : local_file option }
  | Animated of playback
  | Deferred_preview of Lui_scene.image * string
type owner =
  { url : string
  ; max_edge : int
  ; scope : Signal.scope
  ; entry : decoded Resource.entry
  ; mutable preview : Lui_scene.image option
  }
type t={pixel_scale:(unit -> float) option;cache:decoded Resource.t;owners:(int,owner) Hashtbl.t;
  pending:(int,int option) Hashtbl.t;visible:int -> bool;
  mutable recent:(string * local_file * Lui_scene.image) list;
  playing:(int,playback) Hashtbl.t;executor:Resource.executor;
  defer_webp:bool;previews:(int,string) Hashtbl.t;
  source:Lui_store.t -> int -> string -> Lui_resource_loaders.source;on_change:int -> unit;mutable disposed:bool}

(* Only resolve pasted share URLs inside the active graph's asset directory. *)
let shared_asset_path ~asset_dir uri =
  let root = Uri.of_string (Platform_native.external_file_url ~windows:true asset_dir) in
  let path = Uri.pct_decode (Uri.path uri) in
  let prefix = Uri.pct_decode (Uri.path root) ^ "/" in
  if Uri.scheme uri <> Some "file" || Uri.host uri <> Uri.host root
     || Uri.userinfo uri <> None || Uri.port uri <> None
     || not (String.starts_with ~prefix path) then None
  else
    let start = String.length prefix in
    let name = String.sub path start (String.length path - start) in
    match String.split_on_char '.' name with
    | [uuid; ext] when Wire.is_canonical_uuid_string uuid
        && ext <> "" && String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' -> true | _ -> false) ext ->
        Some (Resource_native.asset_path ~asset_dir name)
    | _ -> None

let hex_of_color = function
  | Some { Lui_scene.r; g; b; _ } -> Some (Printf.sprintf "#%02x%02x%02x" r g b)
  | None -> None

let theme_math_ink () =
  match hex_of_color (Theme_vars.color_of "var(--ls-primary-text-color)") with
  | Some _ as ink -> ink
  | None -> hex_of_color (Theme_vars.color_of "foreground")

let resolve_math_ink = function
  | None -> theme_math_ink ()
  | Some color -> (
      match hex_of_color (Theme_vars.color_of color) with
      | Some _ as ink -> ink
      | None -> theme_math_ink ())

let source_of_url url =
  let uri = Uri.of_string url in
  match Uri.scheme uri, Uri.host uri with
  | Some "file", (None | Some "") -> Loaders.Path (Platform_native.file_uri_path uri)
  | Some "file", Some host when Sys.win32 ->
      (match Option.bind (Resource_native.current_asset_dir ()) (fun asset_dir ->
         shared_asset_path ~asset_dir uri) with
       | Some path -> Loaders.Path path
       | None when host = "localhost" -> Loaders.Path (Platform_native.file_uri_path uri)
       | None -> Loaders.Bytes Bytes.empty)
  | Some "file", Some "localhost" -> Loaders.Path (Platform_native.file_uri_path uri)
  | _ ->
      (* Browser image loading in master does not impose a Logseq-level
         private-network policy. Match it for remote image content; general
         application fetches keep their stricter default. *)
      Loaders.Fetch { (Lui_plugin_fetch.request url) with allow_private = true }

let animation_executor = lazy (
  let jobs = Queue.create () in
  let lock = Mutex.create () in
  let ready = Condition.create () in
  let rec worker () =
    let job = Mutex.protect lock (fun () ->
      while Queue.is_empty jobs do Condition.wait ready lock done;
      Queue.take jobs) in
    (try job () with exn ->
      Printf.eprintf "[native image] %s\n%!" (Printexc.to_string exn));
    worker ()
  in
  for _ = 1 to 2 do ignore (Thread.create worker ()) done;
  fun job -> Mutex.protect lock (fun () ->
    Queue.add job jobs;
    Condition.signal ready))

let animation_slots = Semaphore.Counting.make 4
let still_image_slots = Semaphore.Counting.make 2

let decode_animation f =
  Semaphore.Counting.acquire animation_slots;
  Fun.protect ~finally:(fun () -> Semaphore.Counting.release animation_slots) f

let stop playback =
  playback.next <- Stopped;
  playback.deadline <- None;
  Host_image.finish_animation playback.decoder

let create ?pixel_scale ?executor ?(source=fun _store _id url -> source_of_url url) ?(visible=fun _ -> true)
    ?(defer_webp=false) ~on_change () =
  let publish=ref (fun () -> invalid_arg "Image cache is not initialized") in
  let load_executor = Option.value executor ~default:Resource.executor_domain in
  let executor job = match executor with
    | Some run -> run job
    | None -> Lazy.force animation_executor job in
  let load job=load_executor (fun () -> job ();Host.enqueue (fun () -> !publish ())) in
  let playing = Hashtbl.create 4 in
  let previews = Hashtbl.create 4 in
  let retire = function
    | Still _ -> ()
    | Deferred_preview (image, path) ->
        Hashtbl.remove previews image.iid;
        Sys.remove path
    | Animated playback ->
        Hashtbl.remove playing playback.image.iid;
        stop playback;
        Host_image.close_animation playback.decoder
  in
  let cache=Resource.create ~executor:load ~retire () in
  publish:=(fun () -> ignore (Resource.drain cache));
  {pixel_scale;cache;owners=Hashtbl.create 16;pending=Hashtbl.create 8;recent=[];visible;playing;executor;
   defer_webp;previews;source;on_change;disposed=false}

let detach retired id owner =
  (match Resource.state owner.entry with
   | Ready (Animated p) -> p.owner_ids <- List.filter ((<>) id) p.owner_ids
   | _ -> ());
  retired := owner.scope :: !retired

let release t retired id =
  Hashtbl.remove t.pending id;
  match Hashtbl.find_opt t.owners id with
  | None -> ()
  | Some owner ->
      Hashtbl.remove t.owners id;
      detach retired id owner

let stage_preview encoded =
  Result.bind (Host_image.animated_webp_dimensions encoded) (fun (width, height) ->
    try
      let path, output = Filename.open_temp_file ~mode:[Open_binary] "logseq-webp-" ".webp" in
      try
        output_bytes output encoded;
        close_out output;
        let image = Lui_scene.new_image ~w:width ~h:height Bytes.empty in
        Ok (Deferred_preview (image, path))
      with exn ->
        close_out_noerr output;
        Sys.remove path;
        raise exn
    with Sys_error message -> Error message)

let decode_first_frame task (decoder, (info : Host_image.animation_info)) =
  let first =
    if Resource.task_cancelled task then Error "cancelled"
    else Host_image.next_frame decoder ~restart:false in
  match first with
  | Ok frame when not (Resource.task_cancelled task) ->
      let image = Lui_scene.new_image ~w:info.width ~h:info.height frame.pixels in
      if info.frames = 1 then begin
        Host_image.close_animation decoder;
        Ok (Still { image; size = info.width, info.height; original = None; file = None })
      end else
        Ok (Animated
          { decoder; image; frames = info.frames; plays = info.plays; index = 0
          ; remaining = frame.duration; deadline = None; next = Idle; owner_ids = [] })
  | cancelled_or_failed ->
      Host_image.close_animation decoder;
      match cancelled_or_failed with Ok _ -> Error "cancelled" | Error message -> Error message

let local_file path =
  try
    let stat = Unix.stat path in
    Some { path; device = stat.st_dev; inode = stat.st_ino; size = stat.st_size;
           mtime = stat.st_mtime; ctime = stat.st_ctime }
  with Unix.Unix_error _ -> None

let remember_preview t url file image =
  let rec trim slots budget = function
    | [] -> []
    | _ when slots = 0 -> []
    | (key, _, _) :: rest when key = url -> trim slots budget rest
    | ((_, _, bitmap) as item) :: rest ->
        let remaining = budget - Bytes.length bitmap.Lui_scene.ipix in
        if remaining < 0 then [] else item :: trim (slots - 1) remaining rest in
  let max_images = 16 and max_bytes = 32 * 1024 * 1024 in
  let cost = Bytes.length image.Lui_scene.ipix in
  if cost <= max_bytes then
    t.recent <- (url, file, image) :: trim (max_images - 1) (max_bytes - cost) t.recent

let recent_preview t url =
  List.find_map (fun (key, file, image) ->
    if key = url && local_file file.path = Some file then Some image else None) t.recent

let decode ~max_edge ~defer_webp ~source ~file task encoded =
  let still () =
    (* A scroll can reveal several full-resolution images in one frame.
       Limit in-flight pixel buffers and skip queued images once their
       last owner has scrolled away. *)
    Semaphore.Counting.acquire still_image_slots;
    Fun.protect ~finally:(fun () -> Semaphore.Counting.release still_image_slots) (fun () ->
      if Resource.task_cancelled task then Error "cancelled"
      else Result.map (fun ((image : Lui_scene.image), size) ->
        (* Only reduced previews need a second decode for Copy image. Reopen
           local files on demand and avoid fetching remote images twice. *)
        let original =
          if size = (image.iw, image.ih) then None
          else match source with
            | Loaders.Path path -> Some (fun () ->
                In_channel.with_open_bin path In_channel.input_all |> Bytes.unsafe_of_string)
            | Bytes _ | Fetch _ -> Some (fun () -> encoded) in
        Still {image; size; original; file})
        (Host_image.decode_sized ~max_edge encoded)) in
  if Resource.task_cancelled task then Error "cancelled"
  else if Host_image.animated_webp encoded then
    decode_animation (fun () ->
      if Resource.task_cancelled task then Error "cancelled"
      else if defer_webp then stage_preview encoded
      else Result.bind (Host_image.open_animation encoded) (decode_first_frame task))
  else if not defer_webp && Host_image.animated_gif encoded then
    decode_animation (fun () ->
      if Resource.task_cancelled task then Error "cancelled"
      else Result.bind (Host_image.open_gif_animation encoded) (function
        | Some animation -> decode_first_frame task animation
        | None -> still ()))
  else if not defer_webp && Host_image.animated_avif encoded then
    decode_animation (fun () ->
      let cancelled () = Resource.task_cancelled task in
      if cancelled () then Error "cancelled"
      else match Host_image.open_avif_animation encoded ~cancelled with
        | Some animation -> decode_first_frame task animation
        | None when cancelled () -> Error "cancelled"
        | None -> still ())
  else still ()

let request_image t store id url max_edge scope =
  let source = t.source store id url in
  let load task =
    let file = match source with
      | Loaders.Path path when max_edge > 0 -> local_file path
      | _ -> None in
    match Loaders.bytes_of_source task source with
    | Error _ as error -> error
    | Ok encoded -> decode ~max_edge ~defer_webp:t.defer_webp ~source ~file task encoded
  in
  Resource.request t.cache ~scope ~load
    (Loaders.key_of_source ~kind:("img:" ^ string_of_int max_edge) source)

let request_math t url scope =
  let dark = Theme_vars.current_dark () in
  let resource = Native_katex.resource_of_url url in
  let ink =
    match resource with
    | Some (r : Native_katex.resource) -> resolve_math_ink r.ink
    | None -> theme_math_ink ()
  in
  let key = Printf.sprintf "math:%b:%s:%s" dark (Option.value ink ~default:"auto") url in
  let prepare () =
    match resource with
    | None -> Error "Invalid formula URL"
    | Some resource ->
        Host_math.prepare ?ink ?font_size:resource.font_size ~dark
          ~tex:resource.tex ~display:resource.display () in
  let load =
    (* On a hit request only attaches the new scope. Avoid shaping twice. *)
    if Resource.mem t.cache key then fun _ -> invalid_arg "Existing formula requested a second load"
    else
      let prepared = prepare () in
      fun task ->
        Semaphore.Counting.acquire still_image_slots;
        Fun.protect ~finally:(fun () -> Semaphore.Counting.release still_image_slots) (fun () ->
          if Resource.task_cancelled task then Error "cancelled"
          else Result.map (fun draw ->
            let image = draw () in
            Still {image; size = (image.Lui_scene.iw, image.ih); original = None; file = None})
            prepared) in
  Resource.request t.cache ~scope ~load key

let sync_node t retired store id =
  let url =
    if Lui_store.mem store id && Lui_store.kind store id = "image"
       && Lui_store.prop store id "image" = None
    then Lui_store.string_prop store id "url"
    else None
  in
  (* Only resize fixed-size lazy thumbnails. The lightbox and export
     resolve independent full-resolution resources for the same URL. *)
  let lazy_image = url <> None && Lui_store.string_prop store id "loading" = Some "lazy" in
  let max_edge =
    match t.pixel_scale with
    | Some scale when lazy_image ->
        (match Lui_store.int_prop store id "width", Lui_store.int_prop store id "height" with
         | Some w, Some h when w > 0 && h > 0 && Lui_store.prop store id "source-width" = None ->
             int_of_float (ceil (float (max w h) *. scale ()))
         | _ -> 0)
    | _ -> 0 in
  match url, Hashtbl.find_opt t.owners id with
  | Some url, Some owner when owner.url = url &&
      (owner.max_edge = max_edge ||
       (lazy_image && Lui_query.data_attr store id "data-asset-resizing" = Some "true")) -> ()
  | url, previous ->
      (* Keep the last pixels on screen while the final resolution decodes. *)
      let preview = match url, previous with
        | Some url, Some owner when lazy_image && owner.url = url ->
            (match Resource.state owner.entry with
             | Ready (Still {image; _}) -> Some image
             | Loading -> owner.preview
             | _ -> None)
        | Some url, _ when max_edge > 0 -> recent_preview t url
        | _ -> None in
      release t retired id;
      Option.iter
        (fun url ->
          if lazy_image && not (t.visible id)
          then Hashtbl.replace t.pending id (Option.map (fun image -> image.Lui_scene.iid) preview)
          else begin
            Hashtbl.remove t.pending id;
            let scope = Signal.scope "native-image" in
            let entry =
              if Native_katex.is_resource_url url
                 && Lui_query.data_attr store id "data-plugin-image-private" = None
                 && Lui_query.data_attr store id "data-chat-attachment" <> Some "true"
              then request_math t url scope
              else request_image t store id url max_edge scope in
            let owner = { url; max_edge; scope; entry; preview } in
            Hashtbl.add t.owners id owner;
            Resource.watch ~scope entry (fun entry ->
              let had_preview = Option.is_some owner.preview in
              owner.preview <- None;
              match Resource.state entry with
              | Loading -> ()
              | Ready (Still {image; file; _}) ->
                  Option.iter (fun file -> remember_preview t url file image) file;
                  t.on_change id
              | Ready (Deferred_preview (image, path)) ->
                  Hashtbl.replace t.previews image.iid path;
                  t.on_change id
              | Ready (Animated p) ->
                  p.owner_ids <- id :: p.owner_ids;
                  if p.next <> Stopped then Hashtbl.replace t.playing p.image.iid p;
                  t.on_change id
              | Failed error ->
                  if had_preview then t.on_change id;
                  Printf.eprintf "[native image] %s: %s\n%!" url error)
          end)
        url

let sync_batch t store batch =
  if t.disposed then invalid_arg "Image cache is disposed";
  let dropped = ref false and retired = ref [] in
  let dirty = Hashtbl.create 8 in
  List.iter
    (function
      | Lui_protocol.DropNode id | DetachSubtree id ->
          dropped := true;
          release t retired id
      | CreateNode (id, kind) ->
          dropped := true;
          release t retired id;
          if kind = Image then Hashtbl.replace dirty id ()
      | CreateExtension (id, _, _) ->
          dropped := true;
          release t retired id
      | SetProp (id, DataAttrs, _) | RemoveProp (id, DataAttrs)
        when Hashtbl.mem t.owners id -> Hashtbl.replace dirty id ()
      | SetProp (id, (UrlValue | ImageIdValue | LoadingValue | WidthValue | HeightValue | SourceWidth), _)
      | RemoveProp (id, (UrlValue | ImageIdValue | LoadingValue | WidthValue | HeightValue | SourceWidth)) ->
          Hashtbl.replace dirty id ()
      | _ -> ())
    batch.Lui_protocol.ops;
  if !dropped then begin
    Hashtbl.filter_map_inplace
      (fun id owner ->
        if Lui_store.mem store id then Some owner
        else (detach retired id owner; None))
      t.owners;
    Hashtbl.filter_map_inplace
      (fun id preview -> if Lui_store.mem store id then Some preview else None)
      t.pending
  end;
  (* Image constructor patches set url before loading. Deferring the load
     decision until the whole batch is applied keeps a lazy image from
     starting an eager fetch in between those two property ops. *)
  Hashtbl.iter (fun id () -> sync_node t retired store id) dirty;
  List.iter Signal.dispose_scope !retired

let sync_visible t store =
  let ids=Hashtbl.fold (fun id _ acc -> id::acc) t.pending [] in
  let retired=ref [] in
  List.iter (fun id ->
    if not (Lui_store.mem store id) then Hashtbl.remove t.pending id
    else if t.visible id then sync_node t retired store id) ids;
  List.iter Signal.dispose_scope !retired


let refresh_math t store =
  let ids =
    Hashtbl.fold (fun id owner ids ->
      if Native_katex.is_resource_url owner.url then id :: ids
      else ids) t.owners []
  in
  let retired = ref [] in
  List.iter (fun id ->
    release t retired id;
    sync_node t retired store id) ids;
  List.iter Signal.dispose_scope !retired

let image_of t id = match Hashtbl.find_opt t.owners id with
  | Some owner -> (match Resource.state owner.entry with
      | Ready (Still {image; _} | Deferred_preview (image, _)) -> Some image
      | Ready (Animated p) -> Some p.image
      | Loading -> owner.preview
      | Failed _ -> None)
  | None ->
      match Hashtbl.find_opt t.pending id with
      | Some (Some iid) -> List.find_map (fun (_, _, image) ->
          if image.Lui_scene.iid = iid then Some image else None) t.recent
      | _ -> None

let natural_size t id =
  match Hashtbl.find_opt t.owners id with
  | Some owner ->
      (match Resource.state owner.entry with
       | Ready (Still {size; _}) -> Some size
       | Ready (Animated {image; _} | Deferred_preview (image, _)) -> Some (image.iw, image.ih)
       | Loading | Failed _ -> None)
  | None -> None

let clipboard_png t id =
  let encode (image : Lui_scene.image) =
    Host_png.encode_compressed ~w:image.iw ~h:image.ih (Host_png.unpremultiply image.ipix) in
  match Hashtbl.find_opt t.owners id with
  | None -> None
  | Some owner ->
      match Resource.state owner.entry with
      | Ready (Still {original = Some original; _}) -> Some (fun () ->
          match Host_image.decode (original ()) with
          | Ok image -> encode image
          | Error message -> failwith message)
      | Ready (Still {image; original = None; _} | Animated {image; _}) -> Some (fun () -> encode image)
      | Ready (Deferred_preview _) | Loading | Failed _ -> None

let resolve_export_image t image =
  match Hashtbl.find_opt t.previews image.Lui_scene.iid with
  | None -> Some image
  | Some path ->
      let result =
        try decode_animation (fun () ->
          let encoded = In_channel.with_open_bin path In_channel.input_all in
          Host_image.animated_webp_preview (Bytes.unsafe_of_string encoded))
        with Sys_error message -> Error message
      in
      match result with
      | Ok preview -> Some preview
      | Error message ->
          Printf.eprintf "[native image export] %s\n%!" message;
          None

let export_image_resolver t =
  if Hashtbl.length t.previews = 0 then None else Some (resolve_export_image t)

let queue_frame t p =
  let restart = p.index + 1 = p.frames in
  p.next <- Loading;
  t.executor (fun () ->
    let result = decode_animation (fun () -> Host_image.next_frame p.decoder ~restart) in
    Host.enqueue (fun () ->
      if p.next <> Stopped then
        match result with
        | Ok frame -> p.next <- Buffered frame
        | Error message ->
            Printf.eprintf "[native image] %s\n%!" message;
            stop p))

let tick t ~now ~visible ~on_frame =
  let earliest = ref infinity in
  Hashtbl.filter_map_inplace (fun _ p ->
    let visible_ids = List.filter visible p.owner_ids in
    (match visible_ids with
     | [] ->
         Option.iter (fun deadline ->
           p.remaining <- Float.max 0. (deadline -. now);
           p.deadline <- None) p.deadline
     | _ ->
         let deadline = match p.deadline with
           | Some time -> time
           | None -> now +. p.remaining in
         if p.next <> Stopped then p.deadline <- Some deadline;
         (match p.next with
          | Buffered frame when now >= deadline ->
              Bytes.blit frame.pixels 0 p.image.ipix 0 (Bytes.length frame.pixels);
              Lui_scene.image_changed p.image;
              List.iter on_frame visible_ids;
              p.index <- p.index + 1;
              if p.index = p.frames then begin
                p.index <- 0;
                if p.plays > 0 then p.plays <- p.plays - 1
              end;
              if p.index + 1 = p.frames && p.plays = 1 then stop p
              else begin
                p.deadline <- Some (now +. frame.duration);
                queue_frame t p
              end
          | Idle -> queue_frame t p
          | _ -> ());
         Option.iter (fun time ->
           if time > now then earliest := Float.min !earliest time) p.deadline);
    if p.next = Stopped then None else Some p) t.playing;
  !earliest

let owner_url t id =
  match Hashtbl.find_opt t.owners id with
  | Some owner -> Some owner.url
  | None -> None
let owner_count t=Hashtbl.length t.owners
let resource_count t=Resource.length t.cache

let dispose t =
  if not t.disposed then begin
    t.disposed<-true;
    Hashtbl.iter (fun _ owner -> Signal.dispose_scope owner.scope) t.owners;
    Hashtbl.clear t.owners;Hashtbl.clear t.pending;t.recent <- [];
    Resource.clear t.cache;Resource.unregister t.cache
  end

(* Export support: scan retained nodes and start their image loads. *)
let sync_image_node t store id =
  let retired = ref [] in
  sync_node t retired store id;
  List.iter Signal.dispose_scope !retired

let sync_subtree t store root =
  let retired = ref [] in
  Lui_store.iter_preorder ~root store (fun id ->
    if Lui_store.kind store id = "image" then sync_node t retired store id);
  List.iter Signal.dispose_scope !retired

(* Drive load completion without the host event queue so a synchronous
   exporter can wait for images. *)
let pump t = ignore (Resource.drain t.cache)

let loading_count t =
  Hashtbl.fold
    (fun _ owner acc ->
      match Resource.state owner.entry with
      | Resource.Loading -> acc + 1
      | _ -> acc)
    t.owners 0
