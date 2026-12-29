open Window_chrome

let check message condition = if not condition then failwith message

let () =
  let open Linux_decoration in
  check "GNOME is a token in a compound desktop name" (is_gnome (Some "ubuntu:GNOME"));
  check "Similar desktop tokens are distinct" (not (is_gnome (Some "GNOME-Flashback")));
  check "An unset desktop leaves system decoration" (not (is_gnome None));
  check "GNOME default layout"
    (parse_layout "appmenu:close" = Some { left = []; right = [Close] });
  check "Both sides are physical left-to-right"
    (parse_layout "close,maximize:minimize" =
       Some { left = [Close; Maximize]; right = [Minimize] });
  check "Duplicates and unknown tokens are ignored"
    (parse_layout "close,shade:close,minimize" =
       Some { left = [Close]; right = [Minimize] });
  check "An empty layout hides all controls"
    (parse_layout ":" = Some { left = []; right = [] });
  check "An invalid layout retains system decoration" (parse_layout "close" = None);
  let unavailable () = failwith "Settings probed for an ineligible window" in
  check "Other desktops retain system decoration"
    (layout ~gnome:false ~wayland:true ~eligible:true unavailable = None);
  check "X11 retains system decoration"
    (layout ~gnome:true ~wayland:false ~eligible:true unavailable = None);
  check "Capture windows retain their current decoration"
    (layout ~gnome:true ~wayland:true ~eligible:false unavailable = None);
  check "Unavailable settings retain system decoration"
    (layout ~gnome:true ~wayland:true ~eligible:true (fun () -> None) = None)

let () =
  check "Settings retains the desktop side of the close button"
    (settings_layout { left = [Minimize; Close]; right = [Maximize] } =
     { left = [Close]; right = [] });
  check "Settings preserves a desktop layout with no close button"
    (settings_layout { left = [Minimize]; right = [Maximize] } =
     { left = []; right = [] });
  let module W = Lui_window in
  let module A = W.Assembly in
  let open Lui_protocol in
  let open Lui_elements in
  let app_presses = ref 0 and window_actions = ref [] in
  Window_chrome.install ~metrics:{ width = 34; height = 34; gap = 3; margin = 7 }
    ~close_only:false ~layout:{ left = [Minimize]; right = [Maximize] }
    ~dispatch:(fun action -> window_actions := action :: !window_actions)
    { maximized = false; fullscreen = false };
  let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref 1.)
    ~text:{ measure = (fun _ _ -> 0., 0.); text_ops = (fun _ _ _ _ -> []);
            hit_text = (fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
            caret_ops = (fun _ _ ~lw:_ ~lh:_ ->
              { W.Ui.c_before = Fun.id; c_after = Fun.id; c_up = Fun.id; c_down = Fun.id;
                c_rect = (fun _ -> 0., 0., 0.) }) }
    ~renderer:{ Lui_host.name = "window-controls-test"; render = (fun _ -> Bytes.empty) }
    ~width:400 ~height:200 () in
  let app = Lui_app.create (A.backend surface (profile LinuxOS GenericHost))
    () (fun () () -> ()) (fun _ _ _ ->
      stack ~width:400 ~height:200
        (row ~width:400 ~height:48 ~main:`center ~cross:`center
           [button ~text:"" ~accessibility_identifier:"app-test-button" ~width:36 ~height:34
              ~on_press:(fun () -> incr app_presses) []]
         :: Window_chrome.view ~height:48)) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    let refresh () =
      ignore (Lui_app.flush app);
      ignore (A.store_changed surface);
      ignore (A.repaint surface) in
    let send input = A.handle surface input |> List.iter (function
      | W.Dispatch event -> ignore (Lui_app.dispatch_event app event)
      | _ -> ()) in
    let click x y =
      send (W.Input.Move (x, y));
      send (W.Input.Button_down (x, y, W.Input.Left, 1, W.Input.mods_none));
      send (W.Input.Button_up (x, y, W.Input.Left, W.Input.mods_none));
      refresh () in
    let click_button identifier =
      let id = Option.get (Lui_store.find_identifier (A.store surface) identifier) in
      let r = W.Rects.get (A.rects surface) id in
      click (r.x +. r.w /. 2.) (r.y +. r.h /. 2.) in
    refresh ();
    click_button "app-test-button";
    check "Window controls leave the application toolbar clickable" (!app_presses = 1);
    click_button "window-minimize";
    click_button "window-maximize";
    check "Both window control groups handle presses"
      (!window_actions = [Toggle_maximize; Minimize_window]);
    Window_chrome.set_metrics { width = 66; height = 54; gap = 21; margin = 16 };
    refresh ();
    let rect identifier =
      let id = Option.get (Lui_store.find_identifier (A.store surface) identifier) in
      W.Rects.get (A.rects surface) id in
    let left = rect "window-minimize" and right = rect "window-maximize" in
    check "Live metrics move both groups and fit tall buttons into the header"
      (left.x = 16. && right.x = 318. && right.w = 66. && right.y = 0. && right.h = 48.);
    click 320. 2.;
    check "The new upper edge accepts presses" (List.length !window_actions = 3);
    Window_chrome.set_metrics { width = 34; height = 34; gap = 3; margin = 7 };
    Window_chrome.set_state { maximized = false; fullscreen = true };
    refresh ();
    let visible identifier =
      Option.is_some (Lui_store.find_identifier (A.store surface) identifier) in
    check "Both window control groups unmount in fullscreen"
      (not (visible "window-minimize" || visible "window-maximize"));
    Window_chrome.set_layout { left = [Maximize; Minimize]; right = [] };
    refresh ();
    check "A layout change leaves the fullscreen controls hidden"
      (not (visible "window-minimize" || visible "window-maximize"));
    Window_chrome.set_state { maximized = false; fullscreen = false };
    refresh ();
    let x identifier =
      let id = Option.get (Lui_store.find_identifier (A.store surface) identifier) in
      (W.Rects.get (A.rects surface) id).x in
    check "The restored window uses the latest button side and order"
      (x "window-maximize" < x "window-minimize" && x "window-minimize" < 80.);
    Window_chrome.set_layout { left = []; right = [] };
    refresh ();
    check "An empty layout removes both control groups"
      (not (visible "window-minimize" || visible "window-maximize"));
    click_button "app-test-button";
    check "Empty control groups leave the application toolbar clickable" (!app_presses = 2))

