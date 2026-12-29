(* Icon resolution for the paint image_of hook.

   The app pushes one "app-icons" envelope at boot on the native
   boot: {name: svg-source}. The paint pass reaches us with the node's
   "name"/"icon" prop and we rasterize lazily per (name, size) —
   Lui_svg.render already yields premultiplied scene images. *)

module J = Yojson.Safe

(* Full wire names keep application and framework assets in separate namespaces. *)
let svgs : (string, string) Hashtbl.t = Hashtbl.create 256

(* (name, w, h) -> rendered image; entries that fail to parse keep a
   negative cache so a bad icon can't re-fail every frame. *)
let cache :
    (string * int * int * Lui_scene.color option, Lui_scene.image option)
    Hashtbl.t =
  Hashtbl.create 256

(* the app pushes data URIs ("data:image/svg+xml,<percent-encoded>");
   Lui_svg.parse wants the raw document *)
let svg_payload (s : string) =
  let prefix = "data:image/svg+xml," in
  let n = String.length s and pn = String.length prefix in
  if n <= pn || String.sub s 0 pn <> prefix then s
  else
    let body = String.sub s pn (n - pn) in
    let buf = Buffer.create (String.length body) in
    let rec dec i =
      if i < String.length body then
        match body.[i] with
        | '%' when i + 2 < String.length body ->
          (match
             int_of_string_opt ("0x" ^ String.sub body (i + 1) 2)
           with
           | Some c -> Buffer.add_char buf (Char.chr c); dec (i + 3)
           | None -> Buffer.add_char buf '%'; dec (i + 1))
        | '+' -> Buffer.add_char buf ' '; dec (i + 1)
        | c -> Buffer.add_char buf c; dec (i + 1)
    in
    dec 0;
    Buffer.contents buf

let install (payload : string) =
  match J.from_string payload with
  | `Assoc kvs ->
    Hashtbl.reset svgs;
    List.iter
      (fun (name, v) ->
         match v with
         | `String s -> Hashtbl.replace svgs ("app:" ^ name) (svg_payload s)
         | _ -> ())
      kvs;
    Hashtbl.reset cache
  | _ -> ()

let count () = Hashtbl.length svgs

let icon_name store id =
  match Lui_store.string_prop store id "name" with
  | Some _ as n -> n
  | None -> (match Lui_store.string_prop store id "icon" with
    | Some _ as name -> name
    | None -> (match Lui_store.kind store id with
      | "select" | "combobox" -> Some "chevron-down"
      | _ -> None))

(* Application assets resolve from the shared registry and bundled Tabler data.
   Bare names belong to framework chrome; neither namespace aliases the other. *)
let svg_of name =
  match Hashtbl.find_opt svgs name with
  | Some _ as svg -> svg
  | None ->
      let resolved =
        if String.starts_with ~prefix:"app:" name then
          let asset = String.sub name 4 (String.length name - 4) in
          match Icon_tabler_data.tabler_children asset with
          | [] -> None
          | children -> Some (Icons.svg_of_children ~size:24. asset children)
        else List.assoc_opt name Host_builtin_icons.all
      in
      Option.iter (fun svg -> Hashtbl.add svgs name svg) resolved;
      resolved

