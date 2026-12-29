(* Embedded webviews for the self-drawn host.

   This module owns the node-keyed lifetime of provider iframes and
   media players. On Wayland, the scene draws WPE frames and the
   host routes SDL input. Other platforms use native subviews over the scene. *)

open Lui_scene

type env = {
  host_window : unit -> Lui_webview.host_window;
  on_zoom_shortcut : Lui_webview.zoom_shortcut -> unit;
  backing_scale : unit -> float;
  clip_of : int -> rect -> rect;
  occluded : int -> rect -> bool;
  defer_embed : unit -> bool;
  corner : unit -> rect;
}

type content = Embed of string option | Audio | Video | Browser

type playback_check

type browser_toolbar
external attach_toolbar : Lui_webview.host_window -> browser_toolbar = "logseq_browser_toolbar"
external release_toolbar : browser_toolbar -> unit = "logseq_webview_untrack"
external toolbar_direction : browser_toolbar -> int = "logseq_browser_toolbar_direction"
external present_browser : browser_toolbar -> unit = "logseq_browser_present"
external browser_presented : browser_toolbar -> bool = "logseq_browser_presented"

external track_playback : Lui_webview.host_window -> playback_check = "logseq_webview_track"
external video_event : playback_check -> int = "logseq_webview_video_event"
external pause_video : playback_check -> unit = "logseq_webview_pause"
external playback_idle : playback_check -> bool = "logseq_webview_idle"
external cancel_check : playback_check -> unit = "logseq_webview_cancel"
external untrack_playback : playback_check -> unit = "logseq_webview_untrack"

