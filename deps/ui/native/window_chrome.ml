open Lui_elements

type control = Minimize | Maximize | Close
type layout = { left : control list; right : control list }
type action = Minimize_window | Toggle_maximize
type state = { maximized : bool; fullscreen : bool }

type metrics = { width : int; height : int; gap : int; margin : int }

let settings_layout layout =
  { left = List.filter (( = ) Close) layout.left;
    right = List.filter (( = ) Close) layout.right }

type config = {
  metrics : metrics;
  close_only : bool;
  mutable layout : layout;
  dispatch : action -> unit;
  mutable state : state;
  mutable updates : (layout -> state -> unit) list;
}

let config = ref None

let group_width metrics count =
  count * metrics.width + (count - 1) * metrics.gap

let update_insets config =
  let width buttons =
    match buttons with
    | [] -> 0.
    | _ when config.state.fullscreen -> 0.
    | _ -> float (config.metrics.margin + group_width config.metrics (List.length buttons)
                   + config.metrics.gap) in
  Host.set_titlebar_left (width config.layout.left);
  Host.set_titlebar_right (width config.layout.right)

let install ~metrics ~close_only ~layout ~dispatch state =
  let layout = if close_only then settings_layout layout else layout in
  let installed = { metrics; close_only; layout; dispatch; state; updates = [] } in
  config := Some installed;
  update_insets installed

let set_state state =
  Option.iter (fun config ->
    if config.state <> state then begin
      config.state <- state;
      update_insets config;
      List.iter (fun update -> update config.layout state) config.updates
    end) !config

let set_layout layout =
  Option.iter (fun config ->
    let layout = if config.close_only then settings_layout layout else layout in
    if config.layout <> layout then begin
      config.layout <- layout;
      update_insets config;
      List.iter (fun update -> update layout config.state) config.updates
    end) !config

let view ~height =
  match !config with
  | None -> []
  | Some config ->
    let metrics = config.metrics in
    (* Separate overlays keep the application toolbar in the hit-test path. *)
    let group key edge side =
      scoped (fun ctx ->
          let scheduler = ctx.Lui_ui.ui_scheduler in
          let current = Signal.state scheduler config.state in
          let buttons = Signal.state scheduler (side config.layout) in
          let update layout state =
            Signal.set current state;
            Signal.set buttons (side layout) in
          config.updates <- update :: config.updates;
          Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
            config.updates <- List.filter (fun registered -> registered != update) config.updates);
          let state = Signal.value current in
          let control role =
            let key, face, label, press = match role with
              | Minimize -> "minimize", (fun _ -> "window-control-minimize"),
                            (fun _ -> "window/minimize"), (fun () -> config.dispatch Minimize_window)
              | Maximize -> "maximize", (fun s ->
                              if s.maximized then "window-control-restore" else "window-control-maximize"),
                            (fun s -> if s.maximized then "window/restore" else "window/maximize"),
                            (fun () -> config.dispatch Toggle_maximize)
              | Close -> "close", (fun _ -> "window-control-close"),
                         (fun _ -> "window/close"), Host.request_window_close in
            Ui_parts.string_prop Lui_protocol.AccessibilityLabel
              ~value:(reactive (fun s -> I18n.t (label s)) state)
              (button ~key ~accessibility_identifier:("window-" ^ key)
                ~text:"" ~width:metrics.width ~height:metrics.height ~padding:0
                ~style:(Slot_style.make ~hover_background:"transparent"
                          ~focus_shadow:"none" ())
                ~background:"transparent" ~border_width:0
                ~data_attrs:["data-window-control-face", "true"]
                ~tooltip:(reactive (fun s -> I18n.t (label s)) state)
                ~on_press:press
                [icon ~width:metrics.width ~height:metrics.height
                   ~name:(reactive (fun s -> `app (face s)) state) []])
          in
          if_ ~test:(reactive (fun state -> not state.fullscreen) state)
            (reactive ~equal:( = ) (function
              | [] -> Logseq_el.nothing
              | buttons ->
                  Ui_components.with_props
                    [ Ui_components.Prop.position `absolute
                    ; Ui_components.Prop.inset_top 0.
                    ; Ui_components.Prop.z_index 4
                    ; edge ]
                    (row ~key ~width:(group_width metrics (List.length buttons)) ~height ~gap:metrics.gap
                       ~cross:`center (List.map control buttons))) (Signal.value buttons)))
    in
    [group "left-controls" (Ui_components.Prop.inset_left (float metrics.margin)) (fun layout -> layout.left);
     group "right-controls" (Ui_components.Prop.inset_right (float metrics.margin)) (fun layout -> layout.right)]

let reserve_right header =
  match !config with
  | None -> header
  | Some _ ->
    scoped (fun ctx ->
      let inset = Host.titlebar_right_signal
        ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope in
      Ui_parts.int_prop Lui_protocol.PaddingRight ~value:(reactive Fun.id inset) header)
