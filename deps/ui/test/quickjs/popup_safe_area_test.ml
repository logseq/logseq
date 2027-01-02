let check label condition =
  if not condition then failwith label

let test_sized_popup_geometry () =
  let header = float_of_int Ui_components.window_header_height in
  check "window header height is 48" (header = 48.);

  (* top_inset = 0 (Web / fullscreen / non-overlay window) *)
  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:1440. ~viewport_height:900. ~top_inset:0.
      ~width_fraction:(Some 1.0) ~height_fraction:(Some 1.0)
  in
  check "top_inset=0 height=1.0 fills viewport"
    (g.popup_x = 0. && g.popup_y = 0. && g.popup_width = Some 1440 && g.popup_height = Some 900);

  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:1440. ~viewport_height:900. ~top_inset:0.
      ~width_fraction:(Some 0.8) ~height_fraction:(Some 0.8)
  in
  check "top_inset=0 height=0.8 centers in full viewport"
    (g.popup_x = 144. && g.popup_y = 90. && g.popup_width = Some 1152 && g.popup_height = Some 720
     && g.popup_y >= 0. && g.popup_y +. 720. <= 900.);

  (* top_inset = 48 (native macOS / overlay titlebar) *)
  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:1440. ~viewport_height:900. ~top_inset:header
      ~width_fraction:(Some 1.0) ~height_fraction:(Some 1.0)
  in
  check "top_inset=48 height=1.0 clamps below titlebar"
    (g.popup_x = 0. && g.popup_y = 48. && g.popup_width = Some 1440 && g.popup_height = Some 852
     && g.popup_y >= header && g.popup_y +. 852. <= 900.);

  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:1440. ~viewport_height:900. ~top_inset:header
      ~width_fraction:(Some 0.8) ~height_fraction:(Some 0.8)
  in
  check "top_inset=48 height=0.8 centers in usable area"
    (g.popup_x = 144. && g.popup_y = 133. && g.popup_width = Some 1152 && g.popup_height = Some 682
     && g.popup_y >= header && g.popup_y +. 682. <= 900.);

  (* Fractional / odd viewport heights and near-1 fractions *)
  List.iter
    (fun (vw, vh, inset, wf, hf) ->
      let g =
        Plugin_popup_view.sized_popup_geometry
          ~viewport_width:vw ~viewport_height:vh ~top_inset:inset
          ~width_fraction:(Some wf) ~height_fraction:(Some hf)
      in
      let w = Option.get g.popup_width in
      let h = Option.get g.popup_height in
      check
        (Printf.sprintf "safe bounds for %.1fx%.1f inset=%.1f frac=%.3fx%.3f" vw vh inset wf hf)
        (g.popup_x >= 0.
         && g.popup_x +. float_of_int w <= vw
         && g.popup_y >= inset
         && g.popup_y +. float_of_int h <= vh))
    [ (1440., 900., 0., 1.0, 1.0)
    ; (1440., 900., 48., 1.0, 1.0)
    ; (1440., 900., 48., 0.8, 0.8)
    ; (1280., 849., 48., 0.95, 0.999)
    ; (1280.4, 848.6, 48., 1.0, 1.0)
    ; (800., 601.5, 48., 0.75, 0.9)
    ; (640., 480., 56., 1.0, 0.5)
    ; (640., 48., 48., 1.0, 1.0)
    ];

  (* Width-only sized popup stays below top_inset *)
  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:1440. ~viewport_height:900. ~top_inset:header
      ~width_fraction:(Some 0.8) ~height_fraction:None
  in
  check "width-only sized popup stays below titlebar"
    (g.popup_width = Some 1152 && g.popup_height = None && g.popup_y >= header);

  (* Height-only sized popup clamps height and stays below top_inset *)
  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:1440. ~viewport_height:900. ~top_inset:header
      ~width_fraction:None ~height_fraction:(Some 1.0)
  in
  check "height-only sized popup clamps height below titlebar"
    (g.popup_width = None && g.popup_height = Some 852
     && g.popup_y = header && g.popup_y +. 852. <= 900.);

  (* Degenerate viewport shorter than top_inset *)
  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:400. ~viewport_height:30. ~top_inset:header
      ~width_fraction:(Some 1.0) ~height_fraction:(Some 1.0)
  in
  check "degenerate tiny viewport clamps cleanly"
    (g.popup_height = Some 0 && g.popup_y = 30. && g.popup_y +. 0. <= 30.);

  (* Negative top_inset treated as 0 *)
  let g =
    Plugin_popup_view.sized_popup_geometry
      ~viewport_width:1440. ~viewport_height:900. ~top_inset:(-20.)
      ~width_fraction:(Some 1.0) ~height_fraction:(Some 1.0)
  in
  check "negative top_inset treated as 0"
    (g.popup_y = 0. && g.popup_height = Some 900);

  print_endline "PASS sized_popup_geometry safe-area invariants"