(* SVG currentColor shares the painter's declared foreground resolution. *)
let effective_fg hooks store id =
  match Lui_store.kind store id with
  | "select" | "combobox" ->
      let state = Lui_paint.effective_state hooks store id in
      if state.hovered && not state.disabled && Lui_store.prop store id "hover-foreground" <> None
      then Lui_paint.node_foreground hooks store id state
      else Theme_vars.color_of "muted-foreground"
  | _ -> (match Lui_paint.declared_foreground hooks store id with
      | Some _ as ink -> ink | None -> Theme_vars.color_of "foreground")

let index_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then None
    else if String.sub s i m = sub then Some i
    else go (i + 1)
  in
  go 0

(* Inject color="<css>" on the root <svg> tag so stroke/fill=
   "currentColor" (tabler glyphs, pushed app icons) resolves to the
   element's foreground; a root-level color attribute is kept. *)
let with_color src css =
  match index_sub src "<svg" with
  | None -> src
  | Some i -> (
    try
      let gt = String.index_from src i '>' in
      let tag = String.sub src i (gt - i) in
      match index_sub tag "color=" with
      | Some _ -> src
      | None ->
        String.sub src 0 gt
        ^ " color=\"" ^ css ^ "\""
        ^ String.sub src gt (String.length src - gt)
    with Not_found -> src)

(* debug: resolution status for tree dumps — "ok:<name>" when an svg
   matches, "miss:<name>" when nothing does. *)
let resolved_name store id =
  match icon_name store id with
  | None -> None
  | Some name -> (
    match svg_of name with
    | Some _ -> Some ("ok:" ^ name)
    | None -> Some ("miss:" ^ name))

external gtk3_controls_available : dark:bool -> bool = "logseq_gtk_window_controls_available"
external gtk3_metrics : unit -> (int * int * int * int) option = "logseq_gtk_window_controls_geometry"
external gtk3_set_dark : bool -> unit = "logseq_gtk_window_controls_set_dark"

external gtk3_control_image :
  int -> int * int * float -> bool * bool * bool * bool -> bytes option
  = "logseq_gtk_window_control"
external window_control_generation : unit -> int = "logseq_gtk_window_control_generation"

let control_cache = Hashtbl.create 32
let seen_control_generation = ref (-1)

let window_controls_dark = ref false
let use_adwaita_controls = ref false

let window_control_metrics ~dark =
  window_controls_dark := dark;
  let native = Option.bind (Adwaita_controls.metrics ~dark)
    (fun (m : Window_chrome.metrics) ->
       Option.map (fun _ -> m) (Adwaita_controls.sheet ~dark ~geometry:(m.width, m.height, 1.))) in
  use_adwaita_controls := Option.is_some native;
  match native with
  | Some _ ->
      if Sys.getenv_opt "LOGSEQ_NATIVE_DEBUG" <> None then
        Printf.eprintf "Window controls: GTK 4/libadwaita helper\n%!";
      native
  | None when gtk3_controls_available ~dark ->
      gtk3_set_dark dark;
      Option.map (fun (width, height, gap, margin) ->
        { Window_chrome.width; height; gap; margin }) (gtk3_metrics ())
  | None -> None

let set_window_controls_dark dark =
  if !window_controls_dark <> dark then begin
    window_controls_dark := dark;
    Hashtbl.clear control_cache;
    gtk3_set_dark dark;
    true
  end else false

let refresh_window_control_style () =
  Hashtbl.clear control_cache;
  Adwaita_controls.clear_cache ()

let window_control_image role geometry state =
  let dark = !window_controls_dark in
  let fallback () =
    if gtk3_controls_available ~dark then begin
      gtk3_set_dark dark;
      gtk3_control_image role geometry state
    end else None in
  if !use_adwaita_controls then
    match Adwaita_controls.face ~dark ~geometry role state with
    | Some _ as face -> face
    | None -> fallback ()
  else fallback ()

let window_control_role = function
  | "app:window-control-minimize" -> Some 0
  | "app:window-control-maximize" -> Some 1
  | "app:window-control-close" -> Some 2
  | "app:window-control-restore" -> Some 3
  | _ -> None

let control_image_of ~hooks ~window_focused store scale id role w h =
  let generation = window_control_generation () in
  if !seen_control_generation <> generation then begin
    seen_control_generation := generation;
    Hashtbl.clear control_cache
  end;
  Option.bind (Lui_store.parent store id) (fun button ->
    let state = Lui_paint.effective_state hooks store button in
    let state = state.hovered, state.pressed, state.focused && state.focus_visible, window_focused () in
    let geometry = w, h, scale in
    let key = role, geometry, state in
    match Hashtbl.find_opt control_cache key with
    | Some result -> result
    | None ->
        let result =
          window_control_image role geometry state
          |> Option.map (fun pixels -> Lui_scene.new_image ~w ~h pixels) in
        Hashtbl.replace control_cache key result;
        result)

let svg_image_of ~hooks ~window_focused store scale id r : Lui_scene.image option =
  match icon_name store id with
  | None -> None
  | Some name ->
    let w = max 1 (int_of_float (Float.ceil (r.Lui_scene.w *. scale)))
    and h = max 1 (int_of_float (Float.ceil (r.Lui_scene.h *. scale))) in
    match window_control_role name with
    | Some role ->
        (* The host layout rectangle is already in device pixels. *)
        let w = max 1 (int_of_float (Float.ceil r.Lui_scene.w))
        and h = max 1 (int_of_float (Float.ceil r.Lui_scene.h)) in
        control_image_of ~hooks ~window_focused store scale id role w h
    | None ->
      match svg_of name with
      | None -> None
      | Some src0 ->
        let color = effective_fg hooks store id in
        let key = (name, w, h, color) in
        match Hashtbl.find cache key with
        | hit -> hit
        | exception Not_found ->
          let src =
            match color with
            | Some { Lui_scene.r; g; b; a } ->
              with_color src0 (Printf.sprintf "#%02x%02x%02x%02x" r g b a)
            | None -> src0
          in
          let rendered =
            match Lui_svg.render src ~w ~h with
            | Ok img -> Some img
            | Error _ -> None
          in
          Hashtbl.replace cache key rendered;
          rendered

(* Mounted nodes retain their image. A separately bounded resource cache
   avoids decoding small shared assets again when a surface remounts. *)
let file_images : (int, string * Lui_scene.image) Hashtbl.t = Hashtbl.create 8
let file_store = ref None
let file_revision = ref (-1)

let prune_file_images store =
  let revision = Lui_store.revision store in
  if
    (match !file_store with Some owner -> owner == store | None -> false)
    && revision = !file_revision
  then ()
  else begin
    (match !file_store with
    | Some owner when owner == store -> ()
    | _ -> Hashtbl.clear file_images);
    file_store := Some store;
    file_revision := revision;
    Hashtbl.filter_map_inplace
      (fun id ((path, _) as entry) ->
        if
          Lui_store.mem store id
          && Lui_store.kind store id = "file-image"
          && Lui_store.string_prop store id "path" = Some path
        then Some entry
        else None)
      file_images
  end

let asset_path = Platform_native.asset_path


let file_resources : ((string * string) * Lui_scene.image) list ref = ref []
let file_resource_budget = 1024 * 1024
let file_resource_entries = 32

let file_image path =
  let encoded = In_channel.with_open_bin path In_channel.input_all in
  let key = (path, Digest.string encoded) in
  match List.assoc_opt key !file_resources with
  | Some image -> image
  | None ->
      let image = match Host_image.decode (Bytes.unsafe_of_string encoded) with
        | Ok image -> image
        | Error message -> failwith message in
      if Bytes.length image.Lui_scene.ipix <= file_resource_budget then begin
        let rec retain budget entries = function
          | [] -> []
          | (_, resource_image) :: _
            when entries = 0
                 || Bytes.length resource_image.Lui_scene.ipix > budget ->
              []
          | ((_, resource_image) as resource) :: rest ->
              resource
              :: retain
                   (budget - Bytes.length resource_image.Lui_scene.ipix)
                   (entries - 1) rest
        in
        file_resources :=
          retain file_resource_budget file_resource_entries
            ((key, image) :: !file_resources)
      end;
      image

let image_of ~hooks ?(window_focused = fun () -> true) store scale id r =
  prune_file_images store;
  if Lui_store.kind store id <> "file-image" then svg_image_of ~hooks ~window_focused store scale id r
  else
    match Lui_store.string_prop store id "path" with
    | None -> None
    | Some path -> (
        match Hashtbl.find_opt file_images id with
        | Some (cached, image) when cached = path -> Some image
        | _ ->
            let image = file_image (asset_path path) in
            Hashtbl.replace file_images id (path, image);
            Some image)
