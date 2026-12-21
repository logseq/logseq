(* Installs the shared chrome's native-host hooks at startup: the pdf
   container leading the panes row, the metrics panel trailing it, the
   performance bar below the row, and the locale document refresh.
   The shared chrome (src/shell/chrome.ml) is the single implementation
   for web and native; these hooks keep the native-only leaf modules out
   of the web compilation. *)
open Lui_elements

let performance_bar_height = 29

(* FPS presentation telemetry is Metal-only; on hosts without it the
   bar can only render the meaningless "n/a FPS" residue, so hide the
   strip — reactively: Unavailable is the initial sample on every host,
   and Metal transitions out of it once the first frame measures. *)
let performance_bar () =
  Lui_elements.custom (fun ctx parent ->
    match Ui_services.native_performance () with
    | None ->
        Lui_elements.mount ctx ?parent
          (box ~key:"native-performance-bar-off" ~display:`none [])
    | Some service ->
        let sample = Signal.state ctx.Lui_ui.ui_scheduler (service.current ()) in
        let cancel =
          service.subscribe (fun value ->
            Signal.set sample value;
            Ui_services.request_flush ())
        in
        Signal.on_dispose ctx.Lui_ui.ui_scope cancel;
        let visible (value : Ui_services.native_performance_sample) =
          match value.Ui_services.fps with
          | Ui_services.Unavailable -> false
          | Ui_services.Idle | Ui_services.Measuring | Ui_services.Measured _ -> true
        in
        let height_prop value = if visible value then performance_bar_height else 0 in
        Lui_elements.mount ctx ?parent
          (Ui_parts.int_prop Lui_protocol.HeightValue
            ~value_signal:(Signal.map height_prop (Signal.value sample))
          (Ui_parts.int_prop Lui_protocol.MinHeight
            ~value_signal:(Signal.map height_prop (Signal.value sample))
          (column ~key:"native-performance-bar" ~accessibility_identifier:"native-performance-bar"
             ~gap:0 ~cross:`stretch
             ~background:"var(--ls-primary-background-color)"
             [if_ ~test:(reactive visible (Signal.value sample))
                (column ~key:"native-performance-content" ~gap:0
                   [box ~key:"performance-rule" ~height:1 ~background:"var(--lx-gray-05, var(--ls-border-color))" [];
                    Ui_components.native_performance
                      ~label:(I18n.t "profiler.native/metrics-dialog-label")
                      ~unavailable:(I18n.t "profiler.native/fps-unavailable-label")
                      ~idle:(I18n.t "profiler.native/fps-idle-label")
                      ~measuring:(I18n.t "profiler.native/fps-measuring-label")
                      ~format_fps:(I18n.t1 "profiler.native/fps-label") ()])]))))

let pdf_container () =
  Lui_elements.scoped (fun context ->
    let inset = Host.titlebar_left_signal
      ~scheduler:context.Lui_ui.ui_scheduler ~scope:context.Lui_ui.ui_scope in
    let toolbar_left =
      Logseq_el.own context (Signal.map (fun left -> left + 96) inset) in
    Pdf.container_el ~key:"asc" ~id:"app-single-container" ~toolbar_left)

let inset_clearance inner =
  Lui_elements.scoped (fun ctx ->
    let inset = Host.titlebar_left_signal
      ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope in
    Ui_parts.int_prop Lui_protocol.MarginLeft ~value_signal:inset inner)

(* Keep search fixed while a docked sidebar pushes the workspace strip to
   the content edge. The static leading chrome is 80 logical points: 16 of
   horizontal padding, the 32-point menu reservation, and the 32-point
   search button. *)
let tab_strip_spacer ms =
  Lui_elements.scoped (fun ctx ->
    let st = Sidebar_state.ensure ms in
    let inset = Host.titlebar_left_signal
      ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope in
    let reserved (m : Model.t) inset left_width viewport =
      if Sidebar_state.left_docked m.Model.left_sidebar_open viewport then
        max 0 (Float.to_int (Float.round
          (left_width -. Float.of_int inset -. 80.)))
      else 0
    in
    Ui_parts.int_prop Lui_protocol.MinWidth
      ~value:(reactive reserved ms inset
        (Signal.value st.Sidebar_state.left_width)
        (Signal.value st.Sidebar_state.viewport_w))
      (box ~key:"ws-dock-spacer" ~shrink:0. ~height:1 []))

let install () =
  Chrome.native_inset_clearance := inset_clearance;
  Chrome.native_tab_strip_spacer := tab_strip_spacer;
  Chrome.native_pane_prefix := pdf_container;
  Chrome.native_pane_suffix := (fun () -> Host_metrics.panel ());
  Chrome.native_shell_bottom := performance_bar;
  Chrome.install_document_refresh := (fun ~scope refresh ->
    let refresh () = Menu_commands.refresh_labels (); refresh (); Runtime.flush () in
    Platform_native.document_refresh := Some refresh;
    (* the mounted interface owns its refresh handler — when the document
       unmounts the handler must not keep targeting a dead revision signal,
       and a later document must be free to install its own *)
    Signal.on_dispose scope (fun () ->
      match !Platform_native.document_refresh with
      | Some current when current == refresh -> Platform_native.document_refresh := None
      | _ -> ()))