let () =
  let open Lui_scene in
  List.iter (fun (width, height) ->
    let scene = create ~mask_atlas:(Atlas.create ~bpp:1 ~w:1 ~h:1)
      ~color_atlas:(Atlas.create ~bpp:4 ~w:1 ~h:1) in
    reset scene ~width ~height ~scale:(float width /. 80.) ~clear:(color 255 255 255 255);
    scene.ops <- Native_window.corner_mask ~radius:Native_window.corner_radius ~window_size:(80, 60) width height;
    let image = Lui_raster.render ~scene () in
    let alpha x y = Bytes.get_uint8 image.pix (y * image.stride + x * 4 + 3) in
    check "The frame mask clears the extreme corners"
      (alpha 0 0 = 0 && alpha (width - 1) (height - 1) = 0);
    check "The frame mask keeps the straight edges and the center opaque"
      (alpha (width / 2) 0 = 255 && alpha (width / 2) (height / 2) = 255);
    let at_inset = alpha (width / 16) (height / 12) in
    scene.ops <- Native_window.corner_mask ~radius:24 ~window_size:(80, 60) width height;
    let wider = Lui_raster.render ~scene () in
    check "A larger toolkit radius clips more of the same frame"
      (at_inset = 255 && Bytes.get_uint8 wider.pix
         ((height / 12) * wider.stride + (width / 16) * 4 + 3) = 0);
    let edge = List.init (width / 2) (fun x -> alpha x 0) in
    check "The frame mask preserves fractional coverage at the rounded edge"
      (List.exists (fun a -> a > 0 && a < 255) edge);
    check "The frame mask mirrors the antialiased edge to all four corners"
      (List.mapi (fun x a ->
         a = alpha (width - x - 1) 0
         && a = alpha x (height - 1)
         && a = alpha (width - x - 1) (height - 1)) edge |> List.for_all Fun.id))
    [80, 60; 100, 75]
