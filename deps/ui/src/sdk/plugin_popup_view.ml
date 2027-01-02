(* Shared renderer for plugin popups, workspace panes and the left sidebar. *)

open Lui_elements

(* Validated declarative trees pushed by plugins
   through the broker, rendered here as host-owned widgets. Mounting is
   two-level keyed: the outer key is the stable surface identity, the
   inner key is the tree structural fingerprint — a re-render that only
   changes values updates reactive props in place (a focused input keeps
   focus), while a shape change remounts just this panel. *)
let observe_pane scope leaf emit =
  let dimensions = ref None and last = ref None and timer = ref None in
  let st = Layout_state.get () in
  let flush () =
    timer := None;
    let layout = Runtime.signal_get st.Layout_state.layout in
    let w = Layout_model.active layout in
    match !dimensions, Layout_model.find_leaf leaf w.root with
    | Some (width, height), Some _ ->
        let focused = w.focus = leaf in
        let frame = Some (width, height, focused) in
        if frame <> !last then begin
          last := frame;
          emit (Json.Object ["width", Json.Number width; "height", Json.Number height;
                             "focused", Json.Bool focused])
        end
    | _ -> () in
  let schedule () =
    if !timer = None && not (Signal.scope_is_disposed scope) then
      timer := Some (Ui_services.timers_timeout flush 16) in
  let subscription = Signal.subscribe (Signal.value st.layout) (fun _ -> schedule ()) in
  Signal.on_dispose scope (fun () ->
    Signal.dispose_subscription subscription;
    Option.iter Ui_services.timers_clear_timeout !timer);
  fun (frame : frame) ->
    let size = Some (Float.round frame.width, Float.round frame.height) in
    if !dimensions <> size then (dimensions := size; schedule ())

let surface_panel ?scope ?(fill = false) ?(frameless = false) surface_s =
  let surface = Signal.get surface_s in
  let key = surface.Plugin_host.surface_id ^ "/" ^
    Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor in
  let kind = Plugin_protocol.surface_kind surface.surface_descriptor in
  let sidebar = match kind with
    | Sidebar_surface | Sidebar_widget -> true
    | _ -> false in
  let popup = kind = Plugin_protocol.Popup_surface in
  let fingerprint = if sidebar then Plugin_surface_view.sidebar_fingerprint
    else Plugin_surface_view.fingerprint_string in
  let dispatch ~slot ~args =
    match Plugin_protocol.plugin_id surface.Plugin_host.surface_id with
    | Error _ -> ()
    | Ok id ->
        let slot, args =
          Plugin_protocol.surface_event surface.surface_descriptor ~slot ~args in
        let services, reads, writes = Plugin_read_services.capture_editor ~id in
        ignore
          (Plugin_host.invoke_surface_event ~writes ~id:surface.Plugin_host.surface_id
             ~slot ~args services reads) in
  let navigation_deadline = Option.map (fun _ -> ref 0.) scope in
  let on_frame =
    let d = surface.surface_descriptor in
    match scope, Plugin_protocol.surface_opening d with
    | Some scope, Some (_, leaf) when Plugin_protocol.surface_observes_frame d ->
        (* Action IDs are positive. Zero carries only the host's frame notification. *)
        Some (observe_pane scope leaf (fun args -> dispatch ~slot:0 ~args))
    | _ -> None in
  (* Popup chrome belongs to the outer popover in [overlay] (or to the plugin
     tree itself when frameless); avoid painting a second card surface or
     adding widget stack spacing inside popups. *)
  column ?on_frame ~key:("plugin-surface-" ^ key)
    ~corner_radius:(if sidebar || popup then 0 else 6)
    ~margin_bottom:(if fill || popup then 0 else if sidebar then 12 else 8)
    ?grow:(if fill then Some 1. else None)
    ?min_width:(if fill then Some 0 else None)
    ?min_height:(if fill then Some 0 else None)
    ~background:(if sidebar || popup then "transparent" else Ui_components.panel_background)
    ~style_class:(if sidebar || popup then "cp__plugin-surface" else "content color-level cp__plugin-surface")
    ~accessibility_identifier:("sbi-plugin-" ^ key)
    ((if frameless then []
     else
       [ row ~key:("psh-" ^ key) ~padding_horizontal:12 ~padding_vertical:8
           ~cross:`center
           [ text ~role:`headline
               ~value:(Plugin_protocol.surface_title surface.Plugin_host.surface_descriptor) [] ] ])
    @ [ keyed
        ~source:(reactive
          (fun current ->
             match current.Plugin_host.surface_tree with
             | Some tree -> [ fingerprint tree, tree ]
             | None -> [])
          surface_s)
        ~key:(fun (fingerprint, _) -> fingerprint)
        ~cmp:String.compare
        ~mount:(fun entry ->
          Lui_elements.scoped (fun ctx ->
            let _, tree = Signal.get entry in
            let tree_s = Logseq_el.own ctx
              (Signal.map (fun (_, tree) -> tree) entry) in
            let content =
              [ Plugin_surface_view.render_signaled ?navigation_deadline ~sidebar dispatch tree_s [] tree ] in
            if fill then
              (* box is a plain container, so a growing plugin tree inside
                 it has no flexible parent. Popup filling needs a real
                 column here; an unsized popup hugs a box. *)
              column ~key:("psb-" ^ key)
                ~padding_horizontal:(if frameless then 0 else 12)
                ~padding_vertical:(if frameless then 0 else 4)
                ~grow:1. ~min_width:0 ~min_height:0 content
            else
              box ~key:("psb-" ^ key)
                ~padding_horizontal:(if frameless then 0 else 12)
                ~padding_vertical:(if frameless then 0 else 4) content))
    ])

