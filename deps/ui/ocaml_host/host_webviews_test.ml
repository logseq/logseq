open Host_webviews
module Sdl = Lui_sdl3

external live_count : unit -> int = "logseq_webview_live_count"

let run window =
  let host = Lui_webview.host_of_sdl_window (Sdl.unsafe_ptr_of_window window) in
  let t = create
    { host_window = (fun () -> host); on_zoom_shortcut = ignore
    ; backing_scale = (fun () -> 1.); clip_of = (fun _ r -> r)
    ; corner = (fun () -> Lui_scene.rect 190. 110. 120. 70.)
    ; defer_embed = (fun () -> false); occluded = (fun _ _ -> false) } in
  let store = Lui_store.create () in
  let open Lui_protocol in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, Root); CreateNode (2, Box); InsertChild (1, 2, 0)
    ; CreateNode (3, Box); InsertChild (1, 3, 1) ];
  let spin seconds ready =
    let deadline = Unix.gettimeofday () +. seconds in
    while not (ready ()) && Unix.gettimeofday () < deadline do
      Sdl.pump_events ();
      ignore (pump t store);
      Unix.sleepf 0.01
    done
  in
  ignore (live_count ());
  let exercise () =
    let state = state_for t 2 (Embed None) in
    let mount () =
      let frame = Lui_webview.rect 0. 0. 240. 140. in
      enter_viewport state;
      ensure t state "about:blank" (Embed None) ~local_path:None ~pin_host:None
        ~frame ~clipped:frame;
      match state.view with
      | None -> failwith state.error
      | Some view ->
        spin 5. (fun () -> not (Lui_webview.is_loading view));
        view
    in
    let wait_release () =
      spin 3. (fun () -> state.view = None);
      if state.view <> None then failwith "Idle iframe stayed alive offscreen"
    in
    let view = mount () in
    hide t state;
    spin 0.2 (fun () -> false);
    if state.view = None then failwith "Transient overlay unloaded iframe";
    leave_viewport t state;
    ignore (mount ());
    spin 0.3 (fun () -> false);
    if Option.get state.view != view then failwith "A stale playback check closed a visible iframe";
    begin_frame t;
    end_frame t store;
    wait_release ();
    let view = mount () in
    let transparent = ref None in
    Lui_webview.call_async view {|
      return [document.documentElement, document.body].every(el =>
        getComputedStyle(el).backgroundColor === 'rgba(0, 0, 0, 0)') ? 1 : 0;
    |} (fun value -> transparent := Some value);
    spin 5. (fun () -> !transparent <> None);
    if !transparent <> Some "1" then failwith "Opaque background around provider iframe";
    let play view =
      let result = ref None in
      (* A local, silent PCM loop inside the child frame needs no external server. *)
      Lui_webview.call_async view {|
        const frame = document.querySelector('iframe');
        const video = frame.contentDocument.createElement('video');
        frame.contentDocument.body.appendChild(video);
        video.loop = true;
        const pcm = new Uint8Array(8044);
        pcm.fill(128, 44);
        pcm.set([82,73,70,70,100,31,0,0,87,65,86,69,102,109,116,32,
          16,0,0,0,1,0,1,0,64,31,0,0,64,31,0,0,1,0,8,0,100,97,116,97,64,31,0,0]);
        video.src = 'data:audio/wav;base64,' + btoa(String.fromCharCode(...pcm));
        await video.play();
        return video.paused ? 0 : 1;
      |} (fun value -> result := Some value);
      spin 5. (fun () -> !result <> None);
      if !result <> Some "1" then failwith ("Playback failed: " ^ Option.value ~default:"timeout" !result)
    in
    play view;
    spin 1. (fun () -> Host_video.owns 2);
    if not (Host_video.owns 2) then failwith "No video owner";
    leave_viewport t state;
    spin 1.2 (fun () -> false);
    if state.view = None then failwith "Playing iframe was evicted";
    let frame = Lui_webview.frame view in
    if frame.x <> 190. || frame.y <> 110. then failwith "Missing floating playback";
    ignore (mount ());
    if (Lui_webview.frame view).x <> 0. then failwith "Failed to restore inline bounds";
    let second = state_for t 3 (Embed None) in
    let frame = Lui_webview.rect 0. 0. 240. 140. in
    ensure t second "about:blank" (Embed None) ~local_path:None ~pin_host:None ~frame ~clipped:frame;
    let next = Option.get second.view in
    spin 5. (fun () -> not (Lui_webview.is_loading next));
    play next;
    spin 1. (fun () -> Host_video.owns 3);
    if not (Host_video.owns 3) then failwith "Second video failed to take over";
    leave_viewport t state;
    wait_release ();
    if not (Host_video.owns 3) then failwith "A late pause released the new player";
    leave_viewport t second;
    Lui_webview.eval next "document.querySelector('iframe').contentDocument.querySelector('video').pause()";
    spin 3. (fun () -> second.view = None);
    if second.view <> None || Host_video.owner () <> None then failwith "Floating pause leaked a player";
    ignore (mount ());
    leave_viewport t state;
    if live_count () = 0 then failwith "Missing live WebKit view";
    destroy_all t
  in
  Native_window.with_autorelease_pool exercise;
  spin 3. (fun () -> live_count () = 0);
  if live_count () <> 0 then failwith "Detached WKWebView retained after pool drain";
  print_endline "WebKit iframe lifetime: OK"

let () =
  match Sdl.init Sdl.Init.video with
  | Error (`Msg msg) -> Printf.printf "SKIP: %s\n" msg
  | Ok () ->
    Fun.protect ~finally:Sdl.quit (fun () ->
      match Sdl.create_window ~w:320 ~h:200 "Iframe lifetime" Sdl.Window.hidden with
      | Error (`Msg msg) -> Printf.printf "SKIP: %s\n" msg
      | Ok window ->
        Fun.protect ~finally:(fun () -> Sdl.destroy_window window) (fun () -> run window))
