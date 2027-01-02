(* Regression coverage for plugin popup and surface chrome props in
   Plugin_popup_view (issue #16399). *)

let check name ok = if not ok then failwith name

let spin ready =
  let deadline = Unix.gettimeofday () +. 10. in
  let rec loop () =
    Host.drain ();
    if not (ready ()) then begin
      if Unix.gettimeofday () > deadline then failwith "popup chrome test deadline";
      Thread.delay 0.001;
      loop ()
    end
  in
  loop ()

let await_task task =
  let result = ref None in
  ignore
    (Ui_task.catch
       (Ui_task.bind task (fun value ->
            result := Some (Ok value);
            Ui_task.resolve ()))
       (fun error ->
         result := Some (Error error);
         Ui_task.resolve ()));
  spin (fun () -> Option.is_some !result);
  match Option.get !result with
  | Ok value -> value
  | Error error -> raise error

let prop_of application node prop =
  match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
  | None -> None
  | Some props -> Lui_protocol.Property_map.find_opt prop props

let rec find_node application predicate node =
  if predicate node then Some node
  else
    List.find_map (find_node application predicate)
      (Lui_runtime.children application node)

let find_by_kind application root kind =
  find_node application
    (fun node ->
      Hashtbl.find_opt application.Lui_runtime.mounted_nodes node = Some kind)
    root

let find_by_a11y application root id =
  find_node application
    (fun node ->
      prop_of application node Lui_protocol.AccessibilityIdentifier
      = Some (Lui_protocol.StringValue id))
    root

let runtime_texts application root =
  let rec walk node acc =
    let acc =
      match prop_of application node Lui_protocol.TextValue with
      | Some (Lui_protocol.StringValue value) -> value :: acc
      | _ -> acc
    in
    List.fold_left (fun acc child -> walk child acc) acc
      (Lui_runtime.children application node)
  in
  List.rev (walk root [])

let check_prop application node prop expected label =
  let actual = prop_of application node prop in
  check label (actual = expected)

let () =
  let owner = Thread.id (Thread.self ()) in
  Platform.install_ui_services ~paints_caret:true
    ~assert_owner:(fun () ->
      check "owner thread" (Thread.id (Thread.self ()) = owner))
    ~request_flush:(fun () -> ())
    ~dom:Ui_dom_native.ops
    ~timers:Ui_dom_native.timers
    ~files:Ui_dom_native.files;
  Runtime.read_model := (fun () -> Model.initial);
  let scheduler = Signal.scheduler () in
  let backend =
    { Lui_protocol.backend_profile =
        Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost
    ; apply_batch = (fun _ -> true) }
  in
  let application = Lui_runtime.create scheduler backend in
  Runtime.app_flush := (fun () -> ignore (Lui_runtime.flush application));
  Runtime.schedule_flush := (fun callback -> callback ());
  Plugin_broker.chrome_wired := true;

  let plugin_id_str = "popup-chrome-test" in
  let id = Result.get_ok (Plugin_protocol.plugin_id plugin_id_str) in
  let source =
    {|export async function run(host) {
      await host.registerSurface({key:"framed", title:"Framed", kind:"popup"});
      await host.setUiTree("framed", {type:"text", content:"Framed body"});
      await host.registerSurface({key:"sized-framed", title:"Sized Framed", kind:"popup", chrome:"framed", width:0.5, height:0.5});
      await host.setUiTree("sized-framed", {type:"text", content:"Sized framed body"});
      await host.registerSurface({key:"frameless", title:"Frameless", kind:"popup", chrome:"frameless"});
      await host.setUiTree("frameless", {type:"text", content:"Frameless body"});
      await host.registerSurface({key:"sized-frameless", title:"Sized Frameless", kind:"popup", chrome:"frameless", width:0.5, height:0.5});
      await host.setUiTree("sized-frameless", {type:"text", content:"Sized frameless body"});
      await host.registerSurface({key:"sb-widget", title:"Sidebar Widget", kind:"sidebar-widget"});
      await host.setUiTree("sb-widget", {type:"text", content:"Sidebar widget"});
      await host.registerSurface({key:"rv-widget", title:"Review Widget", kind:"review-widget"});
      await host.setUiTree("rv-widget", {type:"text", content:"Review widget"});
      await host.registerSurface({key:"tool-pane", title:"Tool Pane", kind:"pane"});
      await host.setUiTree("tool-pane", {type:"text", content:"Tool pane"});
      await host.registerSurface({key:"custom-sb", title:"Custom Sidebar", kind:"sidebar"});
      await host.setUiTree("custom-sb", {type:"text", content:"Custom sidebar"});
      return [];
    }|}
  in
  let plugin =
    match
      await_task
        (Plugin_host.load_command_plugin ~renderers:[] ~id
           ~grants:[ Plugin_protocol.Editor_command ] ~source)
    with
    | Ok plugin -> plugin
    | Error error ->
        failwith ("load plugin failed: " ^ Plugin_protocol.error_name error)
  in

  let framed_bg = "var(--ls-primary-background-color, hsl(var(--background)))" in
  let framed_shadow =
    Some
      (Lui_protocol.StringValue
         "0 10px 15px -3px rgb(0 0 0 / 0.2), 0 4px 6px -4px rgb(0 0 0 / 0.2)")
  in
  let frameless_anchored_shadow =
    Some (Lui_protocol.StringValue "0 0 12px rgb(0 0 0 / 0.2)")
  in
  let popup_cell = Plugin_host.Popup_visible.get_or_init scheduler None in
  let scope = Signal.scope "popup-chrome-test" in
  let ctx = Lui_ui.context application scope in
  let overlay_root = Lui_elements.mount ctx (Lui_elements.box [Plugin_popup_view.overlay ctx]) in
  let sidebar_widgets_root =
    Lui_elements.mount ctx
      (Plugin_popup_view.widgets Plugin_protocol.Sidebar_widget)
  in
  let review_widgets_root =
    Lui_elements.mount ctx
      (Plugin_popup_view.widgets Plugin_protocol.Review_widget)
  in
  let pane_root =
    Lui_elements.mount ctx
      (Plugin_popup_view.pane ~leaf:1 ~key:(plugin_id_str ^ "/tool-pane")
         ~unavailable:(fun () -> Logseq_el.nothing))
  in
  let sidebar_root =
    Lui_elements.mount ctx
      (Plugin_popup_view.sidebar ~key:(plugin_id_str ^ "/custom-sb"))
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);

  let inspect_popup ~key ~title ~expected_header ~expected_outer_bg
      ~expected_padding ~expected_border_width ~expected_outer_radius
      ~expected_shadow ~expected_fill =
    Runtime.signal_set popup_cell (Some (plugin_id_str, key, None));
    ignore (Lui_runtime.flush application);
    let popover =
      match find_by_kind application overlay_root Lui_protocol.Popover with
      | Some node -> node
      | None -> failwith ("missing popover for " ^ key)
    in
    let panel =
      match
        find_by_a11y application overlay_root
          ("sbi-plugin-" ^ plugin_id_str ^ "/" ^ key)
      with
      | Some node -> node
      | None -> failwith ("missing surface_panel for " ^ key)
    in
    check_prop application popover Lui_protocol.StyleClass
      (Some (Lui_protocol.StringValue "cp__plugin-popup"))
      (key ^ ": popover style_class");
    check_prop application popover Lui_protocol.BackgroundValue
      (Some (Lui_protocol.StringValue expected_outer_bg))
      (key ^ ": popover background");
    check_prop application popover Lui_protocol.PaddingValue
      (Some (Lui_protocol.IntValue expected_padding))
      (key ^ ": popover padding");
    check_prop application popover Lui_protocol.BorderWidth
      (Some (Lui_protocol.IntValue expected_border_width))
      (key ^ ": popover border_width");
    check_prop application popover Lui_protocol.CornerRadius
      (Some (Lui_protocol.IntValue expected_outer_radius))
      (key ^ ": popover corner_radius");
    check_prop application popover Lui_protocol.Shadow expected_shadow
      (key ^ ": popover shadow");
    check_prop application panel Lui_protocol.BackgroundValue
      (Some (Lui_protocol.StringValue "transparent"))
      (key ^ ": inner surface_panel background is transparent");
    check_prop application panel Lui_protocol.CornerRadius
      (Some (Lui_protocol.IntValue 0))
      (key ^ ": inner surface_panel corner_radius is 0");
    check_prop application panel Lui_protocol.MarginBottom
      (Some (Lui_protocol.IntValue 0))
      (key ^ ": inner surface_panel margin_bottom is 0");
    check_prop application panel Lui_protocol.StyleClass
      (Some (Lui_protocol.StringValue "cp__plugin-surface"))
      (key ^ ": inner surface_panel style_class");
    check_prop application panel Lui_protocol.GrowValue
      (if expected_fill then Some (Lui_protocol.FloatValue 1.) else None)
      (key ^ ": inner surface_panel grow");
    let texts = runtime_texts application panel in
    check
      (key ^ ": title header visibility")
      (List.mem title texts = expected_header)
  in

  (* 1. Framed popups (unsized and sized): single outer card, transparent inner panel, no 8px bottom strip. *)
  inspect_popup ~key:"framed" ~title:"Framed" ~expected_header:true
    ~expected_outer_bg:framed_bg ~expected_padding:8 ~expected_border_width:1
    ~expected_outer_radius:8 ~expected_shadow:framed_shadow ~expected_fill:false;
  inspect_popup ~key:"sized-framed" ~title:"Sized Framed" ~expected_header:true
    ~expected_outer_bg:framed_bg ~expected_padding:8 ~expected_border_width:1
    ~expected_outer_radius:8 ~expected_shadow:framed_shadow ~expected_fill:true;

  (* 2. Frameless popups (unsized and sized): transparent outer popover and inner panel, no host frame or 8px strip. *)
  inspect_popup ~key:"frameless" ~title:"Frameless" ~expected_header:false
    ~expected_outer_bg:"transparent" ~expected_padding:0
    ~expected_border_width:0 ~expected_outer_radius:0
    ~expected_shadow:frameless_anchored_shadow ~expected_fill:false;
  inspect_popup ~key:"sized-frameless" ~title:"Sized Frameless"
    ~expected_header:false ~expected_outer_bg:"transparent" ~expected_padding:0
    ~expected_border_width:0 ~expected_outer_radius:0 ~expected_shadow:None
    ~expected_fill:true;

  (* 3. Non-popup surfaces keep their existing chrome and spacing. *)
  let check_surface root key ~bg ~radius ~margin_bottom ~style_class ~grow =
    let panel =
      match
        find_by_a11y application root
          ("sbi-plugin-" ^ plugin_id_str ^ "/" ^ key)
      with
      | Some node -> node
      | None -> failwith ("missing non-popup surface_panel for " ^ key)
    in
    check_prop application panel Lui_protocol.BackgroundValue
      (Some (Lui_protocol.StringValue bg))
      (key ^ ": background");
    check_prop application panel Lui_protocol.CornerRadius
      (Some (Lui_protocol.IntValue radius))
      (key ^ ": corner_radius");
    check_prop application panel Lui_protocol.MarginBottom
      (Some (Lui_protocol.IntValue margin_bottom))
      (key ^ ": margin_bottom");
    check_prop application panel Lui_protocol.StyleClass
      (Some (Lui_protocol.StringValue style_class))
      (key ^ ": style_class");
    check_prop application panel Lui_protocol.GrowValue grow (key ^ ": grow")
  in
  check_surface sidebar_widgets_root "sb-widget" ~bg:"transparent" ~radius:0
    ~margin_bottom:12 ~style_class:"cp__plugin-surface" ~grow:None;
  check_surface review_widgets_root "rv-widget"
    ~bg:Ui_components.panel_background ~radius:6 ~margin_bottom:8
    ~style_class:"content color-level cp__plugin-surface" ~grow:None;
  check_surface pane_root "tool-pane" ~bg:Ui_components.panel_background
    ~radius:6 ~margin_bottom:0
    ~style_class:"content color-level cp__plugin-surface"
    ~grow:(Some (Lui_protocol.FloatValue 1.));
  check_surface sidebar_root "custom-sb" ~bg:"transparent" ~radius:0
    ~margin_bottom:0 ~style_class:"cp__plugin-surface"
    ~grow:(Some (Lui_protocol.FloatValue 1.));

  Runtime.signal_set popup_cell None;
  ignore (Lui_runtime.flush application);
  Signal.dispose_scope scope;
  List.iter (Lui_runtime.drop_subtree application)
    [ overlay_root; sidebar_widgets_root; review_widgets_root; pane_root;
      sidebar_root ];
  ignore (Lui_runtime.flush application);
  Plugin_host.unload_command_plugin plugin;
  print_endline "popup chrome test ok"