type state = {
  id : int;
  mutable source : string;
  mutable content : content;
  mutable view : Lui_webview.t option;
  mutable playback_check : playback_check option;
  mutable offscreen : bool;
  mutable composited : bool;
  mutable input_frame : (Lui_webview.rect * int) option;
  mutable image : image option;
  mutable error : string;
  mutable painted_frame : int;
  mutable player_ready : bool;
  mutable playback_seconds : float;
  mutable playback_state : int;
  mutable playback_rate : float;
  mutable playback_wall_at : float;
  mutable player_poll_at : float;
  mutable http_video_fallback : bool;
  mutable local_media : bool;
  mutable local_media_committed : bool;
  mutable source_rejected : bool;
  mutable cache_bypass_requested : bool;
  mutable load_generation : int;
  mutable browser_token : (string * int) option;
  mutable browser_node : int option;
  mutable browser_request : [ `Idle | `Loading of string | `Stopped ];
  mutable browser_committed : string;
  mutable browser_presented : bool;
  mutable browser_toolbar : browser_toolbar option;
  mutable browser_command : string;
  mutable browser_min_width : float;
}

type t = {
  env : env;
  states : (int, state) Hashtbl.t;
  browser_keys : (string * int, int) Hashtbl.t;
  pending_seeks : (int, int) Hashtbl.t;
  mutable next_browser_key : int;
  mutable frame_index : int;
  mutable backend_error : string;
  mutable passive_paints : int;
  mutable input_capture : bool;
  mutable painted : state list;
  mutable focused : state option;
  mutable window_focused : bool;
  mutable pressed : (state option * int list) option;
  mutable pointer : float * float;
}

let create env =
  { env; states = Hashtbl.create 8; browser_keys = Hashtbl.create 4
  ; pending_seeks = Hashtbl.create 4; next_browser_key = -1
  ; frame_index = 0; backend_error = ""; passive_paints = 0
  ; input_capture = false; painted = []; focused = None; window_focused = true
  ; pressed = None
  ; pointer = (0., 0.) }

let with_passive_paints t f =
  t.passive_paints <- t.passive_paints + 1;
  Fun.protect
    ~finally:(fun () -> t.passive_paints <- t.passive_paints - 1)
    f

let passive_painting t = t.passive_paints > 0

let debug =
  lazy
    (match Sys.getenv_opt "LOGSEQ_NATIVE_WEBVIEW_DEBUG" with
     | Some ("1" | "true") -> true
     | _ -> false)

let log fmt =
  if Lazy.force debug then Printf.eprintf (fmt ^^ "\n%!")
  else Printf.ifprintf stderr fmt

let count t = Hashtbl.length t.states

(* A browser uses a persistent session key across pane remounts. Repaint
   and hit testing must always address the currently mounted LUI node. *)
let paint_node state = Option.value state.browser_node ~default:state.id

let ids t = Hashtbl.fold (fun _ state acc -> paint_node state :: acc) t.states []

let begin_frame t =
  t.frame_index <- t.frame_index + 1;
  t.painted <- []

let url_host source =
  let rest =
    if String.length source > 8 && String.sub source 0 8 = "https://" then
      Some (String.sub source 8 (String.length source - 8))
    else if String.length source > 7 && String.sub source 0 7 = "http://" then
      Some (String.sub source 7 (String.length source - 7))
    else None
  in
  match rest with
  | None -> None
  | Some rest ->
      let authority_end = ref (String.length rest) in
      String.iteri
        (fun i c ->
          if (c = '/' || c = '?' || c = '#') && i < !authority_end then
            authority_end := i)
        rest;
      let authority = String.sub rest 0 !authority_end in
      let hostport =
        match String.rindex_opt authority '@' with
        | Some at ->
            String.sub authority (at + 1) (String.length authority - at - 1)
        | None -> authority
      in
      let host =
        match String.index_opt hostport ':' with
        | Some colon -> String.sub hostport 0 colon
        | None -> hostport
      in
      Some (String.lowercase_ascii host)

let ends_with s suf =
  let n = String.length suf and h = String.length s in
  h >= n && String.sub s (h - n) n = suf

let domain_or_subdomain host domain = host = domain || ends_with host ("." ^ domain)

let youtube_source source =
  match url_host source with
  | Some host ->
      domain_or_subdomain host "youtube.com"
      || domain_or_subdomain host "youtube-nocookie.com"
  | None -> false

let youtube_embed state =
  match state.content with
  | Embed _ -> youtube_source state.source
  | Audio | Video | Browser -> false

let hosted_youtube source sandbox =
  (* Navigate the app's YouTube embeds to the wrapper used by Logseq mobile.
     An inline WebView2 document has no HTTP origin to send as Referer.
     Iframes with custom parameters or a sandbox retain their own wrapper. *)
  if sandbox <> None then None
  else
    let uri = Uri.of_string source in
    match Uri.scheme uri, Uri.host uri, String.split_on_char '/' (Uri.path uri) with
    | Some "https", Some ("www.youtube.com" | "www.youtube-nocookie.com"),
      [ ""; "embed"; id ]
      when String.length id = 11
           && String.for_all
                (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' -> true
                        | _ -> false) id
           && Uri.get_query_param uri "enablejsapi" = Some "1"
           && List.for_all (fun (key, _) -> key = "enablejsapi" || key = "start")
                (Uri.query uri) ->
        let start = Option.bind (Uri.get_query_param uri "start") int_of_string_opt in
        let url = "https://logseq.com/youtube.html?v=" ^ id ^ "&enablejsapi=1" in
        Some (url, start)
    | _ -> None

let player_poll_interval = 0.5

let reset_player state =
  state.player_ready <- false;
  state.playback_seconds <- 0.;
  state.playback_state <- -1;
  state.playback_rate <- 1.;
  state.playback_wall_at <- 0.;
  state.player_poll_at <- 0.;
  state.load_generation <- state.load_generation + 1;
  state.local_media_committed <- false;
  state.source_rejected <- false

let perform_seek view seconds =
  let js =
    Printf.sprintf
      "(function(){var sec=%d;var frame=document.getElementById('logseq-embed-player')||window.logseqPlayerFrame;if(window.logseqPlayer&&window.logseqPlayer.seekTo){window.logseqPlayer.seekTo(sec,true);return}if(frame&&frame.contentWindow){frame.contentWindow.postMessage(JSON.stringify({event:'command',func:'seekTo',args:[sec,true]}),'*')}})()"
      (max 0 seconds)
  in
  try Lui_webview.eval view js
  with exn -> log "youtube seek eval failed: %s" (Printexc.to_string exn)

let poll_player t state view =
  if youtube_embed state then begin
    let now = Unix.gettimeofday () in
    if now -. state.player_poll_at >= player_poll_interval then begin
      state.player_poll_at <- now;
      try
        Lui_webview.call_async view
          "return (window.logseqPlayerReady && window.logseqPlayer && typeof window.logseqPlayer.getCurrentTime === 'function') ? [window.logseqPlayer.getCurrentTime(), window.logseqPlayer.getPlayerState(), (typeof window.logseqPlayer.getPlaybackRate === 'function' ? window.logseqPlayer.getPlaybackRate() : null)] : [-1, -1, 1]"
          (fun result ->
            let sample =
              try
                match Yojson.Safe.from_string result with
                | `List [time; player_state; playback_rate] ->
                    let number = function
                      | `Float value -> Some value
                      | `Int value -> Some (float_of_int value)
                      | _ -> None
                    in
                    let integer = function
                      | `Int value -> Some value
                      | `Float value -> Some (int_of_float value)
                      | _ -> None
                    in
                    (match number time, integer player_state, number playback_rate with
                     | Some seconds, Some player_state, Some playback_rate
                       when playback_rate > 0. ->
                         Some (seconds, player_state, playback_rate)
                     | _ -> None)
                | _ -> None
              with _ -> None
            in
            match sample with
            | Some (seconds, player_state, playback_rate) when seconds >= 0. ->
              if not state.player_ready then
                log "youtube player ready id=%d seconds=%.1f" state.id seconds;
              state.player_ready <- true;
              state.playback_seconds <- seconds;
              state.playback_state <- player_state;
              state.playback_rate <- playback_rate;
              state.playback_wall_at <- Unix.gettimeofday ();
              (match Hashtbl.find_opt t.pending_seeks state.id with
               | Some pending ->
                   Hashtbl.remove t.pending_seeks state.id;
                   log "youtube apply pending seek id=%d seconds=%d" state.id pending;
                   perform_seek view pending
               | None -> ())
            | _ ->
              state.player_ready <- false;
              state.playback_seconds <- 0.;
              state.playback_state <- -1;
              state.playback_rate <- 1.;
              state.playback_wall_at <- 0.)
      with exn -> log "youtube playback poll failed: %s" (Printexc.to_string exn)
    end
  end

let escape_html s =
  let b = Buffer.create (String.length s + 16) in
  String.iter
    (fun c ->
      match c with
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '"' -> Buffer.add_string b "&quot;"
      | '\'' -> Buffer.add_string b "&#39;"
      | _ -> Buffer.add_char b c)
    s;
  Buffer.contents b

let http_source s =
  (String.length s > 8 && Str_util.starts_with_ci s "https://")
  || (String.length s > 7 && Str_util.starts_with_ci s "http://")

let local_video_path store id source =
  if Lui_store.string_prop store id "local-video-fallback" = Some "active" then
    Asset_dom.local_mp4_path source
  else Asset_dom.local_webm_path source

let local_path_for content store id source =
  match content with
  | Audio -> Asset_dom.local_webm_path source
  | Video -> local_video_path store id source
  | Embed _ | Browser -> None

let youtube_driver frame_id start =
  let start_script =
    match start with
    | Some seconds ->
        (* The hosted wrapper does not forward the start parameter yet. *)
        Printf.sprintf
          "var src=new URL(frame.src);src.searchParams.set('start',%d);frame.src=src.href;"
          seconds
    | None -> ""
  in
  Printf.sprintf
    "(function(){\
     var frame=document.getElementById('%s');\
     if(!frame||window.logseqPlayerFrame)return;\
     window.logseqPlayerFrame=frame;%s\
     window.logseqPlayerReady=false;window.logseqPlayer=null;\
     var register=function(){\
     if(frame&&window.YT&&YT.Player){\
     window.logseqPlayer=new YT.Player(frame,{events:{\
     onReady:function(){window.logseqPlayerReady=true},\
     onError:function(){window.logseqPlayerReady=false}\
     }});\
     }};\
     if(window.YT&&YT.Player){register();return}\
     window.onYouTubeIframeAPIReady=register;\
     var tag=document.createElement('script');\
     tag.src='https://www.youtube.com/iframe_api';\
     document.head.appendChild(tag);\
     })();"
    frame_id start_script

let wrapper_html ?sandbox source =
  let sandbox_attr =
    match sandbox with
    | Some value -> " sandbox=\"" ^ escape_html value ^ "\""
    | None -> ""
  in
  "<!doctype html><html><head><meta charset=\"utf-8\"><style>\
   html,body{margin:0;width:100%;height:100%;overflow:hidden}\
   iframe{display:block;width:100%;height:100%;border:0}\
   </style></head><body><iframe id=\"logseq-embed-player\" src=\""
  ^ escape_html source
  ^ "\""
  ^ sandbox_attr
  ^ " allow=\"accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; web-share\" allowfullscreen referrerpolicy=\"strict-origin-when-cross-origin\"></iframe>"
  ^ (if youtube_source source then
       "<script>" ^ youtube_driver "logseq-embed-player" None ^ "</script>"
     else "")
  ^ "</body></html>"

(* Plugin media sources are broker-validated final redirect targets. Pinning
   the document's media-src to that exact host makes WebKit enforce the
   policy on every play-time request as well: a re-directing endpoint can
   only stay on the already validated host, never reach a host outside the
   plugin's network grant. Hosts are URL-authority characters only, so the
   interpolated value cannot escape the CSP directive. *)
let media_url_authority source =
  match String.index_opt source ':' with
  | Some colon when colon + 2 < String.length source
                    && source.[colon + 1] = '/' && source.[colon + 2] = '/' ->
      let start = colon + 3 in
      let stop = ref start in
      let length = String.length source in
      while !stop < length && not (String.contains "/?#" source.[!stop]) do
        incr stop
      done;
      let authority = String.sub source start (!stop - start) in
      if authority = "" then None else Some authority
  | Some _ | None -> None

let media_src_csp pin_host =
  match pin_host with
  | Some authority ->
      "media-src http://" ^ authority ^ " https://" ^ authority ^ ";"
  | None -> "media-src http: https:;"

let media_html ~tag ~attributes ~pin_host source =
  "<!doctype html><html><head><meta charset=\"utf-8\">\
   <meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; "
  ^ media_src_csp pin_host
  ^ " style-src 'unsafe-inline'\">\
   <style>html,body{margin:0;height:100%;background:#000}\
   audio,video{display:block;width:100%;height:100%}</style></head><body><"
  ^ tag ^ " controls" ^ attributes ^ " preload=\"metadata\" src=\""
  ^ escape_html source ^ "\"></" ^ tag ^ "></body></html>"

let windows_video_error_script = {|const media = document.querySelector('video');
const failure = document.querySelector('#media-failure');
const retry = failure.querySelector('button');
let retryPending = false;

function showError() {
  const wasFocused = document.activeElement === media;
  media.hidden = true;
  failure.hidden = false;
  if (wasFocused) retry.focus();
}

media.addEventListener('error', showError);
if (media.error) showError();

retry.addEventListener('click', () => {
  if (retryPending) return;
  retryPending = true;
  retry.setAttribute('aria-disabled', 'true');
  window.chrome.webview.postMessage('logseq-retry-video');
});

window.logseqRetryVideo = () => {
  if (!retryPending) return;
  const wasFocused = document.activeElement === retry;
  retryPending = false;
  retry.removeAttribute('aria-disabled');
  media.hidden = false;
  failure.hidden = true;
  if (wasFocused) media.focus();
  media.load();
};|}

let windows_video_html ~pin_host source =
  (* SHA-256 of [windows_video_error_script], the only script allowed here. *)
  let script_hash = "M5d1QHbninKVonUxQPBqPLhxoe4ZpyyxRZYxWa6KBmU=" in
  "<!doctype html><html><head><meta charset=\"utf-8\">\
   <meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; "
  ^ media_src_csp pin_host
  ^ " style-src 'unsafe-inline'; script-src 'sha256-"
  ^ script_hash
  ^ "'\"><style>html,body{margin:0;height:100%;background:#000;color:#fff}\
   video{display:block;width:100%;height:100%}\
   #media-failure{display:grid;place-content:center;justify-items:center;\
   gap:.5em;box-sizing:border-box;height:100%;padding:.5em;text-align:center;font:menu}\
   [hidden]{display:none!important}</style></head><body>\
   <video controls playsinline preload=\"metadata\" tabindex=\"0\" src=\""
  ^ escape_html source
  ^ "\"></video><div id=\"media-failure\" hidden><span role=\"alert\">"
  ^ escape_html (I18n.t "asset/media-open-error")
  ^ "</span><button type=\"button\">"
  ^ escape_html (I18n.t "asset/media-retry")
  ^ "</button></div><script>" ^ windows_video_error_script ^ "</script></body></html>"

let base_url = "https://logseq.com/"

let json_string_member_opt json key =
  match json with
  | `Assoc fields -> (
    match List.assoc_opt key fields with
    | Some (`String value) -> Some value
    | _ -> None)
  | _ -> None