let surfaces kind =
  Plugin_host.portable_surfaces () |> List.filter_map (fun surface ->
    let descriptor = surface.Plugin_host.surface_descriptor in
    if Plugin_protocol.surface_kind descriptor = kind then
      Some (surface.surface_id ^ "/" ^ Plugin_protocol.surface_key descriptor, surface)
    else None)

let widgets kind = scoped (fun ctx ->
  let items () =
    surfaces kind
    |> List.filter (fun (_, s) -> Option.is_some s.Plugin_host.surface_tree)
    |> List.sort (fun (a, _) (b, _) -> String.compare a b) in
  keyed ~source:(reactive (fun _ -> items ()) (Plugin_host.dirty_value ctx.ui_scheduler))
    ~key:fst ~cmp:String.compare ~mount:(fun pair ->
      scoped (fun child ->
        surface_panel ~frameless:true (Logseq_el.own child (Signal.map snd pair)))))

let destinations () =
  List.filter_map (fun (key, surface) ->
    let descriptor = surface.Plugin_host.surface_descriptor in
    if Plugin_protocol.surface_opening descriptor <> None then None
    else Some (key, Plugin_protocol.surface_title descriptor))
    (surfaces Plugin_protocol.Pane_surface)
  |> List.sort compare

let embedded kind ~leaf ~key ~unavailable = scoped (fun ctx ->
  let lookup () =
    let entries = surfaces kind in
    match List.assoc_opt key entries with
    | Some surface when Plugin_protocol.surface_instance_slot surface.Plugin_host.surface_descriptor <> None ->
        List.find_map (fun (_, child) ->
          match Plugin_protocol.surface_opening child.Plugin_host.surface_descriptor with
          | Some (parent, id) when Some id = leaf && child.surface_id ^ "/" ^ parent = key -> Some child
          | _ -> None) entries
    | entry -> entry in
  let surface = Logseq_el.own ctx (Signal.map (fun _ -> lookup ())
    (Plugin_host.dirty_value ctx.Lui_ui.ui_scheduler)) in
  column ~grow:1. ~min_width:0 ~min_height:0
    [ keyed ~source:(reactive (fun entry -> [entry]) surface)
        ~key:(Option.map (fun entry ->
          Plugin_protocol.surface_key entry.Plugin_host.surface_descriptor, entry.surface_failed))
        ~cmp:compare ~mount:(fun item ->
          match Signal.get item with
          | None -> unavailable ()
          | Some entry when entry.surface_failed ->
              let key = Plugin_protocol.surface_key entry.surface_descriptor in
              column ~grow:1. ~main:`center ~cross:`center ~gap:8
                [ text ~value:(I18n.t "plugin/pane-load-failed") []
                ; Ui_components.button ~variant:`outline ~text:(I18n.t "ui/retry")
                    ~on_press:(fun _ -> Plugin_host.retry_pane ~id:entry.surface_id ~key) [] ]
          | Some _ -> scoped (fun child ->
            surface_panel ~scope:child.ui_scope ~fill:true ~frameless:true
              (Logseq_el.own child (Signal.map Option.get item)))) ])

let pane ~leaf = embedded Plugin_protocol.Pane_surface ~leaf:(Some leaf)
let sidebar ~key =
  Ui_components.with_props [Ui_components.Prop.overflow `hidden]
    (embedded Plugin_protocol.Sidebar_surface ~leaf:None ~key ~unavailable:(fun () -> Logseq_el.nothing))

type sized_popup_geometry = {
  popup_x : float;
  popup_y : float;
  popup_width : int option;
  popup_height : int option;
}

let usable_viewport_height ~viewport_height ~top_inset =
  Float.max 0. (Float.max 0. viewport_height -. Float.max 0. top_inset)

let pixel_clamped fraction available =
  let available = Float.max 0. available in
  let max_px = int_of_float (Float.floor available) in
  let target = int_of_float (Float.round (available *. fraction)) in
  max 0 (min max_px target)

let sized_popup_geometry ~viewport_width ~viewport_height ~top_inset
    ~width_fraction ~height_fraction =
  let viewport_width = Float.max 0. viewport_width in
  let viewport_height = Float.max 0. viewport_height in
  let top_inset = Float.min (Float.max 0. top_inset) viewport_height in
  let usable_height = usable_viewport_height ~viewport_height ~top_inset in
  let popup_width =
    Option.map (fun fraction -> pixel_clamped fraction viewport_width) width_fraction
  in
  let popup_height =
    Option.map (fun fraction -> pixel_clamped fraction usable_height) height_fraction
  in
  let width_for_center =
    match popup_width with
    | Some width -> float_of_int width
    | None -> Float.min 300. (viewport_width *. 0.8)
  in
  let height_for_center =
    match popup_height with
    | Some height -> float_of_int height
    | None -> Float.min 240. (usable_height *. 0.8)
  in
  let popup_x = Float.max 0. ((viewport_width -. width_for_center) /. 2.) in
  let popup_y = top_inset +. Float.max 0. ((usable_height -. height_for_center) /. 2.) in
  { popup_x; popup_y; popup_width; popup_height }

let popup_overlay ?top_inset ctx =
  let visible_s = Plugin_host.popup_visible_value ctx.Lui_ui.ui_scheduler in
  keyed
    ~source:(reactive
      (fun visible _dirty ->
        match visible with
        | None -> []
        | Some (id, key, chrome_key) ->
            List.filter_map (fun (surface : Plugin_host.portable_surface) ->
              if Plugin_protocol.surface_kind surface.surface_descriptor = Plugin_protocol.Popup_surface
                 && surface.Plugin_host.surface_id = id
                 && Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor = key
              then Some ((id, key, chrome_key), surface)
              else None)
              (Plugin_host.portable_surfaces ()))
      visible_s
      (Plugin_host.dirty_value ctx.Lui_ui.ui_scheduler))
    ~key:(fun ((id, key, _), _) -> id ^ "/" ^ key)
    ~cmp:String.compare
    ~mount:(fun entry ->
      Lui_elements.scoped (fun scope_ctx ->
        let (id, _key, chrome_key), surface = Signal.get entry in
        let descriptor = surface.Plugin_host.surface_descriptor in
        let width_fraction = Plugin_protocol.surface_width_of descriptor in
        let height_fraction = Plugin_protocol.surface_height_of descriptor in
        let frameless = Plugin_protocol.surface_chrome_of descriptor = Plugin_protocol.Frameless in
        let sized = width_fraction <> None || height_fraction <> None in
        (* Anchored popups sit below the toolbar button that opened them
           and dismiss on outside clicks. Surfaces declaring viewport
           fractions instead float centered within the usable viewport
           below any host titlebar safe-area inset so native window
           controls are never overlapped. *)
        let top_inset_s =
          match top_inset with
          | Some signal -> signal
          | None -> Signal.constant scope_ctx.Lui_ui.ui_scheduler 0.
        in
        let viewport_w, viewport_h, initial_geometry =
          if sized then
            let w =
              Ui_services.viewport_width_signal
                ~scheduler:scope_ctx.Lui_ui.ui_scheduler
                ~scope:scope_ctx.Lui_ui.ui_scope
            and h =
              Ui_services.viewport_height_signal
                ~scheduler:scope_ctx.Lui_ui.ui_scheduler
                ~scope:scope_ctx.Lui_ui.ui_scope
            in
            let geom =
              sized_popup_geometry
                ~viewport_width:(Ui_services.dom_viewport_width ())
                ~viewport_height:(Ui_services.dom_viewport_height ())
                ~top_inset:(Signal.get top_inset_s)
                ~width_fraction ~height_fraction
            in
            Some w, Some h, Some geom
          else None, None, None
        in
        let static_width =
          match initial_geometry with
          | Some geom -> geom.popup_width
          | None -> Some 300
        in
        let static_height =
          match initial_geometry with
          | Some geom -> geom.popup_height
          | None -> None
        in
        let panel_children =
          [ surface_panel ~fill:sized ~frameless
              (Logseq_el.own scope_ctx (Signal.map (fun (_, surface) -> surface) entry)) ]
        in
        (* Sized popups are point-positioned rather than Cover-positioned.
           Cover is a fullscreen surface mode: its child is stretched by
           platform popup rules and then laid out before the reactive size
           props land. A point target makes the declared size authoritative
           at creation, clamped below top_inset, and recenters reactively
           when the viewport or titlebar inset changes. *)
        let anchored, frame =
          match viewport_w, viewport_h with
          | Some w_s, Some h_s ->
              let frame =
                popover ~key:"plugin-popup" ~style_class:"cp__plugin-popup"
                  (* Plugin popups are non-modal floating cards. In particular the
                     link-preview hover card must not acquire dialog/modal scrim
                     semantics; upstream hover cards have no backdrop at all. *)
                  ~target:(reactive
                    (fun viewport_width viewport_height top_inset ->
                      let geom =
                        sized_popup_geometry
                          ~viewport_width ~viewport_height ~top_inset
                          ~width_fraction ~height_fraction
                      in
                      At (geom.popup_x, geom.popup_y))
                    w_s h_s top_inset_s)
                  ?width:static_width ?height:static_height
                  ~padding:(if frameless then 0 else 8)
                  ~border_width:(if frameless then 0 else 1)
                  ~border_color:"var(--ls-border-color, hsl(var(--border)))"
                  ~corner_radius:(if frameless then 0 else 8)
                  ~background:(if frameless then "transparent" else "var(--ls-primary-background-color, hsl(var(--background)))")
                  ~on_dismiss:(fun _ -> Plugin_host.close_popup ())
                  panel_children
              in
              let frame =
                match width_fraction with
                | None -> frame
                | Some fraction ->
                    Ui_parts.int_prop Lui_protocol.WidthValue
                      ~value:(reactive
                        (fun viewport_width -> pixel_clamped fraction viewport_width)
                        w_s)
                      frame
              in
              let frame =
                match height_fraction with
                | None -> frame
                | Some fraction ->
                    Ui_parts.int_prop Lui_protocol.HeightValue
                      ~value:(reactive
                        (fun viewport_height top_inset ->
                          pixel_clamped fraction
                            (usable_viewport_height ~viewport_height ~top_inset))
                        h_s top_inset_s)
                      frame
              in
              true, frame
          | _ ->
              let key = Plugin_protocol.surface_key descriptor in
              let target =
                match Plugin_host.popup_anchor_rect id key with
                | Some rect ->
                    Some
                      (Anchor
                         { side = `above
                         ; source =
                             Rect
                               { x = rect.Plugin_protocol.anchor_x
                               ; y = rect.Plugin_protocol.anchor_y
                               ; width = rect.Plugin_protocol.anchor_width
                               ; height = rect.Plugin_protocol.anchor_height
                               }
                         ; align = `center
                         ; offset = 8.
                         ; align_offset = 0.
                         })
                | None ->
                    (match Plugin_host.popup_anchor_target id chrome_key with
                     | Some target ->
                         (* Keep the retained target even before it mounts. The
                            backend resolves it reactively; while unresolved its
                            anchor rect is empty, so the surface is absent rather
                            than a Cover-mode fullscreen layer. *)
                         Some
                           (Anchor
                              { side = `below
                              ; source = Target target
                              ; align = `end_
                              ; offset = 4.
                              ; align_offset = 0.
                              })
                     | None ->
                         (* Never degrade a plugin popup to Cover: Cover stretches
                            across the viewport and can become an invisible
                            input-eating layer. An unanchored plugin surface is
                            simply absent until its real anchor exists. *)
                         None)
              in
              (match target with
               | Some target ->
                   true,
                   popover ~key:"plugin-popup" ~style_class:"cp__plugin-popup"
                     (* Plugin popups are non-modal floating cards. In particular the
                        link-preview hover card must not acquire dialog/modal scrim
                        semantics; upstream hover cards have no backdrop at all. *)
                     ~target
                     ?width:static_width ?height:static_height
                     ~padding:(if frameless then 0 else 8)
                     ~border_width:(if frameless then 0 else 1)
                     ~border_color:"var(--ls-border-color, hsl(var(--border)))"
                     ~corner_radius:(if frameless then 0 else 8)
                     ~background:(if frameless then "transparent" else "var(--ls-primary-background-color, hsl(var(--background)))")
                     ~on_dismiss:(fun _ -> Plugin_host.close_popup ())
                     panel_children
               | None ->
                   (* A logically-open popup that cannot anchor renders nothing, yet
                      it still owns a keyed surface entry and — worse — stays open
                      forever because no visible surface exists to dismiss. Close it
                      on appear so the popup state cannot persist as an invisible
                      zombie layer. on_appear fires after mount, outside view
                      construction, so mutating the popup signal here is safe. *)
                   false,
                   spacer ~key:"plugin-popup-unanchored"
                     ~on_appear:(fun _ -> Plugin_host.close_popup ()) [])
        in
        if not anchored then
          frame
        else if frameless then
          (* Anchored frameless popups are plugin-owned hover/preview cards:
             upstream paints them with filter:drop-shadow(0 0 12px
             rgba(0,0,0,.2)) and no frame of their own. Viewport-fraction
             surfaces fill the usable window instead, where a surrounding
             shadow would only clip at the edges. *)
          if sized then frame
          else
            Ui_components.with_props
              [Ui_components.Prop.shadow "0 0 12px rgb(0 0 0 / 0.2)"]
              frame
        else
          Ui_components.with_props
            [Ui_components.Prop.shadow "0 10px 15px -3px rgb(0 0 0 / 0.2), 0 4px 6px -4px rgb(0 0 0 / 0.2)"]
            frame))

let context_menu_view (menu : Plugin_host.active_context_menu) =
  let epoch = menu.menu_epoch in
  let request = menu.menu_request in
  let entries =
    List.mapi
      (fun index item ->
        let key = "pcm-item-" ^ string_of_int index in
        match item with
        | Plugin_protocol.Context_menu_separator ->
            dropdown_menu_divider ~key []
        | Plugin_protocol.Context_menu_action action ->
            let variant =
              match action.tone with
              | Plugin_protocol.Context_menu_destructive -> Some `destructive
              | Plugin_protocol.Context_menu_default -> None
            in
            Ui_components.dropdown_menu_item ~key ~text:action.label
              ?icon:(Option.map Icons.name_ref action.icon)
              ?shortcut_hint:action.shortcut
              ?variant
              ~disabled:action.disabled
              ~on_press:(fun () ->
                if not action.disabled then
                  Plugin_host.select_context_menu ~epoch ~id:action.id)
              [])
      request.Plugin_protocol.menu_items
  in
  dropdown_menu_view
    (Ui_components.dropdown_menu
       ~key:("plugin-cm-" ^ string_of_int epoch)
       ~target:(Menu_at (request.menu_x, request.menu_y))
       ~min_width:180
       ~accessibility_identifier:"plugin-context-menu"
       ~on_dismiss:(fun () -> Plugin_host.dismiss_context_menu ~epoch)
       entries)

let context_menu_overlay ctx =
  let menu_s = Plugin_host.context_menu_value ctx.Lui_ui.ui_scheduler in
  keyed
    ~source:(reactive (fun active -> Option.to_list active) menu_s)
    ~key:(fun (menu : Plugin_host.active_context_menu) -> menu.menu_epoch)
    ~cmp:Int.compare
    ~mount:(fun entry -> context_menu_view (Signal.get entry))

let overlay ?top_inset ctx =
  Logseq_el.fragment
    [ popup_overlay ?top_inset ctx
    ; context_menu_overlay ctx ]