let test_mounted_overlay_safe_area () =
  let owner = Thread.id (Thread.self ()) in
  let model = ref Model.initial in
  Platform.install_ui_services ~paints_caret:true
    ~assert_owner:(fun () -> check "owner thread" (Thread.id (Thread.self ()) = owner))
    ~request_flush:(fun () -> ()) ~dom:Ui_dom_native.ops
    ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  Runtime.read_model := (fun () -> !model);
  Host.set_window_size 1440. 900.;

  let spin ready =
    let deadline = Unix.gettimeofday () +. 10. in
    let rec loop () =
      Host.drain ();
      if not (ready ()) then begin
        if Unix.gettimeofday () > deadline then failwith "popup safe area test timeout";
        Thread.delay 0.001;
        loop ()
      end
    in
    loop ()
  in
  let settle task =
    let result = ref None in
    let observer =
      Ui_task.bind task (fun v -> result := Some (Ok v); Ui_task.resolve ())
    in
    ignore (Ui_task.catch observer (fun e -> result := Some (Error e); Ui_task.resolve ()));
    spin (fun () -> Option.is_some !result);
    match !result with
    | Some (Ok (Ok v)) -> v
    | Some (Ok (Error err)) -> failwith (Plugin_protocol.error_name err)
    | Some (Error exn) -> raise exn
    | None -> assert false
  in

  let previous_chrome_wired = !Plugin_broker.chrome_wired in
  let previous_host_op = !Host.host_op in
  Host.set_host_op (fun _ _ -> ());
  Plugin_broker.chrome_wired := true;
  let plugin_id =
    match Plugin_protocol.plugin_id "popup-safe-area-test" with
    | Ok id -> id
    | Error _ -> assert false
  in
  let source =
    {|export async function run(host) {
        await host.registerChrome({ kind: "toolbar", key: "btn", label: "Open", icon: "calendar" }, () => []);
        await host.registerSurface({ kind: "popup", key: "full", title: "Full", width: 1, height: 1, chrome: "frameless" });
        await host.setUiTree("full", { type: "text", content: "full" });
        await host.registerSurface({ kind: "popup", key: "modal", title: "Modal", width: 0.8, height: 0.8 });
        await host.setUiTree("modal", { type: "text", content: "modal" });
        await host.registerSurface({ kind: "popup", key: "anchored", title: "Anchored" });
        await host.setUiTree("anchored", { type: "text", content: "anchored" });
        return [];
      }|}
  in
  let loaded =
    settle
      (Plugin_host.load_command_plugin ~renderers:[] ~id:plugin_id
         ~grants:[Plugin_protocol.Editor_command] ~source)
  in
  Fun.protect
    ~finally:(fun () ->
      Plugin_host.close_popup ();
      Plugin_host.unload_command_plugin loaded;
      Host.set_titlebar_left 0.;
      Host.set_titlebar_top 0.;
      Chrome.set_window_controls None;
      Host.set_host_op previous_host_op;
      Plugin_broker.chrome_wired := previous_chrome_wired)
    (fun () ->
      let popup_x_prop = "x" in
      let popup_y_prop = "y" in
      let width_prop = "width" in
      let height_prop = "height" in
      let anchor_prop = "anchor" in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;
      Logseq_katex.register registry;
      Logseq_codemirror.register registry;
      Logseq_editor.register registry;

      (* 0. Overlay without ~top_inset (Web call site) keeps top_inset = 0 *)
      let web_store = Lui_store.create () in
      let web_backend =
        { Lui_protocol.backend_profile =
            Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch web_store batch; true)
        }
      in
      let web_app =
        Lui_app.create_with_extensions web_backend registry !model
          (fun _ next -> next)
          (fun _ _ _ ->
            Lui_elements.box [Lui_elements.scoped (fun ctx -> Plugin_popup_view.overlay ctx)])
      in
      Runtime.app_flush := (fun () -> ignore (Lui_app.flush web_app));
      Runtime.schedule_flush := (fun cb -> cb ());
      ignore (Lui_app.start web_app);
      ignore (Lui_app.flush web_app);
      let web_cell = Option.get !(Plugin_host.Popup_visible.st) in
      Runtime.signal_set web_cell (Some ("popup-safe-area-test", "full", None));
      Plugin_host.bump ();
      ignore (Lui_app.flush web_app);
      let web_node =
        Option.get
          (List.find_opt
             (fun id ->
               Lui_store.string_prop web_store id "style-class" = Some "cp__plugin-popup")
             (Lui_store.preorder web_store))
      in
      check "overlay without top_inset keeps y=0 and full height 900"
        (Lui_store.float_prop web_store web_node popup_y_prop = Some 0.
         && Lui_store.int_prop web_store web_node height_prop = Some 900);
      ignore (Lui_app.dispose web_app);
      Plugin_host.Popup_visible.st := None;
      Plugin_host.Dirty.st := None;

      let store = Lui_store.create () in
      let backend =
        { Lui_protocol.backend_profile =
            Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true)
        }
      in
      Host.set_titlebar_left 80.;
      Host.set_titlebar_top 48.;
      Chrome.set_window_controls None;
      let app =
        Lui_app.create_with_extensions backend registry !model
          (fun _ next -> next)
          (fun _ ms _ ->
            Runtime.model_source := Some ms;
            Chrome.shell ms)
      in
      Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
      Runtime.schedule_flush := (fun cb -> cb ());
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);

      let find_plugin_popup () =
        List.find_opt
          (fun id ->
            Lui_store.string_prop store id "style-class" = Some "cp__plugin-popup")
          (Lui_store.preorder store)
      in
      let open_popup key chrome_key =
        let cell = Option.get !(Plugin_host.Popup_visible.st) in
        Runtime.signal_set cell (Some ("popup-safe-area-test", key, chrome_key));
        Plugin_host.bump ();
        ignore (Lui_app.flush app)
      in

      (* 1. Fullscreen (1.0 x 1.0) popup on macOS windowed host at 100% zoom *)
      open_popup "full" None;
      let node = Option.get (find_plugin_popup ()) in
      check "macOS 100% zoom full popup sits below 48px titlebar"
        (Lui_store.float_prop store node popup_x_prop = Some 0.
         && Lui_store.float_prop store node popup_y_prop = Some 48.
         && Lui_store.int_prop store node width_prop = Some 1440
         && Lui_store.int_prop store node height_prop = Some 852);

      (* 1b. 50% content zoom on macOS (1440x900 window -> 2880x1800 layout,
             48pt AppKit header / traffic lights -> 96 layout units) *)
      Host.set_window_size 2880. 1800.;
      Platform.emit_event "resize" Js.Json.null;
      Host.set_titlebar_left 160.;
      Host.set_titlebar_top 96.;
      ignore (Lui_app.flush app);
      let node = Option.get (find_plugin_popup ()) in
      check "macOS 50% zoom full popup clears 96 layout units (48 window points)"
        (Lui_store.float_prop store node popup_x_prop = Some 0.
         && Lui_store.float_prop store node popup_y_prop = Some 96.
         && Lui_store.int_prop store node width_prop = Some 2880
         && Lui_store.int_prop store node height_prop = Some 1704);

      (* 1c. 50% content zoom entering macOS fullscreen (controls hidden -> 0) *)
      Host.set_titlebar_left 0.;
      Host.set_titlebar_top 0.;
      ignore (Lui_app.flush app);
      let node = Option.get (find_plugin_popup ()) in
      check "macOS 50% zoom fullscreen full popup uses full 1800 layout height"
        (Lui_store.float_prop store node popup_y_prop = Some 0.
         && Lui_store.int_prop store node height_prop = Some 1800);

      (* 1d. 200% content zoom on macOS (1440x900 window -> 720x450 layout,
             48pt AppKit header -> 24 layout units; still clears 48-unit topbar) *)
      Host.set_window_size 720. 450.;
      Platform.emit_event "resize" Js.Json.null;
      Host.set_titlebar_left 40.;
      Host.set_titlebar_top 24.;
      ignore (Lui_app.flush app);
      let node = Option.get (find_plugin_popup ()) in
      check "macOS 200% zoom full popup still clears 48-unit header bar"
        (Lui_store.float_prop store node popup_y_prop = Some 48.
         && Lui_store.int_prop store node width_prop = Some 720
         && Lui_store.int_prop store node height_prop = Some 402);

      (* 2. Returning to 100% zoom and entering macOS fullscreen expands to 900px *)
      Host.set_window_size 1440. 900.;
      Platform.emit_event "resize" Js.Json.null;
      Host.set_titlebar_left 0.;
      Host.set_titlebar_top 0.;
      ignore (Lui_app.flush app);
      let node = Option.get (find_plugin_popup ()) in
      check "macOS 100% zoom fullscreen full popup uses full viewport height"
        (Lui_store.float_prop store node popup_y_prop = Some 0.
         && Lui_store.int_prop store node height_prop = Some 900);

      (* 3. Returning to windowed mode + resizing viewport updates size & position reactively *)
      Host.set_titlebar_left 80.;
      Host.set_titlebar_top 48.;
      Host.set_window_size 1200. 700.;
      Platform.emit_event "resize" Js.Json.null;
      ignore (Lui_app.flush app);
      let node = Option.get (find_plugin_popup ()) in
      check "resized macOS windowed full popup clamps to 700 - 48 = 652"
        (Lui_store.float_prop store node popup_y_prop = Some 48.
         && Lui_store.int_prop store node width_prop = Some 1200
         && Lui_store.int_prop store node height_prop = Some 652);

      (* 4. 0.8 x 0.8 modal popup centers inside safe area *)
      Host.set_window_size 1440. 900.;
      Platform.emit_event "resize" Js.Json.null;
      open_popup "modal" None;
      let node = Option.get (find_plugin_popup ()) in
      check "0.8x0.8 popup centers inside usable area below 48px titlebar"
        (Lui_store.float_prop store node popup_x_prop = Some 144.
         && Lui_store.float_prop store node popup_y_prop = Some 133.
         && Lui_store.int_prop store node width_prop = Some 1152
         && Lui_store.int_prop store node height_prop = Some 682);

      (* 5. Anchored (non-sized) popup stays anchored and unaffected by top_inset *)
      open_popup "anchored" (Some "btn");
      let node = Option.get (find_plugin_popup ()) in
      check "anchored popup keeps toolbar anchor and 300px width"
        (Lui_store.string_prop store node anchor_prop = Some "below"
         && Lui_store.int_prop store node width_prop = Some 300
         && Lui_store.float_prop store node popup_y_prop = None);

      (* 6. Custom desktop window controls (non-macOS overlay titlebar) also reserve top inset,
            and fullscreen Native {width=0; height=0} releases it *)
      Host.set_titlebar_left 0.;
      Host.set_titlebar_top 0.;
      Chrome.set_window_controls (Some (Chrome.Drawn false));
      Option.get !Platform_native.document_refresh ();
      open_popup "full" None;
      let node = Option.get (find_plugin_popup ()) in
      check "custom desktop window controls reserve 48px top inset"
        (Lui_store.float_prop store node popup_y_prop = Some 48.
         && Lui_store.int_prop store node height_prop = Some 852);
      Chrome.set_window_controls (Some (Chrome.Native { width = 0; height = 0 }));
      ignore (Lui_app.flush app);
      let node = Option.get (find_plugin_popup ()) in
      check "fullscreen zero-sized native caption releases top inset"
        (Lui_store.float_prop store node popup_y_prop = Some 0.
         && Lui_store.int_prop store node height_prop = Some 900);
      ignore (Lui_app.dispose app));

  print_endline "PASS mounted Chrome + Plugin_popup_view safe-area reactive behavior"

let () =
  test_sized_popup_geometry ();
  test_mounted_overlay_safe_area ()