let json_string_member json key =
  match json_string_member_opt json key with
  | Some value -> value
  | None -> ""

let attrs_json store id =
  match Lui_store.string_prop store id "attrs" with
  | Some text -> (try Some (Yojson.Safe.from_string text) with _ -> None)
  | None -> None

let source_of store id =
  match Lui_store.string_prop store id "src" with
  | Some source when source <> "" -> source
  | _ -> (
    match attrs_json store id with
    | Some json -> json_string_member json "src"
    | None -> "")

let sandbox_of store id =
  match attrs_json store id with
  | Some json -> json_string_member_opt json "sandbox"
  | None -> None


let has_prefix s prefix =
  String.length s >= String.length prefix
  && String.sub s 0 (String.length prefix) = prefix

(* Backend/environment initialization failures are permanent for this host
   window. Per-controller creation failures (notably WebView2) can be
   transient and must not disable unrelated later embeds. *)
let permanent_backend_error message =
  let prefix = "lui_webview: " in
  let message =
    if has_prefix message prefix then
      String.sub message (String.length prefix)
        (String.length message - String.length prefix)
    else message
  in
  List.exists (has_prefix message)
    [ "cannot load "; "missing symbol "; "gtk_init_check failed"
    ; "SDL3 window is not "; "SDL3 window is NULL"
    ; "built without SDL3"; "host is not "; "host window has no contentView"
    ; "no webview backend"; "WebView2Loader.dll not found"
    ; "cannot initialize the WPE shared-memory backend" ]

let window_rect scale (r : rect) =
  Lui_webview.rect (r.x /. scale) (r.y /. scale) (r.w /. scale) (r.h /. scale)

let close_view state =
  state.cache_bypass_requested <- false;
  match state.view with
  | Some view ->
    Host_video.release state.id;
    Option.iter untrack_playback state.playback_check;
    state.playback_check <- None;
    Option.iter release_toolbar state.browser_toolbar;
    state.browser_toolbar <- None;
    state.browser_presented <- false;
    state.offscreen <- false;
    state.view <- None;
    state.image <- None;
    reset_player state;
    Lui_webview.destroy view
  | None -> ()

