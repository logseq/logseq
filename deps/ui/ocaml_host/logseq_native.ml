(* OCaml native host for the Logseq UI. One OCaml process: the logseq_ui_* app library runs
   inside this binary (native_embed.ml's entries, no caml_startup, no
   patch-callback FFI); the SDL window loop feeds input through
   Lui_window.Ui and returns rendered frames through Lui_host.

   Patch flow: Native_embed entries return typed batches applied directly
   to Lui_host. Cross-language hosts encode JSON at their callback boundary;
   the in-process SDL host shares the original immutable protocol values.

   Outbound flow: Host.enqueue's wakeup lands in Bridge (flag → pump
   next frame) and platform_request envelopes land in Host_requests
   (drained per frame into lui_shell services + the dom-op surface). *)

open Lui_window

module Sdl = Lui_sdl3
module Lui_shell = Host_platform.Shell

(* ocaml_host_stubs.c: NSApplication activation for a bare-binary
   launch — see its comment. *)
external native_activate : unit -> unit = "logseq_native_activate"
external native_malloc_trim : unit -> bool = "logseq_native_malloc_trim"

(* ocaml_host_stubs.c: fullSizeContentView + transparent titlebar so
   cp__header renders where the title bar sits. *)
external native_titlebar_blend : unit -> unit
  = "logseq_native_titlebar_blend"

external install_windows_caption : int -> unit = "logseq_install_windows_caption"
external windows_caption_size : int -> bool -> (int * int) option = "logseq_windows_caption_size"

external native_metal_noanim : int -> unit = "logseq_native_metal_noanim"

(* Align the macOS window buttons with the app header and read the
   titlebar insets (height, left, right). *)
external native_titlebar_insets : int -> int -> float * float * float
  = "logseq_native_titlebar_insets"

external native_text_menu : int -> float -> float -> string -> editing:bool -> bool
  = "logseq_native_text_menu"
external native_menu_theme : bool -> unit = "logseq_native_menu_theme"
external gnome_prefers_dark : unit -> bool = "logseq_gnome_prefers_dark"
external native_push_pinch : int -> int -> float -> unit = "logseq_native_push_pinch"
external native_window_always_on_top : int -> bool -> unit = "logseq_native_window_always_on_top"
external prepare_accessory : unit -> unit = "logseq_native_prepare_accessory"
external present_accessory : int -> unit = "logseq_native_present_accessory"
external style_quick_capture : int -> unit = "logseq_native_style_quick_capture"
external prepare_capture_pipe : Unix.file_descr -> unit = "logseq_native_prepare_capture_pipe"

let usage () =
  let prog =
    if Array.length Sys.argv > 0 then Filename.basename Sys.argv.(0)
    else "LogseqNative"
  in
  let lines =
    [ Printf.sprintf "Usage: %s [OPTIONS]" prog
    ; ""
    ; "Logseq Native desktop application (experimental)."
    ; ""
    ; "Options:"
    ; "  -h, --help                 Show this help message and exit"
    ; "  --quick-capture [GRAPH]    Open Quick Capture for GRAPH (macOS/Linux)"
    ; "  --initial-hash HASH        Navigate to HASH on startup"
    ; "  --settings-window GRAPH    Open the settings window for GRAPH" ]
  in
  print_endline (String.concat "\n" lines);
  flush stdout

let () =
  let rec has_help i =
    if i >= Array.length Sys.argv then false
    else
      match Sys.argv.(i) with
      | "--" -> false
      | "-h" | "--help" -> true
      | _ -> has_help (i + 1)
  in
  if has_help 1 then begin
    usage ();
    exit 0
  end

let quick_capture_window =
  if Host_platform.is_macos && Array.mem "--quick-capture" Sys.argv then Capture_service.launch_editor ();
  let rec find i =
    if i >= Array.length Sys.argv then None
    else if Sys.argv.(i) <> "--quick-capture" then find (i + 1)
    else if Sys.win32 then invalid_arg "Quick capture requires macOS or Linux"
    else if i + 1 = Array.length Sys.argv then Some (Boot.Quick_capture (Capture_service.preferred_repo ()))
    else if Sys.argv.(i + 1) = "" then invalid_arg "Empty capture graph"
    else Some (Boot.Quick_capture (Some Sys.argv.(i + 1)))
  in
  find 1

external native_ax_window : int -> nativeint = "logseq_native_ax_window"

(* ocaml_host_stubs.c: installs the real NSMenu main menu. Every item
   carries a command tag forwarded to the "ocaml_host_menu_command"
   named value registered below. *)
external native_install_menus : bool -> unit
  = "logseq_native_install_menus"
external native_close_menu_keys : bool -> bool -> unit
  = "logseq_native_close_menu_keys"

(* ocaml_host_stubs.c: AppKit verbs the menu dispatch bounces back
   out — about/hide/hide-others/show-all on NSApp, miniaturize/zoom/
   close/fullscreen on the key window. *)
external native_app_op : int -> unit = "logseq_native_app_op"

let log fmt =
  Printf.ksprintf (fun message ->
    Printf.printf "%s\n%!" message;
    Native_diagnostics.append message) fmt
let warn fmt = Printf.ksprintf Native_diagnostics.error fmt

let desktop_server_control =
  Native_server_control.init ~loopback:Native_plugins.loopback
    ~lifecycle:(function
      | `Quit -> Host.enqueue Sdl.push_quit_event
      | `Relaunch -> Host.enqueue Ui_services.doc_restart)
    (fun method_name args -> Native_api_runtime.invoke_on_main method_name args)

let start_desktop_api_server_if_configured () =
  Native_server_control.autostart desktop_server_control;
  let state = Native_server_control.get_state desktop_server_control in
  match state.server_status, state.server_error with
  | "running", _ -> log "logseq_native: API server listening on %s:%d" state.server_host state.server_port
  | "error", Some error -> warn "logseq_native: API server failed to start: %s" error
  | _ -> ()

let sdl_ok = function
  | Ok v -> v
  | Error (`Msg m) -> failwith ("SDL: " ^ m)

(* Bundle launches have no reachable stderr; mirror diagnostics into a
   file too. *)
let log_oc = ref None
let filelog fmt =
  match !log_oc with
  | None -> Printf.ifprintf stdout fmt
  | Some oc -> Printf.fprintf oc (fmt ^^ "\n%!")

let debug = ref false
let dump = ref false
let dump_tree_flag = Atomic.make false
let dbg fmt =
  if !debug then begin
    Printf.eprintf fmt;
    filelog fmt
  end
  else Printf.ifprintf stderr fmt

let renderer_reload_pending = Atomic.make false

let perf_s = Native_window.performance_time

let mods_of_keymod = Native_window.mods_of_keymod

module Host_media = struct
  open Lui_scene

  external media_open : string -> bool -> int = "logseq_native_media_open"
  external media_close : int -> unit = "logseq_native_media_close"
  external media_set_playing : int -> bool -> unit = "logseq_native_media_set_playing"
  external missing_audio_output : unit -> bool = "logseq_native_missing_audio_output"
  external http_media_resume : int -> unit = "logseq_native_http_media_resume"
  external media_set_muted : int -> bool -> bool = "logseq_native_media_set_muted"
  external media_set_volume : int -> float -> bool = "logseq_native_media_set_volume"
  external media_rate : int -> float option -> float = "logseq_native_media_rate"
  external media_playing : int -> bool = "logseq_native_media_playing"
  external media_position : int -> int * int = "logseq_native_media_position"
  external media_seek_ratio : int -> float -> unit = "logseq_native_media_seek_ratio"
  external media_frame : int -> int -> int * int * int * bytes = "logseq_native_media_frame"
  external media_error : int -> string = "logseq_native_media_error"
  external media_pending : int -> bool = "logseq_native_media_pending"
  external http_video_pending : int -> bool = "logseq_native_http_video_pending"
  external windows_media_shutdown : unit -> unit = "logseq_native_windows_media_shutdown"

  type audio_output_check = Waiting_for_metadata of int | Scheduled of int

  type local_video_fallback = No_fallback | Pending_fallback | Requested_fallback

  type state = {
    source : string;
    is_video : bool;
    http_video : bool;
    mutable handle : int;
    mutable audio_player : Lui_media.player option;
    mutable video_player : Lui_media.video option;
    mutable image : image option;
    mutable generation : int;
    mutable playing : bool;
    mutable muted : bool;
    mutable volume : float;
    mutable position_ms : int;
    mutable duration_ms : int;
    mutable error : string;
    mutable audio_output_check : audio_output_check option;
    mutable pending_seek_ratio : float option;
    mutable local_video_fallback : local_video_fallback;
    mutable awaiting_metadata : bool;
    mutable refresh_until : float;
    mutable last_seen : float;
    mutable last_paint_log : float;
  }

  type scrub = {
    id : int;
    surface : int;
    state : state;
    resume : bool;
    mutable ratio : float;
  }

  type picture = { media_id : int; surface_id : int; player : state }
  type picture_click = { picture : picture; timer : int; commit : unit -> unit }

  let states : (int, state) Hashtbl.t = Hashtbl.create 8
  let scrubbing : scrub option ref = ref None
  let picture_press : (picture * (unit -> unit) option) option ref = ref None
  let pending_picture_click : picture_click option ref = ref None
  let slider_drag : int option ref = ref None
  let media_debug = lazy (match Sys.getenv_opt "LOGSEQ_NATIVE_MEDIA_DEBUG" with Some ("1" | "true") -> true | _ -> false)
  let media_log fmt = if Lazy.force media_debug then Printf.eprintf (fmt ^^ "\n%!") else Printf.ifprintf stderr fmt

  let json_parse text = Yojson.Safe.from_string text

  let string_member json key =
    match json with
    | `Assoc fields -> (match List.assoc_opt key fields with
      | Some (`String value) -> value
      | _ -> "")
    | _ -> ""

  let attrs_src store id =
    match Lui_store.string_prop store id "attrs" with
    | Some text -> string_member (json_parse text) "src"
    | None -> ""

  let media_src store id =
    match Lui_store.string_prop store id "src" with
    | Some source when source <> "" -> source
    | _ -> attrs_src store id

  let close_handle handle =
    if handle >= 0 then try media_close handle with _ -> ()

  let cancel_audio_output_check state =
    (match state.audio_output_check with
     | Some (Scheduled timer) -> Host.clear_timeout timer
     | _ -> ());
    state.audio_output_check <- None

  let schedule_audio_output_check state start =
    let check () =
      state.audio_output_check <- None;
      let current, duration = media_position state.handle in
      (* Some assets start without an output device. Give the ready item
         time to start and warn only if it stayed paused at its start position. *)
      if duration > 0 && current < duration && current = start
         && not (media_playing state.handle) && media_error state.handle = ""
         && missing_audio_output ()
      then
        Toast.show ~key:"asset/audio-output-unavailable" ~kind:"warning"
          (I18n.t "asset/audio-output-unavailable")
    in
    state.audio_output_check <- Some (Scheduled (Host.set_timeout check 1000))

  let close_state id state =
    if state.is_video then Host_video.release id;
    cancel_audio_output_check state;
    close_handle state.handle;
    Option.iter (fun player -> try Lui_media.unload player with _ -> ()) state.audio_player;
    Option.iter (fun video -> try Lui_media.video_close video with _ -> ()) state.video_player

  let media_file_path source =
    if String.length source > 7 && String.sub source 0 7 = "file://" then
      try Platform_native.file_uri_path (Uri.of_string source) with _ -> source
    else source

  let local_macos_source source =
    Host_platform.is_macos && Asset_dom.local_media_source source

  let cleartext_macos_audio ~is_video source =
    not is_video && Asset_dom.cleartext_macos_audio source

  let http_video_active store id =
    Lui_store.string_prop store id "http-video-fallback" = Some "active"

  let local_video_active store id =
    Lui_store.string_prop store id "local-video-fallback" = Some "active"

  let video_uses_webview store id source =
    local_video_active store id
    || (Asset_dom.video_uses_webview source && not (http_video_active store id))

  let native_video_surface store id =
    Lui_store.kind store id = "extension:logseq-video"
    && not (video_uses_webview store id (media_src store id))

  let native_video_transport store id =
    Lui_store.kind store id = "button"
    && Lui_store.bool_prop store id "press-enabled"
    && List.exists (fun child ->
      native_video_surface store child
      || Lui_store.string_prop store child "accessibility-identifier"
         = Some Asset_dom.video_fullscreen_surface)
      (Lui_store.child_ids store id)

  let audio_uses_webview store id source =
    let http_webm_audio = Lui_store.bool_prop store id "http-webm-audio" in
    Asset_dom.audio_uses_webview ~http_webm_audio source

  let is_mp4_container path =
    (* Pass only a media container to WebKit's local document loader. *)
    try
      let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_NONBLOCK; Unix.O_CLOEXEC] 0 in
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
        let stat = Unix.LargeFile.fstat fd in
        let header = Bytes.create 16 in
        stat.st_kind = Unix.S_REG
        && Unix.read fd header 0 16 = 16
        && Bytes.sub_string header 4 4 = "ftyp"
        && let size = Int64.logand 0xffffffffL
             (Int64.of_int32 (Bytes.get_int32_be header 0)) in
           size >= 16L && size <= stat.st_size)
    with Unix.Unix_error _ -> false

  let remote_macos_media state =
    state.http_video || cleartext_macos_audio ~is_video:state.is_video state.source

  let local_macos_audio state =
    not state.is_video && local_macos_source state.source

  let open_windows_player id state =
    match Asset_dom.windows_media_path state.source with
    | None ->
      state.handle <- -1;
      state.error <- I18n.t "asset/media-open-error"
    | Some path ->
      try
        state.handle <- media_open path state.is_video;
        if state.handle = -1 then state.error <- I18n.t "asset/media-file-missing"
      with Failure detail | Invalid_argument detail ->
        media_log "media open error id=%d: %s" id detail;
        state.handle <- -1;
        state.error <- I18n.t "asset/media-open-error"

  let open_native_player ~is_video path =
    let load_error message = `Load_error message in
    if is_video then
      if Lui_media.video_available () then
        Lui_media.video_open path
        |> Result.map (fun player -> `Video player)
        |> Result.map_error load_error
      else Error `Unavailable
    else if Lui_media.audio_available () then
      match Lui_media.player_create () with
      | Error message -> Error (load_error message)
      | Ok player ->
        (match Lui_media.load player path with
         | Ok () -> Ok (`Audio player)
         | Error message -> Error (load_error message))
    else Error `Unavailable

  let local_macos_player ~is_video path =
    match Unix.stat path with
    | stat when stat.Unix.st_kind = Unix.S_REG -> open_native_player ~is_video path
    | _ -> Error (`Load_error "expected a regular file")
    | exception Unix.Unix_error ((Unix.ENOENT | Unix.ENOTDIR), _, _) -> Error `Missing
    | exception Unix.Unix_error (error, _, _) ->
      Error (`Load_error (Unix.error_message error))

  let open_posix_player id state =
    let local_macos = local_macos_source state.source in
    let remote_macos = remote_macos_media state in
    let local_macos_audio = local_macos_audio state in
    let open_backend () =
      try
        state.handle <- media_open state.source state.is_video;
        state.awaiting_metadata <- local_macos_audio || (remote_macos && not state.http_video)
      with Failure message | Invalid_argument message ->
        state.handle <- -1;
        state.error <-
          if remote_macos || local_macos_audio then begin
            media_log "media open error id=%d: %s" id message;
            I18n.t "asset/media-open-error"
          end else message
    in
    if local_macos_audio then begin
      let path = media_file_path state.source in
      match Unix.stat path with
      | stat when stat.Unix.st_kind = Unix.S_REG -> open_backend ()
      | exception Unix.Unix_error ((Unix.ENOENT | Unix.ENOTDIR), _, _) ->
          state.error <- I18n.t "asset/media-file-missing"
      | _ | exception Unix.Unix_error _ ->
          state.error <- I18n.t "asset/media-open-error"
    end else if remote_macos then open_backend ()
    else begin
      let media_path = media_file_path state.source in
      let native_player =
        if local_macos then local_macos_player ~is_video:state.is_video media_path
        else open_native_player ~is_video:state.is_video media_path
      in
      match native_player with
      | Ok (`Audio player) ->
        state.audio_player <- Some player;
        state.handle <- -2
      | Ok (`Video player) ->
        state.video_player <- Some player;
        state.handle <- -2
      | Error error when local_macos ->
        state.handle <- -1;
        state.error <- (match error with
          | `Missing -> I18n.t "asset/media-file-missing"
          | `Unavailable when not state.is_video -> I18n.t "asset/audio-output-unavailable"
          | `Unavailable -> I18n.t "asset/media-open-error"
          | `Load_error detail ->
            media_log "media open error id=%d: %s" id detail;
            if state.is_video && Option.exists is_mp4_container
                (Asset_dom.local_mp4_path state.source) then
              state.local_video_fallback <- Pending_fallback;
            I18n.t "asset/media-open-error")
      | Error _ -> open_backend ()
    end

  let set_video_volume state volume =
    match state.video_player with
    | Some video -> Lui_media.video_set_volume video volume; true
    | None -> state.handle >= 0 && media_set_volume state.handle volume

  let set_player_muted state muted =
    match state.audio_player, state.video_player with
    | Some player, _ -> Lui_media.set_volume player (if muted then 0. else 1.); true
    | _ when state.is_video && Asset_dom.local_desktop_media_source state.source ->
      set_video_volume state (if muted then 0. else state.volume)
    | _ when state.handle >= 0 -> media_set_muted state.handle muted
    | _ -> false

  let local_linux_video state =
    Host_platform.platform_code = 4 && state.is_video
    && Asset_dom.local_media_source state.source

  let permanent_local_failure state =
    state.handle = -1
    && (Sys.win32
        || (local_macos_source state.source && state.local_video_fallback = No_fallback)
        || local_linux_video state)

  let open_state id state =
    if state.handle = -3 then begin
      (if Sys.win32 then open_windows_player id state else open_posix_player id state);
      if state.muted then ignore (set_player_muted state true);
      if permanent_local_failure state then
        Asset_dom.notify_local_media_failure id state.source;
      media_log "media open id=%d video=%b handle=%d audio=%b native-video=%b src=%s" id state.is_video state.handle (Option.is_some state.audio_player) (Option.is_some state.video_player) state.source
    end

  let local_media_failed id source =
    match Hashtbl.find_opt states id with
    | Some state -> state.source = source && permanent_local_failure state
    | None -> false

  let state_for id source is_video http_video =
    let now = Unix.gettimeofday () in
    match Hashtbl.find_opt states id with
    | Some state when state.source = source && state.is_video = is_video
                      && state.http_video = http_video ->
      state.last_seen <- now;
      state
    | previous ->
      Option.iter (close_state id) previous;
      let state = {
        source; is_video; http_video; handle = -3; audio_player = None; video_player = None;
        image = None; generation = 0;
        playing = false; muted = false; volume = 1.; position_ms = 0; duration_ms = 0; error = "";
        audio_output_check = None; pending_seek_ratio = None;
        local_video_fallback = No_fallback;
        awaiting_metadata = false;
        refresh_until = now +. 8.; last_seen = now; last_paint_log = 0.;
      } in
      Hashtbl.replace states id state;
      if Asset_dom.local_desktop_media_source source || remote_macos_media state then
        open_state id state;
      state

  let sweep store ~visible ~fullscreen =
    Hashtbl.filter_map_inplace
      (fun id state ->
      if not (Lui_store.mem store id) || media_src store id <> state.source
         || (state.is_video && local_video_active store id)
         || (Host_platform.is_macos && state.is_video && not state.playing
             && not fullscreen && not (visible id)
             && not (Option.exists (fun drag -> drag.state == state) !scrubbing))
         || (state.http_video && (not (http_video_active store id)
                                  || not (Lui_focus.chain_visible store id))) then begin
          media_log "media close detached id=%d src=%s" id state.source;
          close_state id state;
          None
        end else Some state)
      states

  let activate_local_video_fallbacks store =
    (* Schedule the subtree update outside paint. The runtime can publish it
       in a later frame, so keep the native error suppressed after handoff. *)
    let pending = Hashtbl.fold (fun id state pending ->
      if state.local_video_fallback = Pending_fallback then (id, state) :: pending else pending)
        states [] in
    List.iter (fun (id, state) ->
      if Lui_store.mem store id && media_src store id = state.source then
        if Lui_store.string_prop store id "local-video-fallback" = Some "available"
           && Asset_dom.activate_video_fallback id state.source then begin
          state.local_video_fallback <- Requested_fallback;
          media_log "media local WebKit fallback id=%d src=%s" id state.source
        end else begin
          state.local_video_fallback <- No_fallback;
          Asset_dom.notify_local_media_failure id state.source
        end)
      pending

  let state_active now state =
    (state.handle >= 0 || Option.is_some state.audio_player || Option.is_some state.video_player)
    && (state.playing || now < state.refresh_until
        || (state.awaiting_metadata && not (media_pending state.handle))
        || (state.http_video && http_video_pending state.handle
            && now -. state.last_seen >= 0.05))

  let http_video_waiting ~visible =
    Hashtbl.fold (fun id state waiting ->
      waiting || (state.http_video && state.handle >= 0
                  && http_video_pending state.handle && visible id))
      states false

  let close_http_videos () =
    Hashtbl.iter (fun id state -> if state.http_video then close_state id state) states

  let active_ids ~visible =
    let now = Unix.gettimeofday () in
    Hashtbl.fold
      (fun id state acc ->
        if state_active now state && (state.playing || not state.http_video || visible id) then id :: acc
        else acc)
      states []

  let solid_fill fill_color r alpha =
    Lui_paint.fill r (0., 0., 0., 0.) ~paint:Solid ~c1:fill_color ~c2:fill_color
      ~grad:(0., 0., 0., 0.) ~border:(0., 0., 0., 0.)
      ~bcolor:(color 0 0 0 0) ~dashed:false ~alpha

  let rounded_fill fill_color radius r alpha =
    let radii = (radius, radius, radius, radius) in
    Lui_paint.fill r radii ~paint:Solid ~c1:fill_color ~c2:fill_color
      ~grad:(0., 0., 0., 0.) ~border:(0., 0., 0., 0.)
      ~bcolor:(color 0 0 0 0) ~dashed:false ~alpha

  let inside r x y =
    x >= r.x && x <= r.x +. r.w && y >= r.y && y <= r.y +. r.h

  let bar_height ctx = float Asset_dom.Media_bar.height *. ctx.Lui_paint.scale

  type clock = Inline_clock of rect | Raised_clock of rect

  let hour_ms = 3_600_000

  let format_time ~hours ms =
    let total = max 0 ms / 1000 in
    let minutes = total / 60 in
    let seconds = total mod 60 in
    if hours && minutes >= 60 then
      Printf.sprintf "%d:%02d:%02d" (minutes / 60) (minutes mod 60) seconds
    else Printf.sprintf "%d:%02d" minutes seconds

  let long_clock_size measure id state =
    if Option.is_some state.video_player && state.duration_ms >= hour_ms then
      (* Budget for the longest elapsed label from the start, so the seek
         track stays put at the hour boundary. *)
      let sample = String.map (function '0' .. '9' -> '8' | c -> c)
          (format_time ~hours:true state.duration_ms) in
      Some (measure id (sample ^ " / " ^ sample))
    else None

  let control_rects store id ~scale:s ?long_clock frame =
    let open Asset_dom.Media_bar in
    let has_mute = Lui_store.bool_prop store id "mute-control" in
    let has_fullscreen = Lui_store.bool_prop store id "fullscreen-control" in
    let has_speed = Lui_store.bool_prop store id "speed-control" in
    let h = Float.min frame.h (float height *. s) in
    let bar = rect frame.x (frame.y +. frame.h -. h) frame.w h in
    let button_size = Float.max 20. (bar.h -. (float play_button_padding *. s)) in
    let button = rect (bar.x +. (float play_inset *. s))
        (bar.y +. ((bar.h -. button_size) /. 2.)) button_size button_size in
    (* Leave room for the controls drawn by LUI, including their margins. *)
    let volume_width =
      if Lui_store.bool_prop store id "volume-slider-in-bar"
      then volume_reserve
      else 0
    in
    let trailing =
      float ((if has_mute then mute_reserve else 0)
             + (if has_fullscreen then fullscreen_reserve else 0)
             + (if has_speed then speed_reserve else 0)
             + volume_width) *. s
    in
    let progress_x = button.x +. button.w +. (float seek_gap *. s) in
    let controls_end = bar.x +. bar.w -. trailing -. (float end_inset *. s) in
    let clock_gap = 8. *. s in
    let available = controls_end -. progress_x -. (float min_seek_width *. s) in
    let min_clock_width = float clock_width *. s in
    let clock_reserve, raised_clock =
      match long_clock with
      | Some (w, h) ->
        let clock_padding = 4. *. s in
        let text_width = Float.ceil w +. clock_padding in
        let reserve = Float.max min_clock_width (clock_gap +. text_width) in
        let raised_w = text_width +. 2. *. clock_padding in
        let raised_h = Float.ceil h +. 2. *. clock_padding in
        let leading = float play_inset *. s in
        let raised_volume_width =
          if volume_width = 0 && Lui_store.bool_prop store id "volume-slider"
          then float volume_reserve *. s else 0.
        in
        if available >= reserve then reserve, None
        else if bar.y -. frame.y >= raised_h
             && leading +. raised_w +. raised_volume_width <= bar.w then
          0., Some (rect (bar.x +. leading) (bar.y -. raised_h) raised_w raised_h)
        else 0., None
      | None ->
        (if has_mute && available < min_clock_width then 0. else min_clock_width), None
    in
    let progress_end = controls_end -. clock_reserve in
    let progress_w = Float.max 0. (progress_end -. progress_x) in
    let progress_h = 6. *. s in
    let progress = rect progress_x (bar.y +. ((bar.h -. progress_h) /. 2.)) progress_w progress_h in
    let clock =
      match raised_clock with
      | Some r -> Some (Raised_clock r)
      | None when clock_reserve > 0. ->
        Some (Inline_clock (rect (progress_end +. clock_gap) bar.y
          (clock_reserve -. clock_gap) bar.h))
      | None -> None
    in
    (bar, button, progress, clock)

  let icon_images : (string * int, image option) Hashtbl.t = Hashtbl.create 4

  let icon_image name size =
    let key = (name, size) in
    match Hashtbl.find_opt icon_images key with
    | Some cached -> cached
    | None ->
      let rendered =
        match List.assoc_opt name Host_builtin_icons.all with
        | None -> None
        | Some svg ->
          let colored =
            match String.index_opt svg '<' with
            | Some i when String.length svg > i + 4 && String.sub svg i 4 = "<svg" ->
              String.sub svg 0 (i + 4) ^ " color=\"white\"" ^ String.sub svg (i + 4) (String.length svg - i - 4)
            | _ -> svg
          in
          (match Lui_svg.render colored ~w:size ~h:size with
           | Ok image -> Some image
           | Error _ -> None)
      in
      Hashtbl.replace icon_images key rendered;
      rendered

  let image_op image dst =
    Image {
      irect2 = dst;
      iradii = (0., 0., 0., 0.);
      icontinuous = false;
      iimage = image;
      isrc = rect 0. 0. (float image.iw) (float image.ih);
      igrayscale = false;
      iopacity = 1.;
    }

  let fit_rect source_w source_h frame =
    if source_w <= 0 || source_h <= 0 || frame.w <= 0. || frame.h <= 0. then frame
    else
      let sw = float source_w and sh = float source_h in
      let k = Float.min (frame.w /. sw) (frame.h /. sh) in
      let w = sw *. k and h = sh *. k in
      rect (frame.x +. ((frame.w -. w) /. 2.)) (frame.y +. ((frame.h -. h) /. 2.)) w h

  let picture_rect state frame image =
    (* Fit the display dimensions while sampling the full decoded frame. *)
    match state.video_player with
    | Some video ->
      let width, height = Lui_media.video_natural_size video in
      if width > 0 && height > 0 then fit_rect width height frame
      else fit_rect image.iw image.ih frame
    | None -> fit_rect image.iw image.ih frame

  let refresh_player id state =
    match state.audio_player, state.video_player with
    | Some player, None ->
      (try
        let status = Lui_media.status player in
        let position_ms = int_of_float (Lui_media.position player *. 1000.) in
        let duration_ms = int_of_float (Lui_media.duration player *. 1000.) in
        (* End-of-stream zeroes the pipeline position/duration queries, so
           keep the last known duration and park the position at it — the
           same end state web media controls show. *)
        if duration_ms > 0 then state.duration_ms <- duration_ms;
        if status = Lui_media.Ended && state.duration_ms > 0 then
          state.position_ms <- state.duration_ms
        else
          state.position_ms <- position_ms;
        state.playing <- status = Lui_media.Playing
      with _ -> ())
    | None, Some video ->
      (try
        state.position_ms <- int_of_float (Lui_media.video_position video *. 1000.);
        state.duration_ms <- int_of_float (Lui_media.video_duration video *. 1000.);
        if Lui_media.video_status video = Lui_media.Ended && state.duration_ms > 0 then
          state.position_ms <- state.duration_ms;
        state.playing <- Lui_media.video_status video = Lui_media.Playing;
        match Lui_media.current_frame video with
        | Some (Ok image) -> state.image <- Some image
        | Some (Error message) -> state.error <- message
        | None -> ()
      with _ -> ())
    | _ ->
      if state.handle >= 0 then begin
        (try
          if state.awaiting_metadata then
            state.awaiting_metadata <- media_pending state.handle;
          let position, duration = media_position state.handle in
          state.position_ms <- max 0 position;
          state.duration_ms <- max 0 duration;
          state.playing <- media_playing state.handle;
          let backend_error = media_error state.handle in
          (match state.audio_output_check with
           | Some (Waiting_for_metadata start) when not state.awaiting_metadata ->
             if backend_error = "" then schedule_audio_output_check state start
             else state.audio_output_check <- None
           | _ -> ());
          if remote_macos_media state || local_macos_audio state then begin
            if backend_error <> "" && state.error = "" then begin
              media_log "media backend error: %s" backend_error;
              state.error <- I18n.t "asset/media-open-error";
              if state.http_video then begin
                close_handle state.handle;
                state.handle <- -1;
                state.playing <- false
              end
            end;
            match state.pending_seek_ratio with
            | Some ratio when state.duration_ms > 0 ->
              state.pending_seek_ratio <- None;
              media_seek_ratio state.handle ratio;
              state.refresh_until <- Unix.gettimeofday () +. 3.
            | _ -> ()
          end else if backend_error <> "" && backend_error <> state.error then begin
            media_log "media backend error: %s" backend_error;
            if Sys.win32 || local_linux_video state then begin
              close_handle state.handle;
              state.handle <- -1;
              state.playing <- false;
              state.error <-
                if not Sys.win32 then backend_error
                else if backend_error = "audio-output-unavailable" then I18n.t "asset/audio-output-unavailable"
                else I18n.t "asset/media-open-error";
              Asset_dom.notify_local_media_failure id state.source
            end else state.error <- backend_error
          end
        with _ -> ());
        if state.is_video && state.handle >= 0 then
          try
            let width, height, generation, pixels = media_frame state.handle state.generation in
            if width > 0 && height > 0 && generation <> state.generation then begin
              let expected = width * height * 4 in
              if Bytes.length pixels = expected then begin
                (match state.image with
                 | Some image when image.iw = width && image.ih = height ->
                   Bytes.blit pixels 0 image.ipix 0 expected;
                   image_changed image
                 | _ -> state.image <- Some (new_image ~w:width ~h:height (Bytes.copy pixels)));
                state.generation <- generation
              end
            end
          with _ -> ()
      end

  let refresh_state id state =
    refresh_player id state;
    if state.is_video && not state.playing then Host_video.release id

  let show_media_error state =
    (state.handle = -1 && (Sys.win32 || local_macos_source state.source || local_linux_video state))
    || (state.error <> "" && remote_macos_media state)

  let presentation_target store surface =
    Option.bind (Lui_store.int_prop store surface "presentation-source-id") (fun id ->
      match Hashtbl.find_opt states id with
      | Some state when state.is_video && Asset_dom.local_desktop_media_source state.source
                        && native_video_surface store id
                        && not (show_media_error state)
                        && (state.handle >= 0 || Option.is_some state.video_player)
                        && Lui_store.bool_prop store id "fullscreen-control"
                        && media_src store id = state.source
                        && Lui_store.string_prop store surface "presentation-source" = Some state.source ->
        Some (id, state)
      | _ -> None)

  let presentation_surface store =
    Option.bind (Lui_store.find_identifier store Asset_dom.video_fullscreen_surface)
      (fun id -> List.nth_opt (Lui_store.child_ids store id) 0)

  let paint_state ~measure ctx store ~surface frame id state =
      let now = Unix.gettimeofday () in
      if now -. state.last_paint_log >= 1. then begin
        state.last_paint_log <- now;
        media_log "media paint id=%d pos=%d playing=%b" id state.position_ms state.playing
      end;
      refresh_state id state;
      let s = ctx.Lui_paint.scale in
      let alpha = 1. in
      let black = color 0 0 0 255 in
      let dim = color 255 255 255 150 in
      let bar_bg = color 0 0 0 150 in
      let track_bg = color 255 255 255 70 in
      let track_fg = color 96 165 250 255 in
      let base = [ solid_fill black frame alpha ] in
      if show_media_error state then
        let inset = 8. *. s in
        let label = rect (frame.x +. inset) frame.y
            (Float.max 0. (frame.w -. (2. *. inset))) (Float.min frame.h (bar_height ctx)) in
        let clip = Push_clip
            { crect = label; cradii = (0., 0., 0., 0.); ccontinuous = false } in
        base @ (clip :: (ctx.Lui_paint.hooks.text_ops id label
          (color 252 165 165 255) state.error @ [ Pop_clip ]))
      else
      let frame_ops =
        if state.is_video then
          match state.image with
          | Some image -> [ image_op image (picture_rect state frame image) ]
          | None -> []
        else []
      in
      let long_clock = long_clock_size measure id state in
      let bar, button, progress, clock = control_rects store surface ~scale:s ?long_clock frame in
      let progress_ratio, position_ms =
        match !scrubbing with
        | Some drag when drag.state == state ->
          drag.ratio, int_of_float (drag.ratio *. float state.duration_ms)
        | _ ->
          let ratio =
            if state.duration_ms > 0 then Float.min 1. (float state.position_ms /. float state.duration_ms)
            else 0.
          in
          ratio, state.position_ms
      in
      let control_ops =
        [ solid_fill bar_bg bar alpha;
          rounded_fill (color 255 255 255 35) (4. *. s) button alpha ]
        @ (match icon_image (if state.playing then "pause" else "play") (max 1 (int_of_float (16. *. s))) with
           | Some icon ->
             let size = float icon.iw in
             [ image_op icon (rect (button.x +. ((button.w -. size) /. 2.)) (button.y +. ((button.h -. size) /. 2.)) size size) ]
           | None -> [])
        @ [ rounded_fill track_bg (progress.h /. 2.) progress alpha;
            rounded_fill track_fg (progress.h /. 2.) (rect progress.x progress.y (progress.w *. progress_ratio) progress.h) alpha ]
      in
      let time ms = format_time ~hours:(Option.is_some long_clock) ms in
      let paint_clock region =
        ctx.Lui_paint.hooks.text_ops id region dim (time position_ms ^ " / " ^ time state.duration_ms)
      in
      let clock_ops =
        match clock with
        | None -> []
        | Some (Inline_clock region) -> paint_clock region
        | Some (Raised_clock region) ->
          let pad = 4. *. s in
          let text_region = rect (region.x +. pad) region.y (region.w -. 2. *. pad) region.h in
          rounded_fill bar_bg pad region alpha :: paint_clock text_region
      in
      let error_ops =
        if state.error = "" then []
        else
          let r = rect frame.x frame.y frame.w (Float.max 0. (frame.h -. bar.h)) in
          ctx.Lui_paint.hooks.text_ops id r (color 252 165 165 255) state.error
      in
      base @ frame_ops @ control_ops @ clock_ops @ error_ops

  let paint ~measure is_video ctx store node frame =
    let id = Lui_store.node_id node in
    let source = media_src store id in
    if source = "" then []
    else
      let state = state_for id source is_video (is_video && http_video_active store id) in
      paint_state ~measure ctx store ~surface:id frame id state

  let paint_video ~measure webviews ctx store node frame =
    let id = Lui_store.node_id node in
    let source = media_src store id in
    if Lui_store.int_prop store id "presentation-source-id" <> None then
      match presentation_target store id with
      | Some (target, state) -> paint_state ~measure ctx store ~surface:id frame target state
      | None -> []
    else if video_uses_webview store id source then
      Host_webviews.paint_video webviews source ctx store node frame
    else if Host_platform.is_macos && not (Host_webviews.passive_painting webviews)
            && rect_empty (rect_intersect (webviews.env.clip_of id frame) ctx.viewport)
    then []
    else paint ~measure true ctx store node frame

  let paint_audio ~measure webviews ctx store node frame =
    let id = Lui_store.node_id node in
    let source = media_src store id in
    if audio_uses_webview store id source then
      Host_webviews.paint_audio webviews source ctx store node frame
    else if Host_webviews.passive_painting webviews && source <> "" then begin
      (* Native audio controls and output-device errors are interactive host
         chrome. A PDF cannot play them, so export the media source as a
         visible document placeholder instead. *)
      let inset = 8. *. ctx.Lui_paint.scale in
      let label = rect (frame.x +. inset) frame.y
          (Float.max 0. (frame.w -. (2. *. inset))) frame.h in
      let clip = Push_clip
          { crect = label; cradii = (0., 0., 0., 0.); ccontinuous = false } in
      let source_label =
        match String.rindex_opt source '/' with
        | Some slash when slash + 1 < String.length source ->
            String.sub source (slash + 1) (String.length source - slash - 1)
        | _ -> source
      in
      [ solid_fill (color 243 244 246 255) frame 1. ]
      @ (clip :: (ctx.Lui_paint.hooks.text_ops id label (color 55 65 81 255) source_label
        @ [ Pop_clip ]))
    end
    else paint ~measure false ctx store node frame

  let seek state ratio =
    cancel_audio_output_check state;
    media_log "media seek ratio=%f pos=%d src=%s" ratio state.position_ms state.source;
    if state.handle = -3
       || (state.awaiting_metadata && state.duration_ms = 0)
    then state.pending_seek_ratio <- Some ratio
    else (match state.audio_player, state.video_player with
     | Some player, None ->
       Lui_media.seek player (Lui_media.duration player *. Float.min 1. (Float.max 0. ratio))
     | None, Some video ->
       Lui_media.video_seek video (Lui_media.video_duration video *. Float.min 1. (Float.max 0. ratio))
     | _ ->
       if state.handle >= 0 then media_seek_ratio state.handle ratio);
    state.refresh_until <- Unix.gettimeofday () +. 3.

  let set_backend_playing state playing =
    match state.audio_player, state.video_player with
     | Some player, None ->
       if playing then Lui_media.play player else Lui_media.pause player;
       state.playing <- Lui_media.status player = Lui_media.Playing
     | None, Some video ->
       if playing then Lui_media.video_play video else Lui_media.video_pause video;
       state.playing <- Lui_media.video_status video = Lui_media.Playing
     | _ ->
       if state.handle >= 0 then begin
         media_set_playing state.handle playing;
         state.playing <- media_playing state.handle
       end

  let sync_video id state =
    if state.is_video then
      if state.playing then
        Host_video.claim id (fun () ->
          set_backend_playing state false;
          state.refresh_until <- Unix.gettimeofday () +. 2.)
      else Host_video.release id

  let set_playing id state playing =
    set_backend_playing state playing;
    sync_video id state

  let check_audio_output state =
    let position, duration = media_position state.handle in
    (* A Play attempt at the end seeks back to zero before playing. *)
    let start = if duration > 0 && position >= duration then 0 else position in
    if state.awaiting_metadata then
      state.audio_output_check <- Some (Waiting_for_metadata start)
    else schedule_audio_output_check state start

  let toggle id state =
    media_log "media toggle playing=%b pos=%d src=%s" state.playing state.position_ms state.source;
    if state.handle = -3 then open_state id state;
    (match state.pending_seek_ratio with
     | Some ratio ->
       state.pending_seek_ratio <- None;
       seek state ratio
     | None -> ());
    cancel_audio_output_check state;
    let playing = not state.playing in
    if playing && state.handle >= 0
       && (local_macos_audio state
           || cleartext_macos_audio ~is_video:state.is_video state.source)
       && missing_audio_output ()
    then check_audio_output state;
    set_playing id state playing;
    state.refresh_until <- Unix.gettimeofday () +. 2.

  (* Reuse the existing decoder. The retained row is pinned while its
     picture is drawn above the scrolled body. *)
  let floating = ref None
  let corner_ops ~visible ~occluded ~fullscreen frame =
    let previous = !floating in
    floating := None;
    match Host_video.owner () with
    | Some id when not fullscreen && not (visible id) ->
      (match Hashtbl.find_opt states id with
       | Some state when state.playing ->
         refresh_state id state;
         (match state.image with
          | Some image when state.playing && not (occluded id frame) ->
            if previous = None then
              media_log "video floating id=%d pos=%d frame=%.0f,%.0f %.0fx%.0f"
                id state.position_ms frame.x frame.y frame.w frame.h;
            floating := Some (id, state, frame);
            [ solid_fill (color 0 0 0 255) frame 1.
            ; image_op image (picture_rect state frame image) ]
          | _ -> [])
       | _ -> [])
    | _ -> []

  let corner_pressed = ref false
  let corner_input ~scale input =
    let open Lui_window.Input in
    match input, !floating with
    | Button_down (x, y, Left, _, _), Some (id, state, frame)
      when Host_video.owns id && inside frame (x *. scale) (y *. scale) ->
        corner_pressed := true;
        set_playing id state false;
        floating := None;
        true
    | Button_up (_, _, Left, _), _ when !corner_pressed ->
        corner_pressed := false;
        true
    | _ -> false

  let keyboard_control id action =
    match Hashtbl.find_opt states id with
    | Some state when not (show_media_error state)
                      && not (Option.exists (fun drag -> drag.state == state) !scrubbing) ->
      (match action with
       | `Toggle -> toggle id state
       | `Navigate navigation ->
         let seek_by delta_ms =
           if state.duration_ms > 0 then
             seek state (float (state.position_ms + delta_ms) /. float state.duration_ms)
         in
         match navigation with
         | Lui_elements.Key { key = "Home"; _ } -> seek state 0.
         | Lui_elements.Key { key = "End"; _ } -> seek state 1.
         | Lui_elements.Key { key = "ArrowLeft"; _ } -> seek_by (-5000)
         | Lui_elements.Key { key = "ArrowRight"; _ } -> seek_by 5000
         | _ -> ())
    | _ -> ()

  let toggle_mute id state =
    let muted = not state.muted in
    (* Remote Linux audio opens on first Play. Keep the chosen mute state
       so it can be applied before the pipeline starts playing. *)
    if (Host_platform.platform_code = 4 && state.handle = -3)
       || set_player_muted state muted then begin
      state.muted <- muted;
      media_log "media mute id=%d video=%b muted=%b" id state.is_video muted;
      Some muted
    end else None

  let mute_control id source action =
    match Hashtbl.find_opt states id with
    | Some state when state.source = source && not (show_media_error state) ->
      (match action with
       | `Read -> Some state.muted
       | `Toggle -> toggle_mute id state)
    | _ -> None

  let video_volume_control id source action =
    match Hashtbl.find_opt states id with
    | Some state when state.is_video && state.source = source
                   && Asset_dom.local_desktop_media_source source
                   && (state.handle >= 0 || Option.is_some state.video_player)
                   && not (show_media_error state) ->
      let set requested =
        let volume = Float.min 1. (Float.max 0. requested) in
        if (volume > 0. || not state.muted) && set_video_volume state volume then begin
          state.volume <- volume;
          state.muted <- false;
          media_log "media video volume id=%d level=%g" id volume
        end
      in
      (match action with
       | `Read -> ()
       | `Toggle -> ignore (toggle_mute id state)
       | `Set requested -> set requested
       | `Adjust delta -> set ((if state.muted then 0. else state.volume) +. delta));
      Some (state.volume, state.muted)
    | _ -> None

  let video_rate_control id source action =
    match Hashtbl.find_opt states id with
    | Some state when state.is_video && state.source = source
                      && not (show_media_error state) ->
      let requested = match action with `Read -> None | `Set rate -> Some rate in
      let rate =
        match state.video_player with
        | Some video ->
          Option.iter (Lui_media.video_set_rate video) requested;
          Some (Lui_media.video_rate video)
        | None when Sys.win32 && state.handle >= 0 -> Some (media_rate state.handle requested)
        | None -> None
      in
      if Option.is_some requested then
        Option.iter (fun rate -> media_log "media video rate id=%d rate=%g" id rate) rate;
      rate
    | _ -> None

  let scrub_is_live store drag =
    Option.exists (fun state -> state == drag.state) (Hashtbl.find_opt states drag.id)
    && Lui_store.mem store drag.id
    && Lui_focus.chain_visible store drag.id
    && media_src store drag.id = drag.state.source
    && (not drag.state.http_video || http_video_active store drag.id)
    && not (show_media_error drag.state)

  let finish_scrub store drag =
    scrubbing := None;
    let state = drag.state in
    if drag.resume && drag.ratio < 1. && scrub_is_live store drag then
      if remote_macos_media state && state.handle >= 0 then begin
        (* The release seek may still be pending at the previous end position. *)
        http_media_resume state.handle;
        state.playing <- media_playing state.handle;
        sync_video drag.id state
      end else set_playing drag.id state true

  let take_picture_click () =
    let click = !pending_picture_click in
    pending_picture_click := None;
    Option.iter (fun click -> Host.clear_timeout click.timer) click;
    click

  let commit_picture_click () =
    Option.iter (fun click -> click.commit ()) (take_picture_click ())

  let reset_pointer store =
    picture_press := None;
    slider_drag := None;
    match !scrubbing with
    | None -> false
    | Some drag -> finish_scrub store drag; true

  let cancel_pointer store =
    ignore (take_picture_click ());
    reset_pointer store

  let slider_input store id =
    Lui_store.kind store id = "slider"
    && Lui_query.event_supported store id (Lui_protocol.ValueChanged (id, 0.))

  let handle_input store ~scale ~measure ~rect_of ~hit_path ~before_press
      ~accepts_input ~focus_control ~repaint input =
    let open Lui_window.Input in
    let controls id state surface =
      let long_clock = long_clock_size measure id state in
      control_rects store surface ~scale ?long_clock (rect_of surface) in
    let hit_picture state surface bar clock x y =
      y < bar.y && Lui_store.bool_prop store surface "fullscreen-control"
      && (match clock with Some (Raised_clock r) -> not (inside r x y) | _ -> true)
      && Option.exists
           (fun image -> inside (picture_rect state (rect_of surface) image) x y)
           state.image
    in
    let picture_is_live { media_id; surface_id; player } =
      accepts_input surface_id
      && Option.exists (fun live -> live == player) (Hashtbl.find_opt states media_id)
      && Lui_store.mem store media_id && media_src store media_id = player.source
      && not (show_media_error player || video_uses_webview store media_id player.source)
      && (if media_id = surface_id then Lui_store.bool_prop store media_id "fullscreen-control"
          else Option.is_some (presentation_target store surface_id))
    in
    let begin_picture_press picture clicks =
      let first_click =
        match take_picture_click () with
        | Some click when clicks >= 2 && click.picture.surface_id = picture.surface_id
                         && click.picture.player == picture.player ->
          Some click.commit
        | Some click -> click.commit (); None
        | None -> None
      in
      picture_press := Some (picture, first_click)
    in
    let defer_picture_click picture =
      let commit () =
        if picture_is_live picture then begin
          toggle picture.media_id picture.player;
          repaint ()
        end
      in
      (* Give a second press the same window as Chromium's media controls. *)
      let timer = Host.set_timeout (fun () ->
        pending_picture_click := None;
        commit ()) 300
      in
      pending_picture_click := Some { picture; timer; commit }
    in
    (* The pinned LUI slider handles keyboard and accessibility input.
       Send the same value event for native pointer gestures. *)
    let slider_actions id x =
      let track = rect_of id in
      let inset = 10. *. scale in
      let span = track.w -. (2. *. inset) in
      if span <= 0. then []
      else
        let frac = Float.min 1. (Float.max 0. ((x *. scale -. track.x -. inset) /. span)) in
        let lo = Option.value ~default:0. (Lui_store.float_prop store id "min") in
        let hi = Option.value ~default:1. (Lui_store.float_prop store id "max") in
        let value =
          if hi > lo then lo +. (frac *. (hi -. lo)) else frac
        in
        let value =
          match Lui_store.float_prop store id "step" with
          | Some step when step > 0. && hi > lo ->
              let stepped = lo +. (Float.round ((value -. lo) /. step) *. step) in
              Float.min hi (Float.max lo stepped)
          | _ -> value
        in
        if Lui_store.float_prop store id "value" = Some value then []
        else [ Dispatch (Lui_protocol.ValueChanged (id, value)) ]
    in
    match !slider_drag, !scrubbing, input with
    | Some id, _, (Move (x, _) | Button_up (x, _, Left, _)) ->
      (match input with Button_up _ -> slider_drag := None | _ -> ());
      Some (if slider_input store id && accepts_input id then slider_actions id x else [])
    | _, Some drag, (Move (x, _) | Button_up (x, _, Left, _)) ->
      if Lui_store.mem store drag.surface && scrub_is_live store drag then begin
        let _, _, progress, _ = controls drag.id drag.state drag.surface in
        if progress.w > 0. then begin
          let ratio = Float.min 1. (Float.max 0. ((x *. scale -. progress.x) /. progress.w)) in
          if ratio <> drag.ratio then begin
            drag.ratio <- ratio;
            seek drag.state ratio
          end
        end
      end;
      (match input with Button_up _ -> finish_scrub store drag | _ -> ());
      Some []
    | _, _, Button_up (x, y, Left, _) ->
      let press = !picture_press in
      picture_press := None;
      (match press with
       | None -> None
       | Some (picture, first_click) ->
         let { media_id; surface_id; player } = picture in
         let dx = x *. scale and dy = y *. scale in
         let released_on_picture =
           picture_is_live picture && List.mem surface_id (hit_path ~x:dx ~y:dy)
           && let bar, _, _, clock = controls media_id player surface_id in
              hit_picture player surface_id bar clock dx dy
         in
         match first_click, released_on_picture with
         | Some _, true ->
           Some [Dispatch (Lui_protocol.ExtensionEvent
             (surface_id, Logseq_el.identifier "video", Logseq_el.video_fullscreen_event,
              Lui_protocol.String_map.empty))]
         | None, true -> defer_picture_click picture; Some []
         | Some commit, false -> commit (); Some []
         | None, false -> Some [])
    | _, _, Button_down (x, y, Left, clicks, _) -> (
      ignore (reset_pointer store);
      let path = hit_path ~x:(x *. scale) ~y:(y *. scale) in
      let rec find = function
        | id :: _ when native_video_surface store id -> Some id
        | id :: _ when Lui_store.kind store id = "extension:logseq-audio"
                       && not (audio_uses_webview store id (media_src store id)) -> Some id
        | _ :: rest -> find rest
        | [] -> None
      in
      match Lui_query.focus_target store path with
      | Some id when slider_input store id && accepts_input id ->
        commit_picture_click ();
        before_press path;
        slider_drag := Some id;
        let focus = focus_control ~timeline:false path in
        Some (focus @ slider_actions id x)
      | _ ->
      match find path with
      | None -> commit_picture_click (); None
      | Some surface -> (
        before_press path;
        let target =
          if Lui_store.int_prop store surface "presentation-source-id" <> None then
            presentation_target store surface
          else Option.map (fun state -> surface, state) (Hashtbl.find_opt states surface)
        in
        match target with
        | Some (id, state) when not (show_media_error state) ->
          let bar, button, progress, clock = controls id state surface in
          let dx = x *. scale and dy = y *. scale in
          let focus ?(timeline = false) () =
            if Lui_store.bool_prop store surface "fullscreen-control"
            then focus_control ~timeline path
            else []
          in
          if hit_picture state surface bar clock dx dy && accepts_input surface then begin
            begin_picture_press { media_id = id; surface_id = surface; player = state } clicks;
            Some (focus ())
          end else begin
            commit_picture_click ();
            if inside button dx dy then begin
              let actions = focus () in
              toggle id state;
              Some actions
            end
            else if dy >= bar.y && dx >= progress.x && dx <= progress.x +. progress.w
                    && progress.w > 0. then begin
              let actions = focus ~timeline:true () in
              let ratio = (dx -. progress.x) /. progress.w in
              if Host_platform.is_macos then begin
                refresh_state id state;
                let resume = state.playing in
                if resume then set_playing id state false;
                scrubbing := Some { id; surface; state; resume; ratio }
              end;
              seek state ratio;
              Some actions
            end else Some []
          end
        | _ -> commit_picture_click (); Some []))
    | _ -> None
end


external webview_edit : int -> string -> bool = "logseq_webview_edit"
external webview_press_point : int -> float * float = "logseq_webview_press_point"

type clipboard_asset = Clipboard_file of string | Clipboard_png of string

external read_clipboard_assets : unit -> clipboard_asset list
  = "logseq_native_clipboard_assets"

let chat_paths paths =
  List.filter_map (fun path ->
    match Unix.stat path with
    | stat when stat.Unix.st_kind = Unix.S_REG ->
        Some (Js.Json.JObject ["path", JString path; "name", JString (Filename.basename path);
                               "size", JNumber (float stat.st_size)])
    | _ | exception Unix.Unix_error _ -> None) paths

let clipboard_files () =
  let open Js.Json in
  read_clipboard_assets ()
  |> List.filter_map (function
    | Clipboard_file path ->
      (match Unix.stat path with
       | stat when stat.Unix.st_kind = Unix.S_REG ->
         Some (JObject [ "path", JString path
                       ; "name", JString (Filename.basename path)
                       ; "size", JNumber (float_of_int stat.Unix.st_size)
                       ; "last-modified", JNumber (stat.Unix.st_mtime *. 1000.) ])
       | _ | exception Unix.Unix_error _ -> None)
    | Clipboard_png png ->
      Some (JObject [ "name", JString "image.png"
                    ; "type", JString "image/png"
                    ; "size", JNumber (float_of_int (String.length png))
                    ; "data-b64", JString (Platform_native.base64_encode png) ]))

type scrollbar_track = {
  axis : Ui.axis;
  cap : float;
  pos : float;
  edge : float;
  thumb : float;
  travel : float;
  start : float;
}

let () =
  let test_control =
    Host_test_control.start
      ~supported:(Host_platform.platform_code = 4 || Host_platform.is_macos)
  in
  (* The macOS socket driver supplies its own SDL events. Keep its window
     offscreen so AppKit never routes desktop input into the fixture. *)
  let offscreen_test = Host_platform.is_macos && Option.is_some test_control in
  let test_events = Queue.create () in
  Ui_dom_native.install_raw_inflater Host_requests.inflate_zip_entry;
  if Host_image.supports_publish_variants then
    Asset_store.install_image_variant_encoder Host_image.publish_variant_with_width;
  if Host_platform.platform_code = 4 then
    Asset_dom.install_upload_file_opener Host_requests.open_linux_picked_file;
  (* Keep desktop heap slack small while collecting incrementally.
     OCaml 5 allocates minor heaps and per-domain remembered-set tables
     proportionally to minor_heap_size across every spawned domain. *)
  let normal_overhead = 20 in
  Gc.set { (Gc.get ()) with space_overhead = normal_overhead };
  let allocation_profile = ref None in
  let allocation_done = ref false in
  let allocation_trigger_mtime = ref 0. in
  let allocation_census = ref None in
  let allocation_samples = Hashtbl.create 32 in
  let allocation_mutex = Mutex.create () in
  let allocation_live = Sys.getenv_opt "LOGSEQ_NATIVE_ALLOC_LIVE" = Some "1" in
  let allocation_path = Sys.getenv_opt "LOGSEQ_NATIVE_ALLOC_PROFILE" in
  let census_path = match Sys.getenv_opt "LOGSEQ_NATIVE_HEAP_CENSUS", allocation_path with
    | Some _, Some _ ->
      invalid_arg "Configure either native heap census or allocation profiling"
    | Some path, None -> Some path
    | None, Some path -> Some (path ^ ".roots.json")
    | None, None -> None in
  let census_done = ref false in
  let forced_major_collections = ref 0 in
  let write_census () =
    match census_path, !allocation_census with
    | Some path, Some census when not !census_done ->
      census_done := true;
      Yojson.Safe.to_file path (census ())
    | _ -> () in
  let allocation_trigger = Sys.getenv_opt "LOGSEQ_NATIVE_ALLOC_TRIGGER" in
  let allocation_delay = match Sys.getenv_opt "LOGSEQ_NATIVE_ALLOC_DELAY" with
    | None -> 20. | Some value -> float_of_string value in
  let allocation_duration = match Sys.getenv_opt "LOGSEQ_NATIVE_ALLOC_DURATION" with
    | None -> 10. | Some value -> float_of_string value in
  if not (Float.is_finite allocation_delay) || allocation_delay < 0.
     || not (Float.is_finite allocation_duration) || allocation_duration <= 0.
  then invalid_arg "Invalid native allocation profiling interval";
  let capture_started = ref 0. in
  let sample_allocation (sample : Gc.Memprof.allocation) =
    let stack = Printexc.raw_backtrace_to_string sample.callstack in
    Mutex.protect allocation_mutex (fun () ->
    let counts = match Hashtbl.find_opt allocation_samples stack with
      | Some counts -> counts
      | None -> let counts = ref 0,ref 0 in
        Hashtbl.add allocation_samples stack counts; counts in
    let allocated,_ = counts in
    allocated := !allocated + sample.n_samples;
    if allocation_live then Some (counts,sample.n_samples) else None)
  in
  let deallocate ((_,released),samples) =
    Mutex.protect allocation_mutex (fun () -> released := !released + samples) in
  let finish_allocation () =
    match allocation_path,!allocation_profile with
    | Some path,Some profile when not !allocation_done ->
      allocation_done := true;
      if allocation_live then begin
        Gc.full_major (); Gc.full_major ();
        forced_major_collections := 2
      end;
      Gc.Memprof.stop ();
      Gc.Memprof.discard profile;
      allocation_profile := None;
      let rows = Mutex.protect allocation_mutex (fun () ->
        let rows = Hashtbl.fold (fun stack (count,released) acc ->
          (!count,!count - !released,stack)::acc) allocation_samples [] in
        Hashtbl.reset allocation_samples;
        rows) in
      Out_channel.with_open_text path (fun channel ->
        List.iter (fun (count,live,stack) ->
          Printf.fprintf channel "Estimated %.0f bytes; alive %.0f bytes\n%s\n"
            (float count *. 80000.) (float live *. 80000.) stack)
          (List.sort (fun (a,al,_) (b,bl,_) ->
            if allocation_live then compare bl al else compare b a) rows));
      write_census ()
    | _ -> () in
  let start_allocation now =
    capture_started := now;
    census_done := false;
    allocation_profile := Some (Gc.Memprof.start ~sampling_rate:0.0001 ~callstack_size:12
      {Gc.Memprof.alloc_minor=sample_allocation; alloc_major=sample_allocation;
       promote=(fun allocation -> Some allocation);
       dealloc_minor=deallocate; dealloc_major=deallocate}) in
  (* A newly spawned domain inherits its parent's active profile. Starting
     only in the main loop misses application bootstrap and its domain. *)
  (match allocation_path,allocation_trigger with
   | Some _,None when allocation_delay = 0. -> start_allocation (perf_s ())
   | _ -> ());
  let finish_diagnostics () = finish_allocation (); write_census () in
  at_exit finish_diagnostics;
  Daemon_client.boot_mark "main enter";
  debug := (try Sys.getenv "LOGSEQ_NATIVE_DEBUG" <> "" with _ -> false);
  dump := (try Sys.getenv "LOGSEQ_NATIVE_DUMP" <> "" with _ -> false);
  (* Use LUI popups on every desktop. AppKit stays opt-in for testing. *)
  (match Host_platform.is_macos, Sys.getenv_opt "LOGSEQ_NATIVE_MENUS" with
   | false, Some value when value <> "0" ->
     failwith "LOGSEQ_NATIVE_MENUS is only supported on macOS"
   | _ -> ());
  (try
     if Sys.getenv "LOGSEQ_NATIVE_TREEDUMP" <> "" then
       Sys.set_signal Sys.sigusr1
         (Sys.Signal_handle (fun _ -> Atomic.set dump_tree_flag true))
   with _ -> ());
  if !debug then log_oc := Native_diagnostics.open_log ();
  Printf.eprintf "Logseq OCaml native backend (experimental)\n%!";
  let app_name =
    match Sys.getenv_opt "LOGSEQ_NATIVE_APP_NAME" with
    | Some name when name <> "" -> name
    | _ -> "Logseq Native (Experimental)"
  in
  let dimension name =
    (* Geometry overrides are one-shot process-launch state. Consume them so
       later New Window spawns do not inherit stale bounds. *)
    match Sys.getenv_opt name with
    | Some value ->
        Unix.putenv name "";
        int_of_string_opt value
    | None -> None
  in
  let width_override = dimension "LOGSEQ_WIDTH"
  and height_override = dimension "LOGSEQ_HEIGHT"
  and x_override = dimension "LOGSEQ_X"
  and y_override = dimension "LOGSEQ_Y" in
  let fullscreen_override =
    match Sys.getenv_opt "LOGSEQ_FULLSCREEN" with
    | Some value ->
        Unix.putenv "LOGSEQ_FULLSCREEN" "";
        value = "1"
    | None -> false
  in
  let position_override =
    match x_override, y_override with
    | Some x, Some y -> Some (x, y)
    | _ -> None
  in
  let window = match quick_capture_window, Settings_window.repo with
    | Some window, None -> window
    | None, Some repo -> Boot.Settings repo
    | None, None -> Boot.Main
    | Some _, Some _ -> invalid_arg "A window cannot be both Settings and Quick Capture"
  in
  let capture_window = Option.is_some quick_capture_window in
  let custom_titlebar =
    if Host_platform.is_macos then false
    else begin
      let key = "window/native-titlebar?" in
      let get () =
        match Platform_native.local_storage_get key with
        | None -> true
        | Some value -> bool_of_string value in
      Settings_page.install_titlebar ~get
        ~set:(fun on ->
          try Platform_native.local_storage_set key (string_of_bool on)
          with Sys_error _ | Unix.Unix_error _ ->
            Toast.error (I18n.t "ui/save-changes-error"));
      window = Boot.Main && not (Pdf.popout_mode ()) && not (get ())
    end in
  let cli_platform =
    if Host_platform.is_macos then Cli_install.Macos
    else if Sys.win32 then Cli_install.Windows
    else Cli_install.Linux
  in
  let settings_cli_platform =
    match cli_platform with
    | Cli_install.Macos -> Settings_page.Macos
    | Cli_install.Linux -> Settings_page.Linux
    | Cli_install.Windows -> Settings_page.Windows
  in
  Settings_page.install_cli
    {
      Settings_page.platform = settings_cli_platform;
      install =
        (fun () ->
          match Sys.getenv_opt "LOGSEQ_NATIVE_ASSET_DIR" with
          | Some "" -> `Bundle_missing
          | _ ->
              let home =
                match cli_platform with
                | Cli_install.Windows -> Sys.getenv_opt "USERPROFILE"
                | Cli_install.Macos | Cli_install.Linux -> Sys.getenv_opt "HOME"
              in
              Cli_install.install ~platform:cli_platform
                { Cli_install.home = home;
                  cli_dir = Platform_native.asset_path "cli" });
    };
  let windows_caption = custom_titlebar && Sys.win32 in
  let caption_pixels = ref (0, 0, false) in
  if custom_titlebar then
    Chrome.set_window_controls (Some (if windows_caption then Native {width=0; height=0} else Drawn false));
  if Host_platform.platform_code = 4 then begin
    if capture_window then begin
      (match Capture_service.try_lock_editor () with
       | None -> exit 0
       | Some release -> at_exit release);
      let priority = Sdl3.T.(hint_priority_to_enum HINT_OVERRIDE) in
      sdl_ok (Sdl3.Sdl.Hint.set_with_priority "SDL_APP_ID" "LogseqQuickCapture" priority)
    end else Quick_add_state.try_lock_editor := Some Capture_service.try_lock_editor
  end;
  let mac_main_window = Host_platform.is_macos && not capture_window &&
    not Settings_window.is_child && not offscreen_test in
  let keep_running_on_close = mac_main_window && not (Pdf.popout_mode ()) in
  if keep_running_on_close then
    sdl_ok (Sdl3.Sdl.Hint.set "SDL_QUIT_ON_LAST_WINDOW_CLOSE" "0");
  if Host_platform.is_macos then
    Keymap_data.quick_capture_support := Some Capture_service.supports_key;
  let width = Option.value width_override ~default:(if capture_window then 570 else if Settings_window.is_child then 820 else 1440)
  and height = Option.value height_override ~default:(if capture_window then 220 else if Settings_window.is_child then 660 else 900) in
  let env = match Sys.getenv_opt "LUI_GPU" with
    | Some value -> value
    | None -> if Host_platform.is_macos then "cocoa" else if Sys.win32 then "cpu" else "" in
  let use_cocoa = env = "cocoa" in
  if use_cocoa && not Host_platform.is_macos then
    failwith "The CoreGraphics renderer requires macOS";
  let memory_replay_duration = Option.map float_of_string
    (Sys.getenv_opt "LOGSEQ_NATIVE_MEMORY_REPLAY") in
  (match memory_replay_duration with
   | Some duration when not (Float.is_finite duration) || duration <= 0. ->
     invalid_arg "Memory replay requires a positive finite duration"
   | _ -> ());
  let memory_replay = Option.is_some memory_replay_duration in
  let replay_mode = Host_interaction.memory_replay_mode ~enabled:memory_replay
    (Sys.getenv_opt "LOGSEQ_NATIVE_MEMORY_REPLAY_MODE") in
  let continuous_replay = replay_mode=Host_interaction.Replay_continuous in
  if memory_replay then Printf.eprintf "native memory replay policy=%s\n%!"
    (if continuous_replay then "continuous" else "changes");
  let raster_workers = match Sys.getenv_opt "LOGSEQ_NATIVE_RASTER_WORKERS" with
    | None -> 4
    | Some value -> int_of_string value in
  if raster_workers < 1 || raster_workers > 8 then
    invalid_arg "Native raster rendering requires between one and eight workers";
  let use_cpu = env = "0" || env = "cpu" in
  let software_window = use_cpu && not Host_platform.is_macos in
  let prefer_metal =
    Host_platform.is_macos && not use_cpu && not use_cocoa && env <> "gl" && env <> "opengl"
  in
  (* SDL versions before 3.4 accept the hint but still install the early
     drawable-size watcher. Keep the existing present path on those versions. *)
  let stabilize_metal_resize =
    prefer_metal && Sdl3.Sdl.Version.get () >= 3_004_000
  in
  (* Register Inter and KaTeX before the app or resource workers shape text. *)
  let exe_dir = Filename.dirname
    (if Host_platform.is_macos then Unix.realpath Sys.executable_name
     else Sys.executable_name) in
  Native_code_backend.set_loader (fun () -> Code_editor_loader.load ~exe_dir);
  let bundled = Filename.concat exe_dir "../Resources/fonts" in
  let in_tree = Filename.concat exe_dir "../../../assets/fonts" in
  let accessory = capture_window || Settings_window.accessory in
  let register_fonts () =
    (if Host_platform.is_macos then [bundled; in_tree]
     else [bundled; in_tree; Filename.concat (Sys.getcwd ()) "deps/ui/assets/fonts"])
    |> List.filter Sys.file_exists
    |> Host_platform.register_font_directories
  in
  Platform.text_width_hook := (fun ~font_family ~font_size labels ->
    let size =
      Option.bind (Theme_vars.resolve_value font_size) Text_engine.parse_len
      |> Option.value ~default:16. in
    let families =
      match Theme_vars.resolve_value font_family with
      | Some family -> String.split_on_char ',' family |> List.map String.trim
      | None -> ["Inter"] in
    let font = Host_platform.Text.create ~families ~weight:400 ~size () in
    Some (List.fold_left (fun width label ->
      max width (fst (Host_platform.Text.measure font label))) 0. labels));
  (* Portable theme generations register their font assets per file while
     active; the package store owns the lifecycle, the platform owns the
     font system. *)
  Plugin_packages.register_font_files_hook := Host_platform.register_font_files;
  Plugin_packages.unregister_font_files_hook := Host_platform.unregister_font_files;
  Terminal_pane.set_clipboard_io
    ~read:Lui_shell.clipboard_read ~write:Lui_shell.clipboard_write;
  let linux = Host_platform.platform_code = 4 in
  (* Wayland loads its decoration plugin during SDL video initialization. *)
  if linux && Sys.getenv_opt "LIBDECOR_PLUGIN_DIR" = None then begin
    let plugins = Filename.concat exe_dir "../lib/libdecor/plugins-1" in
    if Sys.file_exists (Filename.concat plugins "libdecor-cairo.so") then
      Unix.putenv "LIBDECOR_PLUGIN_DIR" (Unix.realpath plugins)
  end;
  let poll_theme = if linux then Omarchy_theme.start () else fun _ -> false in
  let gnome = linux && Option.fold ~none:false
    ~some:(fun desktop -> List.mem "GNOME" (String.split_on_char ':' desktop))
    (Sys.getenv_opt "XDG_CURRENT_DESKTOP") in
  let sdl_prefers_dark () =
    Omarchy_theme.prefers_dark (fun () ->
      let theme = Sdl3.Sdl.SystemTheme.get () in
      theme = Sdl3.Sdl.system_theme_dark ||
      (gnome && theme = Sdl3.Sdl.system_theme_unknown && gnome_prefers_dark ()))
  in
  let init_sdl () =
    let priority = Sdl3.T.(hint_priority_to_enum HINT_OVERRIDE) in
    sdl_ok (Sdl3.Sdl.Hint.set_with_priority "SDL_VIDEO_ALLOW_SCREENSAVER" "1" priority);
    if Host_platform.is_macos then Sdl.request_scroll_momentum ();
    sdl_ok (Sdl.init Sdl.Init.(video + events))
  in
  let prefers_dark =
    if linux then begin
      init_sdl ();
      ignore (poll_theme (perf_s ()));
      Some (sdl_prefers_dark ())
    end else None
  in
  (* The embedded app's bootstrap (~70ms) is pure OCaml work — it
     touches no SDL/Metal state. Run it on a spare domain while this
     thread does window + renderer setup; joined below right before
     the init patches are applied. *)
  let moved_row = ref None in
  Lazy_children.enable_windowed_rows ~before_move:(fun node -> moved_row := node);
  Pdf.prepare_document := Host_pdf.prepare_document;
  Pdf.forget_unlocked := Host_pdf.forget_unlocked;
  let initialize () =
    Virt_list.enable_table_windows ();
    let patches =
      Native_embed.initialize ?prefers_dark ~window Host_platform.platform_code 0
        {|{"paintsCaret":true}|}
    in
    register_fonts ();
    patches
  in
  (* Load shared preferences before the initialization domain reads them. *)
  let content_zoom = ref (Platform_native.content_zoom ()) in
  let initial_patches = Host_requests.start_accessory initialize in
  if (accessory && Host_platform.is_macos) || offscreen_test then
    sdl_ok (Sdl3.Sdl.Hint.set "SDL_MAC_BACKGROUND_APP" "1");
  if Sys.win32 && Sys.getenv_opt "SDL_IME_IMPLEMENTED_UI" = None then
    (* Request SDL preedit events for the self-drawn editor and let Windows
       display its candidate list. SDL reads the hint during initialization. *)
    sdl_ok (Sdl3.Sdl.Hint.set "SDL_IME_IMPLEMENTED_UI" "composition");
  if not linux then init_sdl ();
  if Host_platform.is_macos && window = Boot.Main then Host_deep_link.install ();
  if accessory then prepare_accessory ();
  Daemon_client.boot_mark "sdl init";
  sdl_ok (Sdl.gl_set_attribute Sdl.Gl.context_major_version 3);
  sdl_ok (Sdl.gl_set_attribute Sdl.Gl.context_minor_version 3);
  sdl_ok
    (Sdl.gl_set_attribute Sdl.Gl.context_profile_mask
       Sdl.Gl.context_profile_core);
  sdl_ok (Sdl.gl_set_attribute Sdl.Gl.doublebuffer 1);
  let flags gl =
    let base = Sdl.Window.(resizable + high_pixel_density) in
    let base = if capture_window || custom_titlebar then Sdl.Window.(base + borderless) else base in
    let base = if capture_window || Sys.win32 || offscreen_test || Settings_window.accessory
      then Sdl.Window.(base + hidden) else base in
    if gl then Sdl.Window.(base + opengl) else base
  in
  let win =
    ref
      (sdl_ok
         (Sdl.create_window app_name ~w:width ~h:height
            (flags (not prefer_metal && not software_window && not use_cocoa))))
  in
  Daemon_client.boot_mark "window created";
  if Sys.win32 then begin
    let open Sdl3.Categories.Video in
    let scale = Window.get_display_scale !win in
    if scale > 1. && (width_override = None || height_override = None) then begin
      let bounds = Sdl3.T.Rect.create () in
      let display = Window.get_display_for !win in
      sdl_ok (Display.get_usable_bounds display (Ctypes.addr bounds));
      let top, left, bottom, right = sdl_ok (Window.get_borders_size !win) in
      let read field = Sdl3.T.Rect.get bounds field in
      let usable_w = read Sdl3.T.Rect.w_ and usable_h = read Sdl3.T.Rect.h_ in
      let client_size override logical available =
        if Option.is_some override then logical
        else min (max 1 available) (int_of_float (Float.round (float logical *. scale))) in
      (* SDL sizes the Windows client area in physical pixels. Keep the
         default size in DIPs and leave room for the window decorations. *)
      let w = client_size width_override width (usable_w - left - right)
      and h = client_size height_override height (usable_h - top - bottom) in
      sdl_ok (Window.set_size !win w h);
      let x = read Sdl3.T.Rect.x_ + left + max 0 ((usable_w - left - right - w) / 2)
      and y = read Sdl3.T.Rect.y_ + top + max 0 ((usable_h - top - bottom - h) / 2) in
      sdl_ok (Window.set_position !win x y)
    end;
    if windows_caption then install_windows_caption (Sdl.get_window_id !win);
    Sdl.show_window !win
  end;
  let metal =
    if prefer_metal then begin
      (* LUI sets drawableSize when it queues a scene. SDL's early resize
         watcher can otherwise change it before the render queue acquires
         that scene's drawable. *)
      if stabilize_metal_resize then begin
        let priority = Sdl3.T.(hint_priority_to_enum HINT_OVERRIDE) in
        sdl_ok (Sdl3.Sdl.Hint.set_with_priority "SDL_VIDEO_METAL_AUTO_RESIZE_DRAWABLE" "0" priority)
      end;
      match Lui_metal.init_window (Sdl.unsafe_ptr_of_window !win) with
      | Ok m -> Some m
      | Error _ ->
        (* Metal needs no GL context; if init failed the window was
           still created without one — retry as GL below. *)
        Sdl.destroy_window !win;
        win :=
          sdl_ok
            (Sdl.create_window app_name ~w:width ~h:height (flags true));
        None
    end else None
  in
  if capture_window then style_quick_capture (Sdl.get_window_id !win);
  (* Use the shell's existing 640px breakpoint as a conservative physical
     desktop floor for SDL window coordinates, paired with the existing
     360px Settings height floor. This is not a guarantee that the sidebar
     stays docked: the responsive overlay below the 640-unit layout
     breakpoint remains deliberate under display scaling and content zoom.
     Apply the minimum exactly once here. SDL_SetWindowMinimumSize also
     issues a size request from SDL's last floating size, so rewriting it
     during resize or zoom can disturb compositor- or user-chosen geometry.
     PDF popouts are not exempt: the same window can navigate from a PDF to
     the normal graph workspace (the Annotations page or a linked
     highlight), and popouts open at the same 1440x900 primary size anyway.
     Quick Capture stays exempt because it is a compact capture-only
     window. *)
  if Settings_window.is_child then Sdl.set_window_minimum_size !win ~w:700 ~h:360
  else if not capture_window then Sdl.set_window_minimum_size !win ~w:640 ~h:360;
  (match position_override with
   | Some (x, y) ->
       let open Sdl3.Categories.Video in
       sdl_ok (Window.set_position !win x y)
   | None -> ());
  (* Match Electron's window icon in taskbars and window switchers.
     Wayland compositors without xdg-toplevel-icon keep their own icon. *)
  let window_icon = Filename.concat exe_dir "../Resources/icons/logseq.png" in
  if (linux || Sys.win32) && Sys.file_exists window_icon then begin
    let error =
      match In_channel.with_open_bin window_icon In_channel.input_all with
      | png -> Native_window.set_icon_png (Sdl.get_window_id !win) png
      | exception Sys_error message -> Some message
    in
    Option.iter (warn "window icon unavailable: %s") error
  end;
  let windowed_size = ref (Sdl.get_window_size !win) in
  let windowed_position =
    ref
      (match position_override with
       | Some position -> Some position
       | None -> (
           match Sdl.get_window_position !win with
           | Ok position -> Some position
           | Error _ -> None))
  in
  let window_is_fullscreen () =
    Int64.logand (Sdl3.Categories.Video.Window.get_flags !win)
      Sdl3.Sdl.window_fullscreen
    <> 0L
  in
  let video_owns_window_fullscreen = ref false in
  let wayland = linux && Native_window.is_wayland () in
  let restore_windowed_geometry () =
    let width, height = !windowed_size in
    (match Sdl3.Categories.Video.Window.set_size !win width height with
     | Ok () -> ()
     | Error (`Msg message) -> warn "windowed size restore failed: %s" message);
    if not wayland then
      match !windowed_position with
      | Some (x, y) -> (
          match Sdl3.Categories.Video.Window.set_position !win x y with
          | Ok () -> ()
          | Error (`Msg message) -> warn "windowed position restore failed: %s" message)
      | None -> ()
  in
  let pending_startup_fullscreen = ref fullscreen_override in
  Daemon_client.boot_mark "window+gpu ctx";
  let gctx =
    if Option.is_some metal || software_window || use_cocoa then None
    else match Sdl.gl_create_context !win with
    | Ok c ->
      sdl_ok (Sdl.gl_make_current !win c);
      Some c
    | Error (`Msg m) -> warn "gl context: %s" m; None
  in
  let vsync =
    match gctx with
    | None -> false
    | Some _ -> (
        match Sdl.gl_set_swap_interval 1 with
        | Ok () -> true
        | Error _ -> false)
  in
  (* A bare-binary launch does not go through LaunchServices, so the
     process can stay behind whatever app was frontmost and the window
     server never routes clicks to it. raise_window re-keys the window;
     a one-shot focus request in the frame loop covers the case where a
     foreign app was still coming to the front while we created it. *)
  if not capture_window then begin
    if not Host_platform.is_macos && not (offscreen_test || Settings_window.accessory) then begin
      Sdl.raise_window !win;
      native_activate ()
    end;
    native_titlebar_blend ()
  end;
  if Host_platform.is_macos then
    native_metal_noanim (Sdl.get_window_id !win);
  let drawable () =
    if software_window then Sdl.get_window_size !win
    else Sdl.get_window_size_in_pixels !win
  in
  let x11 = Host_platform.platform_code = 4
      && Sdl3.Categories.Video.Video.get_current_driver () = "x11" in
  let window_size = ref (Sdl.get_window_size !win) in
  let window_pixels = ref (drawable ()) in
  let window_scales () =
    let w, _ = !window_size and dw, _ = !window_pixels in
    let backing = Float.max 0.01 (float dw /. float (max 1 w)) in
    let display_scale =
      if Sys.win32 then
        (* SDL window coordinates are pixels on Windows. The drawable ratio
           therefore does not include the monitor's content scale. *)
        Sdl3.Categories.Video.Window.get_display_scale !win
      else if x11 then begin
        (* XRandR removal can leave SDL's cached window scale unchanged.
           Use the display under the window from SDL's current topology. *)
        let open Sdl3.Categories.Video in
        backing *. Display.get_content_scale (Window.get_display_for !win)
      end else backing in
    backing, display_scale
  in
  let layout_size ~backing ~scale (w, h) =
    let to_layout pixels =
      max 1 (int_of_float (Float.round (float pixels *. (backing /. scale)))) in
    to_layout w, to_layout h
  in
  let backing, scale = window_scales () in
  if scale <= 0. then failwith ("Initial window display scale: " ^ Sdl.get_error ());
  let display_scale_cell = ref scale in
  let scale = !display_scale_cell *. !content_zoom in
  let initial_layout_width, initial_layout_height =
    layout_size ~backing ~scale !window_size in
  let dw, dh = !window_pixels in
  (* The CoreGraphics surface view is created lazily by the renderer. Create
     it before the first scene paint so webview overlays added by extension
     paint hooks stay above it in the content-view hierarchy. *)
  if use_cocoa then
    Native_window.software_begin (Sdl.get_window_id !win)
      (dw, dh, Lui_raster.Tile_renderer.band_height);
  let unavailable_renderer message =
    if Host_platform.is_macos then failwith message
    else failwith
        (message ^ "; verify the graphics driver or select LUI_GPU=cpu")
  in
  let scale_cell = ref scale in
  let backing_scale = ref backing in
  let metrics = Renderer_metrics.create ~now:(perf_s ()) in
  (* CPU presentation stays in C so SDL can read the raster rows directly;
     the portable ctypes texture API requires a byte-wise bigarray copy. *)
  let cpu_renderer window_id =
    let rr = Lui_raster.Renderer.create () in
    { Lui_host.name = "lui_raster+sdl-cpu";
      Lui_host.render =
        (fun s ->
           let started = perf_s () in
           let dirty = Lui_raster.Renderer.render rr s in
           let raster_done = perf_s () in
           let img = Lui_raster.Renderer.image rr in
           let stride = img.Lui_raster.Image.stride / 4 in
           if Lui_raster.Renderer.whole rr || dirty = [] then
             ignore
               (Native_window.cpu_presenter_update window_id
                  (0, 0, s.Lui_scene.width, s.height)
                  img.Lui_raster.Image.pix stride)
           else
             List.iter
               (fun (r : Lui_scene.irect) ->
                  ignore
                    (Native_window.cpu_presenter_update window_id
                       (r.x0, r.y0, r.x1, r.y1)
                       img.Lui_raster.Image.pix stride))
               dirty;
           let upload_done = perf_s () in
           Native_window.cpu_presenter_present window_id !caption_pixels;
           let presented = perf_s () in
           Renderer_metrics.record_phase metrics Raster
             ((raster_done -. started) *. 1000.);
           Renderer_metrics.record_phase metrics Surface_upload
             ((upload_done -. raster_done) *. 1000.);
           Renderer_metrics.record_phase metrics Surface_present
             ((presented -. upload_done) *. 1000.);
           img.Lui_raster.Image.pix) }
  in
  let cocoa_tiles = if use_cocoa then Some (Lui_raster.Tile_renderer.create ()) else None in
  let raster_background_domains () = match cocoa_tiles with
    | Some tiles -> Lui_raster.Tile_renderer.background_domains tiles
    | None -> 0 in
  let cocoa_scroll = ref 0 in
  let cocoa_renderer tiles =
    let bands = Native_window.scroll_bands () and previous = Scroll_raster.create () in
    let id = Sdl.get_window_id !win in
    { Lui_host.name = "lui_raster+iosurface";
      Lui_host.render = (fun scene ->
        let started = perf_s () in
        let upload_seconds = ref 0. in
        Native_window.software_begin id (scene.Lui_scene.width,scene.height,
          Lui_raster.Tile_renderer.band_height);
        let upload = Native_window.scroll_tiles bands id ~width:scene.width ~height:scene.height
          ~rows:Lui_raster.Tile_renderer.band_height ~dy:!cocoa_scroll in
        let dy = !cocoa_scroll in
        cocoa_scroll := 0;
        let emit y h image =
          let before_upload = perf_s () in
          upload (y, h, image.Lui_raster.Image.stride, image.pix);
          upload_seconds := !upload_seconds +. (perf_s () -. before_upload) in
        Scroll_raster.render ~workers:raster_workers tiles previous ~dy
          ~phase:(Native_window.scroll_phase bands) scene ~emit;
        let raster_done = perf_s () in
        Native_window.software_present ~overlays:!Pane_driver_host.overlays id;
        let presented = perf_s () in
        Renderer_metrics.record_phase metrics Raster ((raster_done -. started -. !upload_seconds) *. 1000.);
        Renderer_metrics.record_phase metrics Surface_upload (!upload_seconds *. 1000.);
        Renderer_metrics.record_phase metrics Surface_present ((presented -. raster_done) *. 1000.);
        Bytes.empty) } in
  metrics.panel_open <- Sys.getenv_opt "LOGSEQ_NATIVE_METRICS_PANEL" = Some "1";
  let presentation = Host_interaction.presentation () in
  let input_present_retry = ref false in
  let pending_input_presentation () =
    !input_present_retry && presentation.pending && Option.is_some metrics.input_at in
  let contains_substring haystack needle =
    let hn = String.length needle in
    let rec loop i =
      i + hn <= String.length haystack
      && (String.sub haystack i hn = needle || loop (i + 1))
    in
    loop 0
  in
  let software_gl_renderer () =
    match Tgl3.Gl.get_string Tgl3.Gl.renderer with
    | Some renderer ->
      let renderer = String.lowercase_ascii renderer in
      List.exists (contains_substring renderer)
        [ "llvmpipe"; "softpipe"; "swrast"; "software" ]
    | None -> false
  in
  let use_software_gl_fallback =
    (* Mesa's software GL rasterizes the full scene on every small UI
       mutation; the CPU renderer's damage path is substantially cheaper. *)
    Option.is_some gctx && env <> "gl" && env <> "opengl" && software_gl_renderer ()
  in
  let create_cpu_renderer () =
    (* SDL otherwise uploads the software window surface through GL again.
       X11 has a native framebuffer; Wayland still needs the texture path. *)
    if x11 && Sys.getenv_opt "SDL_FRAMEBUFFER_ACCELERATION" = None then
      sdl_ok (Sdl3.Sdl.Hint.set "SDL_FRAMEBUFFER_ACCELERATION" "0");
    let window_id = Sdl.get_window_id !win in
    match Native_window.cpu_presenter_create window_id dw dh with
    | Some m ->
      unavailable_renderer ("CPU presenter creation failed: " ^ m)
    | None -> (cpu_renderer window_id, false, Some ())
  in
  let renderer, gl_live, cpu_presenter =
    match metal with
    | Some m ->
      log "renderer: lui_metal";
      Lui_metal.set_frame_rate m 120;
      let layer_style = ref None in
      ( { Lui_host.name = "lui_metal";
          Lui_host.render =
            (fun s ->
               let submitted = Host_interaction.present presentation
                 ~ready:(Lui_metal.ready m) ~submit:(fun s ->
                 if stabilize_metal_resize then begin
                   let scale, clear = !backing_scale, s.Lui_scene.clear in
                   match !layer_style with
                   | Some (previous_scale, previous_clear)
                     when previous_scale = scale && previous_clear = clear -> ()
                   | _ ->
                     Native_window.set_metal_layer_style (Sdl.get_window_id !win)
                       scale (clear.r, clear.g, clear.b, clear.a);
                     layer_style := Some (scale, clear)
                 end;
                 let completed_ms = Lui_metal.gpu_ms m in
                 if completed_ms > 0. then Renderer_metrics.record_phase metrics Gpu_execute completed_ms;
                 let started = perf_s () in
                 Lui_metal.render m s;
                 metrics.gpu_submit_ms <- (perf_s () -. started) *. 1000.;
                 Renderer_metrics.record_phase metrics Gpu_submit metrics.gpu_submit_ms;
                 metrics.gpu_submitted <- metrics.gpu_submitted + 1;
                 Lui_metal.present_async m) s in
               if not submitted then metrics.gpu_busy_skips <- metrics.gpu_busy_skips + 1;
               Bytes.empty) }
      , false, None )
    | None -> (
        if use_cocoa then
          (cocoa_renderer (Option.get cocoa_tiles),false,None)
        else if use_cpu then
          create_cpu_renderer ()
        else
          match gctx with
          | None ->
            unavailable_renderer "No OpenGL context"
          | Some _ when use_software_gl_fallback ->
            log "renderer: lui_raster+sdl-cpu (software OpenGL fallback)";
            create_cpu_renderer ()
          | Some _ -> (
              match Lui_gl.init () with
              | Ok gl ->
                log "renderer: Lui_gl";
                ( { Lui_host.name = "lui_gl";
                    Lui_host.render =
                      (fun s ->
                         Lui_gl.render gl s;
                         let w, h, dark = !caption_pixels in
                         if w > 0 then begin
                           let module Gl = Tgl3.Gl in
                           Gl.enable Gl.scissor_test;
                           Gl.scissor (s.width - w) (s.height - h) w h;
                           if dark then Gl.color_mask false false false true;
                           Gl.clear_color 0. 0. 0. 0.;
                           Gl.clear Gl.color_buffer_bit;
                           if dark then Gl.color_mask true true true true;
                           Gl.disable Gl.scissor_test
                         end;
                         Bytes.empty) }
                , true, None )
              | Error m ->
                unavailable_renderer ("lui_gl.init failed: " ^ m)))
  in
  let frame_vsync = vsync && not use_software_gl_fallback in
  Daemon_client.boot_mark "renderer ready";
  let paint_video_corner = ref (fun () -> []) in
  let paint_metrics = ref (fun (_ : Lui_scene.t) -> []) in
  let renderer_cell = ref renderer and gl_live_cell = ref gl_live in
  let cpu_presenter_cell = ref cpu_presenter and gctx_cell = ref gctx in
  let cached_overlay = ref None in
  let cached_theme_below = ref None in
  (* Caret blink — the idle loop toggles [caret_blink_on] at the shared
     overlay's 500 ms cadence; a changed caret key (move/input) resets
     the phase to visible and re-arms the deadline. *)
  let editor_ime = Host_interaction.Editor_ime.create () in
  let caret_blink_on = ref true
  and caret_blink_deadline = ref 0.
  and caret_last_key = ref None in
  let overlay_viewport = ref (fun () -> (0, 0, 1.)) in
  let overlay_generation () =
    if metrics.panel_open then Renderer_metrics.panel_generation ~now:(perf_s ()) else 0 in
  let renderer_live =
    { Lui_host.name = "lui";
      Lui_host.render =
        (fun s ->
           let retained_ops = s.Lui_scene.ops and retained_glyphs = s.Lui_scene.glyphs in
           let retained_width = s.Lui_scene.width in
           let render_started = perf_s () in
           (* Caret blink state — see the idle-loop block that toggles it.
              Key change (move/input) resets the phase to visible. *)
           Fun.protect ~finally:(fun () ->
             s.Lui_scene.ops <- retained_ops;
             s.Lui_scene.glyphs <- retained_glyphs;
             s.Lui_scene.width <- retained_width;
             metrics.render_ms <- (perf_s () -. render_started) *. 1000.)
             (fun () ->
                Renderer_metrics.render_overlay metrics ~now:perf_s
                  ~prepare:(fun () ->
                    let color =
                      Option.get (Theme_vars.color_of
                        "var(--ls-caret-color, var(--ls-primary-text-color, foreground))")
                    in
                    (* Caret blink — the shared overlay's 500 ms cadence
                       applies here too so the native painter matches the
                       web host: hide the bar while the phase is off. *)
                    let caret =
                      match !editor_ime with
                      | Some (_, ime) -> Host_requests.editor_overlay_ops ~ime ~color
                      | None when !caret_blink_on && not (Pane_driver_host.moving ()) ->
                          Host_requests.editor_overlay_ops ~ime:Lui_ime.initial ~color
                      | None -> []
                    in
                    let video = !paint_video_corner () in
                    let key =
                      (video <> [], s.Lui_scene.width, s.Lui_scene.height, !overlay_viewport (),
                       metrics.panel_open, overlay_generation (),
                       !Theme_vars.generation, caret)
                    in
                    (match !cached_overlay with
                     | Some (body_ops, body_glyphs, previous, ops, glyphs, width)
                       when video = [] && body_ops == retained_ops && body_glyphs == retained_glyphs
                            && previous = key ->
                         s.Lui_scene.ops <- ops;
                         s.Lui_scene.glyphs <- glyphs;
                         s.Lui_scene.width <- width
                     | _ ->
                         (* Metrics labels are the only overlay glyphs. They are
                            prepended while drawing, so only their frames need the
                            paired reversal that keeps body ranges ahead of labels. *)
                         let overlay_has_glyphs = metrics.panel_open in
                         if overlay_has_glyphs then
                           s.Lui_scene.glyphs <- List.rev retained_glyphs;
                         (* The theme scene (wallpaper/veil) paints below
                            every application op; the overlay cache key
                            carries the theme generation, so a generation
                            or mode swap recomputes it. *)
                         let theme_key =
                           (s.Lui_scene.width, s.Lui_scene.height,
                            !Theme_vars.generation, Theme_vars.current_dark ())
                         in
                         let below =
                           match !cached_theme_below with
                           | Some (previous, ops) when previous = theme_key -> ops
                           | _ ->
                               let ops =
                                 Theme_scene.scene_ops
                                   ~width:(float_of_int s.Lui_scene.width)
                                   ~height:(float_of_int s.Lui_scene.height)
                                   (Ui_theme.snapshot
                                      (if Theme_vars.current_dark () then Ui_theme.Dark
                                       else Ui_theme.Light)).scene
                               in
                               cached_theme_below := Some (theme_key, ops);
                               ops
                         in
                         s.Lui_scene.ops <- below @ s.Lui_scene.ops @ caret @ video @ !paint_metrics s;
                         if overlay_has_glyphs then Host_interaction.seal_overlay s;
                         Lui_scene.touch s;
                         cached_overlay := Some
                           (retained_ops, retained_glyphs, key, s.Lui_scene.ops,
                            s.Lui_scene.glyphs, s.Lui_scene.width)))
                  (fun () ->
                    Pane_driver_host.decorate ~now:(perf_s ()) s;
                    (!renderer_cell).Lui_host.render s))) }
  in
  let host_cell = ref None in
  let host_req_repaint = ref false in
  let image_visible = ref (fun _ -> false) in
  let resume_media = ref None in
  let resume_embeds = ref None in
  let resume_a11y = ref None in
  let a11y_deferred = ref false in
  let a11y_last_focus_state = ref (0, 0, 0) in
  let images_cell = ref None in
  let plugin_image_source store id url =
    let plugin_private =
      match Lui_store.string_prop store id "data-attrs" with
      | Some raw -> List.assoc_opt "data-plugin-image-private" (Lui_protocol.data_attrs_decode raw)
      | None -> None
    in
    match plugin_private with
    | Some value ->
        let uri = Uri.of_string url in
        (match Uri.scheme uri, Uri.host uri with
         | Some "file", (None | Some "" | Some "localhost") ->
             (* asset:<path> URLs are confined by the validated plugin tree
                before the host expands them to local resource URIs. Load
                those files through the ordinary local-image path instead of
                the remote fetch policy. *)
             Host_images.source_of_url url
         | _ ->
             (* Plugin image policy is host metadata attached by the validated
                tree renderer. Redirects stay disabled: following them would
                re-enter hosts the broker never validated against the manifest. *)
             Lui_resource_loaders.Fetch
               { (Lui_plugin_fetch.request url) with
                 allow_private = value = "true"
               ; follow_redirects = false
               ; max_redirects = 0
               })
    | None when Lui_query.data_attr store id "data-chat-attachment" = Some "true" ->
        (match String.split_on_char ',' url with
         | [("data:image/png;base64" | "data:image/jpeg;base64" |
             "data:image/gif;base64" | "data:image/webp;base64"); data] ->
             Lui_resource_loaders.Bytes (Bytes.of_string (Transit.base64_decode data))
         | _ -> Lui_resource_loaders.Bytes Bytes.empty)
    | None -> Host_images.source_of_url url
  in
  let images = Host_images.create ~source:plugin_image_source ~pixel_scale:(fun () -> !scale_cell)
    ~visible:(fun id -> !resume_media = None && !image_visible id) ~on_change:(fun id ->
    (match !images_cell with
     | Some images -> (
       match Host_images.natural_size images id with
       | Some (width, height) ->
         let url = Option.value (Host_images.owner_url images id) ~default:"" in
         Native_embed.platform_event
           (Printf.sprintf "node-natural-size\n{\"nodeId\":%d,\"width\":%d,\"height\":%d,\"url\":%s}"
              id width height (Yojson.Safe.to_string (`String url)))
       | None -> ())
     | None -> ());
    let host=Option.get !host_cell in
    (* A decoded bitmap only changes paint when both axes are reserved. *)
    let store = Lui_host.store host in
    (match Lui_store.int_prop store id "width", Lui_store.int_prop store id "height" with
     | Some w, Some h when w > 0 && h > 0 -> ()
     | _ -> Lui_host.invalidate_layout host);
    Lui_host.note_paint host id;
    host_req_repaint:=true) () in
  images_cell := Some images;
  Asset_dom.image_png := Host_images.clipboard_png images;
  let rects = Rects.create () in
  let ui = Ui.create () in
  Ui.set_scale ui scale;
  Ui.set_cocoa_text_keys ui Host_platform.is_macos;
  let window_to_layout v = v *. (!backing_scale /. !scale_cell) in
  let window_coverage () =
    Host_platform.display_coverage ~software_window (Sdl.get_window_id !win)
  in
  let display_coverage = ref (window_coverage ()) in
  let text_engine =
    Text_engine.create_with_coverage
      ~coverage:(fun () -> !display_coverage)
      ~scene:(fun () -> Lui_host.scene (Option.get !host_cell))
      ~scale:(fun () -> !scale_cell)
      ~store:(fun () -> Lui_host.store (Option.get !host_cell))
  in
  let store_of () = Lui_host.store (Option.get !host_cell) in
  let engine_rect id =
    match !host_cell with
    | Some h ->
      Option.value ~default:Rects.zero (Lui_host.layout_rect h id)
    | None -> Rects.zero
  in
  let shifted_layout_rect id =
    match !host_cell with
    | None -> None
    | Some host -> Lui_host.presented_rect host id
  in
  let shifted_rect id = Option.value ~default:Rects.zero (shifted_layout_rect id) in
  let walk_visible_frames ?after visit =
    let host = Option.get !host_cell in
    let store = Lui_host.store host in
    let viewport = Lui_host.viewport host in
    let descend = { Lui_paint.b_emit = false; b_down = true; b_ctx = () } in
    let emit = { descend with b_emit = true } in
    Lui_paint.walk ~scale:!scale_cell ~viewport store
      ~mounted:(Lui_host.layout_mounted_children host)
      ~hidden:(fun id -> Ui.hidden ui store id || Lui_host.fit_child_hidden host id)
      ~layout:(fun id -> Lui_paint.placement_of_rect (shifted_rect id))
      ~enter:(fun () (frame : Lui_paint.frame) ->
        let clipped = Lui_scene.rect_intersect frame.f_clipped viewport in
        let visible = not frame.f_contents && not (Lui_scene.rect_empty clipped) in
        if visible then
          visit frame.f_id clipped;
        match after with
        | Some (id, _) when visible && id = frame.f_id -> emit
        | _ -> descend)
      ~ghost_enter:(fun () _ _ -> ())
      ~leave:(fun () _ -> Option.iter (fun (_, visit) -> visit ()) after) ()
  in
  let read_selection = ref None in
  let paint_read_selection id r ops =
    match !read_selection with
    | Some selection -> Text_engine.read_highlight text_engine id r selection @ ops
    | None -> ops
  in
  let clip_scroll_frame id frame =
    Host_interaction.clip_to_scroll_ancestors ~store:(store_of ())
      ~rect_of:shifted_rect id frame
  in
  let win_w = ref initial_layout_width and win_h = ref initial_layout_height in
  let webview_overlay_epoch = ref 0 in
  let webview_overlay_cache = ref (-1, [], []) in
  let webview_stacking_cache = ref (-1, Hashtbl.create 16, []) in
  let has_class store id cls =
    Option.exists (fun classes -> List.mem cls (String.split_on_char ' ' classes))
      (Lui_store.string_prop store id "style-class")
  in
  let sidebar_sticky store id =
    has_class store id "hd"
    && (match Lui_store.parent store id with
        | Some group -> has_class store group "sidebar-content-group-inner"
        | None -> false) in
  let sticky_above_embed store embed_id frame =
    let epoch, ranks, sticky = !webview_stacking_cache in
    let ranks, sticky =
      if epoch = !webview_overlay_epoch then ranks, sticky
      else begin
        Hashtbl.clear ranks;
        let sticky = ref [] and rank = ref 0 in
        walk_visible_frames (fun id bounds ->
          incr rank;
          Hashtbl.replace ranks id !rank;
          if Lui_store.string_prop store id "position" = Some "sticky"
             && sidebar_sticky store id then
            sticky := (id, !rank, bounds) :: !sticky);
        webview_stacking_cache := (!webview_overlay_epoch, ranks, !sticky);
        ranks, !sticky
      end in
    match Hashtbl.find_opt ranks embed_id with
    | None -> []
    | Some below ->
        List.filter_map (fun (id, rank, bounds) ->
          if rank > below
             && not (Lui_scene.rect_empty (Lui_scene.rect_intersect frame bounds))
          then Some id else None) sticky
  in
  (* OS webviews always sit above the self-drawn scene. A presented modal
     covers the page even when its own panel rect is small; light overlays,
     including host-drawn tooltips, occlude only where their rectangles
     intersect. Hiding the embed keeps
     input and paint ownership truthful, at the cost of a rectangular
     occlusion approximation. *)
  let presented_overlay_state () =
    let cached_epoch, _, _ = !webview_overlay_cache in
    if cached_epoch <> !webview_overlay_epoch then begin
      let current_store = store_of () in
      let modal_ids = ref [] in
      let light_overlays = ref [] in
      Lui_store.iter_preorder current_store (fun id ->
        let tooltip = Lui_store.kind current_store id = "tooltip" in
        if (tooltip || Lui_query.presented_overlay current_store id)
           && not (Ui.hidden ui current_store id)
           && not (Lui_store.inert_in_chain current_store id)
           && Lui_focus.chain_visible current_store id then
          match
            if tooltip then `light else Lui_overlay.overlay_class current_store id
          with
          | `modal -> modal_ids := id :: !modal_ids
          | `light -> (
            match shifted_layout_rect id with
            | Some r when not (Lui_scene.rect_empty r) ->
                light_overlays := (id, r) :: !light_overlays
            | _ -> ())
          | `none -> ());
      webview_overlay_cache := (!webview_overlay_epoch, !modal_ids, !light_overlays)
    end;
    let _, modal_ids, light_overlays = !webview_overlay_cache in
    modal_ids, light_overlays
  in
  let overlay_contains_embed store overlay_id embed_id =
    let rec walk node =
      node = overlay_id
      ||
      match Lui_store.parent store node with
      | Some parent -> walk parent
      | None -> false
    in
    walk embed_id
  in
  let webview_occluded embed_id frame =
    let modal_ids, overlay_rects = presented_overlay_state () in
    let current_store = store_of () in
    let separate_overlay overlay_id =
      not (overlay_contains_embed current_store overlay_id embed_id)
    in
    List.exists separate_overlay modal_ids
    || List.exists
         (fun (overlay_id, overlay) ->
           separate_overlay overlay_id
           && not (Lui_scene.rect_empty (Lui_scene.rect_intersect frame overlay)))
         overlay_rects
    || List.exists separate_overlay (sticky_above_embed current_store embed_id frame)
  in
  let webview_host_window =
    lazy (Lui_webview.host_of_sdl_window (Sdl.unsafe_ptr_of_window !win))
  in
  let webview_zoom_shortcut = ref ignore in
  let video_corner () =
    Host_video.corner ~width:(float !win_w *. !scale_cell)
      ~height:(float !win_h *. !scale_cell) ~scale:!scale_cell in
  let webviews =
    Host_webviews.create
      { Host_webviews.host_window = (fun () -> Lazy.force webview_host_window)
      ; on_zoom_shortcut = (fun shortcut -> !webview_zoom_shortcut shortcut)
      ; backing_scale = (fun () -> !backing_scale)
      ; clip_of = clip_scroll_frame
      ; defer_embed = (fun () -> Option.is_some !resume_embeds)
      ; corner = video_corner
      ; occluded = webview_occluded }
  in
  Render_libs.youtube_seek_hook := Host_webviews.seek_youtube webviews;
  Render_libs.youtube_time_hook := Host_webviews.playback_time webviews;
  Render_libs.embeds_input_capture_hook := Host_webviews.set_input_capture webviews;
  let content_bounds = Text_engine.Int_tbl.create 16 in
  let bounds_revision = ref (-1, -1) in
  let content_box id =
    let host = Option.get !host_cell in
    let revision = Lui_store.layout_rev (store_of ()), Lui_host.invalidation_count host in
    if !bounds_revision <> revision then begin
      Text_engine.Int_tbl.reset content_bounds; bounds_revision := revision
    end;
    match Text_engine.Int_tbl.find content_bounds id with
    | bounds -> bounds
    | exception Not_found ->
    let bounds = Host_interaction.content_bounds ~store:(store_of ()) ~rect_of:engine_rect id in
    Text_engine.Int_tbl.replace content_bounds id bounds; bounds
  in
  let rec clip_paint_ancestors id frame =
    match Lui_store.parent (store_of ()) id with
    | None -> frame
    | Some parent ->
        let kind = Lui_store.kind (store_of ()) parent in
        let frame =
          if Lui_paint.clips kind (store_of ()) parent then
            Lui_scene.rect_intersect frame (shifted_rect parent)
          else frame
        in
        if Lui_paint.popup_kind kind then frame
        else clip_paint_ancestors parent frame
  in
  let rec clipped_before_scroll id =
    match Lui_store.parent (store_of ()) id with
    | None -> false
    | Some parent ->
        let kind = Lui_store.kind (store_of ()) parent in
        if Lui_window.Ui.scrollable (store_of ()) parent then false
        else if
          (match Lui_store.string_prop (store_of ()) parent "overflow" with
           | Some ("hidden" | "clip") -> true
           | _ -> false)
        then true
        else if Lui_paint.popup_kind kind then false
        else clipped_before_scroll parent
  in
  let retained_scroll = ref None in
  let rec retain_scroll_position store id =
    match Lui_store.parent store id with
    | Some parent when Ui.scrollable store parent && Ui.scroll_offset ui parent > 0. ->
        retained_scroll := Some (parent, Lui_store.layout_rev store)
    | Some parent -> retain_scroll_position store parent
    | None -> ()
  in
  let end_pin_actions = ref [] in
  let update_scroll_caps id =
    let _, _, right, bottom = content_box id in
    let x, y = Host_interaction.scroll_extent (engine_rect id) ~right ~bottom in
    let cap_y =
      match Lui_store.kind (store_of ()) id with
      | "virtual-list" ->
          (match Lui_host.layout_virtual_extent (Option.get !host_cell) id with
           | Some extent ->
               let rect = engine_rect id in
               if rect.Lui_scene.h +. 1. < extent || clipped_before_scroll id then
                 match Lui_host.layout_virtual_view (Option.get !host_cell) id with
                 | Some (_, visible) when visible > 0. ->
                     Some (Float.max 0. (extent -. visible))
                 | _ -> None
               else Some 0.
           | None -> Some y)
      | _ -> Some y
    in
    Option.iter (fun cap ->
      let cap = match !retained_scroll with
        | Some (scroll, before) when id = scroll ->
            (* A fold near the bottom must not pull the viewport up to
               the new end. The extra range shrinks as the user scrolls
               back and disappears once the content covers the offset. *)
            let offset = Ui.scroll_offset ui id in
            if offset > cap +. 0.5 then offset
            else begin
              if Lui_store.layout_rev (store_of ()) <> before || offset = 0. then
                retained_scroll := None;
              cap
            end
        | _ -> cap in
      (* Follow a streaming tail only while the reader is at the previous
         end. Scrolling up takes precedence until they return to the end. *)
      let follow = Lui_store.bool_prop (store_of ()) id "scroll-end-pin"
        && cap > Ui.scroll_cap ui id
        && Ui.scroll_offset ui id >= Ui.scroll_cap ui id -. 1. in
      Ui.set_scroll_cap ui id cap;
      if follow then end_pin_actions := List.rev_append
        (Ui.scroll_to ui (store_of ()) id cap) !end_pin_actions) cap_y;
    Ui.set_scroll_cap_x ui id x
  in
  let geometry_nodes = Host_interaction.geometry_nodes () in
  (* Scroll offsets are host input state rather than layout/store edits.
     Entries must follow scrollable node lifetime: a detached node can be
     replaced by a fresh scrollable with the same id, and a stale offset
     snapshot would suppress or misdirect the first repaint after remount. *)
  let painted_scroll_offsets = Text_engine.Int_tbl.create 32 in
  let windowed_nodes store =
    match Lui_store.find_identifier store "all-pages-window",
          Lui_store.find_identifier store "main-content-container" with
    | Some list, Some scroll when Lui_query.is_desc store list scroll -> Some (list, scroll)
    | _ -> None in
  let windowed_offset store list =
    Option.bind (Lui_query.data_attr store list "data-window-offset") float_of_string_opt in
  let previous_scroll_scale = ref None in
  let scroll_scale_ratio () =
    match !previous_scroll_scale with
    | None -> 1.
    | Some previous -> !scale_cell /. previous
  in
  let dpi_scroll_actions = ref [] in
  let outline_scroll_anchor = ref None in
  let outline_scroll_actions = ref [] in
  let restore_outline_scroll store =
    let anchor = !outline_scroll_anchor in
    outline_scroll_anchor := None;
    Option.iter (fun (scroll, node, scale, anchor) ->
      if scale = !scale_cell && Lui_store.mem store node && Lui_store.mem store scroll then begin
        let rect = engine_rect node in
        let offset = Ui.scroll_offset ui scroll in
        let target = match anchor with
          | `Row old_y -> offset +. (rect.Lui_scene.y -. old_y)
          | `End last when last = offset ->
              update_scroll_caps scroll;
              Ui.scroll_cap ui scroll
          | `End _ -> offset in
        if rect.h > 0. && offset > 0. && Float.abs (target -. offset) >= 0.5 then begin
          (match anchor with `Row _ -> update_scroll_caps scroll | `End _ -> ());
          outline_scroll_actions := Ui.scroll_to ui store scroll target;
          if Sys.getenv_opt "LOGSEQ_DEBUG_WINDOW" <> None then
            Printf.eprintf "[outline-anchor] t=%.3f drift=%.1f applied=%.1f\n%!"
              (Unix.gettimeofday ()) ((target -. offset) /. scale)
              ((Ui.scroll_offset ui scroll -. offset) /. scale)
        end
      end) anchor in
  let restore_dpi_scroll store =
    let ratio = scroll_scale_ratio () in
    previous_scroll_scale := None;
    if ratio <> 1. then begin
      Ui.notify_layout ui;
      let windowed_target = Option.bind (windowed_nodes store) (fun (list, scroll) ->
        Option.map (fun offset -> scroll, offset *. !scale_cell) (windowed_offset store list)) in
      Host_interaction.Node_ids.iter (fun id ->
        let x = Ui.scroll_offset_x ui id and y = Ui.scroll_offset ui id in
        let target_y = match windowed_target with
          | Some (scroll, pixel) when id = scroll -> pixel
          | _ -> y *. ratio in
        if x > 0. || y > 0. || target_y > 0. then begin
          (* Preserve logical offsets and clamp against the freshly laid out range. *)
          update_scroll_caps id;
          let vertical = Ui.scroll_to ui store id target_y in
          let horizontal = Ui.scroll_to ~axis:Ui.X ui store id (x *. ratio) in
          dpi_scroll_actions := List.rev_append horizontal
            (List.rev_append vertical !dpi_scroll_actions)
        end) geometry_nodes.scrollables
    end
  in
  let window_thumb = ref None in
  let hovered_scrollbar = ref None in
  let expanded_width = 2. *. Lui_theme.scrollbar_width in
  let scrollbar_gutter width =
    (width +. Lui_theme.scrollbar_margin) *. !scale_cell in
  let normal_gutter () = scrollbar_gutter Lui_theme.scrollbar_width in
  let vertical_gutter () = if Sys.win32 then scrollbar_gutter expanded_width else normal_gutter () in
  let window_thumb_offset store id =
    match !window_thumb with
    | Some (list, scroll, offset) when id = scroll
        && Lui_store.find_identifier store "all-pages-window" = Some list ->
        offset *. !scale_cell
    | _ -> Ui.scroll_offset ui id in
  let scrollbar_metrics ~painting id =
    let store = store_of () in
    let horizontal = Lui_paint.horizontal_scrollbar store id in
    let cap = (if horizontal then Ui.scroll_cap_x else Ui.scroll_cap) ui id in
    if cap <= 0.001 then None
    (* A tab strip scrolls too, but its buttons occupy the entire height. *)
    else if horizontal && not (has_class store id "force-visible-scrollbar") then None
    else if horizontal then
      let width = (engine_rect id).Lui_scene.w in
      Some (Ui.X, cap, Lui_paint.{ sm_offset = Ui.scroll_offset_x ui id /. cap;
                                  sm_extent = width /. (width +. cap) })
    else if painting && not (!hovered_scrollbar = Some id || Ui.scrollbar_visible ui id ||
        (Lui_store.find_identifier store "main-content-container" = Some id
         && Lui_store.find_identifier store "all-pages-window" <> None)) then None
    else
      let _, top, _, bottom = content_box id in
      let content = Float.max (bottom -. top) 0.001 in
      let extent = (engine_rect id).Lui_scene.h /. content in
      if extent >= 1. then None
      else Some (Ui.Y, cap, Lui_paint.{ sm_offset = min 1. (window_thumb_offset store id /. cap);
                                       sm_extent = extent })
  in
  let paint_states = Text_engine.Int_tbl.create 512 in
  let paint_hover_chain = Text_engine.Int_tbl.create 32 in
  let paint_focus_chain = Text_engine.Int_tbl.create 32 in
  let paint_special = ref false in
  let paint_pressed = ref 0 in
  let painting = ref false in
  let prepare_paint_states store =
    Text_engine.Int_tbl.clear paint_states;
    Text_engine.Int_tbl.clear paint_hover_chain;
    Text_engine.Int_tbl.clear paint_focus_chain;
    let rec mark tbl id =
      if id <> 0 then begin
        Text_engine.Int_tbl.replace tbl id ();
        match Lui_store.parent store id with
        | Some parent when parent <> id -> mark tbl parent
        | _ -> ()
      end
    in
    mark paint_hover_chain (Ui.hovered ui);
    mark paint_focus_chain (Ui.focused ui);
    paint_pressed := Ui.pressed ui;
    paint_special := Ui.drag_active ui || Ui.open_menu ui <> 0 || Ui.hl_item ui <> 0
  in
  let read_interaction_state id =
    match !host_cell with
    | Some host ->
        let store = Lui_host.store host in
        let state = Host_interaction.property_menu_paint_state store
            ~keyboard:(Ui.keyboard_input ui) ~hovered:(Ui.hovered ui) id (Ui.state_of ui store id) in
        (* Keyboard focus reveals hover actions. Only draw a ring when
           the button provides one explicitly. *)
        if state.focus_visible then
          match Lui_store.kind store id with
          | "button" | "toggle-button" ->
              (match Lui_store.string_prop store id "focus-shadow" with
               | Some shadow when shadow <> "none" -> {state with hovered = true}
               | _ -> {state with focus_visible = false; hovered = true})
          | _ -> state
        else state
    | None -> Lui_paint.state_neutral in
  let interaction_state id =
    if not !painting then read_interaction_state id
    else if not !paint_special && !paint_pressed <> id
            && not (Text_engine.Int_tbl.mem paint_hover_chain id)
            && not (Text_engine.Int_tbl.mem paint_focus_chain id) then
      match !host_cell with
      | None -> Lui_paint.state_neutral
      | Some host ->
          let store = Lui_host.store host in
          let selected = Lui_query.bool_prop store id "selected" in
          let disabled = not (Lui_query.node_enabled store id) in
          if not selected && not disabled then Lui_paint.state_neutral
          else { Lui_paint.state_neutral with selected; disabled }
    else match Text_engine.Int_tbl.find paint_states id with
      | state -> state
      | exception Not_found ->
          let state = read_interaction_state id in
          Text_engine.Int_tbl.add paint_states id state;
          state in
  let rec hooks =
    Lui_paint.
      { color_of = Theme_vars.color_of;
        hidden = (fun _ -> false);
        (* Virtual lists publish the mounted window. Every other kind
           returns None and the walk stays the full child list. *)
        mounted_children =
          (fun id ->
             match !host_cell with
             | Some h -> Lui_host.layout_mounted_children h id
             | None -> None);
        layout = Lui_paint.default_hooks.layout;
        state_of = interaction_state;
        scroll_of = (fun id ->
          Option.map (fun (_, _, metrics) -> metrics) (scrollbar_metrics ~painting:true id));
        scrollbar_width = (fun id ->
          if !hovered_scrollbar = Some id then expanded_width else Lui_theme.scrollbar_width);
        text_flow = Text_engine.text_flow text_engine;
        text_flow_ops =
          (fun ctx id r fg ->
             let store = text_engine.store () in
             if Text_engine.is_code_editor store id then
                 (* The gutter also paints for an empty, unfocused code block. *)
                 let text = Option.value ~default:"" (Lui_store.string_prop store id "text") in
                 Some (Text_engine.control_text_ops text_engine ~ui
                   ~color_of:Theme_vars.color_of id r fg text)
             else Option.map (paint_read_selection id r)
               (Text_engine.text_flow_ops text_engine ctx id r fg));
        text_ops =
          (fun id r fg s ->
             let ops = Text_engine.control_text_ops text_engine ~ui
               ~color_of:Theme_vars.color_of
               id r fg s in
             let ops = paint_read_selection id r ops in
             let ops =
               match !host_cell with
               | None -> ops
               | Some h -> (
                 let store = Lui_host.store h in
                 match
                   Text_engine.cached_text_decoration text_engine store id
                 with
                 | None -> ops
                 | Some deco ->
                   let pad =
                     (Lui_paint.text_placement_of store id).tp_pad_left
                     *. !scale_cell
                   in
                   let mw, mh =
                     Text_engine.measure_text text_engine id s
                   in
                   let fill y =
                     Lui_scene.Fill
                       { frect =
                           Lui_scene.rect (r.Lui_scene.x +. pad) y mw 2.;
                         fradii = (0., 0., 0., 0.);
                         fcontinuous = false;
                         fcolor = fg;
                         fpaint = Lui_scene.Solid;
                         fcolor2 = fg;
                         fgradient = (0., 0., 0., 0.);
                         fborder = (0., 0., 0., 0.);
                         fborder_color = Lui_scene.color 0 0 0 0;
                         fdashed = false;
                         fwide = 0;
                         fopacity = 1. }
                   in
                   ops
                   @ (String.split_on_char ' ' deco
                     |> List.filter_map (fun tok ->
                            match String.trim tok with
                            | "underline" ->
                              Some
                                (fill
                                   (r.Lui_scene.y
                                    +. (r.Lui_scene.h +. mh) /. 2.
                                    -. 2.))
                            | "line-through" ->
                              Some
                                (fill
                                   (r.Lui_scene.y
                                    +. (r.Lui_scene.h -. mh) /. 2.
                                    +. mh *. 0.55))
                            | "overline" ->
                              Some
                                (fill
                                   (r.Lui_scene.y
                                    +. (r.Lui_scene.h -. mh) /. 2.))
                            | _ -> None)))
             in
             let marked = Ui.marked ui in
             if Text_engine.ordinary_input (store_of ()) id
                || marked = "" || id <> Ui.focused ui then ops
             else begin
               let caret =
                 min (Ui.caret ui) (String.length (Ui.shadow ui))
               in
               let ops =
                 let has_text =
                   match !host_cell with
                   | Some h -> (
                       match
                         Lui_store.prop (Lui_host.store h) id "text"
                       with
                       | Some (Lui_protocol.StringValue v) -> v <> ""
                       | _ -> false)
                   | None -> false
                 in
                 if has_text then ops else []
               in
               let dx, _ =
                 Text_engine.measure_text text_engine id
                   (String.sub (Ui.shadow ui) 0 caret)
               in
               let mw, mh =
                 Text_engine.measure_text text_engine id marked
               in
               let pad =
                 match !host_cell with
                 | Some h ->
                   (Lui_paint.text_placement_of (Lui_host.store h) id)
                     .tp_pad_left
                   *. !scale_cell
                 | None -> 0.
               in
               let underline =
                 Lui_scene.Fill
                   { frect =
                       Lui_scene.rect
                         (r.Lui_scene.x +. pad +. dx)
                         (r.Lui_scene.y
                          +. (r.Lui_scene.h +. mh) /. 2. -. 2.)
                         mw 2.;
                     fradii = (0., 0., 0., 0.); fcontinuous = false;
                     fcolor = fg; fpaint = Lui_scene.Solid; fcolor2 = fg;
                     fgradient = (0., 0., 0., 0.);
                     fborder = (0., 0., 0., 0.);
                     fborder_color = Lui_scene.color 0 0 0 0;
                     fdashed = false; fwide = 0; fopacity = 1. }
               in
               let mr = { r with Lui_scene.x = r.Lui_scene.x +. dx } in
               ops @ [ underline ]
                 @ Text_engine.text_ops text_engine id mr fg marked
             end);
        image_of =
          (fun id ->
             match !host_cell with
             | Some h ->
               let r = engine_rect id in
               let r =
                 match Lui_store.string_prop (Lui_host.store h) id "icon"
                 with
                 | Some _ ->
                   (* icon-prop slots (button, menu-item…) paint the
                      whole image inside an <=18px slot — rasterizing at
                      the host node's rect stretches the glyph *)
                   let slot =
                     Float.min 18.
                       (Float.min r.Lui_scene.w r.Lui_scene.h)
                   in
                   { r with Lui_scene.w = slot; Lui_scene.h = slot }
                 | None -> r
               in
               if Lui_store.kind (Lui_host.store h) id="image" then Host_images.image_of images id
               else Host_icons.image_of ~hooks (Lui_host.store h) !scale_cell id r
             | None -> None);
        image_in =
          (fun id r ->
             match !host_cell with
             | Some h ->
               if Lui_store.kind (Lui_host.store h) id="image" then Host_images.image_of images id
               else Host_icons.image_of ~hooks (Lui_host.store h) !scale_cell id r
             | None -> None);
        shadow_of =
          (fun name ->
            (* shadow strings carry raw css vars like --kbd-glow-*;
               the theme-var table resolves them, the token palette
               can't. A spec that is itself a var(--x, fallback) must
               resolve to its spec string before parsing — the
               per-token color resolver can't unwrap the whole layer. *)
            let name =
              match Theme_vars.resolve_value name with
              | Some s -> s
              | None -> name
            in
            Lui_theme.shadow_of
              ~resolve:(fun _mode s -> Theme_vars.color_of s)
              !Theme_vars.mode name) }
  in
  (* logseq-em-emoji is a leaf extension element whose glyph travels in
     its "text" prop (mirrored in the attrs data-emoji for web parity):
     paint it through the text engine so font-size/foreground inherit
     like any label. *)
  Lui_paint.register_extension ~identifier:"logseq-em-emoji"
    { Lui_paint.paint =
        (fun ctx store node r ->
           let id = Lui_store.node_id node in
           match Lui_store.string_prop store id "text" with
           | Some s when s <> "" ->
             let fg = Lui_paint.text_fg ctx store id in
             ctx.Lui_paint.hooks.Lui_paint.text_ops id r fg s
           | _ -> []) };
  let paint_raw_text ctx store node r =
    let id = Lui_store.node_id node in
    match Lui_store.string_prop store id "text" with
    | Some s when s <> "" ->
      let warning =
        match Lui_store.string_prop store id "style-class" with
        | Some classes -> List.mem "warning" (String.split_on_char ' ' classes)
        | None -> false
      in
      let inherited = Lui_paint.text_fg ctx store id in
      let fg =
        if warning then Option.value (Theme_vars.color_of "warning") ~default:inherited
        else inherited
      in
      ctx.Lui_paint.hooks.Lui_paint.text_ops id r fg s
    | _ -> []
  in
  List.iter
    (fun tag ->
      if not (List.mem tag [ "em-emoji"; "pdf"; "video"; "audio"; "iframe" ]) then
        Lui_paint.register_extension ~identifier:("logseq-" ^ tag)
          { Lui_paint.paint = paint_raw_text })
    Logseq_el.tags;
  let repaint_node id =
    Option.iter (fun host ->
      Lui_host.note_paint host id;
      host_req_repaint := true) !host_cell
  in
  Lui_paint.register_extension ~identifier:"logseq-pdf"
    { Lui_paint.paint = Host_pdf_viewer.paint ~repaint:repaint_node };
  Lui_paint.register_extension ~identifier:"logseq-terminal"
    { Lui_paint.paint = (fun ctx store node box ->
      let id = Lui_store.node_id node in
      let ime = Option.value (Host_interaction.Editor_ime.current editor_ime ~focused:id)
        ~default:Lui_ime.initial in
      Host_terminal.paint ~blink_on:(!caret_blink_on || Ui.focused ui <> id)
        ~ime ~measure:(Text_engine.measure_text text_engine) ctx store node box) };
  Pdf.activate_toolbar_action := (fun ~node_id ~instance ~trigger action ->
    let store = store_of () in
    if Ui.accepts_accessibility_input ui store node_id then
      Option.iter (fun frame ->
        Host_pdf_viewer.activate_toolbar_action ~repaint:repaint_node store
          ~scale:!scale_cell ~frame ~node_id ~instance ~trigger action) (shifted_layout_rect node_id));
  let measure_media_text = Text_engine.measure_text text_engine in
  Lui_paint.register_extension ~identifier:"logseq-video"
    { Lui_paint.paint = Host_media.paint_video ~measure:measure_media_text webviews };
  Lui_paint.register_extension ~identifier:"logseq-audio"
    { Lui_paint.paint = Host_media.paint_audio ~measure:measure_media_text webviews };
  Asset_dom.on_native_media_control := (fun id action ->
    if not (Host_webviews.keyboard_media_control webviews id action) then
      Host_media.keyboard_control id action);
  Asset_dom.on_native_media_mute := (fun ~webkit id source action on_muted ->
    if webkit then
      Host_webviews.mute_media_control webviews id source action on_muted
    else
      Option.iter on_muted (Host_media.mute_control id source action));
  Asset_dom.on_native_video_rate := Host_media.video_rate_control;
  (* The painted timeline and picture share a transport focus node. Remember
     a timeline press until the transport is refocused or loses focus. *)
  let video_timeline_focus = ref None in
  Asset_dom.on_native_video_volume := (fun id source action ->
    match action with
    | `Adjust _ when !video_timeline_focus = Some (Ui.focused ui) -> None
    | _ -> Host_media.video_volume_control id source action);
  Asset_dom.local_media_failed := (fun id source ->
    Host_webviews.local_media_failed webviews id source || Host_media.local_media_failed id source);
  (* Binding a retained webview can emit an event during paint. Only dispatch
     it after the frame has finished traversing the mounted tree. *)
  let browser_events = Queue.create () in
  Host_webviews.browser_event_sink := (fun node identifier name data ->
    Queue.push (node, identifier, name, data) browser_events);
  Lui_paint.register_extension ~identifier:Browser_pane.identifier
    { Lui_paint.paint = Host_webviews.paint_browser webviews };
  Lui_paint.register_extension ~identifier:"logseq-iframe"
    { Lui_paint.paint = Host_webviews.paint webviews };
  let measure_memo : (string * float * float * (float * float) option) list Text_engine.Int_tbl.t =
    Text_engine.Int_tbl.create 256
  in
  let measure_rev = ref (-1, -1) in
  let layout_capture_path = Sys.getenv_opt "LOGSEQ_NATIVE_LAYOUT_CAPTURE" in
  let layout_trace = Option.map open_out_bin (Sys.getenv_opt "LOGSEQ_NATIVE_LAYOUT_TRACE") in
  let layout_moves = ref None and layout_rebuilt = ref false in
  let rect_edits = Hashtbl.create 32 in
  let deferred_paint_moves = Hashtbl.create 32 in
  let placement_epoch = ref 0 in
  let uncovered = ref false and uncovered_abort = ref false in
  let exception View_rows_uncovered in
  let view_row_rect id =
    Option.map (fun (r : Lui_scene.rect) ->
      r.y /. !scale_cell, r.h /. !scale_cell,
      !win_w - int_of_float (floor (r.x /. !scale_cell)))
      (shifted_layout_rect id) in
  let layout_engine = ref None in
  let plugin_layout = Plugin_layout.create ~now:perf_s in
  let module Timed_layout = struct
    include Lui_layout

    let create () =
      let layout = Lui_layout.create () in
      Lui_layout.set_custom_layout_provider layout
        ~on_error:(fun id _ -> log "Plugin column %d used fallback layout" id)
        (Some (fun id ->
          Option.map (fun token ->
            { Lui_layout.sizing = (fun _ -> Lui.Custom_layout.Constrained);
              algorithm = (fun _ -> Plugin_layout.algorithm plugin_layout token) })
            (Lui_query.data_attr (store_of ()) id "data-plugin-layout")));
      layout_engine := Some layout;
      layout

    let take_rect_changes t =
      let moved = Lui_layout.take_rect_changes t in
      if Hashtbl.length deferred_paint_moves > 0 then begin
        Hashtbl.iter (fun id () -> Hashtbl.replace moved id ()) deferred_paint_moves;
        Hashtbl.clear deferred_paint_moves
      end;
      (* A second paint can materialize virtual rows before populate_rects.
         Keep earlier moves for hit testing without replaying them in paint. *)
      Option.iter (Hashtbl.iter (Hashtbl.replace rect_edits)) !layout_moves;
      layout_moves := Some moved;
      if !uncovered_abort && Virt_list.has_view_rows () then begin
        if Hashtbl.length moved > 0 then incr placement_epoch;
        if Virt_list.has_visible_spacer ~height:(float !win_h) ~rect_of:view_row_rect then begin
          Hashtbl.iter (fun id () -> Hashtbl.replace deferred_paint_moves id ()) moved;
          uncovered := true;
          raise_notrace View_rows_uncovered
        end
      end;
      moved

    let sync ?scale ?measure ?text_flow ?image_measure ?hidden ?ctx_anchor ?vport ?anchor_shift ~width ~height t store =
      Option.iter (fun channel ->
        let hidden_ids = List.filter
          (fun id -> match hidden with Some predicate -> predicate id | None -> false)
          (Lui_store.preorder store) in
        Marshal.to_channel channel
          (store,width,height,Option.value scale ~default:1.,hidden_ids,ctx_anchor) [];
        flush channel) layout_trace;
      let started = perf_s () and before = stat_syncs t and before_steps = stat_steps t in
      sync ?scale ?measure ?text_flow ?image_measure ?hidden ?ctx_anchor ?vport ?anchor_shift ~width ~height t store;
      restore_dpi_scroll store;
      restore_outline_scroll store;
      (* The optimistic reorder can reach the viewport edge before the worker
         reply. Reveal the retained row against its new layout before painting. *)
      (match !moved_row with
       | None -> ()
       | Some id ->
           moved_row := None;
           if Lui_store.mem store id then
             outline_scroll_actions := !outline_scroll_actions @ Ui.scroll_show ui store id);
      Asset_dom.apply_lightbox_zoom_anchor ();
      metrics.layout_ms <- (perf_s () -. started) *. 1000.;
      let runs = stat_syncs t - before in
      if runs > 0 && stat_steps t = before_steps then layout_rebuilt := true;
      (match layout_capture_path with
       | Some path when runs > 0 && metrics.layout_ms >= 50. ->
         let hidden_ids = List.filter
           (fun id -> match hidden with Some predicate -> predicate id | None -> false)
           (Lui_store.preorder store) in
         Out_channel.with_open_bin path (fun channel -> Marshal.to_channel channel
           (store, width, height, Option.value scale ~default:1., hidden_ids, ctx_anchor) []);
         Printf.eprintf "layout capture: nodes=%d elapsed_ms=%.3f\n%!"
           (Lui_store.node_count store) metrics.layout_ms
       | _ -> ());
      if runs > 0 then Renderer_metrics.record_phase metrics Layout metrics.layout_ms;
      metrics.layout_count <- metrics.layout_count + runs
  end in
  (* A page append or resize can introduce visible rows whose geometry
     did not exist before layout. Never submit that intermediate scene. *)
  let renderer = {renderer_live with Lui_host.render = (fun scene ->
    uncovered := Virt_list.has_view_rows () &&
      Virt_list.has_visible_spacer ~height:(float !win_h) ~rect_of:view_row_rect;
    if !uncovered then Bytes.empty else renderer_live.render scene)} in
  let host =
    Lui_host.create ~hooks ~layout:(module Timed_layout)
      ~measure:(fun id text w _h ->
        (* Memoized per store revision: nested inline flex rows (a
           linked-reference block's "see [[Alpha]]" runs) re-measure
           the same leaf at the same offered width tens of thousands
           of times per layout pass — ~2.5s frames that held linked
           references on "Loading...". Text shaping is pure in
           (node font, text, width) and node fonts only move with a
           store revision or a layout invalidation. *)
        let store' = text_engine.store () in
        (* a font that finished loading pokes invalidate_layout under
           an unchanged store — that must drop the memo too *)
        let rev =
          ( Lui_store.layout_rev store'
          , match !host_cell with
            | Some h -> Lui_host.invalidation_count h
            | None -> 0 )
        in
        if rev <> !measure_rev then begin
          Text_engine.Int_tbl.reset measure_memo;
          measure_rev := rev
        end;
        let scale_now = text_engine.scale () in
        let w = Host_interaction.measure_width w in
        let text = Option.value ~default:text (Logseq_codemirror.projected_text id) in
        let text = Text_engine.folded_text id text in
        let rec find_entry = function
          | (mt, mw, ms, r) :: _ when mw = w && ms = scale_now && (mt == text || String.equal mt text) -> Some r
          | _ :: rest -> find_entry rest
          | [] -> None
        in
        let entries = match Text_engine.Int_tbl.find_opt measure_memo id with Some xs -> xs | None -> [] in
        match find_entry entries with
        | Some r -> r
        | None ->
          let mw, mh = Text_engine.measure_text ~width:w text_engine id text in
          let r = Some (Text_engine.pad_size store' id ~scale:scale_now (mw,mh)) in
          Text_engine.Int_tbl.replace measure_memo id ((text, w, scale_now, r) :: entries);
          r)
      ~renderer ~width:dw ~height:dh ~scale ()
  in
  host_cell := Some host;
  let sticky_enabled store id =
    sidebar_sticky store id
    (* A clipped flat row is its own sticky scrollport. Only the table
       header and unclipped grouped rows pin to the horizontal viewport. *)
    || Lui_store.string_prop store id "style-class" = Some "sticky-columns"
  in
  Lui_host.set_scroll_offsets host ~sticky:sticky_enabled
    ~epoch:(fun () -> Ui.scroll_epoch ui + !placement_epoch)
    ~x:(Ui.scroll_offset_x ui) ~y:(Ui.scroll_offset ui);
  let fit_child_hidden = Lui_host.fit_child_hidden host in
  (* Memoize the last hit walk: one input event consults the path at the
     same point through several owners (pdf viewer, plugin canvas, scroll
     dispatch), each a full tree walk. The spatial index identity captures
     the store revision, scroll epoch and rect snapshot it was built
     under, so a matching index means the inputs are unchanged. *)
  let last_hit = ref None in
  let pointer_hit ?spatial store rects ~x ~y =
    let walk () =
      let path = Lui_query.hit_path ?spatial ~hidden:fit_child_hidden store rects ~x ~y in
      match path with
      | [] -> [], None
      | target :: ancestors ->
          let filter = List.find_map (fun root ->
            if Text_engine.is_flow_root store root then
              Text_engine.flow_hit_filter text_engine root (Rects.get rects root) ~x ~y
            else None) ancestors in
          match filter with
          | Some outside when outside target ->
              let hidden id = fit_child_hidden id || outside id in
              Lui_query.hit_path ?spatial ~hidden store rects ~x ~y, Some hidden
          | _ -> path, None
    in
    match spatial with
    | Some idx ->
      (match !last_hit with
       | Some (prev_idx, prev_x, prev_y, path)
         when prev_idx == idx && prev_x = x && prev_y = y -> path
       | _ ->
         let path = walk () in
         last_hit := Some (idx, x, y, path);
         path)
    | None -> walk () in
  let hit_path ?spatial store rects ~x ~y =
    fst (pointer_hit ?spatial store rects ~x ~y) in
  let set_visibility fit_child_hidden =
    Ui.set_presented_rect ui ~frame:(Lui_host.presented_frame host)
      ~fit_child_hidden
      ~reveal_below_sticky:(Lui_host.reveal_below_sticky host)
      (Lui_host.presented_rect host) in
  set_visibility fit_child_hidden;
  (Lui_host.scene host).Lui_scene.text <- Text_engine.scene_text_params;
  let store = Lui_host.store host in
  let current_ime () =
    match Host_interaction.Editor_ime.current editor_ime ~focused:(Ui.focused ui) with
    | Some ime -> ime
    | None -> Ui.ime ui
  in
  let code_editor_window_focused = ref true in
  Lui_host.set_anchor_shift host (Ui.anchor_shift ui store);
  let render_png target ~transparent =
    let png_target =
      (* PDF gained page-uuid scoping and multi-root selection first. PNG
         keeps its previous page/first-block behavior until its renderer
         grows the same target algebra. *)
      match target with
      | `Page | `Page_uuid _ | `Blocks [] -> `Page
      | `Block uuid -> `Block uuid
      | `Blocks (uuid :: _) -> `Block uuid
    in
    Host_export_pdf.with_materialized_rows (fun () ->
      Host_webviews.with_passive_paints webviews (fun () ->
        Host_export_png.render
          { Host_export_png.store = store_of
          ; scale = (fun () -> !scale_cell)
          ; images
          ; live_rect = (fun id -> Lui_host.layout_rect host id) }
          ~target:(png_target :> [ `Page | `Block of string | `Plugin_surface of string * string ]) ~transparent ())) in
  let render_pdf target ~page_size =
      Host_webviews.with_passive_paints webviews (fun () ->
        Host_export_pdf.render
          { Host_export_pdf.store = store_of
          ; scale = (fun () -> !scale_cell)
          ; images
          ; live_rect = (fun id -> Lui_host.layout_rect host id) }
          ~target
          ~page_size:(match page_size with Dom_ext.A4_pdf -> Host_export_pdf.A4 | Dom_ext.Letter_pdf -> Host_export_pdf.Letter)
          ()) in
  let pending_png_export = Atomic.make None in
  Dom_ext.request_png_export := (fun target ~transparent ~current ~complete ->
    Atomic.set pending_png_export (Some (target, transparent, current, complete)));
  let pending_pdf_export = Atomic.make None in
  Dom_ext.request_pdf_export := (fun target ~page_size ~current ~complete ->
    Atomic.set pending_pdf_export (Some (target, page_size, current, complete)));
  let service_png_export () =
    (* UI input owns the application lock. Materializing outline rows for
       export needs that lock, so the host runs the export after dispatch. *)
    Option.iter (fun (target, transparent, current, complete) ->
      if Native_embed.with_entry_lock current then begin
        let result = try Ok (render_png target ~transparent) with error -> Error error in
        Host.enqueue (fun () -> complete result)
      end) (Atomic.exchange pending_png_export None) in
  let service_pdf_export () =
    Option.iter (fun (target, page_size, current, complete) ->
      if Native_embed.with_entry_lock current then begin
        let result = try Ok (render_pdf target ~page_size) with error -> Error error in
        Host.enqueue (fun () -> complete result)
      end) (Atomic.exchange pending_pdf_export None) in
  let plugin_surface_target_available plugin_id surface_key =
    match Host_export_png.find_plugin_surface_canvas (store_of ()) plugin_id surface_key with
    | None -> false
    | Some id -> Option.is_some (Lui_host.layout_rect host id)
  in
  Plugin_broker.surface_export_png_hook :=
    (fun plugin surface_key filename ->
      let plugin_id = Plugin_protocol.plugin_id_value plugin in
      let filename =
        if String.ends_with ~suffix:".png" filename then filename
        else filename ^ ".png"
      in
      if not (plugin_surface_target_available plugin_id surface_key) then Error Plugin_protocol.Unsupported
      else
        (* Raster export re-layouts and repaints the target and can cost far
           longer than QuickJS's activation wall-clock budget. The returned
           closure is invoked only after the invocation is retired; its timer
           then keeps even that post-invocation handoff out of the finish path.
           The save dialog is fire-and-forget through files_download_binary. *)
        Ok (fun () ->
          ignore (Host.set_timeout (fun () ->
            match
              Host_webviews.with_passive_paints webviews (fun () ->
                Host_export_png.render
                  { Host_export_png.store = store_of
                  ; scale = (fun () -> !scale_cell)
                  ; images
                  ; live_rect = (fun id -> Lui_host.layout_rect host id) }
                  ~target:(`Plugin_surface (plugin_id, surface_key)) ~transparent:false ())
            with
            | Some (bytes, _, _) ->
                Ui_services.files_download_binary ~filename ~mime:"image/png" bytes
            | None -> warn "plugin surface PNG export failed: %s/%s" plugin_id surface_key) 0)));
  Plugin_broker.surface_export_svg_hook :=
    (fun plugin surface_key tree filename ->
      let plugin_id = Plugin_protocol.plugin_id_value plugin in
      let filename =
        if String.ends_with ~suffix:".svg" filename then filename
        else filename ^ ".svg"
      in
      match Host_export_png.find_plugin_surface_canvas (store_of ()) plugin_id surface_key with
      | None -> Error Plugin_protocol.Unsupported
      | Some id ->
          (match Lui_host.layout_rect host id with
           | None -> Error Plugin_protocol.Unsupported
           | Some live ->
               let width = live.Lui_scene.w /. !scale_cell in
               let height = live.Lui_scene.h /. !scale_cell in
               if width < 1. || height < 1. then Error Plugin_protocol.Unsupported
               else
                 (* The immutable declarative tree and live viewport dimensions
                    are captured at request time. As with PNG, serialization is
                    returned as a post-invocation operation and then timer-deferred. *)
                 Ok (fun () ->
                   ignore
                     (Host.set_timeout
                        (fun () ->
                          match Host_export_svg.render ~width ~height tree with
                          | Some svg ->
                              Ui_services.files_download_binary ~filename ~mime:"image/svg+xml" svg
                          | None -> warn "plugin surface SVG export failed: %s/%s" plugin_id surface_key)
                        0))));
  Daemon_client.boot_mark "host ready";
  List.iter (fun property ->
    Lui_store.set_extension_prop_mask store ~identifier:"logseq-editor" ~property
      (Lui_store.d_input lor Lui_store.d_paint))
    ["caret"; "composition"; "runs"; "block-id"];

  (* A key press must see the current fitting choice on its first frame.
     The asynchronous DOM measurement cache can still describe the old row. *)
  Ui_dom_native.node_has_layout_box := (fun id ->
    Lui_store.mem store id
    && Lui_focus.chain_visible ~hidden:fit_child_hidden store id
    && not (Lui_store.inert_in_chain store id)
    && not (Lui_scene.rect_empty (shifted_rect id)));
  Lui_host.set_hidden host (Some (fun id -> Ui.hidden ui store id));
  Lui_host.set_ctx_anchor host
    (Some (fun () ->
       Host_interaction.context_anchor store (Ui.open_menu ui) (Ui.pointer ui)));
  image_visible := (fun id ->
    match shifted_layout_rect id with
    | None -> false
    | Some r ->
      Host_interaction.rect_approaches_viewport
        ~width:(float !win_w *. !scale_cell)
        ~height:(float !win_h *. !scale_cell) r);
  let viewport_rect_cache = ref None in
  let viewport_rect () =
    let width = float !win_w *. !scale_cell and height = float !win_h *. !scale_cell in
    match !viewport_rect_cache with
    | Some (cached_width, cached_height, cached) when cached_width = width && cached_height = height -> cached
    | _ ->
      let cached = Lui_scene.rect 0. 0. width height in
      viewport_rect_cache := Some (width, height, cached);
      cached
  in
  let visible_rect_in_viewport id =
    let viewport = viewport_rect () in
    match shifted_layout_rect id with
    | Some rect when Lui_scene.rect_overlaps rect viewport
        && Lui_focus.chain_visible store id && not (Ui.hidden ui store id) ->
        let clipped = clip_scroll_frame id
          (Lui_scene.rect_intersect rect viewport) in
        if Lui_scene.rect_empty clipped then None else Some clipped
    | _ -> None
  in
  let visible_in_viewport id = Option.is_some (visible_rect_in_viewport id) in
  paint_video_corner := (fun () ->
    if Host_video.owner () = None && !Host_media.floating = None then []
    else Host_media.corner_ops ~visible:visible_in_viewport ~occluded:webview_occluded
      ~fullscreen:(Option.is_some (Host_media.presentation_surface store)) (video_corner ()));
  overlay_viewport := (fun () -> (!win_w, !win_h, !scale_cell));
  (* Content-space visible range for virtual-list nodes. Rects are
     published after this callback on the sync that creates the list,
     so a missing rect means "first screen", not "lay out every row". *)
  let vport_of id =
    if Lui_store.kind store id <> "virtual-list" then None
    else
      let er = engine_rect id in
      let shifted = shifted_rect id in
      let vw = float !win_w *. !scale_cell in
      let vh = float !win_h *. !scale_cell in
      let frame = Lui_scene.rect 0. 0. vw vh in
      if er.Lui_scene.h < 1. || er.Lui_scene.w < 1. then
        Some (0., vh *. 0.62)
      else
        let clip =
          clip_paint_ancestors id (Lui_scene.rect_intersect shifted frame)
        in
        Some
          ( (* Mount rows at the new pixel offset on the first DPI relayout. *)
            (Ui.scroll_offset ui id *. scroll_scale_ratio ())
            +. Float.max 0. (clip.Lui_scene.y -. shifted.Lui_scene.y)
          , Float.max 1. clip.Lui_scene.h )
  in
  Lui_host.set_vport host vport_of;
  let lazy_fired : (int, unit) Hashtbl.t = Hashtbl.create 64 in
  let ax_block_edit_cache : (string * (string * string) option) Text_engine.Int_tbl.t = Text_engine.Int_tbl.create 256 in
  let ax_block_content_nodes : unit Text_engine.Int_tbl.t = Text_engine.Int_tbl.create 128 in
  let drop_ax_caches id =
    let drop node =
      Text_engine.Int_tbl.remove ax_block_edit_cache node;
      Text_engine.Int_tbl.remove ax_block_content_nodes node
    in
    if Lui_store.mem store id then Lui_store.iter_preorder ~root:id store drop
    else drop id
  in
  let apply_batch ?event b =
    Host_interaction.note_rect_edits rect_edits store b;
    Text_engine.note_batch text_engine store b;
    List.iter (function
      | Lui_protocol.DropNode id | DetachSubtree id -> drop_ax_caches id
      | CreateNode (id, _) | CreateExtension (id, _, _) when Lui_store.mem store id ->
        drop_ax_caches id
      | _ -> ()) b.Lui_protocol.ops;
    let applied = match event with
      | Some event -> Host_interaction.apply_event_batch host event b
      | None -> Lui_host.apply_batch host b in
    if applied then begin
      Text_engine.finish_batch text_engine store;
      List.iter (function
        | Lui_protocol.SetProp (id, AccessibilityIdentifier, StringValue s) ->
          if String.starts_with ~prefix:"block-content-" s then
            Text_engine.Int_tbl.replace ax_block_content_nodes id ()
          else Text_engine.Int_tbl.remove ax_block_content_nodes id
        | SetProp (id, AccessibilityIdentifier, _) | RemoveProp (id, AccessibilityIdentifier) ->
          Text_engine.Int_tbl.remove ax_block_content_nodes id
        | SetProp (id, DataAttrs, _) | RemoveProp (id, DataAttrs) ->
          Text_engine.Int_tbl.remove ax_block_edit_cache id
        | _ -> ()) b.Lui_protocol.ops;
      Host_interaction.update_geometry_nodes
        ~dropped_scrollable:(Text_engine.Int_tbl.remove painted_scroll_offsets)
        geometry_nodes store b;
      Host_interaction.rearm_viewport_rows lazy_fired b;
      Host_images.sync_batch images store b;
      Host_requests.claim_autofocus geometry_nodes.autofocus_fields b
    end
  in
  let apply_patches ?event batches =
    if batches <> [] then begin
      let started = perf_s () in
      List.iter
        (fun b ->
           metrics.patch_ops <- metrics.patch_ops + List.length b.Lui_protocol.ops;
           apply_batch ?event b)
        batches;
      Host_pdf_viewer.release_unmounted store;
      Option.iter (fun app ->
        Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
          ~pending_autosave_revision:Outliner_ops.pending_autosave_revision
          ~invalidate:(fun node ->
            Lui_host.note_paint host node;
            host_req_repaint := true)
          ~invalidate_layout:(fun node ->
            Lui_host.invalidate_layout host;
            Lui_host.note_paint host node;
            host_req_repaint := true)
          ~with_entry:Native_embed.with_entry_lock
          ~window_focused:(fun () -> !code_editor_window_focused))
        !Native_embed.current_app;
      (* a set-input-focus request may have queued waiting on a sink
         that this batch just mounted *)
      Host_requests.flush_pending_focus ~restore_editor:(not (Host_webviews.has_keyboard_focus webviews));
      Renderer_metrics.record_phase metrics Patch_apply ((perf_s () -. started) *. 1000.)
    end
  in
  Host_export_pdf.apply_generated_patches := (fun batches -> apply_patches batches);
  let content_width () =
    Renderer_metrics.content_width metrics (float !win_w)
  in
  let resize_scene () =
    let dw, dh = !window_pixels in
    let width = if metrics.panel_open then
        int_of_float (content_width () *. !scale_cell)
      else dw in
    Lui_host.resize host ~width ~height:dh ~scale:!scale_cell
  in
  let resize_metrics_split () =
    resize_scene ();
    Native_embed.platform_event
      (Printf.sprintf "window-size\n{\"width\":%d,\"height\":%d}"
         (int_of_float (content_width ())) !win_h)
  in
  let touch = Sdl.Touch.create () in
  let canceled_touch = ref [] in
  let sync_display_scale ~preserve_scroll () =
    let backing, display_scale = window_scales () in
    if display_scale > 0. then display_scale_cell := display_scale
    else warn "Window display scale unavailable; retaining %.2f" !display_scale_cell;
    let scale = !display_scale_cell *. !content_zoom in
    let layout_width, layout_height = layout_size ~backing ~scale !window_size in
    if scale <> !scale_cell || layout_width <> !win_w || layout_height <> !win_h then
      canceled_touch := Sdl.Touch.cancel touch @ !canceled_touch;
    win_w := layout_width;
    win_h := layout_height;
    backing_scale := backing;
    if (preserve_scroll || Sys.win32) && scale <> !scale_cell
       && !previous_scroll_scale = None then
      previous_scroll_scale := Some !scale_cell;
    scale_cell := scale;
    Ui.set_scale ui scale
  in
  let last_titlebar_insets = ref None in
  let last_maximized = ref false in
  let last_caption = ref None in
  let emit_titlebar_insets () =
    if windows_caption then begin
      let flags = Sdl3.Categories.Video.Window.get_flags !win in
      let dark = !Theme_vars.mode = Lui_theme.Dark in
      let key = (Int64.logand flags Sdl3.Sdl.(Int64.logor window_fullscreen window_maximized),
                 !window_size, !scale_cell, !display_scale_cell, dark) in
      if !last_caption <> Some key then begin
        let size = if window_is_fullscreen () then Some (0, 0)
          else windows_caption_size (Sdl.get_window_id !win) dark in
        Option.iter (fun (w, h) ->
          last_caption := Some key;
          caption_pixels := (w, h, dark);
          let length n = int_of_float (Float.ceil (window_to_layout (float n))) in
          let width = length w and height = length h in
          Host.enqueue (fun () -> Chrome.set_window_controls (Some (Native {width; height})))) size
      end
    end else if custom_titlebar then begin
      let flags = Sdl3.Categories.Video.Window.get_flags !win in
      let maximized = Int64.logand flags Sdl3.Sdl.window_maximized <> 0L in
      if maximized <> !last_maximized then begin
        last_maximized := maximized;
        Host.enqueue (fun () -> Chrome.set_window_controls (Some (Drawn maximized)))
      end
    end else if Host_platform.is_macos then begin
      let height, left, right =
        native_titlebar_insets (Sdl.get_window_id !win) Chrome.header_height
      in
      (* AppKit measures the traffic-light insets in window points; LUI
         lengths are zoomed CSS units. Convert both left and height with the
         same backing/scene ratio as pointer input so zooming out cannot
         move chrome or popups back under the native buttons. Keep height
         at 0 when controls are hidden (fullscreen). *)
      let top = if left > 0. || right > 0. then height else 0. in
      let next =
        (window_to_layout top, window_to_layout left, window_to_layout right)
      in
      if !last_titlebar_insets <> Some next then begin
        last_titlebar_insets := Some next;
        let height, left, right = next in
        Native_embed.platform_event
          (Printf.sprintf
             "window-titlebar\n{\"height\":%.3f,\"left\":%.3f,\"right\":%.3f}"
             height left right)
      end
    end
  in
  let set_content_zoom zoom =
    let zoom = Float.max 0.5 (Float.min 3. zoom) in
    (try Platform_native.save_content_zoom zoom with
     | (Sys_error _ | Unix.Unix_error _) as exn ->
         warn "Cannot save desktop zoom: %s" (Printexc.to_string exn));
    if zoom <> !content_zoom then begin
      content_zoom := zoom;
      sync_display_scale ~preserve_scroll:true ();
      resize_metrics_split ();
      emit_titlebar_insets ();
      Lui_host.invalidate_layout host;
      Lui_host.invalidate_paint host;
      host_req_repaint := true
    end
  in
  let apply_content_zoom = function
    | `In -> set_content_zoom (!content_zoom *. 1.1)
    | `Out -> set_content_zoom (!content_zoom /. 1.1)
    | `Reset -> set_content_zoom 1.
  in
  webview_zoom_shortcut := (fun shortcut ->
    if not (Keyboard_capture.active ()) && not (Atomic.get renderer_reload_pending)
    then apply_content_zoom shortcut);
  let published_performance = ref None in
  (* Unchanged scene submissions can occupy the drawable an input frame needs.
     On slower displays, give the previous frame a refresh interval first. *)
  let replay_interval = ref 0. in
  let update_replay_interval () =
    if Option.is_some metal then
      replay_interval :=
        match Result.bind (Sdl.get_window_display_id !win) Sdl.display_refresh_rate with
        | Ok hz when hz > 0. && hz < Renderer_metrics.target_fps -> 1. /. hz
        | _ -> 0.
  in
  update_replay_interval ();
  (* Pointer interactions repaint through the usual input invalidations.
     Keyboard input and scrolling also renew retained-frame presentation. *)
  let last_presentation_input = ref Float.neg_infinity in
  let note_input ?timestamp_ns input =
    match Host_interaction.presentation_activity input with
    | Untracked -> ()
    | (Latency_only | Retained_frames) as activity ->
      Host.enqueue Editor_state.note_ui_input;
      let now = perf_s () in
      let at =
        match timestamp_ns with
        | None -> now
        | Some timestamp ->
          let age_ns = Int64.sub (Sdl.get_ticks_ns ()) timestamp in
          now -. max 0. (Int64.to_float age_ns /. 1e9)
      in
      if activity = Retained_frames then last_presentation_input := now;
      metrics.input_at <- Some (match metrics.input_at with None -> at | Some old -> min old at)
  in
  let sampling_presentation = ref false in
  let presentation_rate () : Ui_services.presentation_rate =
    match metal, metrics.fps with
    | None, _ -> Unavailable
    | Some _, _ when not !sampling_presentation -> Idle
    | Some _, None -> Measuring
    | Some _, Some fps -> Measured fps in
  let publish_native_performance () =
    let sample = Ui_services.{fps = presentation_rate (); panel_open = metrics.panel_open} in
    if !published_performance <> Some sample then begin
      published_performance := Some sample;
      Native_embed.with_entry_lock (fun () -> Platform.update_native_performance sample)
    end
  in
  let toggle_native_performance () =
    Renderer_metrics.toggle_panel metrics;
    resize_metrics_split ();
    publish_native_performance ()
  in
  if metrics.panel_open then resize_metrics_split ();
  (* Diagnostic samples have a separate bounded layout cache. Each
     label retains only its latest fragment, including stable glyphs
     when another label changes length or the scene body changes. *)
  let metrics_text_engine = {text_engine with Text_engine.layouts=Host_platform.Text.Cache.create 32} in
  let metrics_labels = Hashtbl.create 24 in
  let draw_metrics (scene : Lui_scene.t) =
    let sc = !scale_cell in
    scene.width <- fst !window_pixels;
    if not metrics.panel_open then [] else
    let fg = Option.get (Theme_vars.color_of "foreground") in
    let bg = Option.get (Theme_vars.color_of "background") in
    let accent = Option.get (Theme_vars.color_of "accent") in
    let box x y w h color =
      Lui_scene.Fill
        { frect = Lui_scene.rect (x *. sc) (y *. sc) (w *. sc) (h *. sc);
          fradii=(0.,0.,0.,0.); fcontinuous=false; fcolor=color;
          fpaint=Lui_scene.Solid; fcolor2=color; fgradient=(0.,0.,0.,0.);
          fborder=(0.,0.,0.,0.); fborder_color=Lui_scene.color 0 0 0 0;
          fdashed=false; fwide=0; fopacity=1. }
    in
    let label slot x y w value =
      let cache = match Hashtbl.find_opt metrics_labels slot with
        | Some cache -> cache
        | None -> let cache = Host_interaction.overlay_cache () in
          Hashtbl.add metrics_labels slot cache; cache in
      let rect = Lui_scene.rect (x *. sc) (y *. sc) (w *. sc) (28. *. sc) in
      let key = rect,fg,value,sc,!Theme_vars.generation in
      Host_interaction.overlay_cached cache ~key scene (fun () ->
        Text_engine.text_ops metrics_text_engine 0 rect fg value)
    in
      let x = content_width () in
      let width = float !win_w -. x in
      let lines = Renderer_metrics.sample_panel metrics ~generation:(overlay_generation ()) (fun () ->
        let gc = Gc.quick_stat () in
        [ "Native performance (Dev)"
        ; Printf.sprintf "FPS: %s / %.0f"
            (match presentation_rate () with
             | Unavailable -> "unavailable" | Idle -> "idle" | Measuring -> "measuring"
             | Measured fps -> Printf.sprintf "%.1f" fps)
            Renderer_metrics.target_fps
        ; Printf.sprintf "Frame budget: %.2f ms" Renderer_metrics.frame_budget_ms
        ; (let presented = Renderer_metrics.phase_summary metrics Presentation_interval in
           if presented.count = 0 then "Presented p50 / p95: unavailable"
           else Printf.sprintf "Presented p50 / p95: %.2f / %.2f ms" presented.p50 presented.p95)
        ; Printf.sprintf "Rendered frame work p50 / p95: %.2f / %.2f ms"
            (Renderer_metrics.phase_summary metrics Active_frame).p50
            (Renderer_metrics.phase_summary metrics Active_frame).p95
        ; Printf.sprintf "Over budget: %d frames" metrics.missed
        ; Printf.sprintf "Input to host frame: %.2f ms" metrics.input_latency_ms
        ; Printf.sprintf "Events: %.2f ms (%d total)" metrics.event_ms metrics.event_count
        ; Printf.sprintf "Mailbox: %.2f ms" metrics.pump_ms
        ; Printf.sprintf "Layout: %.2f ms (%d runs)" metrics.layout_ms metrics.layout_count
        ; Printf.sprintf "Layout p95: %.2f ms" (Renderer_metrics.phase_summary metrics Layout).p95
        ; Printf.sprintf "Paint + render: %.2f ms" metrics.paint_ms
        ; Printf.sprintf "GPU submit / execute: %.2f / %.2f ms" metrics.gpu_submit_ms
            (match metal with Some m -> Lui_metal.gpu_ms m | None -> 0.)
        ; Printf.sprintf "GPU execute p95: %.2f ms" (Renderer_metrics.phase_summary metrics Gpu_execute).p95
        ; Printf.sprintf "Hit geometry: %.2f ms" metrics.populate_ms
        ; Printf.sprintf "Nodes: %d / scene ops: %d"
            (Lui_store.node_count store) (List.length scene.ops)
        ; Printf.sprintf "Patch ops: %d" metrics.patch_ops
        ; Printf.sprintf "Heap: %.1f MB" (float gc.Gc.heap_words *. 8. /. 1048576.)
        ; Printf.sprintf "GC minor / major: %d / %d" gc.minor_collections gc.major_collections
        ; "Click dialog again to close this buffer."
        ])
      in
      (box x 48. width (float !win_h -. 48.) bg
        :: box x 48. 1. (float !win_h -. 48.) accent
        :: List.concat (List.mapi (fun i line ->
             label (i+2) (x +. 18.) (64. +. float i *. 31.) (width -. 36.) line) lines)) in
  (* Values are sampled at the panel cadence; label fragments and the complete
     renderer overlay already have their own caches. *)
  paint_metrics := draw_metrics;
  let populate_revision = ref (-1, -1, -1) in
  let previous_drag_regions = ref None in
  let hit_cache = Host_interaction.hit_cache () in
  let hit_epoch = ref 0 in
  let scrolled_deltas = ref [] in
  let scrolled_epoch = ref (-1) in
  let fitting_hidden = ref Host_interaction.Node_ids.empty in
  let fitting_visibility_changed = ref Host_interaction.Node_ids.empty in
  let take_fitting_visibility_changes () =
    let changed = Host_interaction.Node_ids.elements !fitting_visibility_changed in
    fitting_visibility_changed := Host_interaction.Node_ids.empty;
    changed
  in
  let translate_scrolled_rects ?moved deltas =
    let refresh_exact root =
      Lui_store.iter_preorder ~root store (fun id ->
        Hashtbl.replace rects id (shifted_rect id))
    in
    List.iter (fun (scroll_id, dx, dy) ->
      (* The preorder visitor runs before the descent predicate. Read
         position once, including for leaves that never need descent. *)
      let descend = ref true in
      Lui_store.iter_preorder ~root:scroll_id ~descend:(fun _ -> !descend)
        store (fun id ->
          descend := true;
          if id <> scroll_id then
            match Lui_store.string_prop store id "position" with
            | Some "fixed" -> descend := false
            | Some "sticky" -> descend := false; refresh_exact id
            | _ ->
                (* New and reflowed nodes receive final layout coordinates below. *)
                let changed = match moved with
                  | None -> false
                  | Some changes -> Hashtbl.mem changes id || Hashtbl.mem rect_edits id in
                if not changed then
                  match Hashtbl.find rects id with
                  | r ->
                      Hashtbl.replace rects id { r with Lui_scene.x = r.x -. dx; y = r.y -. dy }
                  | exception Not_found ->
                      Hashtbl.replace rects id (shifted_rect id)))
      deltas
  in
  let exact_shift_entry = (true, 0., 0.) in
  let zero_shift_entry = (false, 0., 0.) in
  let fast_shift_memo : (bool * float * float) Text_engine.Int_tbl.t = Text_engine.Int_tbl.create 256 in
  let fast_shifted_rect_fn () =
    if Ui.overlay_top ui <> 0 || Ui.open_menu ui <> 0 then shifted_rect
    else begin
      Text_engine.Int_tbl.clear fast_shift_memo;
      let rec shift_of id =
        match Text_engine.Int_tbl.find fast_shift_memo id with
        | entry -> entry
        | exception Not_found ->
            let entry =
              if Lui_store.string_prop_equal store id "position" "fixed"
                 || Lui_store.string_prop_equal store id "position" "sticky"
              then exact_shift_entry
              else
                match Lui_store.parent store id with
                | None -> zero_shift_entry
                | Some parent ->
                    let parent_entry = shift_of parent in
                    let exact, px, py = parent_entry in
                    if exact then exact_shift_entry
                    else
                      let dx = Ui.scroll_offset_x ui parent and dy = Ui.scroll_offset ui parent in
                      if dx = 0. && dy = 0. then parent_entry
                      else (false, px +. dx, py +. dy)
            in
            Text_engine.Int_tbl.add fast_shift_memo id entry;
            entry
      in
      fun id ->
        let exact, dx, dy = shift_of id in
        if exact then shifted_rect id
        else match Lui_host.layout_rect host id with
          | None -> Rects.zero
          | Some r ->
              if dx = 0. && dy = 0. then r
              else { r with Lui_scene.x = r.x -. dx; y = r.y -. dy }
    end
  in
  let populate_rects () =
    let layout = Lui_store.layout_rev store and invalidations = Lui_host.invalidation_count host in
    let old_layout, old_invalidations, old_scroll = !populate_revision in
    let layout_rev_changed = old_layout <> layout || old_invalidations <> invalidations in
    if layout_rev_changed then begin
      Host_interaction.Node_ids.iter update_scroll_caps geometry_nodes.scrollables;
      let drag_regions = Native_window.drag_regions ~candidates:geometry_nodes.drag_candidates
        ~store ~rect_of:engine_rect
        ~scale:!backing_scale ~blocked:[] in
      if !previous_drag_regions <> Some drag_regions then begin
        Native_window.set_drag_regions (Sdl.get_window_id !win) drag_regions;
        previous_drag_regions := Some drag_regions
      end
    end;
    let scroll = Ui.scroll_epoch ui in
    let revision = layout, invalidations, scroll in
    let moved = !layout_moves and rebuilt = !layout_rebuilt in
    let deltas = !scrolled_deltas and deltas_epoch = !scrolled_epoch in
    layout_moves := None;
    layout_rebuilt := false;
    scrolled_deltas := [];
    let has_moves = Option.fold ~none:false ~some:(fun table -> Hashtbl.length table > 0) moved in
    let layout_changed = layout_rev_changed || rebuilt || Hashtbl.length rect_edits > 0 || has_moves in
    if !populate_revision <> revision || layout_changed then begin
      populate_revision := revision;
      (match moved with
       | Some moved when not rebuilt && old_scroll = scroll ->
           let base = fast_shifted_rect_fn () in
           Host_interaction.refresh_changed_rects ~moved ~touched:rect_edits
             ~store ~base ~shift:(fun _ -> 0.,0.) rects
       | Some moved when not rebuilt && old_scroll <> scroll
                         && deltas_epoch = scroll && Hashtbl.length rects > 0
                         && (match deltas with [_] -> true | _ -> false) ->
           translate_scrolled_rects ~moved deltas;
           let base = fast_shifted_rect_fn () in
           Host_interaction.refresh_changed_rects ~moved ~touched:rect_edits
             ~store ~base ~shift:(fun _ -> 0.,0.) rects
       | _ when not layout_changed && old_scroll <> scroll
                && deltas_epoch = scroll && Hashtbl.length rects > 0
                && (match deltas with [_] -> true | _ -> false) ->
           translate_scrolled_rects deltas
       | _ ->
           let base = fast_shifted_rect_fn () in
           Hashtbl.clear rects;
           Lui_store.iter_preorder store (fun id ->
             Hashtbl.replace rects id (base id)));
      Hashtbl.clear rect_edits;
      incr hit_epoch;
      if layout_changed then begin
        if not layout_rev_changed then
          Host_interaction.Node_ids.iter update_scroll_caps geometry_nodes.scrollables;
        let module Ids = Host_interaction.Node_ids in
        let hidden = ref Ids.empty in
        let rec scan_fit id =
          if fit_child_hidden id then hidden := Ids.add id !hidden;
          List.iter (fun child -> scan_fit (Lui_store.node_id child)) (Lui_store.children store id)
        in
        Ids.iter (fun container ->
          List.iter (fun child -> scan_fit (Lui_store.node_id child)) (Lui_store.children store container))
          geometry_nodes.fit_containers;
        let changed = Ids.union (Ids.diff !hidden !fitting_hidden)
          (Ids.diff !fitting_hidden !hidden) in
        fitting_hidden := !hidden;
        fitting_visibility_changed := Ids.union !fitting_visibility_changed changed
      end;
      Ui.notify_layout ui
    end
  in
  let spatial_index () = Host_interaction.hit_index hit_cache
    ~store ~rects ~epoch:!hit_epoch in
  let point_hit_cache = ref None in
  let spatial_index_at ~x ~y =
    let revision = Lui_store.revision store in
    match hit_cache.Host_interaction.hit_snapshot with
    | Some previous when previous.hit_store == store && previous.hit_rects == rects
        && previous.hit_revision = revision && previous.hit_epoch = !hit_epoch ->
        previous.hit_index
    | _ ->
        let key = x, y, !scale_cell, !hit_epoch, revision in
        match !point_hit_cache with
        | Some (previous, index) when previous = key -> index
        | _ ->
            let index = Host_interaction.point_hit_index ~store ~rects ~x ~y in
            point_hit_cache := Some (key, index);
            index
  in
  let pdf_canvas_present () =
    not (Host_interaction.Node_ids.is_empty geometry_nodes.pdf_nodes),
    not (Host_interaction.Node_ids.is_empty geometry_nodes.canvas_wheel_nodes)
  in
  let component_input = ref false in
  let window_screen_epoch = ref 0 in
  let on_component_input () = component_input := true in
  let overlay_key_releases = Hashtbl.create 3 in
  let editor_pointer = Host_requests.editor_pointer () in
  let fold_press = ref None in
  let fold_at ~x ~y =
    let x = x *. !scale_cell and y = y *. !scale_cell in
    match hit_path ~spatial:(spatial_index ()) store rects ~x ~y with
    | node :: _
      when Text_engine.is_code_editor store node
           && Ui.accepts_accessibility_input ui store node ->
        Option.map (fun range -> node, range)
          (Text_engine.fold_placeholder_at text_engine ~ui node
             (shifted_rect node) ~x ~y)
    | _ -> None
  in
  let invalidate_component_paint () =
    match !host_cell with
    | Some host -> Lui_host.invalidate_paint host; host_req_repaint := true
    | None -> ()
  in
  let focus_media_control ~timeline path =
    match Lui_query.focus_target store path with
    | Some id when (Host_media.native_video_transport store id || Host_media.slider_input store id)
                   && Ui.accepts_accessibility_input ui store id ->
      let moved = id <> Ui.focused ui in
      video_timeline_focus := if timeline then Some id else None;
      Ui.set_focused ui store id;
      if moved then [ Focus_changed id ] else []
    | _ -> []
  in
  let handle_pdf_key ?key_name input =
    if not (Host_pdf_viewer.has_viewer ()) || Ui.overlay_top ui <> 0 || Ui.open_menu ui <> 0
       || Keyboard_capture.active ()
       || (current_ime ()).Lui_ime.marked_text <> ""
    then false
    else
      let handled = Native_embed.with_entry_lock (fun () ->
        Host_pdf_viewer.handle_key store ~ui ~scale:!scale_cell ~rect_of:shifted_rect
          ?key_name input) in
      if handled then invalidate_component_paint ();
      handled
  in
  let selection_bar_chrome_active () =
    Editor_state.selection_active ()
    && Editor_state.ready ()
    && (Editor_state.value ()).Editor_state.action_bar
    && (let overlay = Ui.overlay_top ui in
        overlay <> 0
        && Lui_query.kind_name store overlay = "popover"
        && Lui_query.data_attr store overlay "data-keep-selection" = Some "true")
    && not (Selection_bar.child_layer_open ())
  in
  let selection_bar_owns_escape key mods =
    key = Input.Escape
    && not (mods.Input.ctrl || mods.Input.meta || mods.Input.alt || mods.Input.shift)
    && selection_bar_chrome_active ()
  in
  let selection_bar_owns_tab key mods =
    key = Input.Tab
    && not (mods.Input.ctrl || mods.Input.meta || mods.Input.alt)
    && selection_bar_chrome_active ()
  in
  let scrollbar_drag = ref None in
  let scrollbar_track scroll x y =
    match scrollbar_metrics ~painting:false scroll with
    | None -> None
    | Some (axis, cap, metrics) ->
        let r = shifted_rect scroll in
        let dx = x *. !scale_cell -. r.Lui_scene.x and dy = y *. !scale_cell -. r.y in
        let pos, length, edge = match axis with
          | Ui.X -> dx, r.w, r.h -. dy
          | Ui.Y -> dy, r.h, r.w -. dx in
        let thumb = Float.max (Lui_theme.scrollbar_min_thumb *. !scale_cell)
            (length *. metrics.sm_extent) in
        let travel = length -. thumb in
        if travel <= 0. then None
        else Some { axis; cap; pos; edge; thumb; travel; start = travel *. metrics.sm_offset }
  in
  let scrollbar_path x y =
    let px = x *. !scale_cell and py = y *. !scale_cell in
    hit_path ~spatial:(spatial_index_at ~x:px ~y:py) store rects ~x:px ~y:py
  in
  let in_scrollbar_gutter scroll axis edge x y =
    let rec over_control = function
      | [] -> false
      | id :: _ when id = scroll -> false
      | id :: rest ->
          Lui_store.bool_prop store id "press-enabled" || Lui_query.focus_candidate store id
          || over_control rest
    in
    edge >= 0. && (edge <= normal_gutter () ||
      (axis = Ui.Y && edge <= vertical_gutter () && not (over_control (scrollbar_path x y))))
  in
  let scrollbar_hit x y =
    scrollbar_path x y
    |> List.find_map (fun scroll ->
      if not (Ui.scrollable store scroll) then None
      else match scrollbar_track scroll x y with
      | Some { axis; pos; edge; thumb; travel; start; _ }
        when in_scrollbar_gutter scroll axis edge x y && pos >= 0. && pos <= travel +. thumb ->
          let grab = if pos >= start && pos <= start +. thumb then pos -. start else thumb /. 2. in
          Some (scroll, axis, grab)
      | _ -> None)
  in
  let set_hovered_scrollbar next =
    if next <> !hovered_scrollbar then begin
      let repaint id = if Lui_store.mem store id then repaint_node id in
      Option.iter repaint !hovered_scrollbar;
      hovered_scrollbar := next;
      Option.iter repaint next
    end
  in
  let scrollbar_apply scroll grab x y =
    match scrollbar_track scroll x y with
    | Some { axis; cap; pos; travel; _ } ->
        Ui.scroll_to ~axis ui store scroll ((pos -. grab) /. travel *. cap)
    | None -> []
  in
  (* Component presses and hover must exclude the same gaps between
     wrapped link fragments as the document click dispatcher. *)
  let handle_pointer x y input =
    let px = x *. !scale_cell and py = y *. !scale_cell in
    let spatial = spatial_index_at ~x:px ~y:py in
    let path, filter = pointer_hit ~spatial store rects ~x:px ~y:py in
    let dispatch () =
      Host_interaction.handle_menu_pointer ui store path input (fun () ->
        Ui.handle ~spatial ~on_component_input ui store rects input) in
    match filter with
    | None -> dispatch ()
    | Some hidden ->
        set_visibility hidden;
        Fun.protect ~finally:(fun () -> set_visibility fit_child_hidden) dispatch
  in
  let handle_scrollbar_input input =
    match input with
    | Input.Move (x, y) when !scrollbar_drag <> None ->
        (match !scrollbar_drag with
         | Some (scroll, grab) when Lui_store.mem store scroll ->
             Some (scrollbar_apply scroll grab x y)
         | _ -> scrollbar_drag := None; Some [])
    | Input.Button_up (x, y, Input.Left, _) when !scrollbar_drag <> None ->
        let state = !scrollbar_drag in
        scrollbar_drag := None;
        let scroll_actions =
          match state with
          | Some (scroll, grab) when Lui_store.mem store scroll ->
              scrollbar_apply scroll grab x y
          | _ -> []
        in
        let pointer_actions =
          handle_pointer x y (Input.Move (x, y))
        in
        Some (scroll_actions @ pointer_actions)
    | Input.Button_down (_, _, (Input.Middle | Input.Right), _, _) when !scrollbar_drag <> None ->
        scrollbar_drag := None;
        Some []
    | Input.Button_down (x, y, Input.Left, _, _) ->
        (match scrollbar_hit x y with
         | None -> None
         | Some (scroll, _, grab) ->
             scrollbar_drag := Some (scroll, grab);
             Some (scrollbar_apply scroll grab x y))
    | _ -> None
  in
  let focus_tool id =
    Option.iter (fun pane -> Host.enqueue (fun () ->
      Option.iter (fun st -> Layout_state.focus st pane) !Layout_state.st_ref))
      (Lui_store.int_prop store id "leaf-id")
  in
  let pane_drop ~x ~y content =
    let path = hit_path ~spatial:(spatial_index ()) store rects
      ~x:(x *. !scale_cell) ~y:(y *. !scale_cell) in
    let attr id name = Option.bind (Lui_query.data_attr store id name)
      (function "" -> None | value -> Some value) in
    let pane = List.find_map (fun id ->
      Option.bind (attr id Pane_driver.pane_attr) int_of_string_opt) path in
    let destination = List.find_map (fun id ->
      match attr id "data-parentblockid", attr id "data-containerid", attr id "data-page-uuid" with
      | Some parent, _, _ -> Some (parent, false)
      | _, Some block, _ -> Some (block, true)
      | _, _, Some page -> Some (page, false)
      | _ -> None) path in
    let canvas = List.exists (fun id ->
      has_class store id "ls-pane-scroll" ||
      Lui_store.string_prop store id "accessibility-identifier" = Some "main-content-container") path in
    match pane with
    | Some pane when (Option.is_some destination || canvas)
                     && Native_embed.enqueue_pane_drop ~pane destination content ->
        Host_webviews.clear_focus webviews;
        Ui.set_focused ui store 0;
        true
    | _ -> false
  in
  Callback.register "logseq_pane_drop" (fun (window_id, x, y, image, data, url) ->
    window_id = Sdl.get_window_id !win &&
    pane_drop ~x:(window_to_layout x) ~y:(window_to_layout y)
      (if image then `Png data else `Text (data, Some url)));
  let module Wheel = Lui_scroll.Wheel in
  let wheel_motion = Wheel.create () in
  let native_wheel = ref None in
  let momentum () = !native_wheel = Some Native_window.Momentum in
  (* Only normalize scrollable content. Terminals, plugin canvases and
     zoom commands consume the original event, not animation frames. *)
  let scroll_input = function
    | Input.Wheel_mods (dx, dy, mods) when Option.is_some !native_wheel ->
        let precise = !native_wheel <> Some Native_window.Line in
        let dx, dy = Wheel.feed wheel_motion ~now:(perf_s ()) ~precise
          ~reduced_motion:(not precise && Native_window.reduced_motion ()) ~dx ~dy ~mods in
        Input.Wheel_mods (dx, dy, mods)
    | input -> input
  in
  let input_state = Native_window.input_state ~keymod:(Sdl.get_mod_state ()) ~mac:Host_platform.is_macos in
  let handle_input_without_scrollbar input =
    (match input with
     | Input.Button_down (_, _, Input.Left, _, _) ->
         Native_embed.with_entry_lock Editor_keys.cancel_pending_vertical
     | _ -> ());
    let editor_actions=match input with
      | Input.Move _ when Option.is_none editor_pointer.drag -> None
      | Input.Move _ | Input.Button_down _ | Input.Button_up _ ->
        (match !Host_requests.env with
         | None -> None
         | Some env ->
           let path=match input with
             | Input.Button_down (x,y,Input.Left,_,_) ->
               hit_path ~spatial:(spatial_index ()) store rects
                 ~x:(x*. !scale_cell) ~y:(y*. !scale_cell)
             | _ -> [] in
           Host_requests.handle_editor_pointer env editor_pointer ~path input)
      | _ -> None in
    match editor_actions,input with
    | Some actions,_ -> component_input := true;actions
    | None,input ->
      let media_actions =
        match input with
        | Input.Move _ | Input.Button_down _ | Input.Button_up _ ->
          Host_media.handle_input store ~scale:!scale_cell
            ~measure:measure_media_text
            ~rect_of:shifted_rect
            ~hit_path:(fun ~x ~y -> hit_path ~spatial:(spatial_index ()) store rects ~x ~y)
            ~before_press:(Ui.dismiss_menu_on_outside_press ui store)
            ~accepts_input:(Ui.accepts_accessibility_input ui store)
            ~focus_control:focus_media_control
            ~repaint:invalidate_component_paint
            input
        | _ -> None
      in
      (match input with
       | Input.Move (x, y) -> Host_pdf_viewer.note_pointer x y
       | _ -> ());
      let pdf_owned =
        Option.is_none media_actions &&
        (match input with
         | Input.Move _ | Input.Button_down _ | Input.Button_up _
         | Input.Wheel _ | Input.Wheel_mods _ ->
           fst (pdf_canvas_present ())
           && Host_pdf_viewer.handle_input store ~scroll_input ~momentum:(momentum ()) ~scale:!scale_cell
             ~rect_of:shifted_rect
             ~hit_path:(fun ~x ~y -> hit_path ~spatial:(spatial_index ()) store rects ~x ~y)
             input
         | _ -> false)
      in
      let terminal_owned, terminal_actions =
        if Ui.open_menu ui <> 0 || Ui.overlay_top ui <> 0 then false, [] else
        Host_terminal.handle_input store ~scale:!scale_cell
          ~motion_mods:(Native_window.current_modifiers input_state)
          ~drop:(fun ~x ~y text -> ignore (pane_drop ~x ~y (`Text (text, None))))
          ~rect_of:shifted_rect
          ~hit_path:(fun ~x ~y -> hit_path ~spatial:(spatial_index ()) store rects ~x ~y)
          ~focused:(Ui.focused ui)
          ~focus:(fun id ->
            let moved = id <> Ui.focused ui in
            focus_tool id;
            Ui.set_focused ui store id;
            if moved then [ Focus_changed id ] else [])
          input
      in
      if terminal_owned then begin
        component_input := true;
        invalidate_component_paint ();
        terminal_actions
      end else if pdf_owned || Option.is_some media_actions then begin
        component_input := true;
        invalidate_component_paint ();
        match media_actions, input with
        | Some actions, _ -> actions
        | None, Input.Button_down (_, _, (Input.Left | Input.Right), _, _)
          when Lui_text_input.editable store (Ui.focused ui) ->
            Ui.set_focused ui store 0;
            [ Focus_changed 0 ]
        | _ -> []
      end else
      let plugin_wheel_owned input =
        let wheel_input =
          match input with
          | Input.Wheel _ | Input.Wheel_mods _ -> true
          | _ -> false
        in
        if wheel_input && not (snd (pdf_canvas_present ())) then false
        else
        let dispatch delta_x delta_y ctrl shift alt meta =
          let x, y = Ui.pointer ui in
          let scale = !scale_cell in
          let rec find_canvas = function
            | [] -> None
            | node :: rest -> (
                match Lui_query.data_attr store node "data-plugin-canvas-wheel" with
                | Some key -> Some (node, key)
                | None -> find_canvas rest)
          in
          match find_canvas (hit_path ~spatial:(spatial_index ()) store rects
            ~x:(x *. scale) ~y:(y *. scale)) with
          | None -> false
          | Some (node, key) ->
              let r = Rects.get rects node in
              Plugin_surface_view.dispatch_wheel ~momentum:(momentum ()) key
                ~x:(x -. (r.Lui_scene.x /. scale))
                ~y:(y -. (r.Lui_scene.y /. scale))
                ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta
        in
        match input with
        | Input.Wheel (delta_x, delta_y) -> dispatch delta_x delta_y false false false false
        | Input.Wheel_mods (delta_x, delta_y, mods) ->
            dispatch delta_x delta_y mods.Input.ctrl mods.Input.shift mods.Input.alt mods.Input.meta
        | _ -> false
      in
      if plugin_wheel_owned input then begin
        on_component_input ();
        invalidate_component_paint ();
        []
      end else
      match input with
      | Input.Key_down (key, mods, false) when selection_bar_owns_escape key mods ->
          (* The selection action bar is app-controlled chrome, not a modal
             overlay: unmodified Escape belongs to the outliner document
             handler, which clears the selection and hides the bar. Reserve
             repeats with that same physical press. *)
          Hashtbl.replace overlay_key_releases key ();
          []
      | Input.Key_down _ when Keyboard_capture.active () -> []
      | Input.Text_input _ when Keyboard_capture.active () ->
          component_input := true; []
      | Input.Button_down (x, y, Input.Left, clicks, mods) ->
        fold_press :=
          (if clicks = 1 && not (mods.shift || mods.ctrl || mods.alt || mods.meta)
           then Option.map (fun target -> x, y, target) (fold_at ~x ~y)
           else None);
        handle_pointer x y input
      | Input.Button_up (x, y, Input.Left, _) ->
        let press = !fold_press in
        fold_press := None;
        let dragging = Ui.drag_active ui in
        let actions =
          handle_pointer x y input
        in
        (match press with
         | Some (_, _, ((node, (first, _)) as target))
           when not dragging && Ui.sel_anchor ui = Ui.caret ui
                && fold_at ~x ~y = Some target ->
             Logseq_codemirror.unfold_placeholder ~node ~first
         | _ -> ());
        actions
      | Input.Move (x, y) ->
        let actions =
          handle_pointer x y input
        in
        (match !fold_press with
         | Some (start_x, start_y, _)
           when Ui.sel_anchor ui <> Ui.caret ui
                || abs_float (x -. start_x) > 4. || abs_float (y -. start_y) > 4. ->
             fold_press := None
         | _ -> ());
        actions
      | Input.Button_down (x, y, _, _, _) | Input.Button_up (x, y, _, _) ->
        handle_pointer x y input
      | Input.Wheel _ | Input.Wheel_mods _ ->
        let x, y = Ui.pointer ui in
        let spatial = spatial_index_at ~x:(x *. !scale_cell) ~y:(y *. !scale_cell) in
        Ui.handle ~spatial ~on_component_input ui store rects (scroll_input input)
      | Input.Key_down (key, _, true) when Hashtbl.mem overlay_key_releases key ->
        on_component_input ();
        []
      | Input.Key_down (key, mods, repeat) ->
        if not repeat then Hashtbl.remove overlay_key_releases key;
        let overlay = Ui.overlay_top ui in
        let focused = Ui.focused ui in
        let is_code_editor = Text_engine.is_code_editor store focused in
        let code_key =
          is_code_editor
          && match key with
             | Input.Return -> not (mods.Input.ctrl || mods.Input.meta || mods.Input.alt)
             | Input.Backspace | Input.Delete
             | Input.Arrow_left | Input.Arrow_right
             | Input.Arrow_up | Input.Arrow_down | Input.Home | Input.End -> true
             | Input.Other (4 | 6 | 25 | 27 | 28 | 29) ->
                 (mods.Input.ctrl || mods.Input.meta) && not mods.Input.alt
             | _ -> false
        in
        if key = Input.Escape then
          Ui.set_escape_blurs_focus ui
            (mods = Input.mods_none && is_code_editor
             && Lui_store.bool_prop store focused "submit-on-blur");
        let actions = Ui.handle ~on_component_input ui store rects input in
        (* The action can dismiss the overlay and restore editor focus before
           the physical key is released. Keep the activation with the overlay. *)
        if overlay <> 0 && List.exists (function
          | Dispatch (Lui_protocol.Press id | Lui_protocol.Submit id)
            when key = Input.Return && Lui_query.is_desc store id overlay -> true
          | Dispatch (Lui_protocol.Dismiss id) when key = Input.Escape && id = overlay -> true
          | _ -> false) actions then begin
          Hashtbl.replace overlay_key_releases key ();
          on_component_input ()
        end;
        (* The focused textarea has already handled these editing keys.
           Return can also restore focus from a submit before DOM key dispatch. *)
        if code_key
           || (key = Input.Return &&
               List.exists
                 (function Dispatch (Lui_protocol.Submit _) -> true | _ -> false)
                 actions)
        then on_component_input ();
        (* Master keeps tag settings open on Escape. Use the dismiss target
           so Escape can still close a property popup above the dialog. *)
        if key = Input.Escape then
          List.filter (function
            | Dispatch (Lui_protocol.Dismiss id) ->
                Lui_query.data_attr store id "data-dismiss-on-escape" <> Some "false"
            | _ -> true) actions
        else actions
      | _ -> Ui.handle ~on_component_input ui store rects input
  in
  let handle_input input =
    if Host_media.corner_input ~scale:!scale_cell input then begin
      host_req_repaint := true;
      []
    end else match handle_scrollbar_input input with
    | Some actions -> actions
    | None ->
        let keyboard = Ui.keyboard_input ui in
        let actions = handle_input_without_scrollbar input in
        (* The input method can change without moving focus or the hover target. *)
        if keyboard <> Ui.keyboard_input ui
           && Host_interaction.property_menu_trigger store (Ui.focused ui)
        then repaint_node (Ui.focused ui);
        actions
  in
  (* Swift spine contract stand-in: the Swift host fires "lazy-mount"
     on row spacers scrolling into view and "virt-end" when a virt list
     nears its bottom. Here the layout rects already exist, so emit the
     same dom-events for spacers inside the viewport band (overscan
     margin below the edge) — rows mount in place, pagination works. *)
  let virt_end_fired : (int, float) Hashtbl.t = Hashtbl.create 8 in
  let emit_dom_event name id =
    if !debug then warn "  dom-event %s id=%d" name id;
    let body = if name="lazy-unmount" then
      Printf.sprintf "{\"nodeId\":%d,\"height\":%.6f}" id
        ((shifted_rect id).Lui_scene.h /. !scale_cell)
      else Printf.sprintf "{\"nodeId\":%d}" id in
    Native_embed.platform_event (name ^ "\n" ^ body)
  in
  let viewport_pins () =
    let pinned = Hashtbl.create 16 in
    let rec pin id = if id<>0 then begin
      Hashtbl.replace pinned id ();
      Option.iter pin (Lui_store.parent store id)
    end in
    pin (Ui.focused ui); pin (Ui.pressed ui); pin (Ui.open_menu ui);
    Option.iter pin (Host_video.owner ());
    pinned
  in
  let fire_viewport_events ~pinned =
    let entering = ref [] in
    let _, _, rect_scroll_epoch = !populate_revision in
    let rect_of = if rect_scroll_epoch = Ui.scroll_epoch ui then Rects.get rects else shifted_rect in
    Host_interaction.viewport_events ~pinned
      geometry_nodes.viewport ~store ~rect_of
      ~height:(float !win_h *. !scale_cell) ~lazy_fired ~virt_end_fired
      ~emit:(fun name id -> if name="lazy-mount" then entering := id :: !entering
        else emit_dom_event name id);
    List.iter (fun (parent,children) ->
      match children with
      | [id] when parent=id -> emit_dom_event "lazy-mount" id
      | _ ->
        let uuids = List.map (fun id ->
          match Yojson.Safe.from_string (Option.get (Lui_store.string_prop store id "attrs")) with
          | `Assoc fields -> (match List.assoc "data-lazy-mount" fields with
            | `String key -> `String key | _ -> invalid_arg "Invalid lazy row key")
          | _ -> invalid_arg "Invalid lazy row attributes") children in
        let body = Yojson.Safe.to_string (`Assoc ["nodeId",`Int parent; "uuids",`List uuids]) in
        Native_embed.platform_event ("lazy-mount\n" ^ body))
      (Host_interaction.lazy_mount_groups store (List.rev !entering))
  in
  (* SDL text input feeds XIM. Leaving it armed on a non-editable
     node makes SDL_PollEvent run XFilterEvent, which blocks the main
     thread for an ibus timeout (~20s) on the following keyup. Arm it
     only while a text-entry node owns focus. *)
  let text_entry = Host_interaction.text_entry in
  let set_ime_rect (r : Lui_scene.rect) =
    if not (Host_webviews.has_keyboard_focus webviews) then begin
      let s = !backing_scale in
      Sdl.set_text_input_area !win
        (Some
           (Sdl.Rect.create
              ~x:(int_of_float (r.Lui_scene.x /. s))
              ~y:(int_of_float (r.Lui_scene.y /. s))
              ~w:(max 1 (int_of_float (r.Lui_scene.w /. s)))
              ~h:(max 1 (int_of_float (r.Lui_scene.h /. s)))))
        ~cursor:0
    end
  in
  let caret_rect () =
    let id = Ui.focused ui in
    let r = Rects.get rects id in
    if Lui_store.kind store id = "extension:logseq-editor" then
      (match Host_requests.editor_caret_window_rect (current_ime ()) with
       | Some caret -> caret
       | None -> r)
    else if Lui_scene.rect_empty r then r
    else if Text_engine.ordinary_input store id then
      Text_engine.input_caret_rect text_engine ui id r
    else begin
      let s = !scale_cell in
      let pad =
        (Lui_paint.text_placement_of store id).tp_pad_left *. s
      in
      let text = Ui.shadow ui in
      let prefix =
        String.sub text 0 (min (Ui.caret ui) (String.length text))
      in
      let dx, _ = Text_engine.measure_text text_engine id prefix in
      Lui_scene.rect (r.Lui_scene.x +. pad +. dx) r.Lui_scene.y 2.
        r.Lui_scene.h
    end
  in
  let text_input = Native_window.text_input !win in
  let webview_ime_area = ref None in
  let request_text_input id ~editable =
    match Host_webviews.text_input_area webviews with
    | Some ((x, y, w, h) as area, secure) ->
      if !webview_ime_area <> Some area then begin
        Sdl.set_text_input_area !win (Some (Sdl.Rect.create ~x ~y ~w ~h)) ~cursor:0;
        webview_ime_area := Some area
      end;
      Native_window.request_text_input ~secure text_input true
    | None ->
      webview_ime_area := None;
      let host_enabled = editable || Host_terminal.is_terminal store id || Ui.menu_input_active ui store in
      Native_window.request_text_input text_input
        (host_enabled && not (Host_webviews.has_keyboard_focus webviews))
  in
  let focused_text_input id =
    if id <> 0 then Host_webviews.clear_focus webviews;
    let editable = id <> 0 && Lui_store.mem store id
                   && text_entry (Lui_store.kind store id) in
    request_text_input id ~editable;
    if editable then set_ime_rect (Rects.get rects id)
  in
  let quit = ref false in
  let close_preparing = ref false in
  let close_request = ref None in
  let request_quit () = close_request := Some `Quit in
  let request_close () =
    if !close_request = None then
      close_request := Some (if keep_running_on_close then `Hide else `Quit)
  in
  let prepare_close () =
    if not !close_preparing then begin
      close_preparing := true;
      Host.enqueue (fun () ->
        ignore
          (Native_embed.prepare_window_close ()
           |> Js.Promise.then_ (fun () ->
                (* An explicit quit can supersede a close while saves drain. *)
                (match !close_request with
                 | Some `Quit -> quit := true
                 (* Each workspace window has its own process. Let AppKit
                    restore this window when the user opens the app again. *)
                 | Some `Hide -> native_app_op 1
                 | None -> assert false);
                close_request := None;
                close_preparing := false;
                Js.Promise.resolve ())
           |> Js.Promise.catch (fun error ->
                close_request := None;
                close_preparing := false;
                warn "Window close preparation failed: %s" (Printexc.to_string error);
                if capture_window then begin
                  if not (Dialogs_state.is_open "quick-add") then
                    Dialogs_state.open_ "quick-add";
                  Toast.error (I18n.t "ui/save-changes-error")
                end;
                Js.Promise.resolve ())))
    end
  in
  let capture_close_requested = Atomic.make false in
  let capture_shortcut_requested = Atomic.make false in
  if capture_window && Array.mem "--capture-parent-pipe" Sys.argv then
    ignore (Thread.create (fun () ->
      (* EOF requests the same save-and-close path as closing the window. *)
      let byte = Bytes.create 1 in
      let rec wait () =
        match Unix.read Unix.stdin byte 0 1 with
        | 0 -> Atomic.set capture_close_requested true; Bridge.wakeup ()
        | _ -> Atomic.set capture_shortcut_requested true; Bridge.wakeup (); wait ()
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
        | exception Unix.Unix_error (error, operation, _) ->
            warn "Quick capture control failed: %s: %s" operation (Unix.error_message error)
      in
      wait ()) ());
  let last_online = ref None in
  let next_network_check = ref 0. in
  let poll_network now =
    if now >= !next_network_check then begin
      next_network_check := now +. 1.;
      match Platform.sample_online () with
      | Some online when !last_online <> Some online ->
          dbg "network online=%b\n" online;
          Option.iter (fun _ -> Native_embed.platform_event
            (if online then "online\n{}" else "offline\n{}")) !last_online;
          last_online := Some online
      | _ -> ()
    end
  in
  (* The SDL window driver delivers captured down/up. Keep the same detail
     target for move and cancel, while DOM events continue to use the hit node. *)
  let captured_pointer = ref None in
  let pointer_capture_enabled node =
    Lui_store.bool_prop store node "pointer-capture" in
  let browser_part id =
    match Lui_store.string_prop store id "accessibility-identifier" with
    | Some name when String.starts_with ~prefix:"browser-" name ->
      (match String.split_on_char '-' name with
       | ["browser"; leaf; part] -> Option.map (fun id -> id, part) (int_of_string_opt leaf)
       | _ -> None)
    | _ -> None
  in
  let address_focus = ref None in
  let rec chat_target node =
    if node = 0 then None else
    match Lui_query.data_attr store node "data-chat-pane" with
    | Some id -> int_of_string_opt id
    | None -> Option.bind (Lui_store.parent store node) chat_target
  in
  let chat_draft () =
    let focus = Ui.focused ui in
    match chat_target focus with
    | Some id when Lui_store.string_prop store focus "accessibility-identifier"
                   <> Some (Printf.sprintf "chats-%d-draft" id) -> None
    | target -> target
  in
  let paste_to_chat () =
    match chat_draft () with
    | None -> false
    | Some id ->
        let paths = if Sys.win32 then Host_requests.windows_clipboard_paths ()
          else if Host_platform.platform_code = 4 then Host_requests.linux_clipboard_paths ()
          else [] in
        match paths with
        | _ :: _ ->
            Host.enqueue (fun () ->
              Chats_host.confirm_paths id ~open_file:Host_requests.open_confirmed_path paths);
            true
        | [] ->
            let files = if Host_platform.is_macos then clipboard_files ()
              else Option.to_list (Host_requests.clipboard_image ()) in
            if files <> [] then Host.enqueue (fun () -> Chats_host.deliver id files);
            files <> []
  in
  let rec apply_action = function
    | Dispatch ev ->
      (* LUI pointer details are window-space logical positions. Plugin
         canvas callbacks deliberately expose canvas-local coordinates, so
         translate details targeted at the canvas before dispatching them
         into the UI runtime. Captured moves retain the same target and use
         the same conversion even when the pointer leaves the canvas. *)
      let local_canvas_detail node detail =
        if Lui_store.string_prop store node "style-class" = Some "plugin-canvas"
        then begin
          let r = Rects.get rects node in
          let scale = !scale_cell in
          { detail with
            Lui_protocol.x = detail.Lui_protocol.x -. (r.Lui_scene.x /. scale)
          ; y = detail.Lui_protocol.y -. (r.Lui_scene.y /. scale) }
        end
        else detail
      in
      let raw_ev = ev in
      let ev =
        match ev with
        | Lui_protocol.PointerDown (node, detail) ->
            Lui_protocol.PointerDown (node, local_canvas_detail node detail)
        | PointerMove (node, detail) ->
            PointerMove (node, local_canvas_detail node detail)
        | PointerUp (node, detail) ->
            PointerUp (node, local_canvas_detail node detail)
        | PointerCancel (node, detail) ->
            PointerCancel (node, local_canvas_detail node detail)
        | FrameChanged (node, _, _, width, height)
          when Lui_store.string_prop store node "style-class" = Some "external-link" ->
            (* LUI frame notifications are parent-relative for canvas child
               measurement. External links are host semantic anchors, not
               canvas children: their popup placement contract is viewport
               geometry. Translate at the native dispatch boundary rather
               than making every consumer reimplement host layout walking. *)
            let rect = Rects.get rects node in
            let scale = !scale_cell in
            FrameChanged (node, rect.Lui_scene.x /. scale, rect.Lui_scene.y /. scale, width, height)
        | _ -> ev
      in
      (* Capture bookkeeping must keep the host's original window-space
         detail. Cancellation re-enters dispatch through this same
         translation, so storing the already-localized detail would
         subtract the canvas origin twice. *)
      (match raw_ev with
       | Lui_protocol.PointerDown (node, detail)
         when detail.button = 0 ->
           captured_pointer :=
             (if pointer_capture_enabled node then Some (node, detail) else None)
       | PointerUp (_, detail) when detail.button = 0 -> captured_pointer := None
       | PointerCancel _ -> captured_pointer := None
       | _ -> ());
      let name =
        match ev with
        | Lui_protocol.Press _ -> "Press"
        | LongPress _ -> "LongPress"
        | TextChanged _ -> "TextChanged"
        | TextEdit _ -> "TextEdit"
        | SelectionChanged _ -> "SelectionChanged"
        | Submit _ -> "Submit"
        | FocusWithinChanged _ -> "FocusWithinChanged"
        | NavigatePrevious _ -> "NavigatePrevious"
        | NavigateNext _ -> "NavigateNext"
        | NavigationKey _ -> "NavigationKey"
        | ToggleChanged _ -> "ToggleChanged"
        | ToggleChangedDetail _ -> "ToggleChangedDetail"
        | Change _ -> "Change"
        | ValueChanged _ -> "ValueChanged"
        | Dismiss _ -> "Dismiss"
        | DoublePress _ -> "DoublePress"
        | Appear _ -> "Appear"
        | ScrollCompleted _ -> "ScrollCompleted"
        | VisibleRange _ -> "VisibleRange"
        | VirtualWindow _ -> "VirtualWindow"
        | VirtualRetention _ -> "VirtualRetention"
        | ScrollEdges _ -> "ScrollEdges"
        | Picked _ -> "Picked"
        | PressModifiers _ -> "PressModifiers"
        | PressDetail _ -> "PressDetail"
        | PointerDown _ -> "PointerDown"
        | PointerUp _ -> "PointerUp"
        | PointerMove _ -> "PointerMove"
        | PointerCancel _ -> "PointerCancel"
        | PointerEnter _ -> "PointerEnter"
        | PointerLeave _ -> "PointerLeave"
        | ContextMenuPress _ -> "ContextMenuPress"
        | FrameChanged _ -> "FrameChanged"
        | EnvironmentChanged _ -> "EnvironmentChanged"
        | ScrollPhase _ -> "ScrollPhase"
        | Load _ -> "Load"
        | ExtensionEvent (_, tag, _, _) -> "ExtensionEvent:" ^ tag
      in
      let node = Lui_protocol.event_node ev in
      (match ev with
       | Press _ when Lui_query.data_attr store node "data-retain-scroll-position" = Some "true" ->
           retain_scroll_position store node
       | _ -> ());
      (match Lui_store.string_prop store node "style-class" with
       | Some c -> dbg "dispatch %s node=%d class=%s" name node c
       | None -> dbg "dispatch %s node=%d" name node);
      (* Ancestry trace for identifying mystery hit targets: kind and
         style-class up to the root, gated by LOGSEQ_NATIVE_DUMP. *)
      if !dump then begin
        let kids = Lui_store.child_ids store node in
        dbg "  children of %d: %s" node
          (String.concat " " (List.map string_of_int kids));
        List.iter
          (fun k ->
             dbg "  child %d kind=%s key=%s rect=%.0f,%.0f %.0fx%.0f" k
               (Lui_store.kind store k)
               (Option.value
                  (Lui_store.string_prop store k "key") ~default:"-")
               (let r = Rects.get rects k in
                r.Lui_scene.x) (Rects.get rects k).Lui_scene.y
               (Rects.get rects k).Lui_scene.w
               (Rects.get rects k).Lui_scene.h)
          kids;
        let rec walk id =
          let kind = Lui_store.kind store id in
          let cls =
            match Lui_store.string_prop store id "style-class" with
            | Some c -> c
            | None -> ""
          in
          let key =
            match Lui_store.string_prop store id "key" with
            | Some k -> k
            | None -> "-"
          in
          let r = Rects.get rects id in
          dbg "  node %d kind=%s key=%s class=%s rect=%.0f,%.0f %.0fx%.0f"
            id kind key cls r.Lui_scene.x r.Lui_scene.y
            r.Lui_scene.w r.Lui_scene.h;
          match Lui_store.parent store id with
          | Some p when p <> id -> walk p
          | _ -> ()
        in
        walk node
      end;
      (try
         let r = Native_embed.dispatch_lui ev in
         dbg "  dispatch -> %d batches" (List.length r);
         apply_patches ~event:ev r
       with Invalid_argument msg ->
         warn "dispatch rejected event: %s" msg)
    | Clipboard_write s -> ignore (Lui_shell.clipboard_write s)
    | Paste_request ->
      if not (paste_to_chat ()) then (match Lui_shell.clipboard_read () with
       | Some s ->
         (match Option.bind (chat_draft ()) (fun id ->
           Option.map (fun file -> id, file) (Chats_draft.pasted s)) with
          | Some (id, file) -> Host.enqueue (fun () -> Chats_host.deliver_files id [file])
          | None -> apply_actions (handle_input (Input.Paste s)))
       | None -> ())
    | Resize_host _ ->
      let dw, dh = drawable () in
      window_pixels := (dw, dh);
      window_size := Sdl.get_window_size !win;
      (match !cpu_presenter_cell with
       | Some () ->
         (match Native_window.cpu_presenter_resize (Sdl.get_window_id !win) dw dh with
          | None -> ()
          | Some m -> warn "CPU presenter resize: %s" m)
       | None -> ());
      sync_display_scale ~preserve_scroll:false ();
      resize_scene ();
      (* Drop the retained fragment cache on resize: its shift fast path
         re-emits old-geometry ops alongside the new frame, which shows
         as doubled text during live-resize. *)
      Lui_host.invalidate_paint host;
      push_window_size ()
    | Focus_changed id ->
      if !video_timeline_focus <> Some id then video_timeline_focus := None;
      Dom_ext.note_active_node id;
      focused_text_input id;
      let address = match browser_part id with
        | Some (_, "address") -> Lui_store.parent store id
        | _ -> None in
      if address <> !address_focus then begin
        let previous = !address_focus in
        address_focus := address;
        let notify within row =
          let event = Lui_protocol.FocusWithinChanged (row, within) in
          if Lui_store.mem store row && Lui_query.event_supported store row event then
            apply_action (Dispatch event)
        in
        Option.iter (notify false) previous;
        Option.iter (notify true) address
      end
    | Ime_rect r -> set_ime_rect r
    | Quit -> request_quit ()
  and apply_actions acts = List.iter apply_action acts
  and push_titlebar_insets () =
    (* Re-apply every call: AppKit resets traffic lights on layout.
       Only emit window-titlebar when the converted inset changes. *)
    emit_titlebar_insets ()
  and push_window_size () =
    (* Logical viewport size — Web_dom.win_inner_* drives the
       virtualizer and window-edge popup anchoring. *)
    let body =
      Printf.sprintf "{\"width\":%d,\"height\":%d}"
        (int_of_float (content_width ())) !win_h
    in
    Native_embed.platform_event ("window-size\n" ^ body);
    push_titlebar_insets ()
  in
  let browser_control leaf name =
    Lui_store.find_identifier store (Printf.sprintf "browser-%d-%s" leaf name)
  in
  let focus_page leaf =
    if Host_webviews.focus_page webviews leaf then begin
      Ui.set_focused ui store 0;
      apply_action (Focus_changed 0);
      true
    end else false
  in
  (* A blank pane creates its web view during paint. Consume the request
     exactly once, before a later navigation event could steal focus. *)
  let pending_page = ref None in
  Browser_pane.request_page_focus := (fun leaf ->
    pending_page := Some (leaf, Ui.focused ui);
    host_req_repaint := true);
  (* ---- DOM document events ------------------------------------------

     The app also registers DOM-style listeners through
     Platform.add_event_listener (cmdk shortcuts, editor keys,
     outside-click dismiss, block dnd, ...). Mirror SDL input into the
     same "name\njson" envelopes the bridge uses — platform_event feeds
     them through emit_event's capture -> bubble -> window fan-out.

     Pointer events resolve their target through the same hit test the
     Input.* dispatch uses (deepest node under the cursor, in device
     px). Key events target the open menu, else the focused node — the
     DOM activeElement — like a native host's focus registry. *)
  let json_escape s =
    let b = Buffer.create (String.length s + 8) in
    String.iter
      (fun c ->
         if c = '"' then Buffer.add_string b "\\\""
         else if c = '\\' then Buffer.add_string b "\\\\"
         else if Char.code c < 0x20 then
           Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
         else Buffer.add_char b c)
      s;
    Buffer.contents b
  in
  let jstr s = "\"" ^ json_escape s ^ "\"" in
  let jbool b = if b then "true" else "false" in
  let dom_payload node fields =
    let fields =
      if node > 0 then ("nodeId", string_of_int node) :: fields
      else fields
    in
    "{"
      ^ String.concat ","
          (List.map (fun (k, v) -> jstr k ^ ":" ^ v) fields)
      ^ "}"
  in
  let dom_target node =
    if node > 0 then !Platform.event_target_of node else None
  in
  let dom_event_body ?target_rect node fields =
    let fields =
      match dom_target node with
      | Some target ->
          (* DOM targets are capture-time objects. The platform event queue can
             run after press handlers have already replaced the target, so keep
             the snapshot with the event instead of resolving a live node later. *)
          let target =
            match target, target_rect with
            | Js.Json.JObject props, Some rect ->
                let rect = Host_requests.rect_json ~scale:!scale_cell rect in
                Js.Json.JObject (("rect", Js.Json.of_yojson rect) :: props)
            | _ -> target
          in
          fields @ [ ("target", Js.Json.stringify target) ]
      | None -> fields
    in
    dom_payload node fields
  in
  let emit_dom ?target_rect name node fields =
    let body = dom_event_body ?target_rect node fields in
    dbg "dom %s node=%d %s" name node body;
    Native_embed.platform_event (name ^ "\n" ^ body)
  in
  let editing_editor_node () =
    match Editor_state.editing () with
    | None -> 0
    | Some editing -> (
        match
          List.find_opt
            (fun id ->
              Lui_store.kind store id = "extension:logseq-editor"
              && Lui_store.string_prop store id "block-id" = Some editing.uuid)
            (Lui_store.preorder store)
        with
        | Some id -> id
        | None -> 0)
  in
  let emit_clipboard_paste node clipboard_data =
    (* Focus publication can lag the editing model by a frame after a row
       is created. Clipboard paste is editor semantics, not hit-testing:
       keep the semantic editing target instead of degrading that chord
       into a targetless document paste. *)
    let node = if node <> 0 then node else editing_editor_node () in
    let fields = [ "clipboardData", clipboard_data ] in
    let fields =
      if node > 0 then ("nodeId", Js.Json.JNumber (float_of_int node)) :: fields
      else fields
    in
    let fields = match dom_target node with
      | Some target -> ("target", target) :: fields
      | None -> fields
    in
    (* Clipboard image data stays in-process and out of JSON encoding and logs. *)
    Native_embed.enqueue_platform_event "paste" (Js.Json.JObject fields)
  in
  let dom_root () =
    match Lui_store.root_ids store with
    | id :: _ -> id
    | [] -> 0
  in
  let dom_hit_path ?spatial ~x ~y () =
    let s = !scale_cell in
    let px = x *. s and py = y *. s in
    let spatial = match spatial with Some index -> index | None -> spatial_index_at ~x:px ~y:py in
    hit_path ~spatial store rects ~x:px ~y:py
  in
  let dom_hit ?spatial ~x ~y () =
    match dom_hit_path ?spatial ~x ~y () with
    | id :: _ -> id
    | [] -> dom_root ()
  in
  (* Point queries resolve the surface under the pointer even during capture. *)
  Platform.dom_target_at := (fun x y ->
    match dom_hit_path ~x ~y () with
    | id :: _ -> dom_target id
    | [] -> None);
  Platform.scroll_top_of := (fun identifier ->
    match Lui_store.find_identifier store identifier with
    | Some id ->
        Some (Host_interaction.logical_scroll_offset ~current_scale:!scale_cell
          ~pending_rescale:!previous_scroll_scale (Ui.scroll_offset ui id))
    | None -> None);
  (* Give backdrop presses to the active modal, even with a child popup
     above it. The modal also owns the release so it cannot click through. *)
  let backdrop_pressed = ref false in
  let consume_backdrop_input = function
    | Input.Button_down (x, y, Input.Left, _, _) when Ui.overlay_top ui <> 0 ->
        let backdrop =
          match Lui_overlay.top_scan ~modal_only:true ~fit_hidden:fit_child_hidden
                  store ~open_menu:(Ui.open_menu ui) with
          | Some (modal, _, _)
            when Lui_query.data_attr store modal "data-dismiss-on-backdrop" = Some "true"
                 && (match dom_hit_path ~x ~y () with
                     | target :: _ -> not (Lui_query.in_scope store ~scope:modal target)
                     | [] -> true) ->
              Some modal
          | _ -> None
        in
        backdrop_pressed := Option.is_some backdrop;
        Option.iter (fun modal -> apply_action (Dispatch (Lui_protocol.Dismiss modal))) backdrop;
        !backdrop_pressed
    | Input.Button_up (_, _, Input.Left, _) when !backdrop_pressed ->
        backdrop_pressed := false;
        true
    | _ -> false
  in
  (* DOM `buttons` bitmask: 1 primary, 2 secondary, 4 auxiliary. SDL
     button numbers are 1 left, 2 middle, 3 right while DOM is 0 left,
     1 middle, 2 right — map through Input.mouse_button. *)
  let dom_buttons = ref 0 in
  (* DOM button delivery can be owned by an editor, media control, terminal,
     PDF, webview or another component. Keep the pre-dispatch button mask
     separately so geometry-triggered hover can tell that the physical
     pointer is still captured by any of those owners. *)
  let input_buttons = ref 0 in
  let dom_button_bit (b : Input.mouse_button) =
    match b with
    | Input.Left -> 1
    | Input.Right -> 2
    | Input.Middle -> 4
    | Input.Other n -> 1 lsl (n - 1)
  in
  let note_input_button_state = function
    | Input.Button_down (_, _, button, _, _) ->
        input_buttons := !input_buttons lor dom_button_bit button
    | Input.Button_up (_, _, button, _) ->
        input_buttons := !input_buttons land lnot (dom_button_bit button)
    | _ -> ()
  in
  let dom_down = ref None in
  let dom_down_clicks = ref 0 in
  let cancel_captured_pointer () =
    Option.iter (fun (node, detail) ->
      captured_pointer := None;
      if Lui_store.mem store node then
        apply_action (Dispatch (Lui_protocol.PointerCancel (node, detail))))
      !captured_pointer
  in
  (* Same-hit free moves carry no new information — cap them the way
     native hosts do (~25/s); drags emit every move. *)
  let last_move_emit = ref (0, 0.) in
  let mods_fields (m : Input.mods) =
    [ ("shiftKey", jbool m.Input.shift)
    ; ("metaKey", jbool m.Input.meta)
    ; ("ctrlKey", jbool m.Input.ctrl)
    ; ("altKey", jbool m.Input.alt) ]
  in
  let pointer_fields ~x ~y ~button ~buttons ~mods ~extra =
    [ ("clientX", Native_embed.json_number x)
    ; ("clientY", Native_embed.json_number y)
    ; ("button", string_of_int button)
    ; ("buttons", string_of_int buttons) ]
    @ mods_fields mods @ extra
  in
  let emit_dom_context_menu node ~x ~y ~mods =
    (* Context menu listeners read the hit element's rect during dispatch.
       Attach its painted bounds so that read can complete synchronously. *)
    let target_rect = Rects.get rects node in
    emit_dom ~target_rect "contextmenu" node
      (pointer_fields ~x ~y ~button:(Input.button_to_int Input.Right)
         ~buttons:!dom_buttons ~mods ~extra:[ ("detail", "0") ])
  in
  let has_class = has_class store in
  Platform.center_x := (fun id ->
    let r = shifted_rect id in (r.x +. r.w /. 2.) /. !scale_cell);
  let selected_text ?at ?copy () =
    let at = Option.map (fun (x, y) -> x *. !scale_cell, y *. !scale_cell) at in
    if at = None && Host_terminal.is_terminal store (Ui.focused ui) then
      Host_terminal.selection_text store (Ui.focused ui)
    else Option.bind !read_selection (Text_engine.read_text ?at ?copy text_engine shifted_rect)
  in
  let editor_selection_at ~x ~y =
    let ( let* ) = Option.bind in
    let* env = !Host_requests.env in
    let sink = Ui.focused ui in
    let* bid = Lui_store.string_prop store sink "block-id" in
    let* surface = Lui_store.parent store sink in
    if not (List.mem surface (dom_hit_path ~x ~y ())) then None else
    let* model = Native_embed.editor_model ~sink bid in
    let* (lo, hi) = Edit_model.selection_range model in
    let* ctx = Host_requests.ed_ctx env bid in
    let hit rect =
      Lui_scene.rect_contains rect (x *. !scale_cell -. ctx.ox) (y *. !scale_cell -. ctx.oy)
    in
    if List.exists hit (Host_requests.selection_rects env ctx (lo, hi))
    then Some (sink, bid, String.sub model.source lo (hi - lo))
    else None
  in
  let repaint_selection selection =
    Text_engine.read_nodes selection (fun node ->
      if Lui_store.mem store node then repaint_node node)
  in
  let clear_read_selection () =
    Option.iter (fun selection ->
      read_selection := None;
      repaint_selection selection)
      !read_selection
  in
  Platform.text_selection := (function
    | `At (x,y) -> selected_text ~at:(x,y) ()
    | `Current -> selected_text ()
    | `Copy -> selected_text ~copy:true ());
  Platform.select_all_text := (fun () ->
    Option.iter (fun selection ->
      read_selection := Some (Text_engine.read_select_all selection);
      repaint_selection selection) !read_selection);
  Platform.clear_text_selection := clear_read_selection;
  let title_of_hit node =
    let rec find_title child =
      let id = Lui_store.node_id child in
      if has_class id "block-title-wrap" then Some id
      else List.find_map find_title (Lui_store.children store id)
    in
    let rec title_of_hit id =
      if has_class id "block-title-wrap" then Some id
      else if has_class id "block-head-wrap" then
        List.find_map find_title (Lui_store.children store id)
      else Option.bind (Lui_store.parent store id) title_of_hit
    in
    title_of_hit node
  in
  let click_after_title ~node ~x ~y =
    Option.exists (fun id ->
         let r = shifted_rect id in
         let x = x *. !scale_cell and y = y *. !scale_cell in
         (* A wrapped text node's bounds can cover blank space on a
            shorter row. Use the painted final line for that hit. *)
         match Text_engine.wrapped_title_end_hit text_engine id r
                 ~rect_of:shifted_layout_rect ~x ~y with
         | Some hit -> hit
         | None ->
             (* Native display math can split one source line into
                rendered rows whose trailing space still needs hit testing. *)
             has_class node "block-head-wrap"
             && r.w > 0. && x >= r.x +. r.w && y >= r.y && y < r.y +. r.h
             && not (List.exists
                 (fun child -> Lui_store.kind store (Lui_store.node_id child) = "column")
                 (Lui_store.children store id)))
      (title_of_hit node)
  in
  let on_dom_button_down ~x ~y ~btn ~clicks ~mods =
    let path = dom_hit_path ~x ~y () in
    let node = match path with id :: _ -> id | [] -> dom_root () in
    (* [handle_input] ran first, so the press may already own a scrollbar
       or split. It must not also select content or complete a click. *)
    let host_drag = btn = Input.Left
      && (!scrollbar_drag <> None || Ui.resizing_split ui) in
    if btn = Input.Left && clicks = 1 && mods = Input.mods_none && not host_drag
       && not (List.exists (fun id ->
         Host_interaction.window_control store id || Lui_store.kind store id = "link") path)
    then begin
      let surface =
        if List.exists (fun id -> has_class id "block-content") path then
          List.find_opt (fun id ->
            has_class id "block-title-wrap" || has_class id "block-body") path
        else List.find_opt (fun id -> has_class id "lui-toast-body") path in
      Option.iter (fun id ->
        read_selection := Text_engine.read_press text_engine id shifted_rect
          ~x:(x *. !scale_cell) ~y:(y *. !scale_cell)) surface
    end;
    dom_down := if host_drag then None else Some (btn, node);
    dom_down_clicks := clicks;
    dom_buttons := !dom_buttons lor dom_button_bit btn;
    let button = Input.button_to_int btn in
    let read_hit =
      if btn <> Input.Left || not (Lui_store.mem store node) then []
      else
        let scale = !scale_cell in
        match Host_math.pointer_hit ~store ~rect_of:shifted_rect
          ~text_layout:(fun id text -> Text_engine.text_layout text_engine id (shifted_rect id) text)
          ~scale ~node ~x:(x *. scale) ~y:(y *. scale) with
        | Some { Edit_runs.tex; display; occurrence; count; offset } ->
            [ "mathSourceTex", jstr tex
            ; "mathSourceDisplay", jbool display
            ; "mathSourceOccurrence", string_of_int occurrence
            ; "mathSourceCount", string_of_int count
            ; "mathSourceOffset", string_of_int offset ]
        | None ->
            let source_offset =
              Option.bind (title_of_hit node) (fun title ->
                Text_engine.wrapped_title_text_hit text_engine
                  ~title ~title_rect:(shifted_rect title) ~rect_of:shifted_layout_rect
                  ~node ~rect:(shifted_rect node)
                  ~x:(x *. scale) ~y:(y *. scale)) in
            (match source_offset with
             | Some offset -> [ "readSourceOffset", string_of_int offset ]
             | None -> [])
    in
    emit_dom "mousedown" node
      (pointer_fields ~x ~y ~button ~buttons:!dom_buttons ~mods
         ~extra:(("detail", string_of_int clicks) :: read_hit));
    emit_dom "pointerdown" node
      (pointer_fields ~x ~y ~button ~buttons:!dom_buttons ~mods
         ~extra:(("detail", "0") :: if host_drag then ["hostDrag", "true"] else []))
  in
  let clipboard_default ~block_editor ~target ~windows_clipboard_insert clipboard_action =
    let standalone =
      match clipboard_action with
      | Some action when block_editor && target = Ui.focused ui ->
          Native_embed.standalone_clipboard target action
            ~read:Lui_shell.clipboard_read ~write:Lui_shell.clipboard_write
      | _ -> None
    in
    (match standalone, clipboard_action with
     | Some patches, _ -> apply_patches patches
     | None, Some `Copy ->
         (* Ctrl+Insert at a collapsed caret must not copy a block reference. *)
         if not windows_clipboard_insert ||
            Option.exists (fun editing -> Edit_model.has_selection editing.Editor_state.model)
              (Editor_state.editing ())
         then emit_dom "copy" target []
     | None, Some `Cut -> emit_dom "cut" target []
     | None, Some `Paste ->
         let text =
           Option.value (Lui_shell.clipboard_read ()) ~default:""
         in
         let items = ["text/plain", text] in
         let items = match Lui_shell.clipboard_read_format "text/html" with
           | Some html -> items @ ["text/html", html]
           | None -> items in
         let items = match Lui_shell.clipboard_read_format "application/logseq" with
           | Some logseq -> items @ ["application/logseq", logseq]
           | None -> items in
         if Host_platform.platform_code = 4 && block_editor
         then
           (match Host_requests.linux_clipboard_paths () with
            | [] ->
                let files = Option.to_list (Host_requests.clipboard_image ()) in
                emit_clipboard_paste target (Ui_dom_native.mime_clipboard_data ~files items)
            | paths ->
                Host.enqueue (fun () ->
                  if Option.is_some (Editor_state.editing ()) then
                    Option.iter (fun upload ->
                      Asset_dom.confirm_clipboard_paths ~upload
                        ~prepare:Host_requests.prepare_confirmed_clipboard_file paths)
                      (Editor_actions.capture_asset_upload ())))
         else if Sys.win32 && block_editor then
           (match Host_requests.windows_clipboard_paths () with
            | [] ->
                let files = Option.to_list (Host_requests.clipboard_image ()) in
                emit_clipboard_paste target (Ui_dom_native.mime_clipboard_data ~files items)
            | paths ->
                Host.enqueue (fun () ->
                  if Option.is_some (Editor_state.editing ()) then
                    Option.iter (fun upload ->
                      Asset_dom.confirm_clipboard_paths ~upload
                        ~prepare:Host_requests.prepare_confirmed_clipboard_file paths)
                      (Editor_actions.capture_asset_upload ())))
         else
           let files =
             if Host_platform.is_macos && Option.is_some (Editor_state.editing ())
             then clipboard_files () else []
           in
           emit_clipboard_paste target (Ui_dom_native.mime_clipboard_data ~files items)
     | None, None -> ())
  in
  let run_selection_action scancode ~copy_text ~editor =
    let copy () = ignore (Lui_shell.clipboard_write copy_text) in
    let select_all () = match editor with
      | None -> !Platform.select_all_text ()
      | Some (sink, bid) ->
          apply_patches (Native_embed.update_editor_model ~sink ~typing:false bid Edit_model.select_all) in
    Native_window.selection_action scancode ~copy ~select_all
      ~clipboard:(fun action -> Option.iter (fun (target, _) ->
          clipboard_default ~block_editor:true ~target ~windows_clipboard_insert:false
            (Some action)) editor)
  in
  let pending_selection_menu = ref None in
  let cancel_selection_menu () =
    if Host_platform.cancel_selection_menu () then pending_selection_menu := None
  in
  let poll_selection_menu () =
    match Host_platform.poll_selection_menu () with
    | action when action > 0 ->
        Option.iter
          (fun (copy_text, editor) -> run_selection_action action ~copy_text ~editor)
          !pending_selection_menu;
        pending_selection_menu := None
    | -2 -> pending_selection_menu := None
    | _ -> ()
  in
  let selection_menu ~x ~y ~text ~editor =
    let editing = Option.is_some editor in
    let appkit () =
      let scale = !scale_cell /. !backing_scale in
      if native_text_menu (Sdl.get_window_id !win) (x *. scale) (y *. scale) text ~editing
      then Sdl.Scancode.c else 0 in
    let items = Native_window.selection_items ~editing ~label:I18n.t in
    let copy_text =
      if editing then text
      else Option.value (selected_text ~copy:true ()) ~default:text
    in
    match Host_platform.start_selection_menu ~appkit items with
    | Host_platform.Selection_menu_unavailable -> false
    | Host_platform.Selection_menu_started ->
        pending_selection_menu := Some (copy_text, editor);
        true
    | Host_platform.Selection_menu_chosen scancode ->
        run_selection_action scancode ~copy_text ~editor;
        true
  in
  let on_dom_button_up ~x ~y ~btn ~mods =
    if btn = Input.Left then cancel_captured_pointer ();
    let node = dom_hit ~x ~y () in
    dom_buttons := !dom_buttons land lnot (dom_button_bit btn);
    let button = Input.button_to_int btn in
    let fields ~detail =
      pointer_fields ~x ~y ~button ~buttons:!dom_buttons ~mods
        ~extra:[ ("detail", string_of_int detail) ]
    in
    (* DOM order: mouseup, pointerup, then click *)
    emit_dom "mouseup" node (fields ~detail:1);
    emit_dom "pointerup" node (fields ~detail:0);
    (match btn with
     | Input.Left ->
       if node <> 0 && !dom_down = Some (btn, node) then begin
         let clicks = max 1 !dom_down_clicks in
         let title_end =
           if click_after_title ~node ~x ~y then [ "afterBlockTitle", "true" ] else []
         in
         emit_dom "click" node (fields ~detail:clicks @ title_end);
         if clicks >= 2 then emit_dom "dblclick" node (fields ~detail:clicks)
       end
     | Input.Middle when node <> 0 && !dom_down = Some (btn, node) ->
         emit_dom "auxclick" node (fields ~detail:1)
     | Input.Right ->
         let handled = match selected_text ~at:(x, y) () with
           | Some text -> selection_menu ~x ~y ~text ~editor:None
           | None ->
               clear_read_selection ();
               Option.exists (fun (sink, bid, text) ->
                 selection_menu ~x ~y ~text ~editor:(Some (sink, bid)))
                 (editor_selection_at ~x ~y) in
         if not handled then emit_dom_context_menu node ~x ~y ~mods
     | _ -> ());
    dom_down := None;
    dom_down_clicks := 0
  in
  (* Mouse cursor: SDL never sets one, so the window inherited the X
     root cursor (a black "X" on bare X servers) and showed no I-beam
     over text or hand over links. Resolve the CSS-ish [cursor] prop
     up the hovered path (editor sinks and text inputs read as text). *)
  let cursor_cache = Hashtbl.create 8 in
  let current_cursor = ref "" in
  (* The reference mark-map pen cursor. Lui_svg rasterizes the exact SVG;
     SDL owns the platform color cursor. The surface stays cached with the
     cursor because SDL does not specify copy semantics across backends. *)
  let pencil_svg = {|<svg t='1664251073231' class='icon' viewBox='0 0 1024 1024' version='1.1' xmlns='http://www.w3.org/2000/svg' p-id='9380' width='16' height='16'><path d='M508.202667 270.08l245.76 245.76-337.066667 337.493333a107.562667 107.562667 0 0 1-57.6 29.866667l-202.24 33.706667a41.386667 41.386667 0 0 1-7.253333 0.426666 43.392 43.392 0 0 1-30.293334-12.8 43.861333 43.861333 0 0 1-12.373333-37.546666l33.706667-202.24A107.562667 107.562667 0 0 1 170.666667 607.146667zM866.133333 157.866667a173.056 173.056 0 0 0-245.76 0l-51.626666 51.626666 245.76 245.76 51.626666-51.626666a173.056 173.056 0 0 0 0-245.76z' fill='#41416E' p-id='9381'></path></svg>|} in
  let pencil_cursor_cache = ref None in
  let create_pencil_cursor () =
    let size = 16 in
    match Lui_svg.parse pencil_svg with
    | Error _ -> None
    | Ok doc -> (
      let bgra = Lui_svg.rasterize doc ~w:size ~h:size in
      let format = Sdl3.T.pixel_format_to_enum Sdl3.T.PIXELFORMAT_RGBA32 in
      match Sdl3.Sdl.Surface.create size size format with
      | Error _ -> None
      | Ok surface -> (
        let pixels = Sdl3.Sdl.Surface.get_pixels_ba surface in
        for index = 0 to (size * size) - 1 do
          let at = index * 4 in
          let byte offset = Char.code (Bytes.get bgra (at + offset)) in
          let blue = byte 0 and green = byte 1 and red = byte 2 and alpha = byte 3 in
          let unpremultiply value =
            if alpha = 0 then 0 else min 255 (((value * 255) + (alpha / 2)) / alpha)
          in
          Bigarray.Array1.set pixels at (unpremultiply red);
          Bigarray.Array1.set pixels (at + 1) (unpremultiply green);
          Bigarray.Array1.set pixels (at + 2) (unpremultiply blue);
          Bigarray.Array1.set pixels (at + 3) alpha
        done;
        match Sdl3.Sdl.Cursor.create_color surface 0 12 with
        | Ok cursor -> Some (cursor, surface)
        | Error _ ->
            Sdl3.Sdl.Surface.destroy surface;
            None))
  in
  let pencil_cursor () =
    match !pencil_cursor_cache with
    | Some (cursor, _) -> Some cursor
    | None -> (
      match create_pencil_cursor () with
      | Some (cursor, surface) ->
          pencil_cursor_cache := Some (cursor, surface);
          Some cursor
      | None -> None)
  in
  let sys_cursor name =
    if name = "pencil" then pencil_cursor ()
    else match Hashtbl.find_opt cursor_cache name with
    | Some c -> Some c
    | None ->
      let kind =
        match name with
        | "pointer" -> Sdl3.T.SYSTEM_CURSOR_POINTER
        | "text" -> Sdl.System_cursor.ibeam
        | "not-allowed" -> Sdl.System_cursor.no
        | "wait" | "progress" -> Sdl.System_cursor.waitarrow
        | "col-resize" | "ew-resize" -> Sdl.System_cursor.sizewe
        | "e-resize" -> Sdl3.T.SYSTEM_CURSOR_E_RESIZE
        | "row-resize" | "ns-resize" -> Sdl.System_cursor.sizens
        | "move" | "grab" | "grabbing" -> Sdl.System_cursor.sizeall
        | _ -> Sdl.System_cursor.arrow
      in
      (match Sdl.create_system_cursor kind with
       | Ok c -> Hashtbl.replace cursor_cache name c; Some c
       | Error _ -> None)
  in
  let cursor_shift () = (Native_window.current_modifiers input_state).Input.shift in
  let cursor_for node =
    Host_interaction.pointer_cursor ~shift:(cursor_shift ()) ui store rects node
  in
  let update_cursor node =
    let name = cursor_for node in
    if name <> !current_cursor then begin
      current_cursor := name;
      match sys_cursor name with
      | Some c -> Sdl.set_cursor c
      | None -> ()
    end
  in
  ignore (sys_cursor "default" |> Option.map (fun c -> Sdl.set_cursor c));
  (* Cursor changes only on the next motion. A modal (search) that
     closes under a still pointer otherwise leaves the I-beam stuck
     until the mouse moves. Re-hit after each layout. *)
  (* Geometry refresh must use the physical window point with the conversion
     ratio current at that frame. Layout coordinates captured before a zoom or
     display-scale change would silently hit-test to its right/below. Edge
     scroll re-enters DOM motion with logical coordinates, so only genuine
     window motion updates this cache. *)
  let last_window_ptr : (float * float) option ref = ref None in
  let note_window_motion x y = last_window_ptr := Some (x, y) in
  let previous_cursor_query = ref None in
  let hover_hit_epoch = ref (-1) in
  let hover_rehit_idle () =
    !input_buttons = 0 && !dom_buttons = 0 && Ui.pressed ui = 0
    && Option.is_none !captured_pointer && Option.is_none !scrollbar_drag
    && Option.is_none editor_pointer.drag
    && not (Ui.drag_active ui) && not (Ui.resizing_split ui)
  in
  let refresh_cursor () =
    match !last_window_ptr with
    | Some (window_x, window_y) ->
      let x = window_to_layout window_x and y = window_to_layout window_y in
      let query = x, y, !scale_cell, !hit_epoch, Lui_store.revision store,
        Ui.resizing_split ui, cursor_shift () in
      if !previous_cursor_query <> Some query then begin
        previous_cursor_query := Some query;
        let spatial = spatial_index_at ~x:(x *. !scale_cell) ~y:(y *. !scale_cell) in
        let target = dom_hit ~spatial ~x ~y () in
        update_cursor target
      end;
      (* Hover follows geometry, not only hardware motion: closing a tab or
         scrolling can move another target under a stationary pointer. Re-enter
         the logical move path once for each published hit epoch. This is not a
         DOM mousemove, and it stays pending while a button, drag, selection,
         capture or split owns the pointer. *)
      if !hover_hit_epoch <> !hit_epoch && hover_rehit_idle () then begin
        hover_hit_epoch := !hit_epoch;
        apply_actions (handle_input (Input.Move (x, y)))
      end
    | None -> ()
  in
  let on_dom_motion ~x ~y ~rx ~ry ~mods =
    let node = dom_hit ~x ~y () in
    Option.iter (fun (captured, _) ->
      if Lui_store.mem store captured && pointer_capture_enabled captured then begin
        let modifiers : Lui_input.mods =
          { ctrl = mods.Input.ctrl; shift = mods.shift; alt = mods.alt; meta = mods.meta } in
        let detail = Lui_query.detail_of store captured x y modifiers 0 in
        captured_pointer := Some (captured, detail);
        apply_action (Dispatch (Lui_protocol.PointerMove (captured, detail)))
      end else cancel_captured_pointer ())
      !captured_pointer;
    if !dom_buttons land 1 <> 0 then
      Option.iter (fun selection ->
        let next = Text_engine.read_move text_engine shifted_rect selection
          ~x:(x *. !scale_cell) ~y:(y *. !scale_cell) in
        if next <> !read_selection then begin
          read_selection := next;
          repaint_selection selection
        end) !read_selection;
    update_cursor node;
    let now = Unix.gettimeofday () in
    let last_node, last_t = !last_move_emit in
    let skip =
      !dom_buttons = 0 && last_node = node && now -. last_t < 0.04
    in
    if not skip then begin
      last_move_emit := (node, now);
      let base =
        [ ("clientX", Js.Json.JNumber x)
        ; ("clientY", Js.Json.JNumber y)
        ; ("button", Js.Json.JNumber 0.)
        ; ("buttons", Js.Json.JNumber (float_of_int !dom_buttons))
        ; ("shiftKey", Js.Json.JBoolean mods.Input.shift)
        ; ("metaKey", Js.Json.JBoolean mods.Input.meta)
        ; ("ctrlKey", Js.Json.JBoolean mods.Input.ctrl)
        ; ("altKey", Js.Json.JBoolean mods.Input.alt)
        ; ("movementX", Js.Json.JNumber rx)
        ; ("movementY", Js.Json.JNumber ry) ]
      in
      let fields =
        if node > 0 then ("nodeId", Js.Json.JNumber (float_of_int node)) :: base
        else base
      in
      let fields =
        match dom_target node with
        | Some target -> fields @ [ ("target", target) ]
        | None -> fields
      in
      let payload = Js.Json.JObject fields in
      Native_embed.enqueue_platform_event "mousemove" payload;
      Native_embed.enqueue_platform_event "pointermove" payload
    end
  in
  (* DOM KeyboardEvent.key/code for SDL scancodes. `key` is the
     unshifted name — letters stay lowercase under Shift while the
     produced glyph goes to `keyChar`; `code` is the physical position
     name. Same contract native hosts emit. *)
  let named_dom_key = function
    | 57 -> "CapsLock"
    | n when n >= 58 && n <= 69 -> "F" ^ string_of_int (n - 57)
    | 70 -> "PrintScreen"
    | 71 -> "ScrollLock"
    | 72 -> "Pause"
    | 73 -> "Insert"
    | 83 -> "NumLock"
    | 101 -> "ContextMenu"
    | 102 -> "Power"
    | 224 | 228 -> "Control"
    | 225 | 229 -> "Shift"
    | 226 | 230 -> "Alt"
    | 227 | 231 -> "Meta"
    | n -> Sdl.get_scancode_name n
  in
  (* SDL scancode -> unshifted char for punctuation and keypad keys;
     char_of_scancode only covers letters and top-row digits. *)
  let punct_char = function
    | 45 -> Some '-'
    | 46 -> Some '='
    | 47 -> Some '['
    | 48 -> Some ']'
    | 49 | 100 -> Some '\\'
    | 50 -> Some '#'
    | 51 -> Some ';'
    | 52 -> Some '\''
    | 53 -> Some '`'
    | 54 -> Some ','
    | 55 -> Some '.'
    | 56 | 84 -> Some '/'
    | 85 -> Some '*'
    | 86 -> Some '-'
    | 87 -> Some '+'
    | 99 -> Some '.'
    | n when n >= 89 && n <= 97 ->
      Some (Char.chr (Char.code '1' + n - 89))
    | 98 -> Some '0'
    | _ -> None
  in
  let unshifted_char sc =
    match Input.char_of_scancode sc with
    | Some _ as r -> r
    | None -> punct_char sc
  in
  (* US-layout shift pairs for `keyChar`; non-paired chars return
     themselves. *)
  let shift_glyph = function
    | '1' -> '!' | '2' -> '@' | '3' -> '#' | '4' -> '$' | '5' -> '%'
    | '6' -> '^' | '7' -> '&' | '8' -> '*' | '9' -> '(' | '0' -> ')'
    | '-' -> '_' | '=' -> '+' | '[' -> '{' | ']' -> '}' | '\\' -> '|'
    | ';' -> ':' | '\'' -> '"' | '`' -> '~' | ',' -> '<' | '.' -> '>'
    | '/' -> '?' | '#' -> '~' | c -> c
  in
  let dom_key sc =
    match Input.key_of_sdl_scancode sc with
    | Input.Return -> "Enter"
    | Input.Escape -> "Escape"
    | Input.Backspace -> "Backspace"
    | Input.Delete -> "Delete"
    | Input.Tab -> "Tab"
    | Input.Space -> " "
    | Input.Arrow_left -> "ArrowLeft"
    | Input.Arrow_right -> "ArrowRight"
    | Input.Arrow_up -> "ArrowUp"
    | Input.Arrow_down -> "ArrowDown"
    | Input.Home -> "Home"
    | Input.End -> "End"
    | Input.Page_up -> "PageUp"
    | Input.Page_down -> "PageDown"
    | Input.Other _ -> (
        match unshifted_char sc with
        | Some c -> String.make 1 c
        | None -> named_dom_key sc)
  in
  let focus_browser_control id =
    Ui.set_focused ~kbd:true ui store id;
    if Ui.focused ui <> id then false else begin
      apply_action (Focus_changed id);
      apply_actions (Ui.store_changed ui store);
      true
    end
  in
  let focus_address leaf =
    Option.exists (fun id ->
      focus_browser_control id && begin
        apply_actions (Ui.set_selection ui store id ~anchor:0 ~caret:(String.length (Ui.shadow ui)));
        true
      end) (browser_control leaf "address")
  in
  let focus_navigation_button leaf ~focused ~backwards =
    let buttons = List.filter_map (browser_control leaf) ["back"; "forward"; "reload"]
      |> List.filter (Lui_query.node_enabled store) in
    let order = if backwards then List.rev buttons else buttons in
    let rec next = function
      | current :: id :: _ when current = focused -> Some id
      | _ :: rest -> next rest
      | [] -> List.nth_opt order 0
    in
    Option.exists focus_browser_control (next order)
  in
  let before_page leaf =
    match browser_control leaf "retry" with
    | Some retry -> focus_browser_control retry
    | None -> focus_address leaf
  in
  let browser_key ~injected input =
    match input with
    | Some (Input.Key_down (key, mods, _))
      when not mods.alt && Ui.overlay_top ui = 0 && Ui.open_menu ui = 0
        && not (Keyboard_capture.active ()) && Ui.marked ui = "" ->
      let focused = Ui.focused ui in
      let control = browser_part focused in
      let page = match webviews.focused with
        | Some state when focused = 0 -> Option.map snd state.browser_token
        | _ -> None in
      (match key, control with
       | Input.Other sc, _ when not mods.shift && dom_key sc = "l" &&
           (if Host_platform.is_macos then mods.meta && not mods.ctrl else mods.ctrl && not mods.meta) ->
         (match control, page with
          | Some (leaf, _), _ | _, Some leaf -> focus_address leaf
          | None, None when focused = 0 && not (Host_webviews.has_keyboard_focus webviews) ->
            Option.exists (fun st ->
              let leaf = Layout_state.leaf_of_focus st in
              Option.is_some (browser_control leaf "retry") && focus_address leaf)
              !Layout_state.st_ref
          | _ -> false)
       | _ when mods.meta || mods.ctrl -> false
       | Input.Escape, Some (leaf, "address") when not mods.shift ->
         if not (focus_page leaf) then begin
           (* With no document, restore the empty field and keep editing. *)
           Option.iter (fun row -> apply_action (Dispatch (FocusWithinChanged (row, true)))) !address_focus;
           apply_actions (Ui.store_changed ui store)
         end;
         true
       | Input.Tab, None when mods.shift ->
         (injected || not Host_platform.is_macos) && Option.exists before_page page
       | Input.Tab, Some (leaf, "retry") ->
         if mods.shift then focus_address leaf else focus_page leaf
       | Input.Tab, Some (leaf, "address") ->
         if mods.shift then focus_navigation_button leaf ~focused ~backwards:false
         else (match browser_control leaf "retry" with
           | Some retry -> focus_browser_control retry
           | None -> focus_page leaf)
       | Input.Tab, Some (leaf, ("back" | "forward" | "reload")) when not mods.shift ->
         focus_address leaf
       | (Input.Arrow_left | Arrow_right), Some (leaf, ("back" | "forward" | "reload"))
           when not mods.shift ->
         focus_navigation_button leaf ~focused ~backwards:(key = Input.Arrow_left)
       | _ -> false)
    | _ -> false
  in
  let dom_code sc =
    match sc with
    | 40 -> "Enter"
    | 88 -> "NumpadEnter"
    | n when n >= 4 && n <= 29 ->
      "Key" ^ String.make 1 (Char.chr (Char.code 'A' + n - 4))
    | n when n >= 30 && n <= 38 ->
      "Digit" ^ String.make 1 (Char.chr (Char.code '1' + n - 30))
    | 39 -> "Digit0"
    | 41 -> "Escape" | 42 -> "Backspace" | 43 -> "Tab" | 44 -> "Space"
    | 45 -> "Minus" | 46 -> "Equal" | 47 -> "BracketLeft"
    | 48 -> "BracketRight" | 49 -> "Backslash" | 50 -> "IntlHash"
    | 51 -> "Semicolon" | 52 -> "Quote" | 53 -> "Backquote"
    | 54 -> "Comma" | 55 -> "Period" | 56 -> "Slash"
    | 57 -> "CapsLock"
    | n when n >= 58 && n <= 69 -> "F" ^ string_of_int (n - 57)
    | 70 -> "PrintScreen" | 71 -> "ScrollLock" | 72 -> "Pause"
    | 73 -> "Insert"
    | 74 -> "Home" | 75 -> "PageUp" | 76 -> "Delete" | 77 -> "End"
    | 78 -> "PageDown"
    | 79 -> "ArrowRight" | 80 -> "ArrowLeft" | 81 -> "ArrowDown"
    | 82 -> "ArrowUp"
    | 83 -> "NumLock"
    | 84 -> "NumpadDivide" | 85 -> "NumpadMultiply"
    | 86 -> "NumpadSubtract" | 87 -> "NumpadAdd" | 99 -> "NumpadDecimal"
    | n when n >= 89 && n <= 98 ->
      "Numpad" ^ string_of_int ((n - 88) mod 10)
    | 100 -> "IntlBackslash" | 101 -> "ContextMenu" | 102 -> "Power"
    | 224 -> "ControlLeft" | 225 -> "ShiftLeft" | 226 -> "AltLeft"
    | 227 -> "MetaLeft"
    | 228 -> "ControlRight" | 229 -> "ShiftRight" | 230 -> "AltRight"
    | 231 -> "MetaRight"
    | n -> Sdl.get_scancode_name n
  in
  let dom_keychar ~shift sc =
    match Input.key_of_sdl_scancode sc with
    | Input.Space -> Some " "
    | Input.Other _ -> (
        match unshifted_char sc with
        | Some c ->
          let c =
            if shift then
              match c with
              | 'a' .. 'z' -> Char.uppercase_ascii c
              | c -> shift_glyph c
            else c
          in
          Some (String.make 1 c)
        | None -> None)
    | _ -> None
  in
  let contains_sub haystack needle =
    let n = String.length needle in
    let rec at i =
      i + n <= String.length haystack
      && (String.sub haystack i n = needle || at (i + 1))
    in
    n = 0 || at 0
  in
  let starts_with s prefix =
    let n = String.length prefix in
    String.length s >= n && String.sub s 0 n = prefix
  in
  let rec in_property_submenu ?(depth = 0) node =
    node <> 0 && depth <= 64
    &&
    (match Lui_store.string_prop store node "style-class" with
     | Some cls when contains_sub cls "ls-property-dropdown" -> true
     | _ ->
         (match Lui_store.string_prop store node "accessibility-identifier" with
          | Some id when starts_with id "property-submenu-" -> true
          | _ ->
              (match Lui_store.parent store node with
               | Some parent -> in_property_submenu ~depth:(depth + 1) parent
               | None -> false)))
  in
  let rec in_block_context_menu ?(depth = 0) node =
    node <> 0 && depth <= 64
    &&
    (match Lui_store.string_prop store node "accessibility-identifier" with
     | Some ("block-context-menu" | "block-context-submenu") -> true
     | _ when Lui_query.data_attr store node "data-popup-owner"
              = Some "block-context-menu" -> true
     | _ ->
         (match Lui_store.parent store node with
          | Some parent -> in_block_context_menu ~depth:(depth + 1) parent
          | None -> false))
  in
  let is_cmdk_overlay node =
    Lui_store.string_prop store node "style-class" = Some "ls-dialog-cmdk"
  in
  let cmdk_activation key =
    (key = Input.Return || key = Input.Escape)
    && is_cmdk_overlay (Ui.overlay_top ui)
  in
  let dom_key_target () =
    let menu = Ui.open_menu ui in
    let overlay = Ui.overlay_top ui in
    let focused = Ui.focused ui in
    if focused <> 0 && overlay <> 0
       && text_entry (Lui_store.kind store focused)
       && (focused = overlay || Lui_query.is_desc store focused overlay)
    then focused
    else if menu <> 0 then menu
    else if in_block_context_menu overlay then overlay
    else if is_cmdk_overlay overlay
            && focused <> overlay && not (Lui_query.is_desc store focused overlay)
    then overlay
    else focused
  in
  let block_context_menu_key_target () =
    in_block_context_menu (dom_key_target ())
    || in_block_context_menu (Ui.overlay_top ui)
  in
  let drain_keydown_focus ~menu_owned key =
    (* Keyboard dismissal should restore the visible focus cue as well
       as the element that launched the menu. *)
    let keyboard_focus = menu_owned && (key = Input.Escape || key = Input.Tab) in
    Host_requests.drain_dom_focus ~keyboard_focus ()
  in
  let property_submenu_key_target () =
    in_property_submenu (dom_key_target ())
    || in_property_submenu (Ui.overlay_top ui)
  in
  let block_context_menu_editable_focus () =
    block_context_menu_key_target ()
    &&
    match Lui_store.kind store (Ui.focused ui) with
    | "input" | "textarea" | "search-field" -> true
    | _ -> false
  in
  let focused_editor_escape key mods =
    let overlay = Ui.overlay_top ui in
    let focused = Ui.focused ui in
    key = Input.Escape && Ui.open_menu ui = 0
    && not (mods.Input.ctrl || mods.meta || mods.alt || mods.shift)
    && Lui_store.kind store focused = "extension:logseq-editor"
    && (overlay = 0 || Lui_query.is_desc store focused overlay)
  in
  let sidebar_search_keydown key mods =
    Ui.overlay_top ui = 0 && Ui.open_menu ui = 0
    && (match Lui_store.string_prop store (Ui.focused ui) "style-class" with
        | Some "cp__cmdk-search-input" ->
          (match key with
           | Input.Return | Input.Escape | Input.Arrow_up | Input.Arrow_down -> true
           | Input.Other sc ->
             (match dom_key sc with
              | "n" | "p" -> mods.Input.ctrl
              | "c" | "o" -> if Host_platform.is_macos then mods.Input.meta else mods.Input.ctrl
              | _ -> false)
           | _ -> false)
        | Some "cp__cmdk-search-only-clear" -> key = Input.Return
        | _ -> false)
  in
  let search_field_key key mods =
    match key with
    | Input.Escape | Input.Return | Input.Arrow_up | Input.Arrow_down
    | Input.Arrow_left | Input.Arrow_right ->
        (match Lui_query.data_attr store (dom_key_target ()) "data-search-keys" with
         | Some "escape" -> key = Input.Escape
         | Some "escape-enter" -> key = Input.Escape || key = Input.Return
         | Some "grid" -> key <> Input.Escape &&
             not (mods.Input.ctrl || mods.meta || mods.alt || mods.shift)
         | _ -> false)
    | _ -> false
  in
  let rec in_handbook_popup ?(depth = 0) node =
    node <> 0 && depth <= 64
    &&
    (match Lui_store.string_prop store node "style-class" with
     | Some "cp__handbooks-popup" -> true
     | _ ->
         (match Lui_store.parent store node with
          | Some parent -> in_handbook_popup ~depth:(depth + 1) parent
          | None -> false))
  in
  let handbook_escape key =
    key = Input.Escape && in_handbook_popup (dom_key_target ())
  in
  let move_block_key key mods =
    match key with
    | Input.Arrow_up | Input.Arrow_down ->
        Native_embed.with_entry_lock (fun () ->
          Editor_keys.move_block_chord
            ~key:(if key = Input.Arrow_up then "ArrowUp" else "ArrowDown")
            ~meta:mods.Input.meta ~ctrl:mods.Input.ctrl
            ~shift:mods.Input.shift ~alt:mods.Input.alt)
    | _ -> false
  in
  let focus_in_main_surface () =
    match Ui.focused ui with
    | 0 -> true
    | focused ->
        let rec up node depth =
          node <> 0 && depth <= 64
          && (Lui_store.string_prop store node "accessibility-identifier"
              = Some "main-content-container"
              ||
              (match Lui_store.parent store node with
               | Some parent -> up parent (depth + 1)
               | None -> false))
        in
        up focused 0
  in
  let shared_keydown_first key mods =
    if Keyboard_capture.active ()
       || (current_ime ()).Lui_ime.marked_text <> ""
    then false
    (* Cmd+K handles result navigation, activation and Escape before the
       native search field and dialog defaults. Keymap search and Handbook
       panel targets own staged Escape in their shared handlers before the
       native input or overlay default. *)
    else if Host_terminal.is_terminal store (Ui.focused ui)
            && Ui.open_menu ui = 0 && Ui.overlay_top ui = 0
            && not (mods.Input.meta || (mods.ctrl && mods.alt) || (mods.ctrl && key = Input.Tab))
    then false
    else if cmdk_activation key || sidebar_search_keydown key mods
            || focused_editor_escape key mods || search_field_key key mods
            || handbook_escape key || move_block_key key mods then true
    else if Shortcut_key.context_menu
      ~key:(match key with Input.Other code -> dom_key code | _ -> "")
      ~alt:mods.Input.alt ~shift:mods.Input.shift ~meta:mods.Input.meta ~ctrl:mods.Input.ctrl
    then true
    (* Give the configured tab shortcuts a chance to prevent native focus traversal. *)
    else if key = Input.Tab && mods.Input.ctrl && not (mods.Input.alt || mods.Input.meta)
    then not (Settings_window.is_child || capture_window) && Ui.overlay_top ui = 0
         && Native_embed.with_entry_lock (fun () ->
           Editor_keys.modified_tab_chord ~shift:mods.Input.shift)
    else if (key = Input.Arrow_left || key = Input.Arrow_right) && mods.Input.alt
            && (if Host_platform.is_macos then mods.meta else mods.ctrl) then true
    else if mods.Input.ctrl || mods.Input.meta || mods.Input.alt
       || block_context_menu_editable_focus ()
    then false
    else
      match key with
      | Input.Tab ->
        (* Outliner Tab shortcuts can prevent focus traversal. The
           selection action bar is document chrome rather than a modal
           overlay, so it keeps the outliner binding; other overlays keep
           their own focus order, and the custom block context menu owns
           Tab itself in every case. *)
        block_context_menu_key_target ()
        || (not (Text_engine.is_code_editor store (Ui.focused ui))
            && (Ui.overlay_top ui = 0 || selection_bar_owns_tab key mods))
      | Input.Arrow_left | Input.Arrow_right ->
        (* Horizontal submenu navigation belongs to the shared menu state;
           keep vertical movement on the native focus machine so closed-menu
           focus acquisition is unchanged. *)
        block_context_menu_key_target () || property_submenu_key_target ()
      | Input.Arrow_up | Input.Arrow_down
        when not (Host_pdf_viewer.owns_scroll_keys store)
             && Host_interaction.outliner_vertical_key_first
             ~menu_open:(Ui.open_menu ui <> 0)
             ~overlay_open:(Ui.overlay_top ui <> 0)
             ~selection_bar_chrome:(selection_bar_chrome_active ())
             ~selection_active:(Editor_state.selection_active ())
             ~initial_selection_available:(not (Editor_state.selection_active ())
               && Editor_actions.initial_selection_available ())
             ~focused_in_main:(focus_in_main_surface ()) ->
        (* Fold controls are list items. Let the outliner consume the arrow
           before native list navigation scrolls to an unrelated control. *)
        true
      | Input.Arrow_up
      | Input.Arrow_down | Input.Home | Input.End | Input.Return
      | Input.Space | Input.Escape ->
        (* Logseq's custom context menu has nested submenu state that the
           generic native menu gesture machine cannot know. Give the shared
           DOM keydown first chance so cm.highlighted remains the single
           semantic source instead of the parallel native gesture row. *)
        block_context_menu_key_target ()
      | _ -> false
  in
  let vertically_scrollable id = Ui.scrollable store id && Ui.scroll_cap ui id > 0. in
  let rec vertical_scroll_ancestor id =
    match Lui_store.parent store id with
    | Some parent when vertically_scrollable parent -> parent
    | Some parent -> vertical_scroll_ancestor parent
    | None -> 0
  in
  let scroll_by_key scroll step =
    if scroll <> 0 then begin
      let target = Host_interaction.navigation_offset step
        ~offset:(Ui.scroll_offset ui scroll) ~cap:(Ui.scroll_cap ui scroll)
        ~height:(Rects.get rects scroll).Lui_scene.h ~scale:!scale_cell in
      apply_actions (Ui.scroll_to ui store scroll target)
    end
  in
  let on_dom_key ?(before_default = false) ?(keycode = 0) ?(modified_keycode = 0) ~down ~scancode ~keymod ~repeat () =
    let key = Input.key_of_sdl_scancode scancode in
    if down && key = Input.Escape then cancel_captured_pointer ();
    if not down && Hashtbl.mem overlay_key_releases key then
      Hashtbl.remove overlay_key_releases key
    else if before_default && repeat && Hashtbl.mem overlay_key_releases key then
      on_component_input ()
    else
    let recording = Keyboard_capture.active () in
    let mods = mods_of_keymod keymod in
    let target = dom_key_target () in
    let overlay = Ui.overlay_top ui in
    let target = match key with
      | Input.Arrow_left | Arrow_right | Arrow_up | Arrow_down | Home | End | Page_up | Page_down
        when overlay <> 0 && Ui.open_menu ui = 0 && not (selection_bar_chrome_active ())
          && not (Lui_query.in_scope store ~scope:overlay target) -> overlay
      | _ -> target in
    let primary_shortcut =
      if Host_platform.is_macos then mods.Input.meta && not mods.Input.ctrl
      else mods.Input.ctrl && not mods.Input.meta
    in
    let zoom_key =
      (* macOS menu key equivalents already dispatch Zoom In/Out/Reset. *)
      if (not Host_platform.is_macos) && primary_shortcut && not mods.Input.alt then
        (* SDL keycodes follow the active keyboard layout; scancodes remain the
           fallback for keypad keys and synthetic events without a keycode. *)
        let zoom_of_keycode = function
          | 43 (* '+' *) | 61 (* '=' *) -> Some `In
          | 45 (* '-' *) -> Some `Out
          | 48 (* '0' *) -> Some `Reset
          | _ -> None
        in
        (match zoom_of_keycode modified_keycode with
         | Some direction -> Some direction
         | None ->
             (match zoom_of_keycode keycode with
              | Some direction -> Some direction
              | None ->
                  (match dom_key scancode with
                   | "=" | "+" -> Some `In
                   | "-" -> Some `Out
                   | "0" -> Some `Reset
                   | _ -> None)))
      else None
    in
    (match zoom_key with
     | Some direction when not recording ->
         if down && not repeat then apply_content_zoom direction
     | _ ->
    let key_name = dom_key (Native_window.shortcut_scancode ~mac:Host_platform.is_macos ~scancode
      ~keycode ~modified_keycode ~keymod) in
    let query_selection =
      if key_name = "c" && target = Ui.focused ui
         && Lui_store.string_prop store target "style-class" = Some "cp__cmdk-search-input"
         && Ui.sel_anchor ui <> Ui.caret ui
      then [ "queryTextSelected", "true" ] else [] in
    dbg "dom key down=%b key=%s target=%d identifier=%s" down key_name target
      (Option.value (Lui_store.string_prop store target "accessibility-identifier") ~default:"-");
    let fields =
      [ ("key", jstr key_name)
      ; ("code", jstr (dom_code scancode))
      ; ("repeat", jbool repeat) ]
      @ (match dom_keychar ~shift:mods.Input.shift scancode with
         | Some kc -> [ ("keyChar", jstr kc) ]
         | None -> [])
      @ mods_fields mods
      @ query_selection
    in
    let block_editor =
      target <> 0 && Lui_store.kind store target = "extension:logseq-editor"
    in
    let windows_clipboard_insert =
      Sys.win32 && block_editor && key_name = "Insert"
    in
    let windows_shift_delete =
      Sys.win32 && down && not recording && block_editor && key = Input.Delete
      && mods.Input.shift && not (mods.Input.ctrl || mods.Input.meta || mods.Input.alt)
      && (current_ime ()).Lui_ime.marked_text = ""
    in
    let clipboard_action =
      if not down || recording || repeat || mods.Input.alt then None
      else if primary_shortcut && not mods.Input.shift then
        match key_name with
        | "c" -> Some `Copy
        | "x" -> Some `Cut
        | "v" -> Some `Paste
        | "Insert" when windows_clipboard_insert -> Some `Copy
        | _ -> None
      else if windows_clipboard_insert && mods.Input.shift
              && not (mods.Input.ctrl || mods.Input.meta)
      then Some `Paste
      else if windows_shift_delete then Some `Cut
      else None
    in
    (* A bound copy/cut command may already claim the clipboard on keydown.
       A second Wayland selection write with its serial can lose the offer. *)
    let check_clipboard_keydown =
      match clipboard_action with
      | Some (`Copy | `Cut) -> Native_window.is_wayland ()
      | _ -> false
    in
    let activate_external_link =
      Sys.win32 && down && not (before_default || repeat || recording)
      && key = Input.Return
      && not (mods.Input.ctrl || mods.meta || mods.alt || mods.shift)
      && target = Ui.focused ui && Lui_store.kind store target = "link"
      && not (Lui_store.bool_prop store target "press-enabled")
      && Ui.accepts_accessibility_input ui store target
      && Option.exists (fun url ->
           let url = String.lowercase_ascii url in
           String.starts_with ~prefix:"https://" url || String.starts_with ~prefix:"http://" url)
           (Lui_store.string_prop store target "url")
    in
    begin
      let prevented = if clipboard_action = Some `Copy && Host_interaction.read_copy_allowed
                              ~target:(Lui_store.kind store target)
                              ~focused:(Lui_store.kind store (Ui.focused ui))
                         && Option.fold ~none:false ~some:Lui_shell.clipboard_write (selected_text ~copy:true ())
      then true
      else if down && not recording && block_editor && not windows_shift_delete
      then begin
        (* Dispatch Escape before the native default clears focus or
           dismisses a dialog. Keep repeats with the original editor. *)
        if before_default && focused_editor_escape key mods then
          Hashtbl.replace overlay_key_releases key ();
        dbg "editor key %s" key_name;
        (* The Windows text-editing default for Alt+Backspace is Undo.
           Keep the physical key in the document event for custom bindings. *)
        let editor_key, editor_alt, editor_ctrl =
          if Sys.win32 && key = Input.Backspace && mods.Input.alt
             && not (mods.Input.ctrl || mods.Input.meta || mods.Input.shift)
             && (current_ime ()).Lui_ime.marked_text = ""
          then "z", false, true
          else key_name, mods.Input.alt, mods.Input.ctrl in
        let values = String.concat ""
          [ "{\"key\":"; jstr editor_key
          ; ",\"shift\":"; jbool (mods.Input.shift)
          ; ",\"alt\":"; jbool editor_alt
          ; ",\"meta\":"; jbool (mods.Input.meta)
          ; ",\"ctrl\":"; jbool editor_ctrl
          ; ",\"repeat\":"; jbool repeat; "}" ] in
        let prevented, patches =
          Native_embed.keyboard_event target (dom_payload target fields) values in
        apply_patches patches;
        (* Page the editor's own pane without moving its caret. *)
        (match Host_interaction.navigation_step key mods with
         | Some (`Page _ as step)
           when not prevented && target = Ui.focused ui
                && Ui.open_menu ui = 0 && Ui.overlay_top ui = 0
                && (current_ime ()).Lui_ime.marked_text = "" ->
           scroll_by_key (vertical_scroll_ancestor target) step
         | _ -> ());
        if before_default && (prevented || key <> Input.Tab || not mods.Input.ctrl) then on_component_input ();
        (* A key binding can cancel the default paste on any platform. *)
        prevented && (windows_clipboard_insert || clipboard_action = Some `Paste)
      end
      else if before_default || check_clipboard_keydown || activate_external_link
              || windows_shift_delete then begin
        (* Shift+Delete uses the cut default. Dispatch its keydown without
           sending Delete to the editor conduit, which would remove the
           selection before the cut handler could copy it. *)
        let cmdk_owned = before_default && cmdk_activation key in
        let body =
          if before_default || windows_shift_delete then dom_payload target fields
          else dom_event_body target fields in
        let prevented, patches =
          Native_embed.document_event (if down then "keydown" else "keyup")
            body
        in
        apply_patches patches;
        if before_default && prevented then begin
          if cmdk_owned && not (cmdk_activation key) then
            Hashtbl.replace overlay_key_releases key ();
          on_component_input ()
        end;
        if (not prevented) && activate_external_link
           && Ui.accepts_accessibility_input ui store target
        then
          (* Links without a typed Press handler use the DOM click default. *)
          emit_dom "click" target [ ("button", "0"); ("detail", "0") ];
        prevented
      end
      else begin
        emit_dom (if down then "keydown" else "keyup") target fields;
        false
      end in
      if not prevented then
        clipboard_default ~block_editor ~target ~windows_clipboard_insert clipboard_action
    end
    )
  in
  let emit_dom_event e =
    match (Sdl.Event.value e).kind with
    | Sdl.Event.Mouse_button_down button
      when (match Input.button_of_sdl button.button with
            | Input.Other n -> n = 4 || n = 5
            | _ -> false) ->
      (* Mouse X1/X2 navigation buttons: browsers route them to history
         back/forward without emitting click events. Post a dedicated
         platform event instead of a synthetic keyboard event — a
         key event would be captured as a real Cmd+[ / Cmd+] keystroke
         by keymap shortcut recording. The press is consumed so no DOM
         button event fires. *)
      let name = if Input.button_of_sdl button.button = Input.Other 4 then "nav-back" else "nav-forward" in
      Native_embed.platform_event (Printf.sprintf "%s\n{}" name)
    | Sdl.Event.Mouse_button_down button ->
      on_dom_button_down ~x:(window_to_layout button.x) ~y:(window_to_layout button.y)
        ~btn:(Input.button_of_sdl button.button) ~clicks:button.clicks
        ~mods:(Native_window.current_modifiers input_state)
    | Mouse_button_up button ->
      on_dom_button_up ~x:(window_to_layout button.x) ~y:(window_to_layout button.y)
        ~btn:(Input.button_of_sdl button.button)
        ~mods:(Native_window.current_modifiers input_state)
    | Mouse_motion motion ->
      on_dom_motion ~x:(window_to_layout motion.x) ~y:(window_to_layout motion.y)
        ~rx:(window_to_layout motion.xrel) ~ry:(window_to_layout motion.yrel)
        ~mods:(Native_window.current_modifiers input_state)
    | Key_down key ->
      on_dom_key ~keycode:key.keycode ~modified_keycode:key.modified_keycode ~down:true ~scancode:key.scancode ~keymod:key.keymod ~repeat:key.repeat ()
    | Key_up key ->
      (* Space activates Edit block on release. Apply the resulting editor
         focus before processing any subsequent text in this SDL batch. *)
      let activate_on_release =
        Sys.win32 && dom_key key.scancode = " " && block_context_menu_key_target ()
      in
      on_dom_key ~before_default:activate_on_release ~down:false ~keycode:key.keycode
        ~scancode:key.scancode ~keymod:key.keymod ~repeat:false ();
      if activate_on_release then Host_requests.drain_dom_focus ()
    | _ -> ()
  in
  (* ---- macOS main menu commands -----------------------------------

     ocaml_host_stubs.c installs the NSMenu bar; every item's tag is
     forwarded here through the "ocaml_host_menu_command" named value.
     Direct Edit menu actions become SDL keys; physical key equivalents
     are already owned by SDL and are filtered at the AppKit callback.
     App-level commands reuse the "menu-*" platform_event
     contract Menu_bar.install registers; OS verbs bounce back to the
     AppKit stub (native_app_op). Tags match the kMenu* enum in
     ocaml_host_stubs.c. *)
  let push_menu_key ~down ~scancode ~keymod =
    Sdl.push_key_event !win ~down ~scancode ~keycode:0 ~keymod ~repeat:false
  in
  let menu_key ~scancode ~keymod =
    push_menu_key ~down:true ~scancode ~keymod;
    push_menu_key ~down:false ~scancode ~keymod:(Sdl.get_mod_state ())
  in
  let always_on_top = ref false in
  let always_on_top_dirty = ref false in
  let always_on_top_applied = ref false in
  (* The native renderer shares the host process, so a genuine renderer
     reload cannot be an in-place DOM refresh. Restart this window's host
     process with the current hash and geometry; the graph daemon keeps the
     repository admitted while the new process mounts fresh UI state. *)
  let set_hash_graph_id hash uuid =
    let before_query, query =
      match String.index_opt hash '?' with
      | Some index ->
          (String.sub hash 0 index,
           String.sub hash (index + 1) (String.length hash - index - 1))
      | None -> hash, ""
    in
    let replaced = ref false in
    let pair pair =
      let key =
        match String.index_opt pair '=' with
        | Some index -> String.sub pair 0 index
        | None -> pair
      in
      if key = "graph-id" then begin
        replaced := true;
        "graph-id=" ^ uuid
      end else pair
    in
    let pairs =
      if query = "" then []
      else List.map pair (String.split_on_char '&' query)
    in
    let pairs = if !replaced then pairs else pairs @ ["graph-id=" ^ uuid] in
    before_query ^ "?" ^ String.concat "&" pairs
  in
  let launch_renderer_restart () =
    let hash =
      let hash = Platform_native.location_hash () in
      match !(Runtime.current_graph_uuid) with
      | Some uuid when uuid <> "" && hash <> "" ->
          set_hash_graph_id hash uuid
      | _ -> hash
    in
    let tail =
      let rec loop acc index =
        if index >= Array.length Sys.argv then List.rev acc
        else if Sys.argv.(index) = "--initial-hash" then
          loop acc (if index + 1 < Array.length Sys.argv then index + 2 else index + 1)
        else loop (Sys.argv.(index) :: acc) (index + 1)
      in
      loop [] 1
    in
    let executable =
      try Unix.realpath Sys.executable_name with _ -> Sys.executable_name
    in
    let args =
      executable :: tail
      @ if hash = "" then [] else [ "--initial-hash"; hash ]
    in
    let fullscreen = window_is_fullscreen () in
    let width, height =
      if fullscreen then !windowed_size else Sdl.get_window_size !win
    in
    let position =
      let current =
        if fullscreen then !windowed_position
        else (
          match Sdl.get_window_position !win with
          | Ok position -> Some position
          | Error _ -> None)
      in
      match current with
      | Some (x, y) -> [ "LOGSEQ_X", string_of_int x; "LOGSEQ_Y", string_of_int y ]
      | None -> []
    in
    let write_nav_state contents =
      let rec attempt suffix =
        let path =
          Filename.concat (Filename.get_temp_dir_name ())
            (Printf.sprintf "logseq-nav-%d-%.0f-%d" (Unix.getpid ())
               (Unix.gettimeofday () *. 1e6) suffix)
        in
        try
          let fd =
            Unix.openfile path [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL ] 0o600
          in
          let oc = Unix.out_channel_of_descr fd in
          (try
             output_string oc contents;
             close_out oc;
             Some path
           with exn ->
             close_out_noerr oc;
             raise exn)
        with
        | Unix.Unix_error (Unix.EEXIST, _, _) when suffix < 100 -> attempt (suffix + 1)
        | exn ->
          warn "renderer reload history write failed: %s" (Printexc.to_string exn);
          None
      in
      attempt 0
    in
    match write_nav_state (Platform_native.history_snapshot ()) with
    | None -> false
    | Some nav_state_path ->
      let replacements =
        [ "LOGSEQ_WIDTH", string_of_int width; "LOGSEQ_HEIGHT", string_of_int height
        ; "LOGSEQ_FULLSCREEN", if fullscreen && not !video_owns_window_fullscreen then "1" else "0"
        ; "LOGSEQ_NAV_STATE", nav_state_path ]
        @ position
      in
      let env =
        let replace entries (name, value) =
          let prefix = name ^ "=" in
          let without =
            List.filter
              (fun entry -> not (String.starts_with ~prefix entry))
              entries
          in
          (name ^ "=" ^ value) :: without
        in
        Array.of_list
          (List.fold_left replace (Array.to_list (Unix.environment ())) replacements)
      in
      (* The replacement may bind the same HTTP port before this window exits. *)
      let was_running =
        (Native_server_control.get_state desktop_server_control).server_status = "running" in
      if was_running then ignore (Native_server_control.stop desktop_server_control);
      (match
         Unix.create_process_env executable (Array.of_list args) env
           Unix.stdin Unix.stdout Unix.stderr
       with
       | _pid -> Sdl.push_quit_event (); true
       | exception exn ->
         if was_running then ignore (Native_server_control.start desktop_server_control);
         (try Sys.remove nav_state_path with _ -> ());
         warn "renderer reload failed: %s" (Printexc.to_string exn);
         false)
  in
  let restart_renderer () =
    (* Match window-close semantics before replacing the renderer: submit
       the property editor, commit the live block, flush debounced autosave,
       and wait for the worker. If preparation fails, keep this renderer
       alive rather than discarding unsaved input. *)
    if not (Atomic.get renderer_reload_pending) then begin
      Atomic.set renderer_reload_pending true;
      Host.enqueue (fun () ->
        let boot_failed =
          (* Host.enqueue callbacks already run on the application entry
             thread while it owns the application lock. *)
          match !Native_embed.current_app with
          | Some app -> (
              match (Lui_app.model app).Model.phase with
              | Model.Failed _ -> true
              | _ -> false)
          | None -> false
        in
        (* A boot failure has no live editor or admitted worker writes to
           flush. Waiting for normal window-close preparation in that state
           would make Retry depend on the same worker startup that just
           failed, so the recovery action itself would never run. *)
        let preparation =
          if boot_failed then Js.Promise.resolve ()
          else Native_embed.prepare_window_close ()
        in
        ignore
          (Js.Promise.then_
             (fun () ->
                if not (launch_renderer_restart ()) then
                  Atomic.set renderer_reload_pending false;
                Js.Promise.resolve ())
             preparation
           |> Js.Promise.catch (fun error ->
                Atomic.set renderer_reload_pending false;
                warn "renderer reload preparation failed: %s" (Printexc.to_string error);
                Js.Promise.resolve ())))
    end
  in
  (* Keep disclosures immediate on hosts without a motion preference. *)
  if Host_platform.is_macos || Sys.win32 then
    Platform_native.reduced_motion := Native_window.reduced_motion;
    if not (Settings_window.is_child || capture_window) then
      Pane_driver_host.install
        { store = store_of; scene = (fun () -> Lui_host.scene (Option.get !host_cell));
          rect_of = shifted_layout_rect; scale = (fun () -> !scale_cell);
          color = (fun _ -> Option.value ~default:(Lui_scene.color 255 255 255 255)
            (Theme_vars.color_of "var(--ls-primary-background-color, background)"));
          composite = use_cocoa; request_frame = (fun () -> host_req_repaint := true); now = perf_s;
          snap_layout = (fun () ->
            Option.iter (fun host -> Lui_host.set_reduced_motion host true) !host_cell) };
  Platform_native.document_restart := Some restart_renderer;

  let new_window () = Native_embed.platform_event "menu-new-window\n{}" in
  let menu_command tag =
    dbg "menu-command %d" tag;
    match tag with
    | 1 -> native_app_op 0 (* About *)
    | 2 -> native_app_op 1 (* Hide *)
    | 3 -> native_app_op 2 (* Hide Others *)
    | 4 -> native_app_op 3 (* Show All *)
    | 5 -> (* Quit — through SDL so the app's normal exit path runs *)
      Sdl.push_quit_event ()
    | 6 -> menu_key ~scancode:Sdl.Scancode.z ~keymod:Sdl.Kmod.gui
    | 7 ->
      menu_key ~scancode:Sdl.Scancode.z
        ~keymod:(Sdl.Kmod.gui lor Sdl.Kmod.shift)
    | 8 -> menu_key ~scancode:Sdl.Scancode.x ~keymod:Sdl.Kmod.gui
    | 9 -> menu_key ~scancode:Sdl.Scancode.c ~keymod:Sdl.Kmod.gui
    | 10 -> menu_key ~scancode:Sdl.Scancode.v ~keymod:Sdl.Kmod.gui
    | 11 -> menu_key ~scancode:Sdl.Scancode.a ~keymod:Sdl.Kmod.gui
    | 12 -> native_app_op 7 (* Toggle Full Screen *)
    | 13 -> Native_embed.platform_event "menu-toggle-left-sidebar\n{}"
    | 14 -> restart_renderer ()
    | 15 -> native_app_op 4 (* Minimize *)
    | 16 -> native_app_op 5 (* Zoom *)
    | 17 -> if not (Keyboard_capture.active ()) then native_app_op 6 (* Close Settings *)
    | 18 -> (* Help *)
      ignore
        (Unix.create_process "open"
           [| "open"; "https://docs.logseq.com" |]
           Unix.stdin Unix.stdout Unix.stderr)
    | 19 -> new_window ()
    | 20 ->
      always_on_top := not !always_on_top;
      always_on_top_dirty := true
    | 21 -> Native_embed.platform_event "menu-open-settings\n{}"
    | 22 -> Native_embed.platform_event "menu-toggle-wide-mode\n{}"
    | 23 ->
      Native_embed.platform_event "menu-open-settings\n{\"tab\":\"keymap\"}"
    | 24 -> apply_content_zoom `In
    | 25 -> apply_content_zoom `Out
    | 26 -> apply_content_zoom `Reset
    | 27 -> Native_embed.platform_event "menu-close-tab\n{}"
    | 28 -> native_app_op 6 (* Close Window *)
    | _ -> ()
  in
  Callback.register "ocaml_host_menu_command" menu_command;
  (* The SDL watch can run during a blocking wait. Route gestures only
     from the main event loop, where layout and hit testing are current. *)
  let trackpad_pinches = Queue.create () in
  Callback.register "logseq_host_pinch" (fun phase scale ->
    Queue.add (phase, scale) trackpad_pinches);
  (* Cache the document scroller across key repeats until it remounts. *)
  let main_scroller = ref 0 in
  let main_scroller_id () =
    let id = !main_scroller in
    if
      id <> 0 && Lui_store.mem store id
      && Lui_store.string_prop store id "accessibility-identifier"
         = Some "main-content-container"
    then id
    else
      match
        List.find_opt
          (fun nid ->
            Lui_store.string_prop store nid "accessibility-identifier"
            = Some "main-content-container")
          (Lui_store.preorder store)
      with
      | Some nid ->
        main_scroller := nid;
        nid
      | None ->
        main_scroller := 0;
        0
  in
  (* Browser/master text-selection and HTML5 block dragging auto-scroll a
     scrollport while the primary button is held near its edge. Native input
     has no UA gesture layer, so mirror that behavior for primary-drag
     movements. The timer re-enters the normal move paths because scrolling
     changes the document position under a stationary pointer. *)
  let edge_scroll_node = ref 0 in
  let edge_scroll_start = ref (0., 0.) in
  let edge_scroll_point = ref (0., 0.) in
  let edge_scroll_engaged = ref false in
  let edge_scroll_speed = ref 0. in
  let edge_scroll_timer = ref 0 in
  let edge_scroll_generation = ref 0 in
  let edge_scroll_last = ref 0. in
  let edge_scroll_due = ref None in
  let edge_scroll_now () =
    Int64.to_float (Mtime_clock.elapsed_ns ()) *. 1e-9
  in
  let edge_scroll_clear_timer () =
    if !edge_scroll_timer <> 0 then Host.clear_timeout !edge_scroll_timer;
    edge_scroll_timer := 0
  in
  let edge_scroll_stop () =
    incr edge_scroll_generation;
    edge_scroll_node := 0;
    edge_scroll_speed := 0.;
    edge_scroll_engaged := false;
    edge_scroll_last := 0.;
    edge_scroll_due := None;
    edge_scroll_clear_timer ()
  in
  let edge_scroll_in_gutter x y scroll =
    let r = shifted_rect scroll in
    in_scrollbar_gutter scroll Ui.Y (r.Lui_scene.x +. r.w -. x *. !scale_cell) x y
  in
  let edge_scroll_speed_at x y scroll =
    let scale = !scale_cell in
    let r = shifted_rect scroll in
    let zone = 32. *. scale in
    let y = y *. scale in
    let above = r.Lui_scene.y +. zone -. y in
    let below = y -. (r.Lui_scene.y +. r.Lui_scene.h -. zone) in
    let speed distance =
      600. *. scale *. Float.min 1.25 (distance /. zone)
    in
    if x *. scale >= r.x +. r.w -. normal_gutter () then 0.
    else if above > 0. then -. speed above
    else if below > 0. then speed below
    else 0.
  in
  let rec edge_scroll_tick generation =
    if generation = !edge_scroll_generation
       && !edge_scroll_node <> 0 && !edge_scroll_speed <> 0.
       && Lui_store.mem store !edge_scroll_node then begin
      let scroll = !edge_scroll_node in
      let now = edge_scroll_now () in
      let elapsed =
        if !edge_scroll_last <= 0. then 0.016
        else Float.min 0.25 (Float.max 0.001 (now -. !edge_scroll_last))
      in
      edge_scroll_last := now;
      let before = Ui.scroll_offset ui scroll in
      apply_actions
        (Ui.scroll_by ui store scroll (!edge_scroll_speed *. elapsed));
      let after = Ui.scroll_offset ui scroll in
      if after <> before then begin
        host_req_repaint := true;
        let x, y = !edge_scroll_point in
        apply_actions (handle_input (Input.Move (x, y)));
        on_dom_motion ~x ~y ~rx:0. ~ry:0.
          ~mods:(Native_window.current_modifiers input_state);
        edge_scroll_timer := Host.set_timeout (fun () -> edge_scroll_timer_fire generation) 16
      end
    end
  and edge_scroll_timer_fire generation =
    edge_scroll_timer := 0;
    if generation = !edge_scroll_generation then
      edge_scroll_due := Some generation
  in
  let edge_scroll_schedule generation =
    if !edge_scroll_timer = 0 && !edge_scroll_speed <> 0. then begin
      edge_scroll_last := edge_scroll_now ();
      edge_scroll_timer := Host.set_timeout (fun () -> edge_scroll_timer_fire generation) 16
    end
  in
  (* PhotoSwipe pan: while the zoomed lightbox scroll view is mounted
     (it only exists at zoom > 1x), a primary drag moves the image with
     the pointer. At 1x the scroll node is absent, so arming is
     impossible and the gesture stays inert — matching PhotoSwipe. *)
  let lb_pan_scroll = ref 0 in
  let lb_pan_start = ref (0., 0.) in
  let lb_pan_last = ref (0., 0.) in
  let lb_pan_engaged = ref false in
  let observe_lightbox_pan input =
    match input with
    | Input.Button_down (x, y, Input.Left, _, _) ->
        lb_pan_scroll := 0;
        (match Lui_store.find_identifier store Asset_dom.lightbox_scroll_id with
         | Some scroll ->
             (* PhotoSwipe pans from anywhere in the zoomed viewport, not
                just the image, so arm on viewport containment instead of
                the hit chain — interactive flags of intermediate
                containers do not matter here. *)
             let r = Rects.get rects scroll in
             let px = x *. !scale_cell and py = y *. !scale_cell in
             if px >= r.Lui_scene.x && px < r.Lui_scene.x +. r.Lui_scene.w
                && py >= r.Lui_scene.y && py < r.Lui_scene.y +. r.Lui_scene.h
                && not (Ui.scroll_cap ui scroll > 0.001 && edge_scroll_in_gutter x y scroll)
             then begin
               lb_pan_scroll := scroll;
               lb_pan_start := (x, y);
               lb_pan_last := (x, y);
               lb_pan_engaged := false
             end
         | None -> ())
    | Input.Move (x, y) when !lb_pan_scroll <> 0 ->
        let start_x, start_y = !lb_pan_start in
        if not !lb_pan_engaged
           && (abs_float (x -. start_x) > 4. || abs_float (y -. start_y) > 4.)
        then lb_pan_engaged := true;
        if !lb_pan_engaged && Lui_store.mem store !lb_pan_scroll then begin
          let last_x, last_y = !lb_pan_last in
          let dx = (x -. last_x) *. !scale_cell and dy = (y -. last_y) *. !scale_cell in
          if dx <> 0. || dy <> 0. then begin
            (* Dragging right/down moves the image with the pointer, so
               the scroll offset decreases by the drag delta. *)
            apply_actions
              (Ui.scroll_by ~axis:Ui.X ui store !lb_pan_scroll (-. dx));
            apply_actions
              (Ui.scroll_by ui store !lb_pan_scroll (-. dy));
            Host_interaction.prepare_paint ui host
          end
        end;
        lb_pan_last := (x, y)
    | Input.Button_up (_, _, Input.Left, _) ->
        lb_pan_scroll := 0
    | _ -> ()
  in
  let observe_edge_scroll input =
    match input with
    | Input.Button_down (x, y, Input.Left, _, _) ->
        edge_scroll_stop ();
        let path =
          hit_path ~spatial:(spatial_index ()) store rects
            ~x:(x *. !scale_cell) ~y:(y *. !scale_cell)
        in
        (match path with
         | node :: _ ->
             let scroll = vertical_scroll_ancestor node in
             if scroll <> 0 && not (edge_scroll_in_gutter x y scroll) then begin
               edge_scroll_node := scroll;
               edge_scroll_start := (x, y);
               edge_scroll_point := (x, y);
               edge_scroll_engaged := false
             end
         | [] -> ())
    | Input.Move (x, y) when !edge_scroll_node <> 0 ->
        edge_scroll_point := (x, y);
        let start_x, start_y = !edge_scroll_start in
        if not !edge_scroll_engaged
           && (abs_float (x -. start_x) > 4. || abs_float (y -. start_y) > 4.)
        then edge_scroll_engaged := true;
        if !edge_scroll_engaged then begin
          edge_scroll_speed :=
            edge_scroll_speed_at x y !edge_scroll_node;
          let generation = !edge_scroll_generation in
          if !edge_scroll_speed = 0. then edge_scroll_clear_timer ()
          else edge_scroll_schedule generation
        end
    | Input.Button_up (_, _, Input.Left, _)
    | Input.Button_down (_, _, (Input.Middle | Input.Right), _, _) ->
        edge_scroll_stop ()
    | _ -> ()
  in
  let window_target = ref None and window_drag = ref None in
  let window_request = ref None and window_geometry = ref None in
  let painted_window = ref None in
  let set_window_thumb scroll state =
    if !window_thumb <> state then begin
      window_thumb := state;
      Lui_host.note_paint host scroll;
      host_req_repaint := true
    end in
  let emit_window_request (list, scroll) offset =
    let viewport = engine_rect scroll in
    if viewport.Lui_scene.h > 0. then begin
      let origin = ((engine_rect list).Lui_scene.y -. viewport.y) /. !scale_cell in
      let height = viewport.h /. !scale_cell in
      (* A remounted list keeps its host node but starts without a viewport.
         Its mount-time alias tells it apart from the previous list. *)
      let geometry = list, !Platform.dom_handler_aliases list, origin, height in
      if offset <> None || !window_geometry <> Some geometry then begin
        window_geometry := Some geometry;
        let fields =
          [ "nodeId", `Int list; "origin", `Float origin; "height", `Float height ]
          @ (match offset with Some value -> [ "offset", `Float value ] | None -> []) in
        Native_embed.platform_event ("virt-window\n" ^ Yojson.Safe.to_string (`Assoc fields))
      end
    end in
  let sync_windowed_scroll () =
    (* The offset lives on the same patch as the rows. Apply it before
       painting the new row positions and scrollbar. *)
    Option.bind (windowed_nodes store) (fun (list, scroll) ->
      Option.map (fun offset ->
        let pixel = offset *. !scale_cell in
        (* A pending DPI relayout applies this offset against the new range. *)
        if scroll_scale_ratio () = 1. && abs_float (Ui.scroll_offset ui scroll -. pixel) >= 0.5 then
          apply_actions (Ui.scroll_to ui store scroll pixel);
        (match !window_thumb with
         | Some (id, _, goal) when id = list && abs_float (goal -. offset) < 0.5 ->
             window_thumb := None
         | _ -> ());
        list, offset)
        (windowed_offset store list)) in
  let handle_windowed_input input =
    match windowed_nodes store with
    | None -> window_target := None; window_drag := None; false
    | Some (list, scroll) ->
      let cap = Ui.scroll_cap ui scroll in
      let target = match !window_target with
        | Some (id, offset) when id = list -> min cap (offset *. !scale_cell)
        | _ -> Ui.scroll_offset ui scroll in
      let request ?(thumb = false) pixel =
        let pixel = Float.max 0. (Float.min cap pixel) in
        let offset = pixel /. !scale_cell in
        window_target := Some (list, offset);
        window_request := Some (list, offset);
        (* Scroll input must paint: window evaluation lives in paint_frame,
           and without a per-event repaint the band check starves for
           seconds during fast scrolling — the viewport escapes the
           mounted window and the screen blanks. *)
        host_req_repaint := true;
        (* A held thumb reflects input immediately. The scroll transform
           stays at the populated viewport until the requested rows arrive. *)
        set_window_thumb scroll (if thumb then Some (list, scroll, offset) else None);
        true in
      let on_scroll x y =
        let px = x *. !scale_cell and py = y *. !scale_cell in
        let path =
          hit_path ~spatial:(spatial_index_at ~x:px ~y:py) store rects ~x:px ~y:py
        in
        let rec overlay_before_scroll = function
          | [] -> false
          | id :: _ when id = scroll -> false
          | id :: rest ->
              Lui_query.presented_overlay store id || overlay_before_scroll rest
        in
        (not (overlay_before_scroll path)) && List.mem scroll path in
      let track () =
        let r = shifted_rect scroll in
        let _, top, _, bottom = content_box scroll in
        let fraction = min 1. (r.Lui_scene.h /. max 0.001 (bottom -. top)) in
        let thumb = max (Lui_theme.scrollbar_min_thumb *. !scale_cell) (r.h *. fraction) in
        r, thumb in
      let drag grab y =
        let r, thumb = track () in
        request ~thumb:true ((y *. !scale_cell -. r.y -. grab) *. cap /. max 1. (r.h -. thumb)) in
      let wheel dy =
        let x, y = Ui.pointer ui in
        if dy = 0. || not (on_scroll x y) then false
        else begin
          let dx, dy = match scroll_input input with
            | Input.Wheel (x, y) | Input.Wheel_mods (x, y, _) -> x, y
            | _ -> assert false in
          if dx <> 0. then apply_actions (handle_input (Input.Wheel (dx, 0.)));
          request (target -. Wheel.points dy *. !scale_cell)
        end in
      match input with
      | Input.Move (_, y) when !window_drag <> None ->
          (match !window_drag with
           | Some (id, grab) when id = list -> drag grab y
           | _ -> window_drag := None; false)
      | Input.Button_up (_, y, Input.Left, _) when !window_drag <> None ->
          let state = !window_drag in
          window_drag := None;
          (match state with Some (id, grab) when id = list -> drag grab y | _ -> false)
      | Input.Button_down (x, y, Input.Left, _, _) when cap > 0. && on_scroll x y ->
          let r, thumb = track () in
          let edge = r.x +. r.w -. x *. !scale_cell and dy = y *. !scale_cell -. r.y in
          if not (in_scrollbar_gutter scroll Ui.Y edge x y) then false
          else begin
            let top = (r.h -. thumb) *. min cap (window_thumb_offset store scroll) /. cap in
            let grab = if dy >= top && dy <= top +. thumb then dy -. top else thumb /. 2. in
            window_drag := Some (list, grab);
            drag grab y
          end
      | Input.Wheel (_, dy) -> wheel dy
      | Input.Wheel_mods (_, dy, mods) when not (mods.shift || mods.ctrl) -> wheel dy
      | Input.Key_down (key, mods, _)
        when not (Keyboard_capture.active ())
             && Ui.open_menu ui = 0 && Ui.overlay_top ui = 0 ->
          Option.exists (fun step ->
            let focused = Ui.focused ui in
            let focus_on_pages_link =
              Lui_store.find_identifier store Left_sidebar_view.all_pages_nav_id
              |> Option.exists (fun id -> focused = id || Lui_query.is_desc store focused id) in
            let focus_on_table =
              focused = 0 || ((focused = scroll || Lui_query.is_desc store focused scroll)
                               && not (text_entry (Lui_store.kind store focused)))
              || focus_on_pages_link in
            focus_on_table && Host_interaction.in_active_pane store scroll &&
            request (Host_interaction.navigation_offset step ~offset:target ~cap
              ~height:(engine_rect scroll).Lui_scene.h ~scale:!scale_cell))
            (Host_interaction.navigation_step key mods)
      | _ -> false in
  (* The fitted image and the scroll view have different geometry.
     Capture the image-space point now and use the next layout to place it. *)
  let capture_lightbox_anchor ?pinch (x, y) () =
    let find = Lui_store.find_identifier store in
    let image = match find Asset_dom.lightbox_zoomed_image_id with
      | Some _ as zoomed -> zoomed
      | None -> find Asset_dom.lightbox_image_id in
    match Option.bind image shifted_layout_rect with
    | Some before when not (Lui_scene.rect_empty before) ->
        let x = x *. !scale_cell and y = y *. !scale_cell in
        (* Keep the original image point, but follow the moving midpoint. *)
        let u, v =
          match pinch with
          | Some { contents = Some point } -> point
          | _ ->
              let point = (x -. before.x) /. before.w, (y -. before.y) /. before.h in
              Option.iter (fun slot -> slot := Some point) pinch;
              point
        in
        Some (fun () ->
          match find Asset_dom.lightbox_scroll_id,
                find Asset_dom.lightbox_zoomed_image_id with
          | Some scroll, Some image ->
              (* Use the new scroll limits before converting the image
                 point into a device-pixel scroll adjustment. *)
              Text_engine.Int_tbl.remove content_bounds scroll;
              update_scroll_caps scroll;
              (match shifted_layout_rect image with
               | Some after when not (Lui_scene.rect_empty after) ->
                   ignore (Ui.scroll_by ~axis:X ui store scroll (after.x +. u *. after.w -. x));
                   ignore (Ui.scroll_by ui store scroll (after.y +. v *. after.h -. y));
                   Host_interaction.prepare_paint ui host
               | _ -> ())
          | _ -> ())
    | _ -> None
  in
  let vertical_wheel = ref false in
  let fast_scroll = ref false in
  let last_page_wheel = ref Float.neg_infinity in
  (* Rapid window turnover promotes rows just before they leave the tree.
     Allow more headroom for those short-lived rows during a wheel burst,
     then return to the normal heap target on input or scroll idle. *)
  let set_fast_scroll fast =
    if fast <> !fast_scroll then begin
      fast_scroll := fast;
      Gc.set { (Gc.get ()) with space_overhead = if fast then 80 else normal_overhead }
    end in
  let paint_before_press = ref None in
  let promote_at x y =
    let path = lazy (dom_hit_path ~x ~y ()) in
    let patches = Native_embed.with_entry_lock (fun () ->
      if Lazy_children.promote_preview ~hit:(fun id -> List.mem id (Lazy.force path))
      then begin
        Native_embed.flush ();
        Native_embed.take_patches_dbg "preview press"
      end else []) in
    if patches <> [] then begin
      apply_patches patches;
      (* Hit the real link, bullet or editor on the original button down. *)
      (Option.get !paint_before_press) ()
    end in
  let swallow_option_text = ref false in
  let handle_input ?key_name input =
    (match input with
     | Input.Button_down (x, y, _, _, _) -> promote_at x y
     | Input.Key_down (key, mods, _) ->
         swallow_option_text :=
           Host_platform.is_macos
           && Host_interaction.code_block_leave_chord key mods
           && Logseq_codemirror.navigates (Ui.focused ui)
           && (current_ime ()).Lui_ime.marked_text = ""
     | _ -> ());
    (if Sys.win32 then match input with
     | Input.Move _ when !scrollbar_drag <> None || !window_drag <> None -> ()
     | Input.Move (x, y) | Input.Button_down (x, y, Input.Left, _, _)
     | Input.Button_up (x, y, Input.Left, _) ->
         set_hovered_scrollbar (match scrollbar_hit x y with
           | Some (scroll, Ui.Y, _) -> Some scroll
           | _ -> None)
     | _ -> ());
    (match input with
     | Input.Button_down (x, y, Input.Left, _, _) when !read_selection <> None ->
         if not (in_block_context_menu (dom_hit ~x ~y ())) then clear_read_selection ()
     | Input.Key_down (Input.Escape, _, _) -> clear_read_selection ()
     | _ -> ());
    (match input with
     | Input.Wheel (_,dy) | Input.Wheel_mods (_,dy,_) when dy <> 0. ->
         vertical_wheel := true
     | Input.Key_down _ | Input.Button_down _ ->
         vertical_wheel := false;
         last_page_wheel := Float.neg_infinity;
         set_fast_scroll false
     | _ -> ());
    (match input with
     | Input.Button_down (x, y, (Input.Left | Input.Right), _, _) ->
         let dismissed = Host_pdf_viewer.handle_pointer_press ~focused:(Ui.focused ui)
           ~hit_path:(fun () -> hit_path ~spatial:(spatial_index ()) store rects
             ~x:(x *. !scale_cell) ~y:(y *. !scale_cell)) in
         if dismissed then invalidate_component_paint ()
     | _ -> ());
    match input with
    | Input.Text_input _ when !swallow_option_text ->
        swallow_option_text := false;
        on_component_input ();
        []
    | Input.Key_down (Input.Escape, mods, false)
      when (capture_window || Settings_window.is_child) && mods = Input.mods_none
           && Ui.overlay_top ui = 0 && Ui.open_menu ui = 0
           && (current_ime ()).Lui_ime.marked_text = ""
           && not (Keyboard_capture.active ()) ->
        on_component_input ();
        request_quit ();
        []
    | Input.Wheel_mods (_, dy, mods)
      when mods.ctrl
           && Asset_dom.zoom_lightbox_by_wheel ~momentum:(momentum ())
                ~capture_anchor:(capture_lightbox_anchor (Ui.pointer ui)) dy ->
        on_component_input (); []
    | _ when Host_interaction.handle_key_or_default input
                ~handle_key:(handle_pdf_key ?key_name) ~handle_default:handle_windowed_input ->
        on_component_input (); []
    | _ -> handle_input input
  in
  (* Both SDL and scripted keys give the focused widget first refusal.
     Only provide a document default when it did not already scroll. *)
  let dispatch_input ?key_name input =
    let apply () = apply_actions (handle_input ?key_name input) in
    match input with
    | Input.Key_down (key, mods, _) when not (Keyboard_capture.active ())
        && Ui.open_menu ui = 0
        && (current_ime ()).Lui_ime.marked_text = "" ->
        let epoch = Ui.scroll_epoch ui and fid = Ui.focused ui and overlay = Ui.overlay_top ui in
        apply ();
        (match Host_interaction.navigation_step key mods with
         | Some step when epoch = Ui.scroll_epoch ui && fid = Ui.focused ui
                          && Ui.open_menu ui = 0 && Ui.overlay_top ui = overlay ->
             let media_page = match step with
               | `Page _ when fid <> 0 && overlay = 0 -> Host_webviews.is_media_keyboard_transport store fid
               | _ -> false in
             let selection_owns = match step with
               | `Line _ -> Editor_state.selection_active ()
               | _ -> false in
             if (not !component_input || media_page) && not selection_owns
                && (fid = 0 || not (text_entry (Lui_store.kind store fid))) then
               let focused_pane =
                 if fid = 0 then 0
                 else if vertically_scrollable fid then fid
                 else vertical_scroll_ancestor fid in
               let modal = if overlay = 0 then None else Ui.modal_scope ui store in
               let pane = Host_interaction.navigation_pane store ~overlay ~modal
                 ~focused_pane ~main:main_scroller_id ~scrollable:vertically_scrollable in
               scroll_by_key pane step
         | _ -> ())
    | _ -> apply ()
  in
  let e = Sdl.Event.create () in
  (* Scripted-input channel: LOGSEQ_NATIVE_INPUT_FIFO=<path> reads one
     command per line and replays it as synthetic SDL events so test
     drivers exercise the exact OS input path without touching the
     user's cursor, focus, or keyboard. Mouse coords are window-local
     points; keys carry SDL scancode/keycode/keymod.
     Lines: key|keydown|keyup <sc> <mod> · text <utf8> ·
            move|click|rclick|ldown|lup|rdown|rup|dbl <x> <y> · wheel <dx> <dy> *)
  let input_fifo_queue = Queue.create ()
  and input_fifo_lock = Mutex.create () in
  (* Parse one fifo line into dispatch steps. Each step mirrors the real
     SDL path order: hold_pointer/ensure_ed_focus → handle_input (LUI
     Input) → on_dom_* (DOM mousedown/keydown/etc that editor handlers
     listen to). Keys take SDL scancode/keymod; mouse coords are
     window-local points. *)
  let dispatch_input_line line =
    let nomods = Native_window.mods_of_keymod 0 in
    let btn_of_name = function "r" -> Input.Right | _ -> Input.Left in
    let step event =
      component_input := false;
      match event with
      | `key (down, sc, km) ->
          let key = Input.key_of_sdl_scancode sc in
          let mods = Native_window.mods_of_keymod km in
          let input = Input.Key_down (key, mods, false) in
          let key_name = dom_key sc in
          if down then begin
            Renderer_metrics.note_key metrics key_name;
            note_input input;
            cancel_selection_menu ()
          end;
          if down then Host_requests.drain_dom_focus ();
          if down && not (Keyboard_capture.active ())
             && not (block_context_menu_key_target ())
          then Host_requests.ensure_ed_focus ();
          let pre_dispatched = down && shared_keydown_first key mods in
          if pre_dispatched then begin
            let menu_owned = block_context_menu_key_target () in
            on_dom_key ~before_default:true ~down:true ~scancode:sc ~keymod:km
              ~repeat:false ();
            if menu_owned then on_component_input ();
            drain_keydown_focus ~menu_owned key
          end;
          if down && not !component_input then
            dispatch_input ~key_name input;
          if not pre_dispatched && not !component_input then
            on_dom_key ~down ~scancode:sc ~keymod:km ~repeat:false ()
      | `text s ->
          let input = Input.Text_input s in
          Renderer_metrics.note_text metrics s;
          note_input input;
          cancel_selection_menu ();
          Host_requests.drain_dom_focus ();
          if not (Keyboard_capture.active ())
             && not (block_context_menu_key_target ())
          then Host_requests.ensure_ed_focus ();
          apply_actions (handle_input input);
          (* same insert emit as the SDL path — the logseq-editor
             extension reads commits as "insert" events *)
          (if not !component_input then
             let tgt = Ui.focused ui in
             if tgt <> 0
                && Lui_store.kind store tgt = "extension:logseq-editor"
             then
               apply_patches
                 (Native_embed.extension_event tgt "logseq-editor" "insert"
                    (Printf.sprintf {|{"text":%s}|} (jstr s))))
      | `move (window_x, window_y) ->
          note_window_motion window_x window_y;
          let x = window_to_layout window_x and y = window_to_layout window_y in
          apply_actions (handle_input (Input.Move (x, y)));
          on_dom_motion ~x ~y ~rx:0.
            ~ry:0. ~mods:(Native_window.current_modifiers input_state)
      | `bdown (window_x, window_y, b, clicks) ->
          let x = window_to_layout window_x and y = window_to_layout window_y in
          let input = Input.Button_down (x, y, b, clicks, nomods) in
          note_input_button_state input;
          note_input input;
          cancel_selection_menu ();
          if b = Input.Left then Native_window.hold_pointer text_input true;
          if not (consume_backdrop_input input) then begin
            apply_actions (handle_input input);
            on_dom_button_down ~x ~y ~btn:b
              ~clicks ~mods:(Native_window.current_modifiers input_state)
          end
      | `bup (window_x, window_y, b) ->
          let x = window_to_layout window_x and y = window_to_layout window_y in
          let input = Input.Button_up (x, y, b, nomods) in
          note_input_button_state input;
          note_input input;
          if b = Input.Left then Native_window.hold_pointer text_input false;
          if not (consume_backdrop_input input) then begin
            apply_actions (handle_input input);
            on_dom_button_up ~x ~y ~btn:b
              ~mods:(Native_window.current_modifiers input_state)
          end
      | `wheel (dx, dy) ->
          let input = Input.Wheel (dx, dy) in
          note_input input;
          apply_actions (handle_input input)
    in
    match String.split_on_char ' ' (String.trim line) with
    | "key" :: [s; m] ->
        let s, m = int_of_string s, int_of_string m in
        step (`key (true, s, m)); step (`key (false, s, m))
    | "keydown" :: [s; m] ->
        step (`key (true, int_of_string s, int_of_string m))
    | "keyup" :: [s; m] ->
        step (`key (false, int_of_string s, int_of_string m))
    | "text" :: rest -> step (`text (String.concat " " rest))
    | "move" :: [x; y] -> step (`move (float_of_string x, float_of_string y))
    | ("click" | "rclick" | "dbl") :: [x; y] ->
        let x, y = float_of_string x, float_of_string y in
        let b = btn_of_name (String.sub line 0 1) in
        step (`bdown (x, y, b, 1)); step (`bup (x, y, b));
        if String.sub line 0 1 = "d" then begin
          step (`bdown (x, y, b, 2)); step (`bup (x, y, b))
        end
    | ("ldown" | "rdown" | "lup" | "rup") :: [x; y] ->
        let x, y = float_of_string x, float_of_string y in
        let b = btn_of_name (String.sub line 0 1) in
        if String.get line 1 = 'u' then step (`bup (x, y, b))
        else step (`bdown (x, y, b, 1))
    | "wheel" :: [dx; dy] -> step (`wheel (float_of_string dx, float_of_string dy))
    | "pinch" :: [phase; scale] ->
      native_push_pinch (Sdl.get_window_id !win)
        (int_of_string phase) (float_of_string scale)
    | _ -> ()
  in
  (* The reader domain only enqueues parsed lines — OCaml strings and
     SDL event structs must be built on the main domain, where the
     event loop drains this queue before polling SDL. *)
  (match Sys.getenv_opt "LOGSEQ_NATIVE_INPUT_FIFO" with
   | Some fifo_path ->
     dbg "[fifo] spawn reader for %s" fifo_path;
     ignore
       (Domain.spawn (fun () ->
          let rec serve () =
            dbg "[fifo] open %s" fifo_path;
            let ic =
              try Some (open_in_bin fifo_path)
              with Sys_error _ -> None
            in
            (match ic with
             | Some ic ->
                 (try
                    while true do
                      let line = input_line ic in
                      dbg "[fifo] got: %s" line;
                      Mutex.lock input_fifo_lock;
                      Queue.add line input_fifo_queue;
                      Mutex.unlock input_fifo_lock;
                      (* The main loop blocks in SDL_WaitEvent when idle;
                         without a wake the injected input starves until
                         an unrelated event arrives. *)
                      Bridge.wakeup ()
                    done
                  with End_of_file -> ());
                 close_in_noerr ic
             | None -> Unix.sleepf 0.2);
            serve ()
          in
          serve ()))
   | None -> ());
  let drain_fifo_lines () =
    Mutex.lock input_fifo_lock;
    let n = ref 0 in
    (* Coalesce consecutive wheel lines into one accumulated delta:
       high-frequency scroll input (60-120Hz trackpads) otherwise spends
       the whole frame budget in per-event dispatch and starves paint. *)
    let pending_wheel = ref 0. in
    let flush_wheel () =
      if !pending_wheel <> 0. then begin
        dispatch_input_line (Printf.sprintf "wheel 0 %.0f" !pending_wheel);
        pending_wheel := 0.
      end in
    while not (Queue.is_empty input_fifo_queue) do
      incr n;
      let line = Queue.pop input_fifo_queue in
      match String.split_on_char ' ' line with
      | ["wheel"; dx; dy] when (try float_of_string dx = 0. with _ -> false) ->
          pending_wheel := !pending_wheel +. float_of_string dy
      | _ ->
          flush_wheel ();
          dbg "[fifo] dispatch: %s" line;
          dispatch_input_line line
    done;
    flush_wheel ();
    Mutex.unlock input_fifo_lock;
    !n
  in
  let pending_composition_cancel = ref None in
  let window_has_focus = ref false in
  let raise_window () =
    if not offscreen_test then begin
      if Settings_window.accessory then begin
        Daemon_client.boot_mark "show settings";
        Sdl.show_window !win;
        Daemon_client.boot_mark "settings shown";
        present_accessory (Sdl.get_window_id !win)
      end else begin
        Sdl.raise_window !win;
        native_activate ()
      end
    end
  in
  let last_focused_repo = ref None in
  let record_focused_graph () =
    let repo = if !window_has_focus then (Runtime.model ()).Model.repo else None in
    if repo <> !last_focused_repo then begin
      last_focused_repo := repo;
      Option.iter (Platform_native.local_storage_set "ls-last-repo") repo
    end
  in
  let capture_service = if mac_main_window then Some (Capture_service.install ()) else None in
  let capture_dialog_seen = ref false in
  let capture_visible = ref false in
  let show_capture () =
    capture_visible := true;
    Host_requests.ensure_ed_focus ();
    focused_text_input (Ui.focused ui);
    Daemon_client.boot_mark "show quick capture";
    Sdl.show_window !win;
    present_accessory (Sdl.get_window_id !win);
    Daemon_client.boot_mark "quick capture shown"
  in
  let update_capture () =
    if capture_window then begin
      let opened = Dialogs_state.is_open "quick-add" in
      if opened then capture_dialog_seen := true
      else if !capture_dialog_seen then request_quit ();
      let shortcut = Atomic.exchange capture_shortcut_requested false in
      (* Carbon consumes the chord before SDL. The foreground panel owns
         it even when blocks are selected and no editor has focus. *)
      if shortcut && !capture_visible && !window_has_focus && opened && not !close_preparing
         && Ui.open_menu ui = 0 && (current_ime ()).Lui_ime.marked_text = ""
         && Dialogs_state.is_top "quick-add"
      then Native_embed.with_entry_lock Editor_actions.quick_add_blocks_to_today
      else if shortcut && !capture_visible && not !close_preparing && opened then
        show_capture ()
    end
  in
  let native_popup_seen = ref 0 in
  let present_native_popup_menu ~use_native_popup_menus =
    if use_native_popup_menus && !window_has_focus then begin
      let menu = Ui.overlay_top ui in
      if menu <> !native_popup_seen then begin
        let rect_of id =
          match shifted_layout_rect id with
          | Some r when r.Lui_scene.w > 0. && r.h > 0. ->
              let layout_units value = value /. !scale_cell in
              Some (Lui_scene.rect (layout_units r.x) (layout_units r.y)
                (layout_units r.w) (layout_units r.h))
          | _ -> None in
        let window_scale = !scale_cell /. !backing_scale in
        match Host_interaction.native_menu_position store menu ~rect_of ~window_scale with
        | `Awaiting_anchor -> ()
        | position ->
          native_popup_seen := menu;
          let anchor = match position with `At_anchor value -> Some value | _ -> None in
          let x, y = Ui.pointer ui in
          let coordinate name fallback = match Lui_store.prop store menu name with
          | Some (Lui_protocol.FloatValue value) -> value
          | Some (Lui_protocol.IntValue value) -> float value
          | _ -> fallback in
          let x, y = coordinate "x" x, coordinate "y" y in
          Option.iter (fun spec ->
            let selected = Host_requests.popup_native_menu spec in
            let trigger_owned = Lui_overlay.trigger_owned store menu in
            if trigger_owned then Ui.dismiss_menu_on_outside_press ui store [];
            if selected <> -1 then begin
              let modifiers = Host_requests.native_menu_selected_modifiers () in
              let detail : Lui_protocol.pointer_detail =
                { x; y; modifiers; button = 0;
                  target_class = Option.value ~default:""
                    (Lui_store.string_prop store selected "style-class") } in
              let press_detail = Lui_protocol.PressDetail (selected, detail) in
              if Lui_query.event_supported store selected press_detail then
                apply_action (Dispatch press_detail);
              let press = Lui_protocol.Press selected in
              if Lui_query.event_supported store selected press then
                apply_action (Dispatch press)
            end;
            if not trigger_owned && Lui_query.event_supported store menu (Lui_protocol.Dismiss menu) then
              apply_action (Dispatch (Lui_protocol.Dismiss menu));
            host_req_repaint := true)
          (Host_interaction.native_menu_spec ?anchor store menu
             ~x:(x *. window_scale) ~y:(y *. window_scale))
      end
    end
  in
  let dropped_files = ref [] in
  (* A key that moved focus belongs to the host through its release, even
     when its keydown has already handed the keyboard to a webview. *)
  let browser_keys = Hashtbl.create 4 in
  let pdf_pinch = ref None and image_pinch = ref None in
  let pinch ~phase ~x ~y ~scale =
    if phase = `Begin then Wheel.cancel wheel_motion;
    if phase <> `Update then begin
      pdf_pinch := None;
      image_pinch := None
    end;
    let capture_anchor = capture_lightbox_anchor ~pinch:image_pinch (x, y) in
    if Native_embed.with_entry_lock (fun () ->
         Asset_dom.pinch_lightbox ~capture_anchor ~phase ~scale) then
      host_req_repaint := true
    else if phase <> `End
         && Ui.overlay_top ui = 0 && Ui.open_menu ui = 0
         && fst (pdf_canvas_present ())
         && Host_pdf_viewer.handle_gesture ~pinch:pdf_pinch store ~scale:!scale_cell
              ~rect_of:shifted_rect
              ~hit_path:(fun ~x ~y -> hit_path ~spatial:(spatial_index ()) store rects ~x ~y)
              ~x ~y (`Zoom (if phase = `Begin then 1. else scale))
    then invalidate_component_paint ()
  in
  let drain_events ~open_link_block_menu () =
    let handle_event ~injected e =
        component_input := false;
        let event = Sdl.Event.value e in
        (match event.kind with
         | Sdl.Event.Mouse_button_down _ | Key_down _
         | Window (Focus_lost, _, _) -> Wheel.cancel wheel_motion
         | _ -> ());
        if event.window_id = Sdl.get_window_id !win then
          (match event.kind with
           | Sdl.Event.Drop_begin -> dropped_files := []
           | Sdl.Event.Drop_file path -> dropped_files := path :: !dropped_files
           | Sdl.Event.Drop_complete ->
               let paths = List.rev !dropped_files in
               dropped_files := [];
               let x, y = Ui.pointer ui in
               let path = hit_path ~spatial:(spatial_index ()) store rects
                 ~x:(x *. !scale_cell) ~y:(y *. !scale_cell) in
               if paths <> [] then
                 (match List.find_map (fun node -> Option.bind
                    (Lui_query.data_attr store node "data-chat-pane") int_of_string_opt) path with
                 | Some id -> Host.enqueue (fun () -> Chats_host.deliver id (chat_paths paths))
                 | None -> Native_embed.enqueue_platform_event "file-drop"
                   (Js.Json.JObject
                     [ "paths", Js.Json.JArray
                         (Array.of_list (List.map (fun path -> Js.Json.JString path) paths)) ]))
           | _ -> ());
        (match event.kind with
         | Sdl.Event.User code when code = Bridge.wakeup_event_code ->
             Bridge.note_wakeup_event_consumed ()
         | _ -> ());
        (match event.kind with
         | Sdl.Event.Other kind when linux && kind = Sdl3.Sdl.event_system_theme_changed ->
           Native_embed.enqueue_system_appearance (sdl_prefers_dark ())
         | Sdl.Event.Window ((Restored | Shown), _, _)
           when windows_caption && event.window_id = Sdl.get_window_id !win ->
           last_caption := None
         | Sdl.Event.Window ((Focus_lost | Hidden | Minimized), _, _)
           when event.window_id = Sdl.get_window_id !win ->
           scrollbar_drag := None;
           set_hovered_scrollbar None;
           if Host_media.cancel_pointer store then begin
             Lui_host.invalidate_paint host;
             host_req_repaint := true
           end
         | _ -> ());
        (if Sys.win32 && software_window &&
            (match event.kind with
             | Sdl.Event.Display_changed -> true
             | Sdl.Event.Window ((Display_changed | Focus_gained), _, _) ->
               event.window_id = Sdl.get_window_id !win
             | _ -> false) then begin
           let coverage = window_coverage () in
           if coverage <> !display_coverage then begin
             display_coverage := coverage;
             Lui_host.invalidate_paint host;
             host_req_repaint := true
           end
         end);
        (match event.kind with
         | Sdl.Event.Window ((Focus_gained | Focus_lost as focus), _, _)
           when event.window_id = Sdl.get_window_id !win ->
           window_has_focus := (focus = Focus_gained);
           code_editor_window_focused := (focus = Focus_gained);
           Logseq_codemirror.sync_window_focus ()
         | _ -> ());
        (match event.kind with
         | Sdl.Event.Window (Other_window kind, _, _)
           when Sys.win32 && event.window_id = Sdl.get_window_id !win
             && kind = Sdl3.Sdl.event_window_mouse_leave
             && !scrollbar_drag = None && !window_drag = None ->
           set_hovered_scrollbar None
         | Sdl.Event.Window (Exposed, _, _)
           when wayland && event.window_id = Sdl.get_window_id !win ->
           host_req_repaint := true
         | Sdl.Event.Window (Other_window kind, _, _)
           when event.window_id = Sdl.get_window_id !win
             && kind = Sdl3.Sdl.event_window_leave_fullscreen -> (
           video_owns_window_fullscreen := false;
           if Option.is_some (Host_media.presentation_surface store) then
             Native_embed.with_entry_lock Asset_dom.close_video_fullscreen;
           match Sdl3.Categories.Video.Window.sync !win with
           | Ok () -> restore_windowed_geometry ()
           | Error (`Msg message) ->
             warn "fullscreen exit sync failed: %s" message)
         | Sdl.Event.Window (Resized, width, height)
           when event.window_id = Sdl.get_window_id !win
             && not (window_is_fullscreen ())
             && Sdl.get_window_size !win = (width, height) ->
           windowed_size := (width, height)
         | Sdl.Event.Window (Moved, x, y)
           when event.window_id = Sdl.get_window_id !win
             && not (window_is_fullscreen ())
             && (match Sdl.get_window_position !win with
                 | Ok position -> position = (x, y)
                 | Error _ -> false) ->
           windowed_position := Some (x, y)
         | _ -> ());
        dbg "sdl event window=%d" event.window_id;
        metrics.event_count <- metrics.event_count + 1;
        (match event.kind with
         | Sdl.Event.Display_changed ->
             update_replay_interval ();
             if Host_platform.is_macos then begin
               (* Display topology can change screen coordinates without
                  changing the window's drawable size. *)
               incr window_screen_epoch;
               host_req_repaint := true
             end
         | Sdl.Event.Window (Display_changed, _, _) ->
             update_replay_interval ()
         | _ -> ());
        let backing_changed = match event.kind with
          | Sdl.Event.Display_changed when x11 ->
              incr window_screen_epoch; true
          | Sdl.Event.Window ((Moved | Pixel_size_changed | Display_scale_changed | Display_changed), _, _) ->
              incr window_screen_epoch; true
          | _ -> false in
        let input =
          if backing_changed then
            let width, height = Sdl.get_window_size !win in
            Some (Input.Resize (width, height))
          else
            let was_shift = cursor_shift () in
            let converted = Native_window.input_of_event input_state e in
            if was_shift <> cursor_shift () then refresh_cursor ();
            match converted, event.kind with
            | _, Sdl.Event.Window (Close_requested, _, _) ->
                request_close ();
                None
            | Some (Input.Move (x, y)), _ ->
                if event.window_id = Sdl.get_window_id !win then
                  note_window_motion x y;
                let x, y = window_to_layout x, window_to_layout y in
                if Wheel.active wheel_motion then begin
                  let target (x, y) =
                    dom_hit_path ~x ~y () |> List.find_opt (fun id ->
                      Ui.scrollable store id || Lui_store.kind store id = "extension:logseq-pdf"
                      || Option.is_some (Lui_query.data_attr store id "data-plugin-canvas-wheel"))
                  in
                  if target (Ui.pointer ui) <> target (x, y) then Wheel.cancel wheel_motion
                end;
                Some (Input.Move (x, y))
            | Some (Input.Button_down (x, y, button, clicks, mods)), _ ->
                Some (Input.Button_down
                  (window_to_layout x, window_to_layout y, button, clicks, mods))
            | Some (Input.Button_up (x, y, button, mods)), _ ->
                Some (Input.Button_up (window_to_layout x, window_to_layout y, button, mods))
            | None, Sdl.Event.Window (Focus_lost, _, _)
              when (current_ime ()).Lui_ime.marked_text <> "" ->
              (* macOS does not reliably resume the IME candidate session
                 after app switching: SDL can leave stale inline preedit that
                 Enter no longer commits. Treat window blur as a canceled
                 empty commit so both the host IME session and shared editor
                 composition close cleanly. *)
              Some (Input.Text_input "")
            | converted, _ -> converted
        in
        if event.window_id = Sdl.get_window_id !win then
          (match input with
           | Some (Input.Button_down _ as button_input)
           | Some (Input.Button_up _ as button_input) ->
               note_input_button_state button_input
           | _ -> ());
        let input =
          if Atomic.get renderer_reload_pending || !close_preparing then
            match input with
            | Some (Input.Move _ | Input.Button_down _ | Input.Button_up _
                   | Input.Wheel _ | Input.Wheel_mods _ | Input.Key_down _
                   | Input.Text_input _ | Input.Text_editing _ | Input.Paste _) -> None
            | _ -> input
          else input
        in
        (* Auto-repeat is a rate signal, not a sequence of distinct key
           presses. Once the host falls about one repeat tick behind, older
           structural repeats have already missed their visible frame and
           would otherwise keep mutating the outline after key release.
           Distinct physical presses have repeat=false and remain lossless. *)
        let stale_repeat =
          match input, event.kind with
          | Some (Input.Key_down ((Input.Return | Input.Backspace | Input.Delete), _, true)),
            Sdl.Event.Key_down _ ->
            Int64.sub (Sdl.get_ticks_ns ()) event.timestamp_ns > 50_000_000L
          | _ -> false
        in
        let input = if stale_repeat then None else input in
        (* Menu commands and physical shortcuts share this key path. *)
        let browser_handled = match event.kind with
          | Sdl.Event.Key_down key when key.repeat && Hashtbl.mem browser_keys key.scancode -> true
          | Sdl.Event.Key_down key ->
            let handled = browser_key ~injected input in
            if handled then Hashtbl.replace browser_keys key.scancode ()
            else Hashtbl.remove browser_keys key.scancode;
            handled
          | Sdl.Event.Key_up key when Hashtbl.mem browser_keys key.scancode ->
            Hashtbl.remove browser_keys key.scancode;
            true
          | Sdl.Event.Window (Focus_lost, _, _) -> Hashtbl.clear browser_keys; false
          | _ -> false in
        let webview_editing = browser_handled || match input, event.kind with
          | Some (Input.Key_down (_, mods, _)), Sdl.Event.Key_down key
            when Host_platform.is_macos && mods.meta && not (mods.ctrl || mods.alt)
              && Ui.focused ui = 0 && Ui.overlay_top ui = 0 && Ui.open_menu ui = 0
              && not (Keyboard_capture.active ()) ->
              let scancode = Native_window.shortcut_scancode ~mac:true ~scancode:key.scancode
                ~keycode:key.keycode ~modified_keycode:key.modified_keycode ~keymod:key.keymod in
              let command = match dom_key scancode, mods.shift with
                | "c", false -> Some "copy:" | "x", false -> Some "cut:"
                | "v", false -> Some "paste:" | "a", false -> Some "selectAll:"
                | "z", false -> Some "undo:" | "z", true -> Some "redo:"
                | _ -> None in
              Option.exists (webview_edit event.window_id) command
          | _ -> false in
        (* Injected snapshots have no raw SDL payload for embedded WebKit. *)
        let webview_handled = not webview_editing &&
          match input with
          | Some (Input.Key_down (_, mods, _)) when Host_platform.is_macos &&
              Host_webviews.has_keyboard_focus webviews ->
              (* WebKit already received ordinary keys. Command equivalents
                 still reach the application menu and pane shortcuts. *)
              not mods.meta && Ui.overlay_top ui = 0 && Ui.open_menu ui = 0
          | _ -> not injected && event.window_id = Sdl.get_window_id !win
          && Host_webviews.forward_sdl_event webviews
               ~hit_path:(fun ~x ~y -> dom_hit_path ~x:(window_to_layout x) ~y:(window_to_layout y) ())
               e event in
        if event.window_id = Sdl.get_window_id !win && event.kind = Sdl.Event.User 0x4c535750 then begin
          (* AppKit delivers this click directly to WebKit. Release the host
             text input so SDL cannot also interpret the page's keystrokes. *)
          Ui.set_focused ui store 0;
          apply_action (Focus_changed 0);
          let x, y = webview_press_point event.window_id in
          let path = dom_hit_path ~x:(window_to_layout x) ~y:(window_to_layout y) () in
          Option.iter (fun id ->
            Host_webviews.focus_browser webviews id;
            focus_tool id) (List.find_opt (fun id ->
            Lui_store.kind store id = "extension:" ^ Browser_pane.identifier) path);
          emit_dom "ls:webview-press" 0 []
        end else if webview_editing then ()
        else if webview_handled then begin
          match input with
          | Some (Input.Button_down (x, y, button, clicks, mods)) ->
            if button = Input.Left then emit_dom "ls:webview-press" 0 [];
            (* Let document listeners commit an outside editor without arming
               a Logseq pointer gesture owned by the embedded page. *)
            emit_dom "mousedown" (dom_hit ~x ~y ())
              (pointer_fields ~x ~y ~button:(Input.button_to_int button)
                 ~buttons:0 ~mods ~extra:[("detail", string_of_int clicks)])
          | _ -> ()
        end else begin
        (match event.kind with
         | Sdl.Event.Window ((Restored | Exposed | Shown | Focus_gained), _, _)
           when !always_on_top ->
           (* Fullscreen transitions can reset the Cocoa window level even
              though the menu-owned pinned state remains enabled. *)
           always_on_top_dirty := true
         | _ -> ());
        (if match event.kind with Sdl.Event.Window (Focus_lost, _, _) -> true | _ -> false
         then begin
           Host_terminal.cancel_drag ();
           dom_buttons := 0;
           input_buttons := 0;
           dom_down := None;
           window_drag := None;
           Option.iter (fun (_, scroll, _) -> set_window_thumb scroll None) !window_thumb;
           Host_requests.reset_editor_pointer editor_pointer;
           edge_scroll_stop ();
           fold_press := None;
           backdrop_pressed := false;
           cancel_captured_pointer ();
           (* A button-up outside the window never reaches us — release
              the text-input hold or wanted stays ignored forever. Window
              listeners use the same DOM blur contract as the web host to
              cancel pointer gestures whose release may never arrive. *)
           Native_window.hold_pointer text_input false;
           Platform.emit_event "blur" (Js.Json.JObject [])
         end);
        let key_name = match input, event.kind with
         | Some (Input.Key_down _), Sdl.Event.Key_down key ->
           let name = dom_key key.scancode in
           Renderer_metrics.note_key metrics name;
           Some name
         | Some (Input.Text_input text), _ -> Renderer_metrics.note_text metrics text; None
         | _ -> None
        in
        (match input with
         | Some (Input.Button_down (_,_,Input.Left,_,_)) -> Native_window.hold_pointer text_input true
         | Some (Input.Button_up (_,_,Input.Left,_)) -> Native_window.hold_pointer text_input false
         | _ -> ());
        (match input with
         | Some (Input.Key_down _ | Input.Text_input _ | Input.Text_editing _) ->
             Host_requests.drain_dom_focus ()
         | _ -> ());
        (match input, event.kind with
         | Some (Input.Key_down (Input.Other scancode, mods, false)), _
           when Sys.win32 && event.window_id = Sdl.get_window_id !win
             && not (mods.Input.ctrl || mods.meta || mods.alt)
             && (match scancode with
                 | 67 -> mods.shift (* F10 *)
                 | 101 -> not mods.shift (* Application / context-menu key *)
                 | _ -> false) ->
             if open_link_block_menu () then on_component_input ()
         | Some (Input.Key_down (_, mods, repeat)), Sdl.Event.Key_down { scancode; keycode; _ }
           when Sys.win32 && event.window_id = Sdl.get_window_id !win
             && mods.ctrl && not (Keyboard_capture.active ())
             && (current_ime ()).Lui_ime.marked_text = "" ->
             let key = dom_key (Native_window.layout_scancode ~scancode ~keycode) in
             let available binding =
               Native_embed.with_entry_lock (fun () -> not (Keymap_data.custom_binding_exists binding))
             in
             (match Host_interaction.windows_window_shortcut mods ~repeat key with
              | Some `Restart when available "ctrl+r" ->
                  on_component_input (); restart_renderer ()
              | Some `New_window when available "ctrl+shift+n" ->
                  on_component_input (); new_window ()
              | _ -> ())
         | _ -> ());
        (match input with
         | Some (Input.Key_down _ | Input.Text_input _) when not (Keyboard_capture.active ())
             && not !component_input && not (block_context_menu_key_target ()) ->
             Host_requests.ensure_ed_focus ()
         | _ -> ());
        let key_pre_dispatched =
          match input, event.kind with
          | Some (Input.Key_down (key, mods, repeat)), Sdl.Event.Key_down sdl_key
            when not !component_input && shared_keydown_first key mods ->
              let menu_owned = block_context_menu_key_target () in
              on_dom_key ~before_default:true ~down:true
                ~scancode:sdl_key.scancode ~keycode:sdl_key.keycode
                ~keymod:sdl_key.keymod ~repeat ();
              if menu_owned then on_component_input ();
              drain_keydown_focus ~menu_owned key;
              true
          | _ -> false
        in
        (match input with
         | Some input ->
           note_input ~timestamp_ns:event.timestamp_ns input;
           (* Native selection menus are modeless in the host loop. Input
              delivered to the SDL scene is outside the GTK menu by
              definition, especially control-injected input that GTK can
              never observe; close the menu before that input mutates the
              selection or editor underneath it. *)
           (match input with
            | Input.Button_down _ | Input.Key_down _ | Input.Text_input _ ->
                cancel_selection_menu ()
            | _ -> ());
           (* Pan observing must precede the consume/component gates: a
              lightbox press is legitimately consumed by overlay or
              component input handling, but the gesture still needs the
              button stream to arm and release. *)
           observe_lightbox_pan input
         | None -> ());
        (match input with
         | Some (Input.Resize (w, h)) when backing_changed || (w, h) <> !window_size ->
           apply_actions
             (handle_input (Input.Resize (w, h)))
         | Some (Input.Resize _) -> ()
         | Some _ when !component_input -> ()
         | Some input when consume_backdrop_input input -> on_component_input ()
         | Some input ->
           let editor_target () =
             let tgt = Ui.focused ui in
             if tgt <> 0 && Lui_store.kind store tgt = "extension:logseq-editor"
             then Some tgt
             else None
           in
           let send_editor_event tgt name payload =
             apply_patches
               (Native_embed.extension_event tgt "logseq-editor" name payload)
           in
           let send_composition tgt state text =
             send_editor_event tgt "composition"
               (Printf.sprintf
                  {|{"state":%s,"text":%s,"range":"0,%d"}|}
                  (jstr state) (jstr text) (String.length text))
           in
           let ime_before = current_ime () in
           let marked_before = ime_before.Lui_ime.marked_text in
           let composing_before = marked_before <> "" in
           let target_before = editor_target () in
           let terminal = Ui.focused ui in
           (match target_before, input with
            | None, Input.Text_editing (text, cursor, len) when Host_terminal.is_terminal store terminal ->
                Host_interaction.Editor_ime.feed editor_ime ~sink:terminal (`Editing (text, cursor, len));
                repaint_node terminal
            | None, Input.Key_down _ when composing_before && Host_terminal.is_terminal store terminal -> ()
            | None, Input.Text_input text when composing_before && Host_terminal.is_terminal store terminal ->
                Host_interaction.Editor_ime.feed editor_ime ~sink:terminal (`Commit text);
                repaint_node terminal;
                dispatch_input ?key_name input
            | Some sink, Input.Text_editing (text, cursor, len) ->
                Host_interaction.Editor_ime.feed editor_ime ~sink (`Editing (text, cursor, len))
            | Some sink, Input.Text_input text when composing_before ->
                Host_interaction.Editor_ime.feed editor_ime ~sink (`Commit text)
            | Some _, Input.Key_down _ when composing_before -> ()
            | _, Input.Wheel_mods _ when Host_platform.is_macos && not injected ->
                native_wheel := Some (Native_window.wheel_source event.window_id event.timestamp_ns);
                dispatch_input ?key_name input;
                native_wheel := None
            | _ -> dispatch_input ?key_name input);
           observe_edge_scroll input;
           (match input with
            | Input.Key_down _ when composing_before ->
              (* SDL/LUI already gave the key to the IME. Do not leak the
                 same key into the app's DOM-key path, where Enter or
                 Backspace would act on the editor behind the composition. *)
              on_component_input ()
            | _ -> ());
           let ime_after = current_ime () in
           let marked_after = ime_after.Lui_ime.marked_text in
           (match input, target_before with
            | Input.Text_editing _, Some tgt ->
              (* SDL clears marked text immediately before both commits and
                 cancellations. Defer the empty-preedit cancel until this
                 event batch is drained: a following text-input event in the
                 same batch is the commit payload, while no following commit
                 means the composition really was canceled. *)
              if marked_before = "" && marked_after <> "" then begin
                (match !pending_composition_cancel with
                 | Some old_tgt -> send_composition old_tgt "cancel" ""
                 | None -> ());
                pending_composition_cancel := None;
                send_composition tgt "start" "";
                send_composition tgt "update" marked_after
              end
              else if marked_before <> "" && marked_after = "" then
                pending_composition_cancel := Some tgt
              else if marked_after <> "" && marked_after <> marked_before then
                send_composition tgt "update" marked_after
            | _ -> ());
           let composition_input =
             match input with
             | Input.Text_input _ | Input.Text_editing _ -> true
             | _ -> false
           in
           (match target_before with
            | Some tgt
              when composing_before && marked_after = "" && not composition_input ->
              (* Focus loss and other non-text transitions cancel host-side
                 composition without producing a text commit. *)
              Host_interaction.Editor_ime.feed editor_ime ~sink:tgt (`Focus false);
              send_composition tgt "cancel" ""
            | _ -> ());
           (match input, editor_target () with
            | Input.Text_input s, Some tgt when not !component_input ->
              (* Ordinary text still arrives as insert. SDL clears preedit
                 before delivering the commit payload, so the deferred empty
                 preedit state also counts as an open composition here. *)
              let had_pending_composition =
                !pending_composition_cancel = Some tgt
              in
              if had_pending_composition then pending_composition_cancel := None;
              if composing_before || had_pending_composition then
                if s = "" then send_composition tgt "cancel" ""
                else send_composition tgt "end" s
              else if s <> "" then
                send_editor_event tgt "insert"
                  (Printf.sprintf {|{"text":%s}|} (jstr s))
            | _ -> ())
         | None -> ());
        if not !component_input && not key_pre_dispatched && not stale_repeat then emit_dom_event e
        end;
        (* Count mailbox work when it drains and Cocoa exposures when they paint. *)
        match event.kind with
        | Sdl.Event.User code when use_cocoa && code = Bridge.wakeup_event_code -> 0
        | Sdl.Event.Window (Exposed, _, _) when use_cocoa -> 0
        | _ -> 1
    in
    let drag_at ~x ~y =
      Option.is_some (scrollbar_hit x y) ||
      List.exists (fun id ->
        (pointer_capture_enabled id &&
         Lui_store.string_prop store id "style-class" = Some "image-resize") ||
        (Lui_store.kind store id = "extension:logseq-pdf" &&
         Host_pdf_viewer.scrollbar_hit store id ~scale:!scale_cell ~rect_of:shifted_rect ~x ~y))
        (scrollbar_path x y)
    in
    let dispatch_touch action =
      let send kind =
        let event = Sdl.Event.make ~timestamp_ns:(Sdl.get_ticks_ns ())
          ~window_id:(Sdl.get_window_id !win) kind in
        ignore (handle_event ~injected:false (Sdl.Event.of_event event))
      in
      let move x y =
        let to_window v = v *. (!scale_cell /. !backing_scale) in
        let x = to_window x and y = to_window y in
        send (Mouse_motion { x; y; xrel = 0.; yrel = 0. });
        x, y
      in
      let button x y : Sdl.Event.button =
        let x, y = move x y in
        { x; y; button = 1; clicks = 1 }
      in
      match action with
      | Sdl.Touch.Mouse event ->
          ignore (handle_event ~injected:false (Sdl.Event.of_event event))
      | Sdl.Touch.Tap { x; y } ->
          let button = button x y in
          send (Mouse_button_down button);
          send (Mouse_button_up button)
      | Drag { phase; x; y } ->
          (match phase with
           | `Begin -> send (Mouse_button_down (button x y))
           | `Update -> ignore (move x y)
           | `End -> send (Mouse_button_up (button x y)))
      | Scroll { x; y; dx; dy } ->
          ignore (move x y);
          (* LUI wheel units are 44 layout points; drag moves the content. *)
          let wheel = Input.Wheel (-.dx /. 44., dy /. 44.) in
          note_input wheel;
          dispatch_input wheel
      | Pinch { phase; x; y; scale } -> pinch ~phase ~x ~y ~scale
    in
    let poll_input e =
      let event = Sdl.Event.value e in
      if use_cocoa || (event.window_id <> 0 && event.window_id <> Sdl.get_window_id !win) then
        handle_event ~injected:false e
      else begin
        (match event.kind with
         | Sdl.Event.Window ((Focus_lost | Hidden | Minimized), _, _) ->
             List.iter dispatch_touch (Sdl.Touch.cancel touch)
         | _ -> ());
        match Sdl.Touch.handle ~drag_at touch ~width:(float !win_w) ~height:(float !win_h) e with
        | None -> handle_event ~injected:false e
        | Some actions -> List.iter dispatch_touch actions; 1
      end
    in
    let rec drain n =
      if Sdl.poll_event (Some e) then begin
        let activity = poll_input e in
        drain (n + activity)
      end else
        match Queue.take_opt test_events with
        | Some event ->
            let activity = handle_event ~injected:true event in
            drain (n + activity)
        | None -> n in
    List.iter dispatch_touch !canceled_touch;
    canceled_touch := [];
    let n = drain 0 in
    while not (Queue.is_empty trackpad_pinches) do
      let phase, scale = Queue.take trackpad_pinches in
      let phase = match phase with 0 -> `Begin | 1 -> `Update | _ -> `End in
      let x, y = match !last_window_ptr with
        | Some (x, y) -> window_to_layout x, window_to_layout y
        | None -> Ui.pointer ui in
      pinch ~phase ~x ~y ~scale
    done;
    let inertia =
      if Sdl.Touch.active touch then Sdl.Touch.tick touch ~now_ns:(Sdl.get_ticks_ns ())
      else [] in
    List.iter dispatch_touch inertia;
    let n = n + List.length inertia in
    (match !pending_composition_cancel with
     | Some tgt ->
       pending_composition_cancel := None;
       apply_patches
         (Native_embed.extension_event tgt "logseq-editor" "composition"
            {|{"state":"cancel","text":"","range":"0,0"}|})
     | None -> ());
    n
  in
  (* ---- boot the embedded app ---- *)
  Lui_shell.set_app_name app_name;
  ignore (Lui_shell.set_window_title "Logseq");
  (* The selected platform and generic host profile drive the app's
     shortcuts, app-icons push and host-gated views. *)
  let init_patches = initial_patches () in
  Host.enqueue Native_embed.maybe_autoload_plugins;
  if Host_platform.is_macos && not capture_window then begin
    native_install_menus (not Settings_window.is_child);
    if not Settings_window.is_child then begin
      let update_close_keys _ =
        let bound id shift =
          Keymap_data.matches_key id ~key:"w" ~meta:true ~ctrl:false ~alt:false ~shift
        in
        native_close_menu_keys (bound "tabs/close" false) (bound "window/close" true)
      in
      Native_embed.with_entry_lock (fun () ->
        update_close_keys (Keymap_data.revision ());
        Keymap_data.on_shortcuts_changed update_close_keys)
    end
  end;
  let updater_started = ref false in
  let start_updater () =
    if not !updater_started then begin
      updater_started := true;
      if Host_platform.is_macos && not capture_window && test_control = None then
        match Native_window.updater_start () with
        | 0 -> ()
        | mode ->
            Daemon_client.boot_mark "Sparkle started";
            Settings_page.install_updater ~automatic:(mode = 2)
              ~check:Native_window.updater_check ~set_auto:Native_window.updater_auto
    end
  in
  if window <> Boot.Main || accessory then start_updater ();
  if not capture_window then
    Settings_window.install ~accessory_enabled:mac_main_window ~prepare_pipe:prepare_capture_pipe ~raise_window ~quit:request_quit
      ~control:desktop_server_control;
  if Settings_window.is_child then ignore (Lui_shell.set_window_title (I18n.t "nav/settings"));
  let use_native_popup_menus =
    Native_embed.with_entry_lock Ui_services.env_component_menus in
  Daemon_client.boot_mark "app initialized";
  apply_patches init_patches;
  Daemon_client.boot_mark "init patches applied";
  (* No synchronous first paint: the frame loop repaints once after
     draining the mailbox, so boot pumps are not each gated behind a
     full layout+shaping+render pass. *)
  populate_rects ();
  Text_engine.bind_input text_engine ui;
  Ui.set_content_rect ui engine_rect;
  let module Ids = Host_interaction.Node_ids in
  let ax_modal_hidden = ref Ids.empty in
  let modal_visibility_changes modal =
    let hidden =
      match modal with
      | None -> Ids.empty
      | Some modal ->
        (* Keep the structural paths to the active modal and any popovers
           it owns. A portaled popover may live outside the modal subtree. *)
        let _, light_overlays = presented_overlay_state () in
        let surfaces =
          List.fold_left (fun ids (id, _) ->
            if Lui_query.in_scope store ~scope:modal id then Ids.add id ids
            else ids) (Ids.singleton modal) light_overlays
        in
        let rec keep_path paths id =
          if Ids.mem id paths then paths
          else
            let paths = Ids.add id paths in
            match Lui_store.parent store id with
            | Some parent -> keep_path paths parent
            | None -> paths
        in
        let paths = Ids.fold (fun id paths -> keep_path paths id)
          surfaces Ids.empty in
        let rec hide_branches hidden id =
          if Ids.mem id surfaces then hidden
          else if Ids.mem id paths then
            List.fold_left hide_branches hidden (Lui_store.child_ids store id)
          else Ids.add id hidden
        in
        List.fold_left hide_branches Ids.empty (Lui_store.root_ids store)
    in
    let previous = !ax_modal_hidden in
    ax_modal_hidden := hidden;
    Ids.elements (Ids.union (Ids.diff previous hidden) (Ids.diff hidden previous))
  in
  let a11y =
    Lui_a11y.of_store store ~hidden:(fun id ->
      (not (Ids.is_empty !fitting_hidden) && Ids.mem id !fitting_hidden)
      || (not (Ids.is_empty !ax_modal_hidden) && Ids.mem id !ax_modal_hidden)
      || (Host_platform.is_macos
          && Lui_overlay.menu_hidden store ~open_menu:(Ui.open_menu ui) id))
  in
  let is_ax_block_content id =
    Option.fold ~none:false ~some:(String.starts_with ~prefix:"block-content-")
      (Lui_store.string_prop store id "accessibility-identifier")
  in
  let ax_block_edit_data id =
    match Lui_store.string_prop store id "data-attrs" with
    | None ->
      Text_engine.Int_tbl.remove ax_block_edit_cache id;
      None
    | Some raw ->
      match Text_engine.Int_tbl.find_opt ax_block_edit_cache id with
      | Some (previous, result) when previous == raw || previous = raw -> result
      | _ ->
        let attrs = Lui_protocol.data_attrs_decode raw in
        let result =
          match List.assoc_opt "data-edit-scope" attrs, List.assoc_opt "data-blockid" attrs with
          | Some scope, Some uuid -> Some (scope, uuid)
          | _ -> None
        in
        Text_engine.Int_tbl.replace ax_block_edit_cache id (raw, result);
        result
  in
  let rec find_ax_block_content ?(through_focusable = false) id =
    match Lui_a11y.find a11y id with
    | Some parent when through_focusable || not parent.state.focusable ->
      if is_ax_block_content id then Some parent
      else Option.bind parent.parent (find_ax_block_content ~through_focusable)
    | _ -> None
  in
  let ax_edit_target (node : Lui_a11y.node_a11y) =
    match node.role with
    | Static_text | Heading when not node.state.focusable ->
      Option.bind (Option.bind node.parent find_ax_block_content)
        (fun block -> ax_block_edit_data block.id)
    | _ -> None
  in
  let sole_ax_link (block : Lui_a11y.node_a11y) =
    let rec contains_link id =
      match Lui_a11y.find a11y id with
      | Some { role = Link; _ } -> true
      | Some node -> List.exists contains_link node.children
      | None -> false
    in
    let link = ref None in
    let rec scan id =
      match Lui_a11y.find a11y id with
      | Some { role = Link; state = { disabled = false; _ }; children; _ }
        when !link = None && not (List.exists contains_link children) ->
          link := Some id;
          true
      | Some { role = Group; state = { focusable = false; _ }; children; _ }
      | Some { role = Extension;
               ext_id = Some ("logseq-span" | "logseq-h1" | "logseq-h2"
                 | "logseq-h3" | "logseq-h4" | "logseq-h5" | "logseq-h6"
                 | "logseq-b" | "logseq-strong" | "logseq-i" | "logseq-em"
                 | "logseq-u" | "logseq-ins" | "logseq-del" | "logseq-s"
                 | "logseq-mark" | "logseq-sub" | "logseq-sup");
               state = { focusable = false; _ }; children; _ } ->
        List.for_all scan children
      | Some { role = Static_text; name; children = []; _ } ->
        Lui_store.string_prop store id "style-class" = Some "bracket"
        || Option.fold ~none:true ~some:(fun text -> String.trim text = "") name
      | _ -> false
    in
    if List.for_all scan block.children then !link else None
  in
  let ax_link_edit_target (node : Lui_a11y.node_a11y) =
    if node.role <> Link then None
    else
      match Option.bind node.parent find_ax_block_content with
      | Some block when sole_ax_link block = Some node.id -> ax_block_edit_data block.id
      | _ -> None
  in
  let ax_pure_link_ids () =
    Text_engine.Int_tbl.fold (fun id () acc ->
      match Lui_a11y.find a11y id with
      | Some node when not node.state.focusable && is_ax_block_content id ->
        (match sole_ax_link node with
         | Some link when Option.is_some (ax_block_edit_data id) -> link :: acc
         | _ -> acc)
      | _ -> acc) ax_block_content_nodes []
  in
  let ax_pressable node = Option.is_some (ax_edit_target node) in
  let rec in_modal_subtree id =
    Lui_overlay.overlay_class store id = `modal
    || Option.exists in_modal_subtree (Lui_store.parent store id)
  in
  let ax_show_menu ?(through_focusable = false) (node : Lui_a11y.node_a11y) =
    node.role = Link
    && Option.is_some
         (Option.bind node.parent (find_ax_block_content ~through_focusable))
    (* The block context menu is a global popup with no modal owner. *)
    && not (in_modal_subtree node.id)
  in
  let ax_frames = Text_engine.Int_tbl.create 64 in
  let ax_frame id = Option.value (Text_engine.Int_tbl.find_opt ax_frames id) ~default:Rects.zero in
  let editor_block id =
    if id <> 0 && Lui_store.mem store id
       && Lui_store.kind store id = "extension:logseq-editor"
    then Lui_store.string_prop store id "block-id"
    else None
  in
  let ax_rect_node id =
    match editor_block id with
    | Some _ -> Option.value (Lui_store.parent store id) ~default:id
    | None -> id
  in
  let reveal_ax_node id = apply_actions (Ui.scroll_show ui store (ax_rect_node id)) in
  let press_ax_node ?(link = false) ?(bounds = shifted_rect) id =
    reveal_ax_node id;
    populate_rects ();
    let r = bounds id in
    let r = if link then Text_engine.flow_press_rect text_engine ~rect_of:shifted_rect id r else r in
    let x = r.x +. r.w /. 2. and y = r.y +. r.h /. 2. in
    let path = hit_path ~spatial:(spatial_index ()) store rects ~x ~y in
    let target =
      if link && Lui_store.kind store id = "link" then
        (* Document-delegated link clicks need not have a LUI press handler. *)
        List.find_opt (fun hit -> Lui_store.kind store hit = "link") path
      else Lui_query.press_target store path in
    (* Reuse both pointer paths only if the click still belongs to
       this element. A queued action can outlive a popup or a row. *)
    if not (Lui_scene.rect_empty r) && !dom_buttons = 0
       && target = Some id then begin
      let x = x /. !scale_cell and y = y /. !scale_cell in
      let mods = Native_window.mods_of_keymod 0 in
      component_input := false;
      Native_window.hold_pointer text_input true;
      apply_actions (handle_input (Input.Button_down (x, y, Input.Left, 1, mods)));
      if not !component_input then on_dom_button_down ~x ~y ~btn:Input.Left ~clicks:1 ~mods;
      Native_window.hold_pointer text_input false;
      apply_actions (handle_input (Input.Button_up (x, y, Input.Left, mods)));
      if not !component_input then on_dom_button_up ~x ~y ~btn:Input.Left ~mods;
      true
    end else false
  in
  let layout_key () =
    Lui_store.layout_rev store, Lui_host.invalidation_count host, Ui.scroll_epoch ui in
  let linux_editor_layout = ref None in
  let linux_editor_geometry id text =
    match !linux_editor_layout with
      | Some (sink, source, layout, lines, bounds)
        when sink = id && source = text && layout = layout_key () -> lines, bounds
      | _ -> [], []
  in
  let linux_editor_snapshot id (model : Edit_model.t) =
    let line_starts, bounds = linux_editor_geometry id model.source in
    Lui_ax_linux.{ text = model.source;
                   anchor = Option.value model.anchor ~default:model.caret;
                   caret = model.caret; editable = model.composition = None;
                   line_starts; bounds }
  in
  let linux_editor_accepts_input id =
    !window_has_focus && Ui.focused ui = id
    && not (Host_webviews.has_keyboard_focus webviews)
    && not (Keyboard_capture.active ())
    && Lui_window.Ui.accepts_accessibility_input ui store id
  in
  let linux_editor_target id =
    if linux_editor_accepts_input id then editor_block id else None
  in
  let linux_editor_model id =
    (* Page titles own a standalone draft keyed by the focused editor sink. *)
    Option.bind (linux_editor_target id) (Native_embed.editor_model ~sink:id) in
  let linux_copy source lo hi =
    Lui_shell.clipboard_write (String.sub source lo (hi - lo))
  in
  let linux_paste () =
    match Lui_shell.clipboard_read () with
    | Some text when String.is_valid_utf_8 text && not (String.contains text '\000') ->
        Some text
    | _ -> None
  in
  let linux_edit_block id ~source request =
    Option.bind (linux_editor_target id) (fun bid ->
      let accepted = ref false in
      let accepts (model : Edit_model.t) =
        model.source = source && model.composition = None in
      let copy = linux_copy source in
      let select_exact model anchor caret =
        let selected = Edit_model.select model ~anchor ~focus:caret in
        if selected.anchor = Some anchor && selected.caret = caret then Some selected
        else None in
      let replace model lo hi text =
        Option.map (fun _ -> Edit_model.splice model lo hi text)
          (select_exact model lo hi) in
      (match (request : Lui_ax_linux.text_edit) with
       | Copy (lo, hi) ->
         accepted := Option.fold ~none:false ~some:(fun model ->
           accepts model && copy lo hi) (Native_embed.editor_model ~sink:id bid)
       | _ ->
         apply_patches (Native_embed.update_editor_model ~sink:id ~typing:false bid (fun model ->
           if not (accepts model) then model
           else
             let next = match request with
               | Select (anchor, caret) -> select_exact model anchor caret
               | Replace (lo, hi, text) -> replace model lo hi text
               | Cut (lo, hi) ->
                 (match replace model lo hi "" with
                  | Some next when lo < hi && copy lo hi -> Some next
                  | _ -> None)
               | Paste pos ->
                 Option.bind (linux_paste ()) (replace model pos pos)
               | Copy _ -> assert false in
             accepted := Option.is_some next;
             Option.value ~default:model next)));
      if !accepted then
        Option.map (linux_editor_snapshot id) (Native_embed.editor_model ~sink:id bid)
      else None)
  in
  let linux_code_editor id =
    if linux_editor_accepts_input id then Logseq_codemirror.accessibility_snapshot store id
    else None
  in
  let linux_code_snapshot id ~editable
      ({ text; anchor; head; _ } : Native_code_backend.accessibility_snapshot) =
    let line_starts, bounds = linux_editor_geometry id text in
    Lui_ax_linux.{ text; anchor; caret = head; editable; line_starts; bounds }
  in
  let linux_edit id ~source (request : Lui_ax_linux.text_edit) =
    match linux_code_editor id with
    | None -> linux_edit_block id ~source request
    | Some (before, read_only) ->
        if source <> before.text || Ui.marked ui <> "" then None
        else
          let edit = Logseq_codemirror.accessibility_edit ui store id before in
          let replace from_ to_ insert =
            let caret = from_ + String.length insert in
            edit ~edit:{ Lui_event_payloads.from_; to_; insert }
              ~anchor:caret ~head:caret ()
          in
          let next =
            match request with
            | Select (anchor, head) -> edit ~anchor ~head ()
            | _ when read_only -> None
            | Replace (lo, hi, text) -> replace lo hi text
            | Copy (lo, hi) -> if linux_copy source lo hi then Some before else None
            | Cut (lo, hi) ->
                if lo < hi && linux_copy source lo hi then replace lo hi "" else None
            | Paste pos -> Option.bind (linux_paste ()) (replace pos pos)
          in
          Option.map (linux_code_snapshot id ~editable:(not read_only)) next
  in
  (* The scene and Windows UI Automation both use physical client pixels. *)
  let windows_ax_rect (frame : Lui_scene.rect) =
    Lui_ax_windows.{ x = frame.x; y = frame.y; w = frame.w; h = frame.h }
  in
  let ax_window =
    if Sys.win32 then begin
      let frame_of id = Some (windows_ax_rect (ax_frame (ax_rect_node id))) in
      Some (Lui_ax_windows.attach ~frame_of ~pressable:ax_pressable a11y
        (native_ax_window (Sdl.get_window_id !win)))
    end else None
  in
  let ax_geometry_epoch () =
    metrics.layout_count, !hit_epoch, Ui.scroll_epoch ui,
    Ui.open_menu ui, !win_w, !win_h, !scale_cell
  in
  let collect_visible_ax_frames ?(on_frame = fun _ -> ()) ?after frames =
    Text_engine.Int_tbl.clear frames;
    walk_visible_frames ?after (fun id clipped ->
      Text_engine.Int_tbl.replace frames id clipped;
      on_frame id)
  in
  let linux_ax_frames = Text_engine.Int_tbl.create 64 and linux_ax_epoch = ref None in
  let linux_ax_rect id =
    let epoch = ax_geometry_epoch (), Lui_store.revision store in
    if !linux_ax_epoch <> Some epoch then begin
      collect_visible_ax_frames linux_ax_frames;
      linux_ax_epoch := Some epoch
    end;
    Text_engine.Int_tbl.find_opt linux_ax_frames id
  in
  let visible_press_rect id =
    Option.value (linux_ax_rect id) ~default:Rects.zero
  in
  let show_ax_context_menu ~target ~anchor =
    if !dom_buttons <> 0 || Keyboard_capture.active ()
       || Ui.modal_scope ui store <> None || (current_ime ()).Lui_ime.marked_text <> ""
    then false
    else begin
      reveal_ax_node anchor;
      populate_rects ();
      let r = visible_press_rect anchor in
      if Lui_scene.rect_empty r then false
      else begin
        let scale = !scale_cell in
        emit_dom_context_menu target ~mods:(Native_window.mods_of_keymod 0)
          ~x:((r.x +. r.w /. 2.) /. scale)
          ~y:((r.y +. r.h /. 2.) /. scale);
        true
      end
    end
  in
  let linux_block_editor_allowed target =
    not (Editor_keys.readonly_block_target (Some target))
    && target.Ui_services.closest Editor_keys.block_edit_exclusions = None
  in
  let linux_block_edit_target (node : Lui_a11y.node_a11y) =
    match node.name with
    | Some name when String.trim name <> "" && name <> "\u{200b}" ->
      Option.bind (ax_edit_target node) (fun block ->
        match !Platform.event_target_of node.id with
        | Some target ->
          let target = Ui_dom_native.el_of target in
          if linux_block_editor_allowed target then Some block else None
        | None -> None)
    | _ -> None
  in
  let linux_formula_target (node : Lui_a11y.node_a11y) =
    if node.role <> Image || node.state.focusable then None
    else
      Option.bind (!Platform.event_target_of node.id) (fun target ->
        let target = Ui_dom_native.el_of target in
        if target.Ui_services.attr Logseq_katex.source_attr = None
           || not (linux_block_editor_allowed target)
        then None
        else
          Option.bind (Option.bind node.parent find_ax_block_content) (fun block ->
            Option.map (fun edit -> block.id, edit) (ax_block_edit_data block.id)))
  in
  let linux_block_pressable node = Option.is_some (linux_block_edit_target node) in
  let linux_ax_show_menu (node : Lui_a11y.node_a11y) =
    let cloze_in_block =
      node.role = Toggle_button && has_class node.id "cloze"
      && Option.is_some (Option.bind node.parent find_ax_block_content)
    in
    (* A revealed cloze's focusable toggle can contain a link in the block. *)
    ax_show_menu ~through_focusable:true node
    || ((cloze_in_block || linux_block_pressable node)
        && not (in_modal_subtree node.id))
  in
  let rec page_menu_title id =
    if Option.exists (String.starts_with ~prefix:"page-menu-title-")
         (Lui_store.string_prop store id "accessibility-identifier")
    then Some id
    else Option.bind (Lui_store.parent store id) page_menu_title
  in
  let linux_ax_menu_kind ~formula (node : Lui_a11y.node_a11y) =
    if linux_ax_show_menu node then Some (`Block node.id)
    else if node.role = Text_area && Text_engine.is_code_editor store node.id
            && not (in_modal_subtree node.id)
    then
      Option.bind (Option.bind node.parent find_ax_block_content) (fun block ->
        Option.map (fun _ -> `Block block.id) (ax_block_edit_data block.id))
    else match formula with
      | Some (block, _) when not (in_modal_subtree node.id) -> Some (`Block block)
      | None when (node.role = Static_text || node.role = Image)
                  && Option.exists (fun name -> String.trim name <> "") node.name
                  && not (in_modal_subtree node.id) ->
          Option.map (fun title -> `Page title) (page_menu_title node.id)
      | _ -> None
  in
  let ax_link_is_editable id =
    match !Platform.event_target_of id with
    | Some target ->
      let target = Ui_dom_native.el_of target in
      not (Editor_keys.readonly_block_target (Some target))
      && target.Ui_services.closest Editor_keys.block_edit_exclusions_except_links = None
    | None -> false
  in
  let open_link_block_menu () =
    let id = Ui.focused ui in
    if Keyboard_capture.active () || !dom_buttons <> 0 || Ui.overlay_top ui <> 0
       || (current_ime ()).Lui_ime.marked_text <> ""
       || not (Ui.accepts_accessibility_input ui store id)
    then false
    else match Option.bind (Lui_a11y.find a11y id) ax_link_edit_target with
    | Some (scope, block_id) when ax_link_is_editable id ->
        let r = visible_press_rect id in
        if Lui_scene.rect_empty r then false
        else begin
          let scale = !scale_cell in
          apply_patches (Native_embed.open_link_block_menu ~scope ~block_id
            ~ax:((r.x +. r.w /. 2.) /. scale)
            ~atop:(r.y /. scale) ~abot:((r.y +. r.h) /. scale));
          true
        end
    | _ -> false
  in
  let linux_enter_block_editor target (node : Lui_a11y.node_a11y) =
    match target node with
    | Some (scope, uuid) when !dom_buttons = 0 && not (Keyboard_capture.active ()) ->
      apply_actions (Ui.scroll_show ui store node.id);
      apply_patches (Native_embed.enter_block_editor ~scope uuid);
      true
    | _ -> false
  in
  let edit_block_action = "edit-block" and show_menu_action = "show-menu" in
  let fold_code_action = "fold-code" and unfold_code_action = "unfold-code" in
  let linux_can_fold id =
    linux_editor_accepts_input id && Text_engine.is_code_editor store id
    && Ui.marked ui = ""
  in
  let linux_custom_actions_key = ref None in
  let linux_custom_actions ~visibility_changed () =
    let edit_label = I18n.t "editor/edit-block" in
    let block_menu_label = I18n.t "editor/show-block-menu" in
    let page_menu_label = I18n.t "page/show-menu" in
    let fold_label = I18n.t "editor/fold-code" in
    let unfold_label = I18n.t "editor/unfold-code" in
    let focused = Ui.focused ui in
    let fold_editor = if linux_can_fold focused then Some focused else None in
    let key = Lui_store.revision store, edit_label, block_menu_label, page_menu_label,
      fold_label, unfold_label, fold_editor in
    if visibility_changed = [] && !linux_custom_actions_key = Some key then None
    else begin
      linux_custom_actions_key := Some key;
      let custom name label : Lui_ax_linux.custom_action =
        { action = { name; description = label }; localized_name = label }
      in
      let edit = custom edit_block_action edit_label in
      let block_menu = custom show_menu_action block_menu_label in
      let page_menu = custom show_menu_action page_menu_label in
      let fold = custom fold_code_action fold_label in
      let unfold = custom unfold_code_action unfold_label in
      let nodes = Lui_a11y.flatten a11y in
      let editable_links =
        ax_pure_link_ids () |> List.filter ax_link_is_editable |> Ids.of_list
      in
      Some (List.filter_map (fun (node : Lui_a11y.node_a11y) ->
        let formula = linux_formula_target node in
        let actions = match linux_ax_menu_kind ~formula node with
          | Some (`Block _) -> [block_menu]
          | Some (`Page _) -> [page_menu]
          | None -> []
        in
        let actions =
          if Option.is_some formula || Ids.mem node.id editable_links
          then edit :: actions else actions in
        let actions =
          if fold_editor = Some node.id then actions @ [fold; unfold] else actions in
        if actions = [] then None else Some (node.id, actions)) nodes)
    end
  in
  let linux_a11y =
    Host_platform.Accessibility.start ~ui ~store ~tree:a11y
      ~rect:(fun id -> linux_ax_rect (ax_rect_node id)) ~edit:linux_edit
      ~scale:(fun () -> !backing_scale) ~window:(fun () -> !win)
      ~dispatch:(fun event -> apply_action (Dispatch event))
      ~pressable:linux_block_pressable
      ~press:(fun (node : Lui_a11y.node_a11y) ->
        if node.role = Link then press_ax_node ~link:true ~bounds:visible_press_rect node.id
        else linux_enter_block_editor linux_block_edit_target node)
      ~custom_action:(fun (node : Lui_a11y.node_a11y) action ->
        if action = fold_code_action || action = unfold_code_action then
          linux_can_fold node.id
          && Logseq_codemirror.accessibility_fold ui store node.id
               ~unfold:(action = unfold_code_action)
        else if action = edit_block_action then
          linux_enter_block_editor (fun node ->
            match linux_formula_target node with
            | Some (_, edit) -> Some edit
            | None when ax_link_is_editable node.id -> ax_link_edit_target node
            | None -> None) node
        else action = show_menu_action
             && (match linux_ax_menu_kind ~formula:(linux_formula_target node) node with
                 (* Dispatch on the owner when the originating element has
                    its own context behavior, as in formulas and code editors. *)
                 | Some (`Block target | `Page target) ->
                   show_ax_context_menu ~target ~anchor:node.id
                 | None -> false))
      ~focus:(fun id ->
        if !window_has_focus then begin
          Ui.set_focused ~kbd:true ui store id;
          apply_action (Focus_changed id);
          true
        end else false)
  in
  let publish_accessibility f =
    Native_window.accessibility_publishing true;
    Fun.protect f ~finally:(fun () -> Native_window.accessibility_publishing false)
  in
  let published_ax_frames = Text_engine.Int_tbl.create 64 in
  let ax_view_geometry = ref None in
  let ax_bridge =
    if Host_platform.is_macos then begin
      let view, flipped = Native_window.install_accessibility (Sdl.get_window_id !win) in
      let view_rect (r : Lui_scene.rect) =
        (* Scene geometry is physical pixels. Accessibility frames are
           AppKit window points, so divide by the display backing scale —
           not the zoom-composited layout scale. *)
        let s = !backing_scale in
        let r = Lui_ax.{ x = r.x /. s; y = r.y /. s; w = r.w /. s; h = r.h /. s } in
        if flipped then r
        else Lui_ax.y_flip ~container_height:(float (snd !window_size)) r
      in
      let frame_of id =
        let frame = view_rect (ax_frame (ax_rect_node id)) in
        (* Returning None leaves the bridge's existing frame untouched. *)
        match Text_engine.Int_tbl.find_opt published_ax_frames id with
        | Some previous when previous = frame -> None
        | _ ->
          Text_engine.Int_tbl.replace published_ax_frames id frame;
          Some frame
      in
      let bridge = publish_accessibility (fun () ->
        Lui_ax.attach ~frame_of ~pressable:ax_pressable ~show_menu:ax_show_menu a11y view) in
      Some (bridge, view_rect)
    end else None
  in
  let ax_geometry = ref None in
  let ax_edit_action_key = ref None in
  let rec owned_menu_ancestors id ids =
    if not (Lui_store.mem store id) then ids
    else
      let ids = if Lui_overlay.trigger_owned store id then id :: ids else ids in
      match Lui_store.parent store id with
      | Some parent -> owned_menu_ancestors parent ids
      | None -> ids
  in
  let ax_open_menu = ref (Ui.open_menu ui, owned_menu_ancestors (Ui.open_menu ui) []) in
  let sync_accessibility ~layout_current =
    match ax_bridge, ax_window with
    | None, None -> ()
    | _ ->
      let fitting_changes = take_fitting_visibility_changes () in
      let ax_modal =
        if Ui.overlay_top ui = 0 then None else Ui.modal_scope ui store
      in
      let visibility_changed =
        List.rev_append (modal_visibility_changes ax_modal) fitting_changes in
      let changed = match ax_bridge, ax_window with
        | Some (bridge, _), _ ->
          (* AX stores screen coordinates. A window move or display change
             can change them even when the view-relative boxes are equal. *)
          let geometry = !window_screen_epoch, !win_w, !win_h, !scale_cell in
          if !ax_view_geometry <> Some geometry then begin
            ax_view_geometry := Some geometry;
            Text_engine.Int_tbl.clear published_ax_frames
          end;
          let menu = Ui.open_menu ui in
          let previous_menu, previous_panels = !ax_open_menu in
          let menu_changes =
            if menu = previous_menu then []
            else
              let panels = owned_menu_ancestors menu [] in
              ax_open_menu := menu, panels;
              List.rev_append previous_panels panels
          in
          let changed = publish_accessibility (fun () ->
            Lui_ax.sync ~visibility_changed:(List.rev_append menu_changes
              visibility_changed) bridge) in
          List.iter (fun id ->
            if Option.is_none (Lui_a11y.find a11y id) then
              Text_engine.Int_tbl.remove published_ax_frames id) changed;
          changed
        | None, Some bridge -> Lui_ax_windows.sync ~visibility_changed bridge
        | None, None -> [] in
      let focus =
        let id = Ui.focused ui in
        if id <> 0 && Option.is_some (Lui_a11y.find a11y id) then Some id else None
      in
      (* Report the dialog as focused until keyboard focus enters a control. *)
      let ax_focus =
        match focus, ax_modal with
        | None, Some id when Option.is_some (Lui_a11y.find a11y id) -> Some id
        | _ -> focus
      in
      let editor = Option.bind focus (fun id ->
        Option.bind (editor_block id) (fun bid ->
          (* A standalone title draft belongs to the focused editor sink. *)
          Option.map (fun model -> id, bid, model)
            (Native_embed.editor_model ~sink:id bid))) in
      let editor_hit =
        if Option.is_some ax_bridge then
          Option.map (fun (sink, _, _) -> ax_rect_node sink, sink) editor
        else None in
      let geometry = ax_geometry_epoch (), !window_screen_epoch, editor_hit in
      let edit_label = I18n.t "editor/edit-block" in
      let edit_action_key = Lui_store.revision store, edit_label in
      if !ax_geometry <> Some geometry || changed <> [] then begin
        ax_geometry := Some geometry;
        let hit_order = ref [] in
        let editor_links = ref None in
        (* The sink covers the surface's text runs. Its links take priority
           within that surface, and later siblings and overlays still win. *)
        let after = Option.map (fun (surface, sink) ->
          surface, (fun () ->
            let links = Option.value ~default:[] !editor_links in
            hit_order := links @ (sink :: !hit_order);
            editor_links := None)) editor_hit in
        collect_visible_ax_frames ~on_frame:(fun id ->
          if Option.is_some ax_bridge then begin
            if Option.exists (fun (surface, _) -> id = surface) editor_hit then
              editor_links := Some [];
            if not (Option.exists (fun (_, sink) -> id = sink) editor_hit) then
              match Lui_a11y.find a11y id, !editor_links with
              | Some { role = Link; _ }, Some links ->
                editor_links := Some (id :: links)
              | Some _, _ -> hit_order := id :: !hit_order
              | None, _ -> ()
          end) ?after ax_frames;
        let merge_bounds (a : Lui_scene.rect) (b : Lui_scene.rect) =
          let x = min a.x b.x and y = min a.y b.y in
          let right = max (a.x +. a.w) (b.x +. b.w) in
          let bottom = max (a.y +. a.h) (b.y +. b.h) in
          Lui_scene.rect x y (right -. x) (bottom -. y)
        in
        (* Derive anonymous semantic groups' bounds from their children.
           Point hit order uses the visible paint walk above. *)
        let rec set_bounds (node : Lui_a11y.node_a11y) =
          let own =
            if node.role = Group && node.name = None
               && node.description = None && not node.state.focusable
            then None
            else Text_engine.Int_tbl.find_opt ax_frames node.id in
          let bounds = List.fold_left (fun bounds id ->
            match Option.bind (Lui_a11y.find a11y id) set_bounds, bounds with
            | None, _ -> bounds
            | child, None -> child
            | Some child, Some own -> Some (merge_bounds own child))
            own node.children in
          (match bounds with
           | Some r -> Text_engine.Int_tbl.replace ax_frames node.id r
           | None -> Text_engine.Int_tbl.remove ax_frames node.id);
          (* Keep the AppKit menu's frame and semantic parent, but don't
             enlarge the trigger or its row to include the popup. *)
          if Host_platform.is_macos && Lui_overlay.trigger_owned store node.id
          then None else bounds
        in
        List.iter (fun node -> ignore (set_bounds node)) (Lui_a11y.roots a11y);
        Option.iter (fun (bridge, _) ->
          Lui_ax.refresh_frames bridge;
          Lui_ax.set_hit_order bridge (List.rev !hit_order)) ax_bridge;
        Option.iter Lui_ax_windows.refresh_frames ax_window
      end;
      (* Edit scope and formatting props can change without changing the
         retained AX records. Refresh on store updates as well. *)
      if changed <> [] || !ax_edit_action_key <> Some edit_action_key then begin
        ax_edit_action_key := Some edit_action_key;
        let ids = ax_pure_link_ids () in
        let actions = List.map (fun id -> id, edit_label) in
        Option.iter (fun (bridge, _) ->
          publish_accessibility (fun () -> Lui_ax.set_custom_actions bridge (actions ids))) ax_bridge;
        Option.iter (fun bridge ->
          Lui_ax_windows.set_custom_actions bridge (actions (List.filter ax_link_is_editable ids)))
          ax_window
      end;
      let line_starts, bounds =
        match editor with
        | Some (sink, block_id, model) when layout_current && model.composition = None ->
          (match Host_requests.accessibility_editor ~sink ~block_id ~source:model.source with
           | Some (e, ctx) ->
             let bounds =
               match Text_engine.Int_tbl.find_opt ax_frames (ax_rect_node sink) with
               | None -> []
               | Some clip ->
                 Host_requests.accessibility_bounds ~visual_order:Sys.win32 e ctx
                   ~clip ~caret:model.caret in
             Host_requests.accessibility_line_starts e ctx model.source, bounds
           | None -> [], [])
        | _ -> [], [] in
      let map_bounds convert = List.map (fun (a, b, rect) -> a, b, convert rect) bounds in
      Option.iter (fun (bridge, view_rect) ->
        publish_accessibility (fun () ->
          Lui_ax.set_text_editor ~line_starts ~bounds:(map_bounds view_rect) bridge
            (Option.map (fun (id, _, (model : Edit_model.t)) ->
               let anchor = Option.value model.anchor ~default:model.caret in
               id, Lui_ax.{ text = model.source; anchor; caret = model.caret;
                            editable = model.composition = None }) editor);
          if ax_focus <> Lui_a11y.focused a11y then
            match ax_focus with
            | Some id -> Lui_ax.set_focused bridge id
            | None -> Lui_ax.clear_focused bridge)) ax_bridge;
      Option.iter (fun bridge ->
        Lui_ax_windows.set_text_editor ~line_starts ~bounds:(map_bounds windows_ax_rect) bridge
          (Option.map (fun (id, _, (model : Edit_model.t)) ->
             let anchor = Option.value model.anchor ~default:model.caret in
             id, Lui_ax_windows.{ text = model.source; anchor; caret = model.caret;
                                  editable = model.composition = None }) editor);
        if ax_focus <> Lui_a11y.focused a11y then
          match ax_focus with
          | Some id -> Lui_ax_windows.set_focused bridge id
          | None -> Lui_ax_windows.clear_focused bridge) ax_window
  in
  let drain_accessibility_actions () =
    let mods = Native_window.mods_of_keymod 0 in
    let focus id =
      if Ui.focused ui <> id then begin
        Ui.set_focused ~kbd:true ui store id;
        apply_action (Focus_changed id)
      end
    in
    let reveal = reveal_ax_node in
    let enter_editor id (scope, uuid) =
      if !dom_buttons = 0 && not (Keyboard_capture.active ()) then begin
        reveal id;
        apply_patches (Native_embed.enter_block_editor ~scope uuid)
      end
    in
    let edit_text id update =
      if Ui.focused ui = id && not (Keyboard_capture.active ()) then
        Option.iter (fun bid ->
          apply_patches (Native_embed.update_editor_model ~sink:id bid
            (fun (model : Edit_model.t) ->
              if model.composition = None then update model else model)))
          (editor_block id)
    in
    let delegated_page_ref id =
      Lui_store.kind store id = "link"
      && Lui_store.string_prop store id "url" = Some "#"
      && not (Lui_store.bool_prop store id "press-enabled")
      && Option.exists
           (fun target -> Dom_ext.has_class target "page-ref" || Dom_ext.has_class target "tag")
           (!Platform.event_target_of id)
    in
    let perform (id, action) =
      let rec visible id =
        not (Ui.hidden ui store id)
        && Option.fold ~none:true ~some:visible (Lui_store.parent store id)
      in
      match Lui_a11y.find a11y id with
      | Some node when Ui.accepts_accessibility_input ui store id && visible id ->
        (match action with
         | Lui_ax.Show_menu ->
           if ax_show_menu node then ignore (show_ax_context_menu ~target:id ~anchor:id)
         | Lui_ax.Custom_action ->
           if not Sys.win32 || ax_link_is_editable id then
             Option.iter (enter_editor id) (ax_link_edit_target node)
         | Lui_ax.Press
           when Lui_query.pressable_text store id
                || (Host_platform.is_macos && Host_media.native_video_transport store id)
                || Option.exists Pdf.is_toolbar_action_identifier
                     (Lui_store.string_prop store id "accessibility-identifier") ->
           (* A center click can hit a nested control, video surface, or PDF
              canvas. Dispatch the retained accessibility target's action. *)
           if !dom_buttons = 0 && not (Keyboard_capture.active ()) then begin
             reveal id;
             List.iter (function `Dispatch event -> apply_action (Dispatch event))
               (Lui_query.primary_press store id)
           end
         | Lui_ax.Press when Host_platform.is_macos && node.role = Link
             && delegated_page_ref id ->
           (* A hover preview can cover the link's center. Deliver the
              click to the AX target so the document handles navigation. *)
           if !dom_buttons = 0 && not (Keyboard_capture.active ()) then begin
             reveal id;
             emit_dom "click" id [ ("button", "0"); ("detail", "0") ]
           end
         | Lui_ax.Press when Sys.win32
             && (match node.role with
                 | Lui_a11y.Check_box | Switch | Toggle_button -> true
                 | _ -> false) ->
           (* UIA Toggle targets the control even when a surrounding row
              owns pointer presses. Use the control's normal toggle action. *)
           reveal id;
           List.iter (function `Dispatch event -> apply_action (Dispatch event))
             (Lui_query.primary_press store id)
         | Lui_ax.Press when Host_platform.is_macos || Sys.win32 ->
           (match ax_edit_target node with
            | Some target -> enter_editor id target
            | None when node.role = Link ->
              ignore (press_ax_node ~link:true ~bounds:visible_press_rect id)
            | None -> ignore (press_ax_node id))
         | Lui_ax.Press -> ignore (press_ax_node id)
         | Scroll_to_visible -> reveal id
         | Focus when node.state.focusable || Option.is_some (editor_block id) ->
           reveal id; focus id
         | Increment | Decrement ->
           let direction = if action = Lui_ax.Increment then 1. else -1. in
           List.iter (function `Dispatch event -> apply_action (Dispatch event))
             (Lui_gesture.step_value store id direction)
         | Expand | Collapse ->
           let expanded = action = Lui_ax.Expand in
           let event = Lui_protocol.ToggleChanged (id, expanded) in
           if node.state.expanded = Some (not expanded)
              && Lui_query.event_supported store id event then
             apply_action (Dispatch event)
         | Set_value value when Option.is_some (editor_block id) ->
           edit_text id (fun model ->
             if model.source = value then model
             else Edit_model.insert_text (Edit_model.select_all model) value)
         | Set_text_selection { source; location; length } ->
           edit_text id (fun model ->
             if source <> model.source then model
             else match Lui_ax.utf8_offset_of_utf16 source location,
                        Lui_ax.utf8_offset_of_utf16 source (location + length) with
               | Some anchor, Some focus -> Edit_model.select model ~anchor ~focus
               | _ -> model)
         | Replace_text_selection replacement ->
           edit_text id (fun model ->
             let anchor = Option.value model.Edit_model.anchor ~default:model.Edit_model.caret in
             let lo = min anchor model.Edit_model.caret
             and hi = max anchor model.Edit_model.caret in
             Edit_model.splice model lo hi replacement)
         | Set_value value when not node.state.read_only
                                && Lui_text_input.editable store id
                                && (current_ime ()).Lui_ime.marked_text = ""
                                && not (Keyboard_capture.active ()) ->
           reveal id;
           focus id;
           if Ui.focused ui = id && Ui.shadow ui <> value then begin
             let primary =
               if Host_platform.is_macos then {mods with meta = true}
               else {mods with ctrl = true} in
             let select_all = Input.Key_down (Input.Other Sdl.Scancode.a, primary, false) in
             apply_actions (handle_input select_all);
             if Ui.focused ui = id
                && abs (Ui.caret ui - Ui.sel_anchor ui) = String.length (Ui.shadow ui) then
               apply_actions (handle_input (if value = "" then
                 Input.Key_down (Input.Backspace, mods, false) else Input.Paste value))
           end
         | Set_value value when Sys.win32 && not node.state.read_only ->
           (match float_of_string_opt value with
            | Some number ->
              let event = Lui_protocol.ValueChanged (id, number) in
              if Lui_query.event_supported store id event then apply_action (Dispatch event)
            | None -> ())
         | Focus | Set_value _ -> ())
      | _ -> ()
    in
    let actions = match ax_bridge, ax_window with
      | Some (bridge, _), _ -> Lui_ax.drain_actions bridge
      | None, Some bridge ->
        Lui_ax_windows.drain_actions bridge |> List.map (fun (id, action) ->
          let action : Lui_ax.action = match action with
            | Lui_ax_windows.Press -> Press
            | Custom_action -> Custom_action
            | Increment -> Increment
            | Decrement -> Decrement
            | Focus -> Focus
            | Set_value value -> Set_value value
            | Scroll_to_visible -> Scroll_to_visible
            | Expand -> Expand
            | Collapse -> Collapse
            | Set_text_selection { source; location; length } ->
              Set_text_selection { source; location; length } in
          id, action)
      | None, None -> [] in
    List.iter perform actions;
    actions <> []
  in
  (* Host_requests env: the dom-op/platform-request sink. *)
  native_menu_theme (!Theme_vars.mode = Lui_theme.Dark);
  let theme_gen_seen = ref !Theme_vars.generation in
  Host_requests.install ?test_dir:(Option.map (fun t -> t.Host_test_control.dir) test_control)
    { Host_requests.store;
      ui;
      rects;
      rect_of = shifted_rect;
      scale = (fun () -> !scale_cell);
      measure = (fun id s -> Text_engine.measure_text text_engine id s);
      image_size_of = (fun id ->
        match Host_images.natural_size images id, Host_images.owner_url images id with
        | Some (w, h), Some url -> Some (w, h, url)
        | _ -> None);
      text_layout = (fun id s -> Text_engine.text_layout text_engine id (shifted_rect id) s);
      text_flow = (fun id -> Text_engine.flow_surface text_engine id (shifted_rect id));
      apply_batch = (fun b -> apply_batch b);
      apply_actions;
      set_ime_rect;
      focused_text_input;
      open_graph_link = Host_deep_link.open_from_ui;
      toggle_native_performance;
      (* host requests mark dirty instead of repainting inline: the
         loop already coalesces all pending work into one paint per
         iteration — several boot-time ui-state/theme pushes would
         otherwise each pay a full layout+shape+render. *)
      repaint = (fun () -> host_req_repaint := true) };
  publish_native_performance ();
  Daemon_client.boot_mark "requests installed";
  if window = Boot.Main then start_desktop_api_server_if_configured ();
  (* appearance + window-size environment push — the app's
     prefers_dark and inner_width/inner_height resolve against these. *)
  Option.iter
    (fun dark ->
       Native_embed.platform_event
         (Printf.sprintf "appearance\n{\"dark\":%b}" dark))
    (Native_window.prefers_dark ());
  Daemon_client.boot_mark "appearance pushed";
  push_window_size ();
  Daemon_client.boot_mark "size pushed";
  (match
     List.find_opt
       (fun id -> Lui_store.bool_prop store id "autofocus")
       (Lui_store.preorder store)
   with
   | Some id ->
     Ui.set_focused ui store id;
     focused_text_input id
   | None -> ());
  List.iter
    (fun id ->
      if Lui_store.bool_prop store id "autofocus" then
        Host_requests.mark_autofocus_claimed id)
    (Lui_store.preorder store);
  Daemon_client.boot_mark "autofocus";
  (* app-icons is queued during init, before this thread drains the
     mailbox. Without a drain the startup line always reports icons=0
     and the first frame paints with an empty registry. *)
  Host_requests.drain !win;
  Daemon_client.boot_mark "icons drained";
  log "logseq_native: %dx%d drawable (scale %.2f), renderer=%s, icons=%d"
    dw dh scale (!renderer_cell).Lui_host.name (Host_icons.count ());
  let frame = ref 0 in
  let test_last_activity = ref (0, 0.) in
  (* In-flight scripted drag: press-and-hold, then one move step per host
     tick so activation timers and hit-testing see the same event cadence
     as hardware input. Wall-clock only paces the injection itself. *)
  let test_drag = ref None in
  let test_invoke : Wire.t Js.Promise.t option ref = ref None in
  let test_rtc : (bool * Wire.t Js.Promise.t) option ref = ref None in
  let run_test_command ~idle =
    let open Host_test_control in
    let enqueue kind =
      let event = Sdl.Event.make ~timestamp_ns:(Sdl.get_ticks_ns ())
        ~window_id:(Sdl.get_window_id !win) kind in
      Queue.add (Sdl.Event.of_event event) test_events in
    let modifier_key = function
      | "Ctrl" -> Sdl3.Sdl.scancode_lctrl, Sdl.Kmod.lctrl
      | "Shift" -> Sdl3.Sdl.scancode_lshift, Sdl.Kmod.lshift
      | "Alt" -> Sdl3.Sdl.scancode_lalt, Sdl.Kmod.lalt
      | "Meta" -> Sdl3.Sdl.scancode_lgui, Sdl.Kmod.lgui
      | _ -> invalid "Unknown modifier" in
    let test_key scancode modifiers : Sdl.Event.key =
      let module Scancode = Sdl3.Categories.Keyboard.Scancode in
      let keymod = List.fold_left (fun mask m -> mask lor snd (modifier_key m)) 0 modifiers in
      { scancode; keymod; repeat = false;
        keycode = Scancode.get_key_from scancode keymod true;
        modified_keycode = Scancode.get_key_from scancode keymod false } in
    let input_reply = `Assoc ["frame", `Int !frame] in
    function
    | Tree (target, visible, max_string_bytes, include_data_attrs) ->
        Some (tree store ~scale:!scale_cell ~backing_scale:!backing_scale
          ~visible_rect:visible_rect_in_viewport
          ~focused:(Ui.focused ui) ~frame:!frame target visible max_string_bytes include_data_attrs)
    | State (include_blocks, max_string_bytes) ->
        Native_embed.with_entry_lock (fun () ->
          let app = Option.get !Native_embed.current_app in
          let settings_window = match Settings_window.status () with
            | Settings_window.Open { pid; repo; presented } ->
                `Assoc [ "open", `Bool true; "pid", `Int pid; "repo", `String repo;
                        "presented", `Bool presented ]
            | Settings_window.Closed -> `Assoc [ "open", `Bool false ]
          in
          Some (state (Lui_app.model app) ~include_blocks ~max_string_bytes
                  ~route:(Router.route_path ()) ~frame:!frame
                  ~selected_text:(selected_text ()) ~settings_window))
    | Click (target, mouse_button, modifiers, count) ->
        let matching = Lui_store.preorder store |> List.filter_map (fun id ->
          if matches store target id then
            Option.map (fun rect -> id, rect) (visible_rect_in_viewport id)
          else None) in
        let id, (rect : Lui_scene.rect) = match matching with
          | [node] -> node
          | [] -> fail "target_not_found" "No visible retained node matches the selector"
          | _ -> fail "ambiguous_target" "More than one visible retained node matches" in
        let x = rect.x +. rect.w /. 2. and y = rect.y +. rect.h /. 2. in
        let path = dom_hit_path ~x:(x /. !scale_cell) ~y:(y /. !scale_cell) () in
        if not (List.mem id path) then
          fail "target_obscured" "Target center is outside its current hit path";
        let x = x /. !backing_scale and y = y /. !backing_scale in
        let modifier = match modifiers with
          | [] -> None
          | first :: _ -> Some (test_key (fst (modifier_key first)) modifiers) in
        if Host_platform.is_macos && mouse_button = 1 && modifiers = []
           && Lui_store.kind store id = "extension:" ^ Browser_pane.identifier then begin
          if count <> 1 then invalid "Webview targets only support single clicks";
          (* A WKWebView receives AppKit clicks outside the SDL hit path. *)
          ignore (control_gesture (Sdl.get_window_id !win) x y)
        end else begin
          Option.iter (fun key -> enqueue (Key_down key)) modifier;
          enqueue (Mouse_motion { x; y; xrel = 0.; yrel = 0. });
          (* Keep a double-click together across slow paints and socket round trips. *)
          for clicks = 1 to count do
            let button : Sdl.Event.button = { x; y; button = mouse_button; clicks } in
            enqueue (Mouse_button_down button);
            enqueue (Mouse_button_up button)
          done;
          Option.iter (fun (key : Sdl.Event.key) ->
            enqueue (Key_up { key with keymod = Sdl.get_mod_state () })) modifier
        end;
        host_req_repaint := true;
        Some input_reply
    | Webview_drop (x, y, content) ->
        let point n = float_of_int n /. !backing_scale in
        let accepted = webview_drop (Sdl.get_window_id !win) (point x) (point y) content in
        Some (`Assoc ["accepted", `Bool accepted])
    | Input_area ->
        let module R = Sdl3.T.Rect in
        let area = R.create () in
        ignore (sdl_ok (Sdl3.Sdl.get_text_input_area !win (Some area)));
        Some (`Assoc ["x", `Int (R.get area R.x); "y", `Int (R.get area R.y);
                      "width", `Int (R.get area R.w); "height", `Int (R.get area R.h)])
    | Preedit (text, cursor) ->
        enqueue (Text_editing (text, cursor, 0));
        Some input_reply
    | Type text ->
        enqueue (Text_input text);
        host_req_repaint := true;
        Some input_reply
    | Drop_files paths ->
        enqueue Drop_begin;
        List.iter (fun path -> enqueue (Drop_file path)) paths;
        enqueue Drop_complete;
        host_req_repaint := true;
        Some input_reply
    | Keypress (name, modifiers) ->
        let scancode = Sdl3.Categories.Keyboard.Scancode.get_from_name name in
        if scancode = 0 then invalid ("Unknown SDL key: " ^ name);
        let key = test_key scancode modifiers in
        enqueue (Key_down key);
        enqueue (Key_up { key with keymod = Sdl.get_mod_state () });
        host_req_repaint := true;
        Some input_reply
    | Scroll (x, y, dx, dy, count) ->
        enqueue (Mouse_motion { x; y; xrel = 0.; yrel = 0. });
        for _ = 1 to count do enqueue (Mouse_wheel (dx, dy)) done;
        host_req_repaint := true;
        Some input_reply
    | Drag { x1; y1; x2; y2; steps; hold_ms; escape } ->
        let backing = !backing_scale in
        let sx x = x /. backing and sy y = y /. backing in
        (match !test_drag with
         | None ->
             let x = sx x1 and y = sy y1 in
             enqueue (Mouse_motion { x; y; xrel = 0.; yrel = 0. });
             enqueue (Mouse_button_down { x; y; button = 1; clicks = 1 });
             test_drag := Some (perf_s (), 1);
             None
         | Some (pressed, step) ->
             let held_ms = (perf_s () -. pressed) *. 1000. in
             if held_ms < float_of_int hold_ms then None
             else if step <= steps then begin
               let t = float_of_int step /. float_of_int steps in
               let x = sx (x1 +. ((x2 -. x1) *. t))
               and y = sy (y1 +. ((y2 -. y1) *. t)) in
               enqueue (Mouse_motion { x; y; xrel = 0.; yrel = 0. });
               test_drag := Some (pressed, step + 1);
               None
             end
             else begin
               let x = sx x2 and y = sy y2 in
               enqueue (Mouse_motion { x; y; xrel = 0.; yrel = 0. });
               if escape then begin
                 let key = test_key (Sdl3.Categories.Keyboard.Scancode.get_from_name "Escape") [] in
                 enqueue (Key_down key);
                 enqueue (Key_up key)
               end;
               enqueue (Mouse_button_up { x; y; button = 1; clicks = 1 });
               test_drag := None;
               Some input_reply
             end)
    | Navigate path ->
        Native_embed.with_entry_lock (fun () ->
          Ui_services.nav_set_hash (Runtime.nav_hash path));
        Some input_reply
    | Rtc running ->
        (match !test_rtc with
         | None ->
             let repo = Native_embed.with_entry_lock (fun () -> (Runtime.model ()).Model.repo) in
             let promise =
               match running, repo with
               | true, None -> fail "rtc_unavailable" "RTC start requires an open graph"
               | true, Some repo ->
                   Native_embed.with_entry_lock (fun () -> Rtc_ops.start_observed repo)
               | false, _ ->
                   Native_embed.with_entry_lock (fun () -> Rtc_ops.stop_observed ())
             in
             test_rtc := Some (running, promise);
             None
         | Some (_, promise) ->
             (match promise.Js.Promise.state with
              | Js.Promise.Pending -> None
              | Js.Promise.Resolved wire ->
                  test_rtc := None;
                  if Rtc_error.is_error wire then
                    fail "rtc_failed" (Transit.to_string wire)
                  else Some input_reply
              | Js.Promise.Rejected error ->
                  test_rtc := None;
                  fail "rtc_failed" (Printexc.to_string error)))
    | Export_pdf (block_uuids, page_uuid) ->
        let target : Dom_ext.export_target =
          match block_uuids, page_uuid with
          | [ uuid ], _ -> `Block uuid
          | _ :: _ as uuids, _ -> `Blocks uuids
          | [], Some uuid -> `Page_uuid uuid
          | [], None -> `Page
        in
        (match render_pdf target ~page_size:Dom_ext.A4_pdf with
         | Some (bytes, _preview_png) ->
             Some (`Assoc [
               "bytes", `Int (String.length bytes);
               "data-b64", `String (Platform_native.base64_encode bytes) ])
         | None -> fail "export_failed" "PDF export produced no document")
    | Invoke (name, args, _, include_wire, include_transit) ->
        (match !test_invoke with
         | None ->
             let promise =
               Native_embed.with_entry_lock (fun () -> Runtime.invoke name args)
             in
             test_invoke := Some promise;
             None
         | Some promise ->
             (match promise.Js.Promise.state with
              | Js.Promise.Pending -> None
              | Js.Promise.Resolved wire ->
                  test_invoke := None;
                  let fields =
                    if include_transit then
                      [ "transit", `String (Transit.to_string wire) ]
                    else []
                  in
                  let fields =
                    if include_wire then ("wire", json_of_wire wire) :: fields else fields
                  in
                  Some (`Assoc fields)
              | Js.Promise.Rejected error ->
                  test_invoke := None;
                  fail "invoke_failed" (Printexc.to_string error)))
    | Wait (after_frame, cmdk_query, _) ->
        (* The palette can render local actions and become idle before the
           debounced worker query replaces the result groups. *)
        let results_ready query =
          Native_embed.with_entry_lock (fun () ->
            Option.exists (fun st ->
              let view = Cmdk_state.get st in
              view.open_ && view.input = query && view.results_query = query)
              !Cmdk_state.latest_t)
        in
        if idle && Option.fold ~none:true ~some:(fun after -> !frame > after) after_frame
           && Option.fold ~none:true ~some:results_ready cmdk_query
        then Some input_reply
        else None in
  let mem_mark = ref 0. in
  (* LOGSEQ_MEM_TRACE=1: periodic GC/node-count line for leak hunts *)
  let mem_trace =
    match Sys.getenv_opt "LOGSEQ_MEM_TRACE" with
    | Some ("" | "0") | None -> false
    | Some _ -> true
  in
  let raises_left = ref (if accessory || offscreen_test then 0 else 3) in
  (* (focused id, caret, shadow, rect x/y/w) of the last caret push.
     Unchanged frames skip Input.Caret so a focused field does not
     dirty the painter every tick. *)
  let caret_key = ref None in
  let terminal_anchor = ref None in
  (* [last_busy] gates the idle sleep: any activity below refreshes
     it, so the 1ms fast poll persists through bursts (boot, typing)
     and the blocking wait only kicks in after sustained quiet. *)
  let last_rev = ref 0 and last_busy = ref (perf_s ()) in
  let last_compacted_heap_words = ref 0 in
  let idle_paint_trimmed = ref false in
  let last_idle_heap_check = ref (Float.neg_infinity, false) in
  let heap_growth_limit = 8 * 1024 * 1024 / (Sys.word_size / 8) in
  let idle_heap_pressure = 48 * 1024 * 1024 / (Sys.word_size / 8) in
  let metrics_log = Option.map open_out (Sys.getenv_opt "LOGSEQ_NATIVE_METRICS") in
  let last_metrics_export = ref (perf_s ()) in
  let previous_loop = ref None in
  let frame_deadline = ref (perf_s ()) in
  let last_render = ref (perf_s ()) in
  let memory_replay_started = perf_s () in
  let allocation_started = perf_s () in
  let trace_frames = Sys.getenv_opt "LOGSEQ_NATIVE_FRAME_TRACE" in
  (* Without an explicit geometry mark the retained painter keeps the
     fragment pieces it culled at the previous offset, so horizontally
     scrolling a non-virtualized plugin surface can reveal blank holes.
     The scrollport itself repaints for its scrollbar; descendants use
     geometry-only marks, preserving the retained painter's translation
     fast path. *)
  let note_scroll_geometry_moves () =
    cocoa_scroll := 0;
    let reached_end = ref false in
    let deltas = ref [] in
    Host_interaction.Node_ids.iter
      (fun id ->
        if Lui_store.mem store id && Ui.scrollable store id then begin
          let current = (Ui.scroll_offset_x ui id, Ui.scroll_offset ui id) in
          let previous =
            Option.value ~default:(0., 0.)
              (Text_engine.Int_tbl.find_opt painted_scroll_offsets id)
          in
          if previous <> current then begin
            let dx = fst current -. fst previous and dy = snd current -. snd previous in
            deltas := (id, dx, dy) :: !deltas;
            resume_a11y := Some (perf_s () +. 0.080);
            (* A large jump can cross an entire image between paints. Keep
               its measured slot, but only start new lazy loads once the
               viewport settles. Already decoded images remain visible. *)
            if dy <> 0. then
              resume_embeds := Some (perf_s () +. 0.080);
            let distance = abs_float dy in
            let height = (engine_rect id).h in
            if distance > height *. 0.25 then resume_media := Some (perf_s () +. 0.080);
            if !vertical_wheel && id = main_scroller_id () then begin
              cocoa_scroll := int_of_float (Float.round dy);
              (* A wheel step clipped by the end of a journal batch can
                 be very short even when the gesture is still fast. *)
              let clipped = snd current >= Ui.scroll_cap ui id in
              if clipped && snd current > snd previous then reached_end := true;
              (* Small consecutive wheel steps also consume the preload band.
                 Keep an isolated step fully interactive. *)
              let now = perf_s () in
              let fast = Outline_motion.fast_step ~distance ~height ~clipped ~previous:!fast_scroll in
              let burst = dy <> 0. && now -. !last_page_wheel < 0.080 in
              if dy <> 0. then last_page_wheel := now;
              set_fast_scroll (fast || (burst && Native_embed.with_entry_lock (fun () ->
                match Runtime.route () with Model.Page _ -> true | _ -> false)))
            end;
            Lui_host.note_paint host id;
            if abs_float dx >= 1. || abs_float dy >= 1. then begin
              let rec mark_direct_boxed parent =
                List.iter (fun child ->
                  Lui_host.note_moved host child;
                  if Lui_paint.unboxed store child then mark_direct_boxed child)
                  (Lui_store.child_ids store parent)
              in
              mark_direct_boxed id
            end else
              Lui_store.iter_preorder ~root:id store (fun child ->
                if child <> id then Lui_host.note_moved host child)
          end;
          Text_engine.Int_tbl.replace painted_scroll_offsets id current
        end)
      geometry_nodes.scrollables;
    if !deltas <> [] then begin
      scrolled_deltas := !deltas;
      scrolled_epoch := Ui.scroll_epoch ui
    end;
    !reached_end
  in
  let fit_capture () =
    let open Sdl3.Categories.Video in
    match Lui_store.find_identifier store "quick-add" with
    | None -> false
    | Some editor ->
      let scroll = Option.get (Lui_store.parent store editor) in
      let viewport = engine_rect scroll in
      let content_top = (engine_rect editor).Lui_scene.y in
      let _, _, _, content_bottom = content_box scroll in
      let bounds = Sdl3.T.Rect.create () in
      sdl_ok (Display.get_usable_bounds (Window.get_display_for !win) (Ctypes.addr bounds));
      let read = Sdl3.T.Rect.get bounds in
      let x,y = sdl_ok (Sdl.get_window_position !win) in
      let w,h = Sdl.get_window_size !win in
      let top, target = Host_interaction.capture_frame ~minimum:height
        ~usable_y:(read Sdl3.T.Rect.y_) ~usable_height:(read Sdl3.T.Rect.h_)
        ~y ~height:h ~backing:!backing_scale ~viewport ~content_top ~content_bottom in
      if target = h then false
      else begin
        (* The caret may have been revealed in the old, smaller viewport.
           Clamp its offset before painting at the new size. *)
        let overflow = content_bottom -. viewport.y -. viewport.h
          -. float (target - h) *. !backing_scale in
        Ui.set_scroll_cap ui scroll overflow;
        sdl_ok (Window.set_size !win w target);
        if top <> y then sdl_ok (Window.set_position !win x top);
        apply_actions (handle_input (Input.Resize (w, target)));
        true
      end
  in
  let update_outline_windows ~before_paint ~at_end ~pinned =
    let reveal_actions = ref [] in
    let patches = Native_embed.with_entry_lock (fun () ->
      let scroll = Lui_store.find_identifier store "main-content-container" in
      let top = match scroll with
        | Some id -> (engine_rect id).Lui_scene.y /. !scale_cell
        | None -> 0. in
      let fast = !fast_scroll && (match Runtime.route () with
        | Model.Home | Model.Journals -> true
        | Model.Page _ -> !input_buttons = 0 && not (Ui.drag_active ui) && !read_selection = None
        | _ -> false) in
      let in_scroll node = Option.exists (fun id -> vertical_scroll_ancestor node = id) scroll in
      let height = float !win_h in
      let rect_of id = Option.map (fun (r : Lui_scene.rect) ->
        r.y /. !scale_cell, r.w /. !scale_cell, r.h /. !scale_cell)
        (shifted_layout_rect id) in
      let uncovered (view : Lazy_children.window_view) =
        let node = view.root () in
        in_scroll node && Option.exists (fun (y, _, _) -> view.uncovered ~top ~height ~y)
          (rect_of node) in
      if not before_paint || (fast && List.exists uncovered !Lazy_children.windows) then begin
        Lazy_children.update_windows ~at_end ~fast ~in_scroll ~height ~top ~pinned
          ~anchor:(fun target -> Option.iter (fun id ->
            let node, anchor = match target with
              | `Row row -> row, `Row (engine_rect row).Lui_scene.y
              | `End list -> list, `End (Ui.scroll_offset ui id) in
            (* A background pane also measures rows during this pass. *)
            if vertical_scroll_ancestor node = id then
              outline_scroll_anchor := Some (id, node, !scale_cell, anchor)) scroll)
          ~rect_of
          ~reveal:(fun target ->
            let actions = Host_requests.scroll_into_view ~rect_of:shifted_rect ui store target in
            reveal_actions := List.rev_append actions !reveal_actions) ();
        if before_paint then begin
          Native_embed.flush ();
          Native_embed.take_patches_dbg "page jump"
        end else []
      end else []) in
    if patches <> [] then apply_patches patches;
    apply_actions (List.rev !reveal_actions) in
  let paint_frame () =
    host_req_repaint := false;
    (* Traffic lights: AppKit re-lays out the titlebar each frame. *)
    push_titlebar_insets ();
    let paint_started = perf_s () in
    let layout_before = metrics.layout_count in
    let windowed = sync_windowed_scroll () in
    Host_interaction.prepare_paint ui host;
    let reached_end = note_scroll_geometry_moves () in
    let at_end = reached_end && Native_embed.with_entry_lock (fun () ->
      match Runtime.route () with
      | Model.Page _ | Model.Block_zoom _ -> true
      | _ -> false) in
    (* The outline can first replace its trailing gap with the footer,
       then measure the references on a second prepaint pass. Carry its
       end request across both passes unless the user has moved away. *)
    let keep_end = at_end || match !outline_scroll_anchor with
      | Some (scroll, _, scale, `End offset) ->
          scale = !scale_cell && scroll = main_scroller_id () && offset = Ui.scroll_offset ui scroll
      | _ -> false in
    let sync_view_rows () =
      let pinned = Hashtbl.mem (viewport_pins ()) in
      let patches = Native_embed.with_entry_lock (fun () ->
        if Virt_list.update_view_rows
            ~height:(float !win_h) ~pinned ~rect_of:view_row_rect then begin
          Native_embed.flush ();
          Native_embed.take_patches_dbg "view rows"
        end else []) in
      if keep_end && patches <> [] then begin
        let scroll = main_scroller_id () in
        outline_scroll_anchor := Some (scroll, scroll, !scale_cell, `End (Ui.scroll_offset ui scroll))
      end;
      apply_patches patches in
    (* A wheel burst can cross the entire preload band. Bring the
       destination into the scene before submitting the translated frame. *)
    if !fast_scroll && !cocoa_scroll <> 0 then
      update_outline_windows ~before_paint:true ~at_end ~pinned:(Hashtbl.mem (viewport_pins ()));
    if Virt_list.has_view_rows () then sync_view_rows ();
    vertical_wheel := false;
    incr webview_overlay_epoch;
    List.iter (Lui_host.note_paint host) (Host_webviews.ids webviews);
    Host_webviews.begin_frame webviews;
    (* Foreground inheritance visits the same ancestors repeatedly. Focus,
       pointer and selection state stay fixed for this synchronous paint. *)
    let paint ~abort_uncovered () =
      painting := true;
      uncovered := false;
      uncovered_abort := abort_uncovered;
      prepare_paint_states store;
      Fun.protect ~finally:(fun () ->
        painting := false;
        uncovered_abort := false;
        Text_engine.Int_tbl.clear paint_states)
        (fun () ->
          try ignore (Lui_host.repaint host)
          with View_rows_uncovered -> ()) in
    paint ~abort_uncovered:true ();
    if !uncovered then begin
      sync_view_rows ();
      paint ~abort_uncovered:false ();
      if !uncovered then host_req_repaint := true
    end;
    (if Daemon_client.boot_trace && !painted_window <> windowed then begin
       painted_window := windowed;
       Option.iter (fun (_, offset) -> Daemon_client.boot_mark
         (Printf.sprintf "all-pages paint offset=%.1f work-ms=%.1f"
           offset ((perf_s () -. paint_started) *. 1000.))) windowed
     end);
    let painted_layout = layout_key () in
    Host_webviews.end_frame webviews store;
    (match !pending_page with
     | None -> ()
     | Some (leaf, owner) ->
       pending_page := None;
       (* A successful retry removes the button that owned focus. *)
       let released = Ui.focused ui = 0 && not (Lui_store.mem store owner)
         && not (Host_webviews.has_keyboard_focus webviews) in
       if (owner = Ui.focused ui || released) && Ui.overlay_top ui = 0 && Ui.open_menu ui = 0 then
         ignore (focus_page leaf));
    metrics.paint_ms <- (perf_s () -. paint_started) *. 1000.;
    let layout_ms = if metrics.layout_count > layout_before then metrics.layout_ms else 0. in
    Renderer_metrics.record_phase metrics Scene_build
      (max 0. (metrics.paint_ms -. layout_ms -. metrics.render_ms));
    (* Hit geometry, viewport bookkeeping and cursor state do not feed the
       pixels just rendered. Publish them after the swap so structural input
       reaches the screen before paying this metadata cost. *)
    if !gl_live_cell && not !uncovered then Sdl.gl_swap_window !win;
    let populate_started = perf_s () in
    populate_rects ();
    (* Layout can produce visible-range events. Dispatch after publishing geometry. *)
    let pin_actions = List.rev !end_pin_actions in
    end_pin_actions := [];
    apply_actions pin_actions;
    let dpi_actions = List.rev !dpi_scroll_actions in
    dpi_scroll_actions := [];
    apply_actions dpi_actions;
    Host_interaction.frame_changes geometry_nodes ~store ~rect_of:engine_rect ~scale:!scale_cell
    |> List.iter (fun event -> apply_action (Dispatch event));
    let anchor_actions = !outline_scroll_actions in
    outline_scroll_actions := [];
    apply_actions anchor_actions;
    (match windowed_nodes store with
     | Some nodes -> emit_window_request nodes None
     | None -> window_geometry := None);
    Host_requests.flush_pending_scroll_tops ();
    if !resume_media = None then Host_images.sync_visible images store;
    let pinned = Hashtbl.mem (viewport_pins ()) in
    fire_viewport_events ~pinned;
    update_outline_windows ~before_paint:false ~at_end ~pinned;
    (* Keep physical pointer events live. Replaying a stationary pointer
       against each passing row builds hover overlays that immediately expire.
       The scroll idle repaint refreshes the final target. *)
    if not (!fast_scroll && hover_rehit_idle ()) then refresh_cursor ();
    metrics.populate_ms <- (perf_s () -. populate_started) *. 1000.;
    Renderer_metrics.record_phase metrics Geometry metrics.populate_ms;
    (* Re-assert after AppKit's end-of-frame titlebar layout. *)
    push_titlebar_insets ();
    Ui.frame_done ui;
    if Logseq_codemirror.layout ~rect_of:engine_rect ~scale:!scale_cell
         ~viewport_size:(content_width (), float !win_h) ~focused:(Ui.focused ui)
    then apply_actions (Ui.reveal_textarea_caret ui store);
    Host_requests.flush_pending_focus ~restore_editor:(not (Host_webviews.has_keyboard_focus webviews));
    let a11y_started = perf_s () in
    let layout_current = painted_layout = layout_key () in
    Ui_dom_native.frame_painted ~layout_current;
    (* A restored draft can already fill the panel. Keep the initial
       frame hidden until its drawable matches the measured content. *)
    let first_capture = capture_window && not offscreen_test && not !capture_visible
      && not !close_preparing && (!capture_dialog_seen ||
        match (Runtime.model ()).Model.phase with Model.Failed _ -> true | _ -> false) in
    if capture_window && (metrics.layout_count > layout_before || first_capture) then begin
      (* A compositor can enforce tiling or ignore position requests.
         Keep the Linux panel scrollable at its assigned size. *)
      if (Host_platform.is_macos && fit_capture ()) || not layout_current then host_req_repaint := true
      else if first_capture then show_capture ()
    end;
    if Host_platform.Accessibility.active linux_a11y then begin
      let id = Ui.focused ui in
      let protocol_bounds bounds =
        let pixel p = int_of_float (Float.round (p /. !backing_scale)) in
        List.map (fun (a, b, (r : Lui_scene.rect)) ->
          let x = pixel r.x and y = pixel r.y in
          a, b, { Lui_ax_linux.x; y; width = pixel (r.x +. r.w) - x;
                  height = pixel (r.y +. r.h) - y }) bounds
      in
      linux_editor_layout :=
        (if not layout_current then None
         else match linux_code_editor id with
         | Some (snapshot, _) ->
           if Ui.marked ui <> "" || Ui.shadow ui <> snapshot.text then None
           else
             Option.map (fun clip ->
               let bounds =
                 Text_engine.code_accessibility_bounds text_engine id (shifted_rect id)
                   ~clip ~text:snapshot.text ~caret:snapshot.head in
               id, snapshot.text, painted_layout, [], protocol_bounds bounds)
               (linux_ax_rect id)
         | None ->
           Option.bind (linux_editor_target id) (fun block_id ->
             Option.bind (Native_embed.editor_model ~sink:id block_id) (fun model ->
               if model.composition <> None then None
               else
                 Option.map (fun (e, ctx) ->
                   let bounds = match linux_ax_rect (ax_rect_node id) with
                     | None -> []
                     | Some clip ->
                       Host_requests.accessibility_bounds e ctx ~clip ~caret:model.caret
                       |> protocol_bounds in
                   id, model.source, painted_layout,
                   Host_requests.accessibility_line_starts e ctx model.source, bounds)
                   (Host_requests.accessibility_editor ~sink:id ~block_id ~source:model.source))))
    end;
    let focus_state = Ui.focused ui, Ui.open_menu ui, Ui.overlay_top ui in
    let defer_focus =
      focus_state = !a11y_last_focus_state
      || (Ui.focused ui = 0 && Ui.open_menu ui = 0 && Ui.overlay_top ui = 0)
    in
    if defer_focus
       && (!resume_a11y <> None
           || (Option.is_some ax_bridge && !frame > 0 && layout_current)) then begin
      a11y_last_focus_state := focus_state;
      a11y_deferred := true;
      if !resume_a11y = None then resume_a11y := Some (perf_s () +. 0.032)
    end else begin
      a11y_last_focus_state := focus_state;
      a11y_deferred := false;
      sync_accessibility ~layout_current
    end;
    Renderer_metrics.record_phase metrics Accessibility ((perf_s () -. a11y_started) *. 1000.);
    incr frame;
    (* Let AppKit apply the restored windowed frame before entering fullscreen. *)
    if !pending_startup_fullscreen && !frame >= 2 then begin
      pending_startup_fullscreen := false;
      match Sdl3.Categories.Video.Window.set_fullscreen !win true with
      | Ok () -> ()
      | Error (`Msg message) -> warn "fullscreen restore failed: %s" message
    end;
    if Daemon_client.boot_trace && not !uncovered then
      Native_embed.with_entry_lock (fun () ->
        let model = Lui_app.model (Option.get !Native_embed.current_app) in
        let journals = List.length model.Model.journals in
        let blocks = List.fold_left (fun count page ->
          count + List.length page.Model.page_blocks) 0 model.journals in
        Daemon_client.boot_mark (Printf.sprintf
          "frame presented index=%d ready=%b journals=%d root_blocks=%d scene_ops=%d"
          !frame (model.phase = Model.Ready) journals blocks
          (List.length (Lui_host.scene host).Lui_scene.ops)))
  in
  paint_before_press := Some paint_frame;
  let begin_plugin_frame () =
    Plugin_layout.begin_frame plugin_layout ~invalidate:(fun () ->
      Lui_host.invalidate_layout host;
      host_req_repaint := true)
  in
  let repaint_exposed () =
    (* The display link can present several frames while SDL waits. *)
    begin_plugin_frame ();
    let started = perf_s () in
    Host_interaction.advance_frame ui host ~now:started
      ~reduced_motion:(Native_window.reduced_motion () || Pane_driver_host.changing_layout ());
    let w,h = Sdl.get_window_size !win in
    let resized = (w, h) <> !window_size || (use_cocoa && drawable () <> !window_pixels) in
    if resized then apply_actions (handle_input (Input.Resize (w, h)));
    let can_paint = memory_replay || Native_window.presentable (Sdl.get_window_id !win) in
    (* Cocoa keeps the presented IOSurface layers across window exposures. *)
    let reuse_backing = can_paint && use_cocoa && !frame > 0 && not resized
      && not continuous_replay && not !host_req_repaint && not (Ui.want_frame ui host) in
    if not reuse_backing then begin
      if can_paint then begin
        if use_cocoa then last_busy := started;
        paint_frame ();
        (* When SDL still resizes the drawable, retain the drain to limit
           size races. Otherwise waiting would block AppKit's tracking loop. *)
        if not stabilize_metal_resize then Option.iter Lui_metal.present metal
      end else host_req_repaint := true;
      Renderer_metrics.record_phase metrics Active_frame ((perf_s () -. started) *. 1000.)
    end
  in
  (* On Wayland, SDL can emit Exposed during an xdg_surface configure.
     Rendering there could commit a new-sized buffer before SDL acks it. *)
  if not wayland then Native_window.install !win repaint_exposed;
  (* Cocoa's live-resize tracking loop starves ordinary SDL event delivery.
     The Metal display link calls this registered entry once per refresh while
     SDL is blocked in its runtime-lock-releasing wait, so the newest layout
     can be submitted as the renderer becomes ready. *)
  let live_resize_error = ref None in
  Callback.register "lui_native_live_resize_frame" (fun id ->
    if id = Sdl.get_window_id !win && !live_resize_error = None then
      try repaint_exposed () with exn -> live_resize_error := Some exn);
  let wait_event_timeout timeout =
    let wait () = Sdl.wait_event_timeout None timeout in
    match metal with
    | Some _ ->
      Lui_metal.set_sdl_waiting true;
      Fun.protect ~finally:(fun () -> Lui_metal.set_sdl_waiting false) wait
    | None -> wait ()
  in
  if Option.is_some census_path then allocation_census := Some (fun () ->
    let scene = Lui_host.scene host in
    let app = Option.get !(Native_embed.current_app) in
    let runtime = Lui_app.runtime app in
    let roots =
      [ "host", Obj.repr host
      ; "store", Obj.repr store
      ; "scene", Obj.repr scene
      ; "scene_atlases", Obj.repr (scene.mask_atlas,scene.color_atlas)
      ; "model", Obj.repr (Lui_app.model app)
      ; "runtime", Obj.repr runtime
      ; "runtime_properties", Obj.repr
          (runtime.runtime_properties,runtime.runtime_extension_properties)
      ; "runtime_handlers", Obj.repr runtime.event_handlers
      ; "shallow_snapshots", Obj.repr Native_embed.shallow_cache
      ; "subtree_snapshots", Obj.repr Native_embed.subtree_cache
      ; "parsed_attributes", Obj.repr Native_embed.attrs_parse_cache
      ; "pending_batches", Obj.repr Native_embed.pending_batches
      ; "editing_layouts", Obj.repr text_engine.editing_layouts
      ; "static_layout_cache", Obj.repr text_engine.layouts
      ; "glyph_slots", Obj.repr text_engine.slot_buckets
      ; "metric_layouts", Obj.repr metrics_text_engine.layouts
      ; "icon_sources", Obj.repr Host_icons.svgs
      ; "icon_images", Obj.repr Host_icons.cache
      ; "page_payloads", Obj.repr
          (!(Subs_state.current_page),!(Subs_state.current_journals))
      ; "page_signals", Obj.repr
          (Subs_state.page_items,Subs_state.journal_items,Subs_state.journals_items)
      ] in
    let base_roots = roots in
    let roots = roots @
      [ "property_areas", Obj.repr Properties_state.areas
      ; "primed_properties", Obj.repr Properties_state.primed
      ; "editor_state", Obj.repr
          (Editor_state.st, Editor_state.field_sigs_opt,
           Editor_state.active_frame, Editor_state.pending_focus_actions,
           Editor_state.pending_edit_actions, Editor_state.optimistic_input_replay)
      ; "split_actions", Obj.repr Editor_actions.active_split_batch
      ; "inline_caches", Obj.repr
          (Render_inline.pull_caches, Render_inline.invalidated_gens,
           Render_inline.minted_meta)
      ; "platform_handlers", Obj.repr
          (Platform.dom_handlers, Platform.window_listeners, Platform.capture_listeners)
      ; "dom_overlays", Obj.repr
          (Dom_ext.overlays, Dom_ext.live_fields, Dom_ext.reference_owners,
           Dom_ext.rect_store, Dom_ext.ref_rect_store, Dom_ext.natural_store)
      ; "search_state", Obj.repr
          (Cmdk_state.latest_t, Cmdk_state.latest_st, Cmdk_state.latest_vs,
           Cmdk_state.services_ref)
      ; "worker_reads", Obj.repr Worker_client.inflight_reads
      ; "timers", Mutex.protect Host.timers_lock (fun () ->
          Obj.repr (Hashtbl.fold (fun _ timer acc -> timer :: acc) Host.timers []))
      ] in
    let reachable root = Obj.reachable_words root * (Sys.word_size / 8) in
    let reachable_roots roots =
      reachable (Obj.repr (Array.of_list (List.map snd roots))) in
    let stats = Gc.quick_stat () in
    (* Root graphs overlap. Their union is measured once rather than adding
       individual reachability; native allocations are reported separately. *)
    `Assoc
      [ "allocation_sampler_enabled", `Bool (Option.is_some allocation_path)
      ; "forced_major_collections", `Int !forced_major_collections
      ; "gc_live_bytes", `Int (stats.live_words * (Sys.word_size / 8))
      ; "gc_heap_bytes", `Int (stats.heap_words * (Sys.word_size / 8))
      ; "base_reachable_bytes", `Int (reachable_roots base_roots)
      ; "combined_reachable_bytes", `Int (reachable_roots roots)
      ; "roots", `List (List.map (fun (name,root) ->
          `Assoc ["name",`String name; "reachable_bytes",`Int (reachable root)]) roots)
      ; "counts", `Assoc
          [ "store_nodes",`Int (Lui_store.node_count store)
          ; "shallow_snapshots",`Int (Hashtbl.length Native_embed.shallow_cache)
          ; "subtree_snapshots",`Int (Hashtbl.length Native_embed.subtree_cache)
          ; "editing_nodes",`Int (Text_engine.Int_tbl.length text_engine.editing_layouts)
          ; "static_layout_entries",`Int (Host_platform.Text.Cache.length text_engine.layouts)
          ; "page_signals",`Int (Hashtbl.length Subs_state.page_items)
          ; "journal_signals",`Int (Hashtbl.length Subs_state.journal_items)
          ; "property_areas",`Int (Hashtbl.length Properties_state.areas)
          ; "primed_properties",`Int (Hashtbl.length Properties_state.primed)
          ; "pending_split_actions",`Int
              (match !(Editor_actions.active_split_batch) with
               | None -> 0
               | Some batch -> Queue.length batch.commits)
          ; "pending_edit_actions",`Int (Queue.length Editor_state.pending_edit_actions)
          ; "worker_reads",`Int (Hashtbl.length Worker_client.inflight_reads)
          ]
      ; "native_resources", `Assoc
          [ "software_backing_bytes", `Int
              (if use_cocoa then Native_window.software_owned_bytes (Sdl.get_window_id !win) else 0)
          ; "atlas_bytes",`Int (Bytes.length scene.mask_atlas.pix + Bytes.length scene.color_atlas.pix)
          ]
      ]);
  Daemon_client.boot_mark "loop";
  Fun.protect ~finally:(fun () ->
    Option.iter (fun (bridge, _) ->
      Lui_ax.detach bridge;
      Native_window.remove_accessibility (Lui_ax.view bridge)) ax_bridge;
    Option.iter Lui_ax_windows.detach ax_window;
    finish_diagnostics ()) (fun () ->
  let run_frame () =
    begin_plugin_frame ();
    (match !live_resize_error with
     | Some exn -> raise exn
     | None -> ());
    let t0 = perf_s () in
    let trigger_mtime = match allocation_path,allocation_trigger with
      | Some _,Some path ->
        let mtime =
          try Some (Unix.stat path).st_mtime
          with Unix.Unix_error (Unix.ENOENT, _, _) -> None
        in
        (match mtime with
         | Some mtime when mtime <> !allocation_trigger_mtime -> Some mtime
         | _ -> None)
      | _ -> None in
    let allocation_requested = match allocation_path,allocation_trigger with
      | None,_ -> None
      | Some _,Some _ -> trigger_mtime
      | Some _,None ->
        if not !allocation_done && t0 -. allocation_started >= allocation_delay
        then Some 0. else None in
    let trigger_stopped = match allocation_trigger with
      | Some path -> not (Sys.file_exists path)
      | None -> false in
    (match allocation_path,allocation_requested with
     | Some _,Some trigger_mtime when !allocation_profile = None ->
       allocation_trigger_mtime := trigger_mtime;
       allocation_done := false;
       start_allocation t0
     | Some _,_ when !allocation_profile <> None && not !allocation_done
         && (trigger_stopped || t0 -. !capture_started >= allocation_duration) ->
       finish_allocation ()
     | _ -> ());
    (match !previous_loop with
     | Some previous -> Renderer_metrics.record_phase metrics Loop_interval ((t0 -. previous) *. 1000.)
     | None -> ());
    previous_loop := Some t0;
    Lui_shell.pump ();
    poll_selection_menu ();
    (* New windows receive --initial-hash on every platform. *)
    Host_deep_link.pump ();
    poll_network t0;
    if poll_theme t0 then Native_embed.enqueue_system_appearance ~refresh:true (sdl_prefers_dark ());
    if Atomic.exchange capture_close_requested false then request_quit ();
    (* See the raise_window note above: re-raise briefly after boot so a
       racing frontmost app cannot permanently steal input routing. *)
    (* On macOS, raise_window + activate blocks the main thread on startup;
       defer activation until after the first frame is presented so it runs
       off the critical path. If a Metal/OpenGL window starts fully occluded,
       should_paint skips painting until it is exposed, so raise immediately
       to avoid deadlocking activation and updater startup. *)
    let mac_occluded_before_first_frame =
      Host_platform.is_macos && !frame = 0 && not use_cocoa
      && not (Native_window.presentable (Sdl.get_window_id !win))
    in
    if !raises_left > 0
       && ((!frame >= 1 && Host_platform.is_macos)
           || mac_occluded_before_first_frame || !frame >= 3) then begin
      decr raises_left;
      Daemon_client.boot_mark "raise begin";
      Sdl.raise_window !win;
      Daemon_client.boot_mark "raise win";
      native_activate ();
      Daemon_client.boot_mark "raise end"
    end;
    if not !updater_started && (!frame >= 1 || mac_occluded_before_first_frame) then
      start_updater ();
    Host_interaction.advance_frame ui host ~now:(perf_s ())
      ~reduced_motion:(Native_window.reduced_motion () || Pane_driver_host.changing_layout ());
    let events_before = metrics.event_count in
    let keys_before = metrics.key_downs in
    let events_started = perf_s () in
    if drain_fifo_lines () > 0 then last_busy := t0;
    (match Host_webviews.pump webviews (store_of ()) with
     | [] -> ()
     | ids ->
       List.iter (Lui_host.note_paint host) ids;
       host_req_repaint := true);
    while not (Queue.is_empty browser_events) do
      let node, identifier, name, data = Queue.pop browser_events in
      if Lui_store.mem store node then
        apply_patches (Native_embed.extension_event node identifier name data)
    done;
    (match Host_terminal.pump store ~focused:(Ui.focused ui) with
     | [] -> ()
     | ids ->
       List.iter (Lui_host.note_paint host) ids;
       host_req_repaint := true);
    if drain_events ~open_link_block_menu () > 0 then last_busy := t0;
    (match Wheel.advance wheel_motion ~now:(perf_s ()) with
     | None -> ()
     | Some (dx, dy, mods) -> dispatch_input (Input.Wheel_mods (dx, dy, mods)));
    if mac_main_window then record_focused_graph ();
    (match !window_request, windowed_nodes store with
     | Some (list, offset), Some ((id, _) as nodes) when id = list ->
         emit_window_request nodes (Some offset)
     | _ -> ());
    window_request := None;
    if !always_on_top_dirty || !always_on_top_applied <> !always_on_top then begin
      always_on_top_dirty := false;
      always_on_top_applied := !always_on_top;
      native_window_always_on_top (Sdl.get_window_id !win) !always_on_top_applied
    end;
    (* A close and the last text commit can arrive in one event batch.
       Only freeze input after all events already received have run. *)
    if Option.is_some !close_request then prepare_close ();
    metrics.event_ms <- (perf_s () -. events_started) *. 1000.;
    let had_events = metrics.event_count > events_before || metrics.key_downs > keys_before in
    if had_events then Renderer_metrics.record_phase metrics Events metrics.event_ms;
    if !frame < 3 then Daemon_client.boot_mark "events drained";
    (* LOGSEQ_NATIVE_TREEDUMP=1: SIGUSR1 dumps the retained tree
       (id kind key class rect, indented) to the debug log. *)
    if Atomic.exchange dump_tree_flag false then begin
      Option.iter (fun path ->
        let body = Lui_host.scene host in
        let scene = match !cached_overlay with
          | Some (_,_,_,ops,glyphs,width) -> { body with ops; glyphs; width }
          | None -> body in
        Out_channel.with_open_bin path (fun channel ->
          Marshal.to_channel channel scene []);
        (* Preserve the same frame's inputs for direct-paint comparison.
           A screenshot alone cannot distinguish missing scene operations
           from stale backing pixels or incomplete theme delivery. *)
        let nodes = List.map (fun id ->
          id, Lui_paint.placement_of_rect (shifted_rect id),
          hooks.state_of id, Ui.hidden ui store id,
          hooks.mounted_children id, hooks.scroll_of id)
          (Lui_store.preorder store) in
        let vars = Hashtbl.fold (fun name value values -> (name,value)::values)
          (Theme_vars.vars_of_mode !Theme_vars.mode) [] in
        Out_channel.with_open_bin (path ^ ".context") (fun channel ->
          Marshal.to_channel channel
            (store,nodes,!scale_cell,!Theme_vars.mode,!Theme_vars.accent,vars,
             !theme_gen_seen,!Theme_vars.generation,
             Native_window.presentable (Sdl.get_window_id !win),
             Lui_host.wants_repaint host,perf_s () -. !last_render) []);
        if use_cocoa then
          let pixels = Native_window.software_read (Sdl.get_window_id !win) in
          Platform_native.write_atomic_file (path ^ ".bgra") "scene-" (Bytes.unsafe_to_string pixels))
        (Sys.getenv_opt "LOGSEQ_NATIVE_SCENE_CAPTURE");
      dbg "icons=%d" (Host_icons.count ());
      let rec out depth id =
        let r = Rects.get rects id in
        let fprop name =
          match Lui_store.prop store id name with
          | Some (Lui_protocol.FloatValue v) ->
            Printf.sprintf " %s=%.4g" name v
          | Some (Lui_protocol.IntValue v) ->
            Printf.sprintf " %s=%d" name v
          | Some (Lui_protocol.StringValue v) ->
            Printf.sprintf " %s=%S" name v
          | _ -> ""
        in
        let extra =
          fprop "value" ^ fprop "grow" ^ fprop "role" ^ fprop "index"
          ^ fprop "offset" ^ fprop "height" ^ fprop "width"
          ^ fprop "orientation" ^ fprop "flex-wrap"
          ^ fprop "name" ^ fprop "icon" ^ fprop "text" ^ fprop "font-size"
          ^ fprop "font-weight" ^ fprop "opacity" ^ fprop "margin-left"
          ^ fprop "overflow"
          ^ (if Ui.scrollable store id then
               let raw = engine_rect id in
               Printf.sprintf " scroll-offset=%.1f scroll-cap=%.1f layout=%.1f,%.1f %.1fx%.1f"
                 (Ui.scroll_offset ui id) (Ui.scroll_cap ui id)
                 raw.Lui_scene.x raw.y raw.w raw.h
             else "")
          ^ (match Host_icons.resolved_name store id with
             | Some s -> " ires=" ^ s
             | None -> "")
        in
        dbg "%s%d %s key=%s class=%s%s %.0f,%.0f %.0fx%.0f"
          (String.make (2 * depth) ' ') id (Lui_store.kind store id)
          (Option.value (Lui_store.string_prop store id "key")
             ~default:"-")
          (Option.value
             (Lui_store.string_prop store id "style-class")
             ~default:"-")
          extra
          r.Lui_scene.x r.Lui_scene.y r.Lui_scene.w r.Lui_scene.h;
        List.iter (out (depth + 1)) (Lui_store.child_ids store id)
      in
      List.iter (out 0) (Lui_store.root_ids store);
      (* scene ops in the sidebar band — catches paint-time offsets the
         layout rects above cannot show *)
      (match !host_cell with
       | None -> ()
       | Some h ->
         let sc = Lui_host.scene h in
         List.iteri
           (fun i op ->
             let r =
               match op with
               | Lui_scene.Fill f -> Some f.Lui_scene.frect
               | Lui_scene.Push_clip c -> Some c.Lui_scene.crect
               | Lui_scene.Shadow s -> Some s.Lui_scene.srect
               | Lui_scene.Image im -> Some im.Lui_scene.irect2
               | _ -> None
             in
             match r with
             | Some r when r.Lui_scene.x < 420. && r.Lui_scene.w > 0.5 ->
               dbg "scene[%d] %.0f,%.0f %.0fx%.0f" i r.Lui_scene.x
                 r.Lui_scene.y r.Lui_scene.w r.Lui_scene.h
             | _ -> ())
           sc.Lui_scene.ops)
    end;
    (* OCaml worker threads poke wakeup() when the app mailbox fills —
       pump drains it on this entry thread; returned patches apply.
       Burst coalescing: each pump can enqueue more work (promise
       continuations), so keep pumping until the mailbox is quiet
       before paying for a repaint — otherwise every boot patch
       serializes a full paint into the pump path. *)
    let rec pump_all n =
      if n > 0 && Atomic.exchange Bridge.pending_wakeup false then begin
        last_busy := t0;
        let r = Native_embed.pump () in
        if !debug then warn "pump -> %d batches" (List.length r);
        apply_patches r;
        pump_all (n - 1)
      end
    in
    let had_mailbox = Atomic.get Bridge.pending_wakeup in
    let pump_started = perf_s () in
    pump_all 8;
    (* Host timer callbacks run while Native_embed.pump owns the app entry
       lock. Perform the input re-entry here, on the normal host thread,
       so editor extension dispatch uses the same locking path as real input. *)
    (match !edge_scroll_due with
     | Some generation ->
         edge_scroll_due := None;
         edge_scroll_tick generation
     | None -> ());
    metrics.pump_ms <- (perf_s () -. pump_started) *. 1000.;
    if had_mailbox then Renderer_metrics.record_phase metrics Mailbox metrics.pump_ms;
    if Settings_window.is_child then Settings_window.report_frame ~focused:!window_has_focus ~frame:!frame;
    Option.iter (fun (update, _) ->
      update ~recording:(!Settings_window.recording || (!window_has_focus && Keyboard_capture.active ())) t0)
      capture_service;
    if !frame < 3 then Daemon_client.boot_mark "pumps drained";
    (* platform_request envelopes the app emitted are serviced here. *)
    let requests_started = perf_s () in
    Host_requests.drain !win;
    service_png_export ();
    service_pdf_export ();
    Renderer_metrics.record_phase metrics Requests ((perf_s () -. requests_started) *. 1000.);
    let rev_now = Lui_store.revision store in
    if rev_now <> !last_rev then begin
      last_rev := rev_now; last_busy := t0
    end;
    let sync_acts = Ui.store_changed ui store in
    if sync_acts <> [] then last_busy := t0;
    apply_actions sync_acts;
    (* The mouse-focus FFI allocates through ctypes on every call; with no
       toasts mounted the hover answer is irrelevant, so skip the query. *)
    let toasts_mounted =
      let exception Some_toast in
      try Lui_store.iter_toasts store (fun _ -> raise Some_toast); false
      with Some_toast -> true
    in
    apply_actions (Ui.tick_toasts ui store
      ~pointer_in_window:(toasts_mounted && Sdl.has_mouse_focus !win)
      ~now_ms:(perf_s () *. 1000.));
    (match webviews.focused with
     | Some { browser_token = Some (_, leaf); browser_toolbar = Some toolbar; _ }
       when Host_platform.is_macos && !window_has_focus && Ui.focused ui = 0
         && Ui.overlay_top ui = 0 && Ui.open_menu ui = 0 ->
       (match Host_webviews.toolbar_direction toolbar with
        | -1 -> ignore (before_page leaf)
        | 1 -> ignore (focus_address leaf)
        | _ -> ())
     | _ -> ());
    (* store_changed's dead-focus cleanup may have cleared Ui.focused
       for a remounted ed-sink with no batch pending to re-arm it *)
    let webview_focused = Host_webviews.has_keyboard_focus webviews in
    if not webview_focused && not (Keyboard_capture.active ()) then Host_requests.ensure_ed_focus ();
    update_capture ();
    let a11y_started = perf_s () in
    let native_has_focus = !window_has_focus && not webview_focused in
    let keyboard_focus = if native_has_focus then Ui.focused ui else 0 in
    (match !editor_ime with
     | Some (sink, _) when sink <> Ui.focused ui ->
         Host_interaction.Editor_ime.feed editor_ime ~sink (`Focus false)
     | _ -> ());
    let linux_modal, modal_changes =
      if Host_platform.Accessibility.active linux_a11y then
        let modal =
          if Ui.overlay_top ui = 0 then None else Ui.modal_scope ui store
        in
        modal, modal_visibility_changes modal
      else None, []
    in
    let visibility_changed = match ax_bridge, ax_window with
      | None, None -> List.rev_append modal_changes (take_fitting_visibility_changes ())
      | _ -> []
    in
    Host_platform.Accessibility.pump linux_a11y
      ~focused:(fun () ->
        (* Resolve against the synced tree so a newly exposed dialog can
           own accessibility focus until keyboard focus enters a control. *)
        match linux_modal with
        | Some id when native_has_focus && not (Lui_a11y.mem a11y keyboard_focus) -> id
        | _ -> keyboard_focus)
      ~visibility_changed
      ~custom_actions:(linux_custom_actions ~visibility_changed)
      ~editor:(fun () ->
        match linux_code_editor keyboard_focus with
        | Some (snapshot, read_only) ->
            let editable = not read_only && Ui.marked ui = "" in
            Some (keyboard_focus, linux_code_snapshot keyboard_focus ~editable snapshot)
        | None ->
            Option.map (fun model -> keyboard_focus, linux_editor_snapshot keyboard_focus model)
              (linux_editor_model keyboard_focus));
    Renderer_metrics.record_phase metrics Accessibility ((perf_s () -. a11y_started) *. 1000.);
    if drain_accessibility_actions () then last_busy := t0;
    present_native_popup_menu ~use_native_popup_menus;
    let input_change = Text_engine.tick_input text_engine ui ~now:(perf_s ()) in
    (* Caret geometry is text-entry only, and only when the anchor
       moved. A non-editable focus must not run this every frame. *)
    let fid = if webview_focused then 0 else Ui.focused ui in
    let focused_kind = Lui_store.kind store fid in
    let editable = fid <> 0 && text_entry focused_kind in
    request_text_input fid ~editable;
    let terminal =
      if (native_has_focus || offscreen_test) && Host_terminal.is_terminal store fid
      then Host_terminal.caret fid (shifted_rect fid)
      else None in
    let anchor = Option.map (fun (r, _) -> fid, r, !backing_scale) terminal in
    if anchor <> !terminal_anchor then begin
      terminal_anchor := anchor;
      Option.iter (fun (_, r, _) -> set_ime_rect r) anchor
    end;
    if not editable then
      (if !caret_key <> None && Host_platform.is_macos then
         Native_window.set_ime_character_rects (Sdl.get_window_id !win) "" [||];
       caret_key := None)
    else begin
      let c = Ui.caret ui in
      let sh = Ui.shadow ui in
      let layout_box =
        if focused_kind = "extension:logseq-editor" then
          Option.fold ~none:Rects.zero ~some:(Rects.get rects) (Lui_store.parent store fid)
        else Rects.get rects fid in
      let ime = current_ime () in
      let key = Some (fid, c, sh, ime.Lui_ime.marked_text, ime.cursor, ime.sel_len,
        layout_box, !scale_cell, layout_key (), metrics.layout_count) in
      if key <> !caret_key then begin
        caret_key := key;
        let caret = caret_rect () in
        (* Focus can arrive before the dialog's first layout. Feed SDL the
           first real caret rect as soon as it exists; otherwise macOS keeps
           the stale zero rect and anchors the candidate window at the window
           edge before the IME state machine emits its own move action. *)
        if caret.Lui_scene.x <> 0. || caret.Lui_scene.y <> 0.
           || caret.Lui_scene.w <> 0. || caret.Lui_scene.h <> 0.
        then set_ime_rect caret;
        if Host_platform.is_macos then begin
          let marked, rects = Host_requests.editor_ime_rects ime in
          Native_window.set_ime_character_rects (Sdl.get_window_id !win) marked rects
        end;
        apply_actions (handle_input (Input.Caret caret))
      end
    end;
    if !Theme_vars.generation <> !theme_gen_seen then begin
      theme_gen_seen := !Theme_vars.generation;
      native_menu_theme (!Theme_vars.mode = Lui_theme.Dark);
      Host_images.refresh_math images (Lui_host.store host);
      Lui_host.invalidate_paint host;
      Lui_host.invalidate_layout host;
      host_req_repaint := true
    end;
    Host_media.activate_local_video_fallbacks store;
    let video_surface = Host_media.presentation_surface store in
    Host_media.sweep store ~visible:visible_in_viewport ~fullscreen:(Option.is_some video_surface);
    let media_ids = Host_media.active_ids ~visible:visible_in_viewport in
    let target = Option.bind video_surface (Host_media.presentation_target store) in
    (match video_surface, target with
     | Some _, Some _ when not (window_is_fullscreen () || !video_owns_window_fullscreen) ->
       (match Sdl3.Categories.Video.Window.set_fullscreen !win true with
        | Ok () -> video_owns_window_fullscreen := true
        | Error (`Msg message) ->
          warn "video fullscreen entry failed: %s" message;
          Native_embed.with_entry_lock Asset_dom.close_video_fullscreen)
     | _, Some _ -> ()
     | surface, None ->
       if Option.is_some surface then Native_embed.with_entry_lock Asset_dom.close_video_fullscreen;
       if !video_owns_window_fullscreen then begin
         ignore (Host_media.cancel_pointer store);
         video_owns_window_fullscreen := false;
         match Sdl3.Categories.Video.Window.set_fullscreen !win false with
         | Ok () -> ()
         | Error (`Msg message) -> warn "video fullscreen exit failed: %s" message
       end);
    let media_ids =
      match video_surface, target with
      | Some surface, Some (id, _) when List.mem id media_ids -> surface :: media_ids
      | _ -> media_ids
    in
    let media_dirty = media_ids <> [] in
    if !pending_startup_fullscreen && !frame < 2 then host_req_repaint := true;
    if Ui_dom_native.has_pending_paint () then host_req_repaint := true;
    let ordinary_dirty = Ui.want_frame ui host || !host_req_repaint || media_dirty in
    (match input_change with
     | Some id -> Lui_host.note_paint host id; host_req_repaint := true
     | None -> ());
    let caret_blinked =
      let now = perf_s () in
      let caret_key = match terminal with
        | Some (r, true) -> Some (`Terminal (fid, r))
        | Some (_, false) -> None
        | None -> Option.map (fun key -> `Editor key) (Host_requests.editor_caret_key ()) in
      let repaint_terminal = function
        | Some (`Terminal (id, _)) when Lui_store.mem store id -> repaint_node id
        | _ -> () in
      if caret_key <> !caret_last_key then begin
        if not !caret_blink_on then repaint_terminal !caret_last_key;
        caret_last_key := caret_key;
        caret_blink_on := true;
        if Option.is_some caret_key then host_req_repaint := true;
        caret_blink_deadline := now +. 0.5;
        false
      end else if Option.is_some caret_key && now >= !caret_blink_deadline then begin
        caret_blink_on := not !caret_blink_on;
        repaint_terminal caret_key;
        host_req_repaint := true;
        caret_blink_deadline := now +. 0.5;
        true
      end else false in
    (* Offscreen fixtures still need real layout and presentation for hit
       testing and the control socket's idle barrier. *)
    let can_present = offscreen_test || (capture_window && not !capture_visible)
      || Native_window.presentable (Sdl.get_window_id !win) in
    let image_dirty = ref false in
    let image_now = perf_s () in
    let lazy_deadline = match !resume_media with
      | None -> infinity
      | Some deadline when image_now < deadline -> deadline
      | Some _ ->
          resume_media := None;
          Host_images.sync_visible images store;
          infinity in
    let lazy_deadline = match !resume_embeds with
      | None -> lazy_deadline
      | Some deadline when image_now < deadline -> Float.min deadline lazy_deadline
      | Some _ ->
          resume_embeds := None;
          if Virt_list.has_view_rows () then host_req_repaint := true;
          if !fast_scroll then begin
            set_fast_scroll false;
            host_req_repaint := true
          end;
          if Host_webviews.count webviews > 0 then host_req_repaint := true;
          lazy_deadline in
    let a11y_due = ref false in
    let lazy_deadline = match !resume_a11y with
      | None -> lazy_deadline
      | Some deadline when image_now < deadline -> Float.min deadline lazy_deadline
      | Some _ ->
          a11y_due := true;
          lazy_deadline in
    let image_deadline = Host_images.tick images ~now:image_now
      ~visible:(fun id -> can_present && visible_in_viewport id)
      ~on_frame:(fun id -> Lui_host.note_paint host id; image_dirty := true) in
    let image_deadline = Float.min image_deadline lazy_deadline in
    (* Exercise the real embedded app, its layout, and every viewport pixel
       while occluded. Visibility exports remain truthful; this diagnostic
       does not establish visible presentation FPS or input acceptance. *)
    if continuous_replay then Option.iter Lui_raster.Tile_renderer.invalidate cocoa_tiles;
    let dirty = Host_interaction.should_paint ~replay:replay_mode ~visible:can_present
      ~backing:use_cocoa
      ~dirty:(Ui.want_frame ui host || !host_req_repaint || media_dirty || !image_dirty) in
    let retry = Host_interaction.presentation_due presentation in
    (* An input that produced no frame cannot time an unrelated repaint. *)
    if not dirty && not retry then metrics.input_at <- None;
    let retry_input = can_present && pending_input_presentation () in
    let render_at = perf_s () in
    let frame_due = Renderer_metrics.frame_due ~vsync:frame_vsync
      ~deadline:!frame_deadline ~now:render_at in
    let pane_motion = can_present && Pane_driver_host.active () in
    let present_interaction = Option.is_some metal && can_present
      && render_at -. !last_presentation_input < 0.75 in
    let input_frame_due = dirty && (frame_due || Option.is_some metrics.input_at) in
    let trace_frame = input_frame_due && match trace_frames with
      | Some "all" -> true
      | Some "1" -> metrics.key_downs > keys_before
      | _ -> false in
    let before_paint = if trace_frame then perf_s () else 0. in
    if input_frame_due then begin
      if media_dirty then List.iter (Lui_host.note_paint host) media_ids;
      (* The retained scene already contains the body for a caret-only frame. *)
      if use_cocoa && !frame > 0 && caret_blinked && terminal = None && not ordinary_dirty
         && Option.is_none input_change && not !image_dirty && not continuous_replay
         && not (Ui.want_frame ui host) then begin
        host_req_repaint := false;
        ignore (renderer_live.Lui_host.render (Lui_host.scene host))
      end else paint_frame ();
      if presentation.Host_interaction.pending then input_present_retry := true;
      (* A caret blink must not keep the loop in its post-input fast poll. *)
      if ordinary_dirty then last_busy := t0;
      last_render := perf_s ();
      if !debug then
        dbg "frame %d ops=%d" !frame
          (List.length (Lui_host.scene host).Lui_scene.ops);
    end
    else if not dirty && (frame_due || retry_input)
        && Host_interaction.can_render ~replay:replay_mode ~visible:can_present
          ~backing:use_cocoa
        && (pane_motion || (present_interaction && render_at -. !last_render >= !replay_interval) || retry
            || Renderer_metrics.panel_due metrics ~now:(perf_s ()) ~last_render:!last_render)
        && (match metal with Some m -> Lui_metal.ready m | None -> true) then begin
      (* Reuse the retained scene between input updates. A fresh scene
         still takes precedence whenever the app has visual changes. *)
      last_render := perf_s ();
      ignore (renderer_live.Lui_host.render (Lui_host.scene host));
      if !gl_live_cell then Sdl.gl_swap_window !win
    end;
    if !a11y_due && not input_frame_due then begin
      resume_a11y := None;
      if !a11y_deferred then begin
        a11y_deferred := false;
        a11y_last_focus_state := (Ui.focused ui, Ui.open_menu ui, Ui.overlay_top ui);
        let a11y_started = perf_s () in
        sync_accessibility ~layout_current:true;
        Renderer_metrics.record_phase metrics Accessibility ((perf_s () -. a11y_started) *. 1000.)
      end
    end;
    Option.iter (fun m ->
      let now = perf_s () in
      let active = present_interaction || (can_present && continuous_replay) in
      if active <> !sampling_presentation then begin
        sampling_presentation := active;
        Renderer_metrics.reset_display_count metrics ~now ~presented:(Lui_metal.presented_frames m);
        publish_native_performance ()
      end else if active then begin
        let previous = metrics.fps in
        Renderer_metrics.record_display_count metrics ~now ~presented:(Lui_metal.presented_frames m);
        if previous <> metrics.fps then publish_native_performance ()
      end) metal;
    let work_ms = (perf_s () -. t0) *. 1000. in
    if trace_frame then
      Printf.eprintf
        "[frame-perf] time=%.6f key=%d enter=%d total=%.3f events=%.3f mailbox=%.3f before_paint=%.3f paint=%.3f geometry=%.3f\n%!"
        t0 metrics.key_downs metrics.enter_downs work_ms metrics.event_ms metrics.pump_ms
        ((before_paint -. t0) *. 1000.) metrics.paint_ms metrics.populate_ms;
    if input_frame_due || (retry && not presentation.pending)
    then Renderer_metrics.record_phase metrics Active_frame work_ms;
    let retry_presented_input =
      !input_present_retry && not presentation.Host_interaction.pending
    in
    if retry_presented_input then input_present_retry := false;
    let input_frame_presented =
      (input_frame_due && not presentation.Host_interaction.pending)
      || retry_presented_input
    in
    Renderer_metrics.record_present_frame metrics ~now:(perf_s ()) ~work_ms
      ~presented:input_frame_presented;
    let now = perf_s () in
    (match memory_replay_duration with
     | Some duration when now -. memory_replay_started >= duration -> quit := true
     | _ -> ());
    if now -. !last_metrics_export >= 1. then begin
      last_metrics_export := now;
      metrics.raster_background_domains <- raster_background_domains ();
      if Host_platform.is_macos && Option.is_some metrics_log then begin
        let footprint_bytes,rss_bytes,peak_footprint_bytes = Native_window.memory_usage () in
        let pixel_width,pixel_height = drawable () in
        metrics.process_memory <- Some {footprint_bytes; rss_bytes; peak_footprint_bytes;
          window_visible=Native_window.presentable (Sdl.get_window_id !win);
          width= !win_w; height= !win_h; pixel_width; pixel_height}
      end;
      (match metal with
       | Some m ->
           let total, values = Lui_metal.presentation_samples m in
           Renderer_metrics.record_presentation_samples metrics ~total values
       | None -> ());
      Option.iter (fun channel ->
        Renderer_metrics.write_snapshot channel metrics ~now;
        output_char channel '\n'; flush channel) metrics_log
    end;
    (let iter_ms = (perf_s () -. t0) *. 1000. in
     if iter_ms > 20. then
       Daemon_client.boot_mark (Printf.sprintf "iter %.0fms" iter_ms));
    (let now = perf_s () in
     if mem_trace && now -. !mem_mark > 2.0 then begin
       mem_mark := now;
       let st = Gc.quick_stat () in
       let scene = Lui_host.scene host in
       let software_bytes = if use_cocoa then
           Native_window.software_owned_bytes (Sdl.get_window_id !win) else 0 in
       Printf.eprintf
         "[mem f=%d live=%dMB heap=%dMB free=%dMB top=%dMB nodes=%d slots=%d layouts=%d edit_layouts=%d edit_nodes=%d metric_layouts=%d metric_labels=%d snapshots=%d subtrees=%d handles=%d raster_background_domains=%d software_bytes=%d atlas_bytes=%d pdf_raster_bytes=%d]\n%!"
         !frame
         (st.Gc.live_words * 8 / 1048576)
         (st.Gc.heap_words * 8 / 1048576)
         (st.Gc.free_words * 8 / 1048576)
         (st.Gc.top_heap_words * 8 / 1048576)
         (Lui_store.node_count store)
         (Text_engine.slot_count text_engine)
         (Host_platform.Text.Cache.length text_engine.layouts)
         (Text_engine.Int_tbl.fold (fun _ entry total ->
            total + Host_platform.Text.Cache.length entry.Text_engine.cache)
            text_engine.editing_layouts 0)
         (Text_engine.Int_tbl.length text_engine.editing_layouts)
         (Host_platform.Text.Cache.length metrics_text_engine.layouts)
         (Hashtbl.length metrics_labels)
         (Hashtbl.length Native_embed.shallow_cache)
         (Hashtbl.length Native_embed.subtree_cache)
         (Ui_dom_native.Element_handles.length Ui_dom_native.tokens)
         (raster_background_domains ())
         software_bytes
         (Bytes.length scene.mask_atlas.pix + Bytes.length scene.color_atlas.pix)
         !(Host_pdf_viewer.image_cache_bytes)
     end);
    let now = perf_s () in
    (match test_control with
     | None -> ()
     | Some control ->
         let previous_frame, last_activity = !test_last_activity in
        let busy = !frame <> previous_frame || !last_busy >= t0 || dirty || retry
          || !a11y_deferred
          || presentation.pending || Atomic.get Bridge.pending_wakeup || not can_present in
         (* Count quiet time from the end of the work, including paints
            triggered by an expose callback between loop iterations. *)
         if busy then test_last_activity := (!frame, now);
         let idle = !frame > 0 && not busy && now -. last_activity >= 0.05 in
         Host_test_control.tick control ~now ~run:(run_test_command ~idle)
           ~expire:(function
             | Host_test_control.Invoke _ -> test_invoke := None
             | Host_test_control.Rtc _ -> test_rtc := None
             | _ -> ()));
    match Renderer_metrics.idle_timeout ~dirty:(dirty || present_interaction || pane_motion) ~now ~last_busy:!last_busy with
    | Some timeout ->
        (* Trimming shrinks the drawable to 1x1. Keep it full size while
           visible so an idle accessibility action can present its update. *)
        if not can_present then Option.iter Lui_metal.trim metal;
        let idle_for = now -. !last_busy in
        if idle_for >= 5. then begin
          let editing = Option.is_some !caret_last_key in
          if not editing && idle_for >= 10. then Option.iter Lui_raster.Tile_renderer.trim cocoa_tiles;
          (* Reclaim the heap between blinks. Keep the editor's paint caches
             warm until the first idle period without an active caret. *)
          let idle_state = !last_busy, editing in
          let first_compaction = !last_compacted_heap_words = 0
            || (not editing && not !idle_paint_trimmed) in
          let heap_words = (Gc.quick_stat ()).heap_words in
          let idle_delay =
            if not editing && heap_words >= idle_heap_pressure then 5.
            else if first_compaction then 15. else 20. in
          if !last_idle_heap_check <> idle_state && idle_for >= idle_delay then begin
            last_idle_heap_check := idle_state;
            if (first_compaction || heap_words - !last_compacted_heap_words >= heap_growth_limit)
               && Native_embed.with_entry_lock (fun () ->
                  let ready = Option.exists (fun app ->
                    let model : Model.t = Lui_app.model app in
                    model.phase = Model.Ready && Option.is_some model.repo)
                    !Native_embed.current_app in
                  if ready then begin
                    Hashtbl.reset Native_embed.shallow_cache;
                    Hashtbl.reset Native_embed.subtree_cache
                  end;
                  ready) then begin
              if not editing then begin
                Host_platform.Text.Cache.clear text_engine.layouts;
                Text_engine.Int_tbl.reset text_engine.flow_bodies;
                Text_engine.Int_tbl.reset measure_memo;
                Lui_layout.discard_mirror (Option.get !layout_engine);
                Lui_host.invalidate_paint host;
                idle_paint_trimmed := true
              end;
              (* Reclaim OCaml heap and native allocator capacity after staging or
                 sustained activity. *)
              Daemon_client.boot_mark "compact idle heap";
              Gc.compact ();
              ignore (native_malloc_trim ());
              last_compacted_heap_words := (Gc.quick_stat ()).heap_words;
              Daemon_client.boot_mark "idle heap compacted"
            end
          end
        end;
        (* SDL input and bridge notifications interrupt this wait. Keep the
           Linux shell pump and pending presentations at their existing
           cadence; an open metrics panel refreshes four times a second. *)
        let timeout =
          if not Host_platform.is_macos || (can_present && presentation.pending) then 16
          (* Lui_ax queues AppKit actions for this loop. AppKit may deliver
             them inside SDL's wait without returning an SDL event. *)
          else if Option.is_some ax_bridge || Option.is_some ax_window then min timeout 100
          else timeout in
        let timeout =
          if Host_media.http_video_waiting ~visible:visible_in_viewport then min timeout 50
          else timeout in
        let timeout = if Host_terminal.active () then min timeout 16 else timeout in
        let timeout = match Text_engine.input_deadline text_engine with
          | None -> timeout
          | Some deadline -> min timeout
              (max 1 (int_of_float (ceil ((deadline -. now) *. 1000.)))) in
        let timeout =
          if Float.is_finite image_deadline then
            min timeout (max 1 (int_of_float (ceil ((image_deadline -. now) *. 1000.))))
          else timeout in
        (* A live caret must wake the loop at the next blink deadline. *)
        let timeout = match !caret_last_key with
          | None -> timeout
          | Some _ -> min timeout
              (max 1 (int_of_float (ceil ((!caret_blink_deadline -. now) *. 1000.)))) in
        let deadline = Ui.next_input_deadline ui in
        let timeout =
          if Float.is_finite deadline then
            min timeout (max 1 (int_of_float (ceil (deadline -. now *. 1000.))))
          else timeout in
        let timeout = if Sdl.Touch.active touch then min timeout 16 else timeout in
        let timeout = if Wheel.active wheel_motion then min timeout 8
          else if mac_main_window then min timeout 500 else timeout in
        ignore (wait_event_timeout timeout)
    | None when not frame_vsync ->
        (* An early wakeup can cross the deadline after the render check.
           Keep that pane frame due until we actually get to paint it. *)
        if use_cocoa && pane_motion && Pane_driver_host.just_landed () then
          frame_deadline := now
        else if not (use_cocoa && pane_motion && not frame_due && not input_frame_due) then
          frame_deadline := Renderer_metrics.next_deadline ~previous:!frame_deadline ~now;
        let remaining = !frame_deadline -. now in
        (* Process mailbox and input wakeups immediately, retaining the current
           display deadline so bursts coalesce into one layout and paint. *)
        if remaining > 0. then begin
          (* A rendered input frame may have missed a busy Metal submission.
             Retry it promptly once the backend can accept the scene. *)
          let timeout =
            (* Cocoa scroll work arrives from both SDL and the app mailbox.
               Bound the wait during a wheel burst while preserving the
               deadline for unsolicited paints and the normal idle sleep. *)
            if (use_cocoa && (!fast_scroll || pane_motion)) || (can_present && pending_input_presentation ()) then 1
            else max 1 (int_of_float (ceil (remaining *. 1000.))) in
          ignore (wait_event_timeout timeout)
        end
    | None when not dirty -> Sdl.delay 1
    | None -> ()
  in
  while not !quit do
    if Host_platform.is_macos then Native_window.with_autorelease_pool run_frame
    else run_frame ()
  done);
  Native_server_control.shutdown ();
  Terminal_pane.shutdown ();
  Host_platform.Accessibility.dispose linux_a11y;
  Host_webviews.destroy_all webviews;
  Host_media.close_http_videos ();
  Host_images.dispose images;
  Host_media.windows_media_shutdown ();
  Option.iter close_out metrics_log;
  Settings_window.close ();
  Option.iter (fun (_, close) -> close ()) capture_service;
  Native_window.dispose !win;
  Option.iter Lui_raster.Tile_renderer.release cocoa_tiles;
  Logseq_codemirror.dispose_mounted ();
  ignore (Native_embed.dispose ());
  (* Join the timer thread before SDL and process socket cleanup. *)
  Host.stop_timers ();
  (match !gctx_cell with
   | Some c -> Sdl.gl_delete_context c
   | None -> ());
  Sdl.destroy_window !win;
  Sdl.quit ()