let webview_source ~local_path ~pin_host source content =
  match local_path, content with
  (* WebKit needs an explicit local read grant in a packaged macOS app.
     The file URL loads as WebKit's built-in media document. *)
  | Some path, (Audio | Video) -> Lui_webview.File path
  | _, Audio -> Lui_webview.Html (media_html ~tag:"audio" ~attributes:"" ~pin_host source, "")
  | _, Video when Sys.win32 -> Lui_webview.Html (windows_video_html ~pin_host source, "")
  | _, Video -> Lui_webview.Html (media_html ~tag:"video" ~attributes:" playsinline" ~pin_host source, "")
  | _, Browser -> Lui_webview.Url source
  | _, Embed sandbox ->
    match hosted_youtube source sandbox with
    | Some (url, _) -> Lui_webview.Url url
    | None -> Lui_webview.Html (wrapper_html ?sandbox source, base_url)

let local_media_file_error path =
  match Unix.stat path with
  | stat when stat.Unix.st_kind = Unix.S_REG -> None
  | _ -> Some (I18n.t "asset/media-open-error")
  | exception Unix.Unix_error ((Unix.ENOENT | Unix.ENOTDIR), _, _) ->
    Some (I18n.t "asset/media-file-missing")
  | exception Unix.Unix_error _ -> Some (I18n.t "asset/media-open-error")

let local_media_failed t id source =
  match Hashtbl.find_opt t.states id with
  | Some state when state.source = source && state.error <> "" -> state.local_media
  | _ -> false

let is_media_keyboard_transport store id =
  Lui_store.kind store id = "button"
  && List.exists (fun child ->
    match Lui_store.kind store child with
    | "extension:logseq-video" ->
      let source = source_of store child in
      Asset_dom.macos_webview_media ~is_video:true source
      || Option.is_some (local_video_path store child source)
    | "extension:logseq-audio" ->
      let http_webm_audio = Lui_store.bool_prop store child "http-webm-audio" in
      Asset_dom.macos_webview_audio ~http_webm_audio (source_of store child)
    | _ -> false)
    (Lui_store.child_ids store id)

let keyboard_media_control t id action =
  match Hashtbl.find_opt t.states id with
  | Some { view = Some view; content = ((Audio | Video) as content); local_media; source; _ }
    when local_media || (content = Audio && Platform.is_mac ())
         || (content = Video && Asset_dom.macos_webview_media ~is_video:true source) ->
    let command =
      match action with
      | `Toggle -> "if (media.paused) media.play().catch(() => {}); else media.pause();"
      | `Navigate (Lui_elements.Key { key = "Home"; _ }) -> "media.currentTime = 0;"
      | `Navigate (Lui_elements.Key { key = "End"; _ }) ->
        "if (Number.isFinite(media.duration)) media.currentTime = media.duration;"
      | `Navigate (Lui_elements.Key { key = "ArrowLeft"; _ }) ->
        "media.currentTime = Math.max(0, media.currentTime - 5);"
      | `Navigate (Lui_elements.Key { key = "ArrowRight"; _ }) ->
        "if (Number.isFinite(media.duration)) media.currentTime = Math.min(media.duration, media.currentTime + 5);"
      | `Navigate (Lui_elements.Key { key = "ArrowUp"; _ }) ->
        (if content = Video then "media.muted = false; " else "")
        ^ "media.volume = Math.min(1, media.volume + 0.1);"
      | `Navigate (Lui_elements.Key { key = "ArrowDown"; _ }) ->
        "media.volume = Math.max(0, media.volume - 0.1);"
      | `Navigate _ -> ""
    in
    if command <> "" then
      Lui_webview.eval view
        ("(() => {const media = document.querySelector('audio,video'); if (!media || !media.readyState) return; "
         ^ command ^ "})()");
    true
  | _ -> false

let mute_media_control t id source action on_muted =
  match Hashtbl.find_opt t.states id with
  | Some ({ view = Some view; content = ((Audio | Video) as content); _ } as state)
    when state.source = source ->
    let tag = if content = Audio then "audio" else "video" in
    let generation = state.load_generation in
    let toggle = match action with
      | `Read -> ""
      | `Toggle -> "media.muted = !media.muted;"
    in
    Lui_webview.call_async view
      ("const media = document.querySelector('" ^ tag ^ "'); if (!media) return null; "
       (* The macOS bridge formats scalar booleans as numbers. *)
       ^ toggle ^ " return [media.muted];")
      (fun result ->
        if state.load_generation = generation
           && (match state.view with Some current -> current == view | None -> false) then
          match result with
          | "[true]" | "[false]" ->
            let muted = result = "[true]" in
            if action = `Toggle then log "webview %s mute id=%d muted=%b" tag id muted;
            on_muted muted
          | _ -> ())
  | _ -> ()

let load view = function
  | Lui_webview.Url url -> Lui_webview.load_url view url
  | Lui_webview.Html (html, base_url) -> Lui_webview.load_html view ~base_url html
  | Lui_webview.File path -> Lui_webview.load_file view path
  | Lui_webview.Empty -> assert false

(* A responsive page gets the pane's actual width. Scale only documents
   that overflow at normal zoom. Remember the measured width so widening
   the pane can undo our zoom without probing at two scales every frame. *)
let fit_browser state view width =
  let zoom () =
    let factor = if state.browser_min_width <= width then 1.
      else max 0.65 (width /. state.browser_min_width) in
    if abs_float (Lui_webview.zoom view -. factor) > 0.001 then
      Lui_webview.set_zoom view factor in
  zoom ();
  if width > 0. && state.browser_min_width <= width then begin
    let generation = state.load_generation in
    Lui_webview.call_async view
      {|const root = document.scrollingElement || document.documentElement;
        return root.scrollWidth > root.clientWidth + 1 ? root.scrollWidth : 0;|}
      (fun result ->
        if state.load_generation = generation && Option.exists ((==) view) state.view
           && (Lui_webview.frame view).w = width then
          match int_of_string_opt result with
          | Some pixels when pixels > 0 ->
              state.browser_min_width <- float_of_int pixels;
              zoom ()
          | _ -> ())
  end

let ensure t state source content ~local_path ~pin_host ~frame ~clipped =
  let source_changed = state.source <> source || state.content <> content in
  let element_fullscreen content = Platform.is_mac () && content = Video in
  (* Fullscreen permission is set when the WKWebView is created. *)
  if element_fullscreen state.content <> element_fullscreen content
     || (source_changed && state.playback_check <> None) then
    close_view state;
  let file_error =
    if source_changed then Option.bind local_path local_media_file_error
    else None
  in
  state.local_media <- Option.is_some local_path;
  match file_error, state.view with
  | Some message, _ ->
    close_view state;
    state.source <- source;
    state.content <- content;
    state.error <- message;
    state.image <- None;
    reset_player state;
    Asset_dom.notify_local_media_failure state.id source
  | None, Some view ->
    if source_changed then begin
      Host_video.release state.id;
      load view (webview_source ~local_path ~pin_host source content);
      state.source <- source;
      state.content <- content;
      state.error <- "";
      state.image <- None;
      reset_player state;
      log "webview reload id=%d src=%s" state.id source
    end;
    let previous_width = (Lui_webview.frame view).w in
    Lui_webview.layout_webview_clipped view ~frame ~clip:clipped;
    Lui_webview.set_visible view true;
    if content = Browser && previous_width <> frame.w && not source_changed then
      fit_browser state view frame.w;
    if Lazy.force debug then begin
      let placed = Lui_webview.frame view in
      log "webview layout id=%d host=%.1f,%.1f %.1fx%.1f logical=%.1f,%.1f %.1fx%.1f"
        state.id frame.x frame.y frame.w frame.h placed.x placed.y placed.w placed.h
    end
  | None, None ->
    if t.backend_error <> "" then begin
      state.source <- source;
      state.error <- t.backend_error
    end
    else if state.error = "" || state.source <> source then
      (try
         let host = t.env.host_window () in
         let document = webview_source ~local_path ~pin_host source content in
         let view =
           Lui_webview.create ~composited:true ~element_fullscreen:(element_fullscreen content)
             host clipped
             (Lui_webview.opts (if Host_platform.is_macos then Lui_webview.Empty else document))
         in
         if Host_platform.is_macos then begin
           try
             if content = Browser then state.browser_toolbar <- Some (attach_toolbar host)
             else state.playback_check <- Some (track_playback host);
             load view document
           with exn ->
             Option.iter release_toolbar state.browser_toolbar;
             state.browser_toolbar <- None;
             Option.iter untrack_playback state.playback_check;
             state.playback_check <- None;
             Lui_webview.destroy view;
             raise exn
         end;
         state.view <- Some view;
         if Sys.win32
            && not (Lui_webview.set_on_zoom_shortcut view (Some t.env.on_zoom_shortcut))
         then log "webview zoom shortcuts unavailable id=%d" state.id;
         state.composited <- Lui_webview.is_composited view;
         Lui_webview.layout_webview_clipped view ~frame ~clip:clipped;
         state.source <- source;
         state.content <- content;
         state.error <- "";
         reset_player state;
         log "webview create id=%d src=%s backend=%s frame=%.1f,%.1f %.1fx%.1f"
           state.id source (Lui_webview.backend_name ()) frame.x frame.y frame.w frame.h
       with
       | Failure message ->
         state.source <- source;
         state.error <- message;
         if permanent_backend_error message then t.backend_error <- message
       | Invalid_argument message ->
         state.source <- source;
         state.error <- message;
         if permanent_backend_error message then t.backend_error <- message)

let apply_focus target focused =
  Option.iter (fun state ->
    Option.iter (fun view -> Lui_webview.set_focus view focused) state.view) target

let set_focus t target =
  let key = Option.map (fun state -> state.id) in
  if key t.focused <> key target then begin
    Option.iter (fun state ->
      if state.content = Browser && not state.composited then
        Option.iter (fun view -> ignore (Lui_webview.move_focus view `Host)) state.view) t.focused;
    if t.window_focused then apply_focus t.focused false;
    t.focused <- target;
    if t.window_focused then apply_focus target true
  end

(* AppKit clicks on a WKWebView bypass the SDL mouse event path. *)
let focus_browser t node =
  set_focus t (Hashtbl.to_seq_values t.states
    |> Seq.find (fun state -> state.browser_node = Some node))

(* Explicit keyboard transfers only. A pointer press already chose a
   responder inside the document and must preserve that selection. *)
let focus_page t leaf =
  let token = Option.value !Runtime.current_repo ~default:"", leaf in
  match Option.bind (Hashtbl.find_opt t.browser_keys token) (Hashtbl.find_opt t.states) with
  | Some ({ view = Some view; _ } as state)
      when not (state.offscreen || t.input_capture) && state.painted_frame = t.frame_index ->
    (* A composited view receives keys through the host's SDL target. *)
    let accepted =
      if state.composited then t.window_focused && Option.is_some state.input_frame
      else Lui_webview.move_focus view `Page in
    if accepted then set_focus t (Some state);
    accepted
  | _ -> false

let clear_focus t = set_focus t None

let hide t state =
  state.input_frame <- None;
  (match t.focused with Some focused when focused == state -> set_focus t None | _ -> ());
  (match t.pressed with
   | Some (Some owner, _) when owner == state -> t.pressed <- None
   | _ -> ());
  log "webview hide id=%d" state.id;
  match state.view with
  | Some view -> Lui_webview.set_visible view false
  | None -> ()

(* Clipping and retained-paint culling are two ways to leave the viewport.
   A dialog or a resize drag only obscures the view temporarily. *)
let leave_viewport t state =
  let first = not state.offscreen in
  state.offscreen <- true;
  match state.view with
  | Some view when Host_video.owns state.id ->
    let corner = t.env.corner () in
    if t.input_capture || t.env.occluded state.id corner then hide t state
    else begin
      let frame = window_rect (t.env.backing_scale ()) corner in
      Lui_webview.layout_webview_clipped view ~frame ~clip:frame;
      Lui_webview.set_visible view true
    end
  | _ when first ->
    hide t state;
    Option.iter (fun check -> ignore (playback_idle check)) state.playback_check
  | _ -> ()

let enter_viewport state =
  if state.offscreen then begin
    state.offscreen <- false;
    Option.iter cancel_check state.playback_check
  end

let discard t id =
  match Hashtbl.find_opt t.states id with
  | Some state ->
    hide t state;
    close_view state;
    Option.iter (Hashtbl.remove t.browser_keys) state.browser_token;
    Hashtbl.remove t.states id
  | None -> ()

let set_input_capture t capture =
  if t.input_capture <> capture then begin
    t.input_capture <- capture;
    if capture then Hashtbl.iter (fun _ state -> hide t state) t.states
  end

let forward_sdl_event t ~hit_path raw (event : Lui_sdl3.Event.event) =
  let hit (x, y) =
    if t.painted = [] then None
    else
      let path = hit_path ~x ~y in
      List.find_opt (fun state ->
        match state.input_frame with
        | Some (f, hit_id) -> List.mem hit_id path
                    && x >= f.x && y >= f.y && x < f.x +. f.w && y < f.y +. f.h
        | None -> false) t.painted
  in
  let send = function
    | Some { view = Some view; _ } ->
      let handled = Lui_webview.dispatch_sdl_event view (Lui_sdl3.Event.unsafe_ptr raw) in
      ignore (Sys.opaque_identity raw);
      handled
    | _ -> false
  in
  match event.kind with
  | Window ((Focus_lost | Hidden | Minimized), _, _) ->
    t.window_focused <- false;
    apply_focus t.focused false;
    t.pressed <- None;
    false
  | Window (Focus_gained, _, _) ->
    t.window_focused <- true;
    apply_focus t.focused true;
    false
  | Mouse_motion motion ->
    t.pointer <- (motion.x, motion.y);
    (match t.pressed with
     | Some (owner, _) -> send owner
     | None -> send (hit t.pointer))
  | Mouse_button_down button ->
    t.pointer <- (button.x, button.y);
    let target, buttons =
      match t.pressed with
      | Some (owner, buttons) -> owner, buttons
      | None -> hit t.pointer, []
    in
    set_focus t target;
    t.pressed <- Some (target, button.button :: buttons);
    send target
  | Mouse_button_up button ->
    t.pointer <- (button.x, button.y);
    (match t.pressed with
     | Some (owner, buttons) when List.mem button.button buttons ->
       let remaining = List.filter ((<>) button.button) buttons in
       t.pressed <- (if remaining = [] then None else Some (owner, remaining));
       send owner
     | _ -> false)
  | Mouse_wheel _ ->
    (match hit t.pointer with
     | Some { content = (Audio | Video); _ } -> false
     | target -> send target)
  | Key_down _ | Key_up _ | Text_input _ | Text_editing _ ->
    (match t.focused with
     | Some _ -> ignore (send t.focused); true
     | None -> false)
  | _ -> false

let has_keyboard_focus t = Option.is_some t.focused

let text_input_area t =
  match t.focused with
  | Some { view = Some view; _ } when t.window_focused ->
    Lui_webview.text_input_area view
  | _ -> None

let solid_black r =
  Lui_paint.fill r (0., 0., 0., 0.) ~paint:Solid ~c1:(color 0 0 0 255)
    ~c2:(color 0 0 0 255) ~grad:(0., 0., 0., 0.) ~border:(0., 0., 0., 0.)
    ~bcolor:(color 0 0 0 0) ~dashed:false ~alpha:1.

let solid_export_placeholder r =
  Lui_paint.fill r (0., 0., 0., 0.) ~paint:Solid ~c1:(color 243 244 246 255)
    ~c2:(color 243 244 246 255) ~grad:(0., 0., 0., 0.) ~border:(0., 0., 0., 0.)
    ~bcolor:(color 0 0 0 0) ~dashed:false ~alpha:1.

(* Browser events are delivered by the host executable, which owns the
   patch-application pipeline. The default sink is inert so headless tests can
   exercise the webview lifetime without a mounted LUI application. *)
let browser_event_sink = ref (fun _node _identifier _name _payload -> ())

let browser_key t token =
  match Hashtbl.find_opt t.browser_keys token with
  | Some key -> key
  | None ->
    let key = t.next_browser_key in
    t.next_browser_key <- t.next_browser_key - 1;
    Hashtbl.add t.browser_keys token key;
    key

let emit_browser_event state kind ?error view url =
  match state.browser_node with
  | Some node ->
    let query fn = match view with Some view -> fn view | None -> false in
    let fields =
      [ "kind", `String kind
      ; "url", `String url
      ; "can-back", `Bool (query Lui_webview.can_go_back)
      ; "can-forward", `Bool (query Lui_webview.can_go_forward)
      ; "loading", `Bool (state.browser_request <> `Stopped && query Lui_webview.is_loading)
      ; "presented", `Bool state.browser_presented
      ; "committed-url", `String state.browser_committed ]
      @ match error with
        | Some message when message <> "" -> [ "error", `String message ]
        | _ -> []
    in
    !browser_event_sink node Native_plugins.browser_identifier "browser-event"
      (Yojson.Safe.to_string (`Assoc fields))
  | None -> ()

let emit_browser_status state =
  let url =
    if state.browser_committed <> "" then state.browser_committed
    else state.source
  in
  emit_browser_event state "status" state.view url

let browser_command_action command =
  if command = "" || command = "0" then None
  else
    match String.index_opt command ':' with
    | Some colon when colon + 1 < String.length command ->
      Some (String.sub command (colon + 1) (String.length command - colon - 1))
    | _ -> None

let apply_browser_command state command =
  if command <> state.browser_command then begin
    state.browser_command <- command;
    match browser_command_action command, state.view with
    | Some "back", Some view when Lui_webview.can_go_back view ->
      Lui_webview.go_back view
    | Some "forward", Some view when Lui_webview.can_go_forward view ->
      Lui_webview.go_forward view
    | Some "stop", Some view ->
      state.browser_request <- `Stopped;
      Lui_webview.stop view;
      state.source <- state.browser_committed;
      emit_browser_event state "stop" (Some view) state.source
    | Some "reload", Some view when state.source <> "" ->
      Lui_webview.reload view
    | Some "navigate", Some view when http_source state.source ->
      Lui_webview.load_url view state.source
    | _ -> ()
  end

let browser_retained state =
  match state.browser_token with
  | Some (repo, leaf) ->
    repo = Option.value !Runtime.current_repo ~default:"" && Native_plugins.retains_browser_leaf leaf
  | None -> false

let state_for t id content =
  match Hashtbl.find_opt t.states id with
  | Some state -> state
  | None ->
    let state =
      { id; source = ""; content; view = None; playback_check = None; offscreen = false
      ; composited = false; input_frame = None; image = None; error = ""; painted_frame = 0
      ; player_ready = false; playback_seconds = 0.; playback_state = -1
      ; playback_rate = 1.; playback_wall_at = 0.; player_poll_at = 0.
      ; http_video_fallback = false; local_media = false
      ; local_media_committed = false; source_rejected = false
      ; cache_bypass_requested = false; load_generation = 0
      ; browser_token = None; browser_node = None
      ; browser_request = `Idle; browser_committed = ""; browser_presented = false; browser_toolbar = None
      ; browser_command = ""; browser_min_width = 0. }
    in
    Hashtbl.add t.states id state;
    state

let paint_source ?state_key ?browser_token ?browser_command t content source
    (ctx : Lui_paint.ctx) store node frame =
  let id = Lui_store.node_id node in
  let local_path = local_path_for content store id source in
  let supported =
    match content with
    | Browser -> source = "" || http_source source
    | Embed _ | Audio | Video -> http_source source || Option.is_some local_path
  in
  if not supported then []
  else begin
    let key = Option.value state_key ~default:id in
    let state = state_for t key content in
    if state.browser_token = None then state.browser_token <- browser_token;
    let passive = t.passive_paints > 0 in
    if not passive then state.painted_frame <- t.frame_index;
    (* Provider iframes are CSS-sized to fill their `.video-embed-frame`
       parent on the web. Native layout does not interpret that stylesheet,
       so the raw iframe can measure 560x0 while the typed parent carries
       the real 560x315 rect. Reuse the parent only for missing axes. *)
    let frame, hit_id =
      if frame.w > 1. && frame.h > 1. then frame, id
      else
        match Lui_store.parent store id with
        | Some parent ->
          let placement = ctx.hooks.layout parent in
          let parent_rect =
            match placement.Lui_paint.p_override with
            | Some r -> r
            | None -> placement.Lui_paint.p_rect
          in
          rect
            (if frame.w > 1. then frame.x else parent_rect.x)
            (if frame.h > 1. then frame.y else parent_rect.y)
            (if frame.w > 1. then frame.w else parent_rect.w)
            (if frame.h > 1. then frame.h else parent_rect.h), parent
        | None -> frame, id
    in
    let clipped = rect_intersect (t.env.clip_of id frame) ctx.viewport in
    let scale = t.env.backing_scale () in
    let visible = window_rect scale clipped in
    let outside = rect_empty clipped || visible.w < 1. || visible.h < 1. in
    let occluded = t.input_capture || (not outside && t.env.occluded id clipped) in
    if passive then ()
    else if outside then leave_viewport t state
    else begin
      enter_viewport state;
      if occluded then hide t state
      else if state.view = None && t.env.defer_embed () then ()
      else begin
        (* WebView2 keeps the cache setting until the controller is destroyed. *)
        if state.cache_bypass_requested
           && (state.source <> source || state.content <> content) then begin
          hide t state;
          close_view state;
          state.image <- None
        end;
        state.http_video_fallback <-
          content = Video && Lui_store.string_prop store id "http-video-fallback" = Some "available";
        let pin_host =
          match content with
          | Audio | Video when Lui_store.bool_prop store id "plugin-media" ->
              media_url_authority source
          | Audio | Video | Embed _ | Browser -> None
        in
        let browser_blank = content = Browser && source = "" in
        if browser_blank then begin
          state.input_frame <- None;
          match state.view with
          | Some _ -> hide t state
          | None -> ()
        end
        else begin
          ensure t state source content ~local_path ~pin_host
            ~frame:(window_rect scale frame) ~clipped:visible;
          if content = Browser then begin
            let newly_bound = state.browser_node <> Some id in
            state.browser_node <- Some id;
            if newly_bound then emit_browser_status state;
            Option.iter (apply_browser_command state) browser_command
          end;
          if Option.is_none state.view then hide t state
          else if state.composited then begin
            state.input_frame <- Some (visible, hit_id);
            t.painted <- state :: t.painted
          end
        end
      end
    end;
    let export_source_placeholder =
      passive && source <> "" && (state.image = None || content = Audio)
    in
    let base =
      if occluded && not t.input_capture && not passive then []
      else if export_source_placeholder then [ solid_export_placeholder frame ]
      else
        (* Provider frames can be transparent around their content. *)
        let backing =
          match content with
          | Embed _ | Browser -> []
          | Audio | Video -> [solid_black (if state.composited then clipped else frame)]
        in
        match state.image with
        | Some image
          when (passive || Option.is_some state.input_frame) && not (rect_empty clipped) ->
          let sx = float image.iw /. frame.w and sy = float image.ih /. frame.h in
          let source = rect ((clipped.x -. frame.x) *. sx)
              ((clipped.y -. frame.y) *. sy) (clipped.w *. sx) (clipped.h *. sy) in
          backing @ [ Image { irect2 = clipped; iradii = (0., 0., 0., 0.)
                  ; icontinuous = false; iimage = image
                  ; isrc = source; igrayscale = false; iopacity = 1. } ]
        | _ -> backing
    in
    if export_source_placeholder then begin
      (* PDF/PNG export paints passively, so a composited webview often has
         no portable frame pixels. Keep the media visible as its source URL on
         the backing rectangle instead of exporting an unexplained black box
         or an interactive-load error. The URL is document content, not chrome
         text. *)
      let inset = 8. *. ctx.scale in
      let label = rect (frame.x +. inset) frame.y
          (Float.max 0. (frame.w -. (2. *. inset))) frame.h in
      base
      @ Push_clip { crect = label; cradii = (0., 0., 0., 0.); ccontinuous = false }
        :: (ctx.hooks.text_ops id label (color 55 65 81 255) source)
      @ [ Pop_clip ]
    end
    else if state.error = "" then base
    else
      base
      @ ctx.hooks.text_ops id frame (color 252 165 165 255) state.error
  end

let paint t ctx store node frame =
  let id = Lui_store.node_id node in
  paint_source t (Embed (sandbox_of store id)) (source_of store id) ctx store node frame

let paint_video t source = paint_source t Video source
let paint_audio t source = paint_source t Audio source

let paint_browser t ctx store node frame =
  let id = Lui_store.node_id node in
  let leaf_id =
    match Lui_store.int_prop store id "leaf-id" with
    | Some leaf_id -> leaf_id
    | None -> invalid_arg "logseq-browser requires a leaf-id property"
  in
  let repo = Option.value (Lui_store.string_prop store id "repo") ~default:"" in
  let token = (repo, leaf_id) in
  let state_key = browser_key t token in
  let url = Option.value (Lui_store.string_prop store id "url") ~default:"" in
  let browser_command = Lui_store.string_prop store id "command" in
  paint_source ~state_key ~browser_token:token ?browser_command t Browser url
    ctx store node frame

let seek_youtube t id seconds =
  let seconds = max 0 seconds in
  match Hashtbl.find_opt t.states id with
  | Some ({ view = Some view; player_ready = true; _ } as state)
    when youtube_embed state ->
      log "youtube seek id=%d seconds=%d" id seconds;
      perform_seek view seconds
  | Some ({ view = Some view; _ } as state) when youtube_embed state ->
      Hashtbl.replace t.pending_seeks id seconds;
      log "youtube seek id=%d seconds=%d" id seconds;
      perform_seek view seconds
  | _ -> Hashtbl.replace t.pending_seeks id seconds

let playback_time t id =
  match Hashtbl.find_opt t.states id with
  | Some state when youtube_embed state ->
      if not state.player_ready then Runtime.Player_pending
      else
        let seconds =
          if state.playback_state = 1 then
            state.playback_seconds
            +. ((Unix.gettimeofday () -. state.playback_wall_at) *. state.playback_rate)
          else state.playback_seconds
        in
        Runtime.Playback_time (max 0 (int_of_float (floor seconds)))
  | _ -> Runtime.No_video

let watch_media_source_error state view ~local =
  let generation = state.load_generation in
  let script =
    if local && state.content = Audio then
      (* Keep the media document's file grant and replace its auto-playing
         video element with an audio element in the same document. *)
      {|if (!['audio/webm', 'video/webm'].includes(document.contentType)) return 4;
        if (!document.body) {
          await new Promise(resolve => {
            const observer = new MutationObserver(() => {
              if (document.body) {
                observer.disconnect();
                resolve();
              }
            });
            observer.observe(document, {childList:true, subtree:true});
          });
        }
        const original = document.querySelector('audio,video');
        if (original) {
          original.pause();
          original.removeAttribute('src');
          original.load();
        }
        const audio = document.createElement('audio');
        audio.controls = true;
        audio.preload = 'metadata';
        document.documentElement.style.height = '100%';
        document.body.style.cssText = 'margin:0;height:100%;overflow:hidden;background:#000';
        audio.style.cssText = 'display:block;width:100%;height:100%';
        return new Promise(resolve => {
          audio.addEventListener('loadedmetadata', () => resolve(0), {once:true});
          audio.addEventListener('error', () => resolve(audio.error?.code ?? 0), {once:true});
          audio.src = document.URL;
          document.body.replaceChildren(audio);
        });|}
    else if local then
      {|if (!['video/webm', 'video/mp4'].includes(document.contentType)) return 4;
        if (!document.querySelector('video') && document.readyState === 'loading') {
          await new Promise(resolve =>
            document.addEventListener('DOMContentLoaded', resolve, {once:true}));
        }
        const video = document.querySelector('video');
        if (!video) return 4;
        video.autoplay = false;
        video.pause();
        if (video.currentTime > 0) video.currentTime = 0;
        // WebKit adds this class when metadata arrives. Its full-page
        // stylesheet forces a 700px minimum width on the video.
        const fit = () => video.classList.remove('media-document');
        fit();
        video.addEventListener('loadedmetadata', fit, {once:true});
        document.documentElement.style.height = '100%';
        document.body.style.cssText =
          'display:block;margin:0;height:100%;overflow:hidden;background:#000';
        video.style.cssText =
          'display:block;margin:0;width:100%;height:100%;min-width:0;min-height:0;object-fit:contain';
        if (video.error) return video.error.code;
        return new Promise(resolve =>
          video.addEventListener('error', () => resolve(video.error?.code ?? 0), {once:true}));
      |}
    else
      {|const video = document.querySelector('video');
        if (!video || video.readyState > 0) return 0;
        if (video.error) return video.error.code;
        return new Promise(resolve => {
          video.addEventListener('loadedmetadata', () => resolve(0), {once: true});
          video.addEventListener('error', () => resolve(video.error?.code ?? 0), {once: true});
        });|}
  in
  try
    Lui_webview.call_async view script
      (fun result ->
        if (result = "4" || (local && List.mem result ["2"; "3"]))
           && state.load_generation = generation
           && Option.exists (fun current -> current == view) state.view then
          state.source_rejected <- true)
  with exn -> log "media error observer failed: %s" (Printexc.to_string exn)

let retry_windows_video state view =
  let generation = state.load_generation in
  let reload bypassed =
    if state.load_generation = generation
       && Option.exists (fun current -> current == view) state.view then begin
      if not bypassed then log "webview video retry cache bypass failed id=%d" state.id;
      try Lui_webview.eval view "window.logseqRetryVideo?.()"
      with exn -> log "webview video retry failed: %s" (Printexc.to_string exn)
    end
  in
  state.cache_bypass_requested <- true;
  try Lui_webview.bypass_http_cache view reload
  with exn ->
    log "webview video retry cache bypass failed: %s" (Printexc.to_string exn);
    reload false

let video_mute_message_prefix state =
  Printf.sprintf "logseq-video-mute:%d:" state.load_generation

let watch_video_mute state view =
  let prefix = video_mute_message_prefix state in
  (* Keep the native button in sync when WebKit's speaker changes mute too. *)
  try
    Lui_webview.eval view (Printf.sprintf
      {|(() => {
        const video = document.querySelector('video');
        if (!video) return;
        let muted;
        const report = () => {
          if (muted === video.muted) return;
          muted = video.muted;
          window.webkit.messageHandlers.lui_wv.postMessage(%S + muted);
        };
        video.addEventListener('volumechange', report);
        report();
      })()|} prefix)
  with exn -> log "video mute observer failed: %s" (Printexc.to_string exn)

let macos_remote_video state =
  state.content = Video && Asset_dom.macos_webview_media ~is_video:true state.source

let commit_browser state view url =
  state.load_generation <- state.load_generation + 1;
  state.browser_min_width <- 0.;
  if Lui_webview.zoom view <> 1. then Lui_webview.set_zoom view 1.;
  state.browser_request <- `Idle;
  state.browser_committed <- url;
  state.source <- url;
  state.error <- "";
  (match state.browser_toolbar with
   | Some toolbar -> present_browser toolbar
   | None -> state.browser_presented <- true);
  emit_browser_event state "commit" (Some view) url

let drain_state state =
  match state.view with
  | Some view ->
    List.iter
      (fun event ->
        match event with
        | Lui_webview.Load_error (url, message) when state.content = Browser ->
          (* A provisional failure may report the URL of the document still
             on screen. Retry the request, and leave that document intact. *)
          (match state.browser_request with
           | `Stopped -> ()
           | _ when Lui_webview.is_loading view -> () (* superseded request *)
           | request ->
             let failed = match request with
               | `Loading address when http_source address -> address
               | _ -> if state.source <> state.browser_committed then state.source else url in
             state.browser_request <- `Idle;
             state.source <- state.browser_committed;
             emit_browser_event state "error" ~error:message (Some view) failed;
             log "browser load error id=%d url=%s error=%s" state.id failed message)
        | Lui_webview.Load_error (url, message) ->
          if state.local_media then begin
            (* WebKit can report a navigation error after handing off to its
               media document. Once committed, the media element reports errors. *)
            if not state.local_media_committed then state.source_rejected <- true
          end
          else state.error <- message;
          log "webview load error id=%d url=%s error=%s" state.id url message
        | Lui_webview.Did_commit url when state.content = Browser ->
          commit_browser state view (if url <> "" then url else Lui_webview.url view)
        | Lui_webview.Did_navigate url when state.content = Browser ->
          state.browser_request <- `Loading url;
          emit_browser_event state "navigate" (Some view) url
        | Lui_webview.Did_commit _ when state.local_media ->
          state.local_media_committed <- true;
          watch_media_source_error state view ~local:true
        | Lui_webview.Did_finish url ->
          log "webview finish id=%d url=%s" state.id url;
          if state.content = Browser then begin
            let url = if url <> "" then url else Lui_webview.url view in
            (* WebView2 reports successful navigation only at completion. *)
            (match state.browser_request with
             | `Loading _ when Sys.win32 && http_source url -> commit_browser state view url
             | _ -> ());
            fit_browser state view (Lui_webview.frame view).w;
            emit_browser_event state "finish" (Some view) url
          end;
          if macos_remote_video state then watch_video_mute state view;
          if state.http_video_fallback then watch_media_source_error state view ~local:false;
          (match (match state.content with
                  | Embed sandbox -> hosted_youtube state.source sandbox
                  | Audio | Video | Browser -> None) with
           | Some (url, start) ->
               let expected_url = Yojson.Safe.to_string (`String url) in
               (* WebView2 does not include the URL in Did_finish. Check it
                  inside the view before installing the driver. *)
               (try
                  Lui_webview.eval view
                    ("if(window.location.href===" ^ expected_url ^ "){"
                     ^ youtube_driver "player" start ^ "}")
                with exn ->
                  log "youtube driver install failed: %s" (Printexc.to_string exn))
           | None -> ())
        | Lui_webview.Script_message "logseq-retry-video"
          when Sys.win32 && state.content = Video ->
          retry_windows_video state view
        | Lui_webview.Script_message message when macos_remote_video state ->
          let prefix = video_mute_message_prefix state in
          if message = prefix ^ "true" then
            Asset_dom.notify_webkit_video_mute state.id state.source true
          else if message = prefix ^ "false" then
            Asset_dom.notify_webkit_video_mute state.id state.source false
        | Lui_webview.Did_navigate _ | Lui_webview.Did_commit _
        | Lui_webview.Script_message _ ->
          ())
      (Lui_webview.drain view)
  | None -> ()

(* Multiple frames may start playback before SDL polls again. Process
   their notifications in playback order, independent of hash table order. *)
let video_changes t =
  Hashtbl.fold (fun id state events ->
    match state.playback_check with
    | Some check when state.content <> Audio ->
      let event = video_event check in
      if event = 0 then events else (event, id, check) :: events
    | _ -> events) t.states []
  |> List.sort (fun (a, _, _) (b, _, _) -> Int.compare a b)
  |> List.map (fun (event, id, check) ->
    if event < 0 then Host_video.release id
    else Host_video.claim id (fun () -> pause_video check);
    id)

let pump t store =
  if Hashtbl.length t.states = 0 then []
  else begin
    (* SDL already runs the Cocoa event loop. The additional WK pump waits
       up to four times for 5 ms before we can drain the next wheel event. *)
    if not Host_platform.is_macos then Lui_webview.pump ();
    let fallback = ref [] in
    let videos = video_changes t in
    let changed =
      Hashtbl.fold
        (fun id state changed ->
          drain_state state;
          if not state.browser_presented && Option.exists browser_presented state.browser_toolbar then begin
            state.browser_presented <- true;
            emit_browser_status state
          end;
          if state.offscreen && Option.fold ~none:false ~some:playback_idle state.playback_check then begin
            log "webview release idle id=%d" id;
            close_view state
          end;
          let changed =
            if state.source_rejected
               && Lui_store.mem store id && source_of store id = state.source then
              if state.local_media then begin
                log "local media source rejected id=%d src=%s" id state.source;
                hide t state;
                close_view state;
                state.source_rejected <- false;
                state.error <- I18n.t "asset/media-open-error";
                Asset_dom.notify_local_media_failure id state.source;
                id :: changed
              end else begin
                if Lui_store.string_prop store id "http-video-fallback" = Some "available" then
                  fallback := (id, state.source) :: !fallback;
                changed
              end
            else changed
          in
          match state.view with
          | None -> changed
          | Some view ->
            poll_player t state view;
            match Lui_webview.take_rgba_frame view with
            | None -> changed
            | Some (w, h, pixels) ->
              (match state.image with
               | Some image when image.iw = w && image.ih = h ->
                 Bytes.blit pixels 0 image.ipix 0 (Bytes.length pixels);
                 image_changed image
               | _ -> state.image <- Some (new_image ~w ~h pixels));
              let node = paint_node state in
              if Lui_store.mem store node then node :: changed else changed)
        t.states videos
    in
    List.fold_left (fun changed (id, source) ->
      if Asset_dom.activate_video_fallback id source then begin
        log "webview video source rejected id=%d src=%s" id source;
        discard t id;
        id :: changed
      end else changed) changed !fallback
  end

let end_frame t store =
  Hashtbl.filter_map_inplace
    (fun id seconds ->
      if Lui_store.mem store id then Some seconds else None)
    t.pending_seeks;
  Hashtbl.filter_map_inplace
    (fun id state ->
      let detached =
        match state.content with
        | Browser -> not (browser_retained state)
        | Audio | Video ->
          not (Lui_store.mem store id)
          ||
          (let source = source_of store id in
           not (http_source source
                || Option.is_some (local_path_for state.content store id source)))
        | Embed _ -> not (Lui_store.mem store id)
      in
      if detached then begin
        log "webview destroy detached id=%d src=%s" id state.source;
        hide t state;
        close_view state;
        Option.iter (Hashtbl.remove t.browser_keys) state.browser_token;
        Hashtbl.remove t.pending_seeks id;
        None
      end else begin
        if state.painted_frame <> t.frame_index then begin
          log "webview frame mismatch id=%d painted=%d frame=%d" id state.painted_frame t.frame_index;
          leave_viewport t state
        end;
        if state.content <> Browser && state.offscreen
           && Option.is_none state.view && state.error = "" then None
        else Some state
      end)
    t.states

let destroy_all t =
  Hashtbl.iter (fun _ state -> close_view state) t.states;
  Hashtbl.reset t.states;
  Hashtbl.reset t.browser_keys;
  Hashtbl.reset t.pending_seeks
