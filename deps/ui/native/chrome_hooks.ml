(* Installs the shared chrome's native-host hooks at startup: the pdf
   container leading the panes row, the metrics panel trailing it, the
   performance bar below the row, and the locale document refresh.
   The shared chrome (src/shell/chrome.ml) is the single implementation
   for web and native; these hooks keep the native-only leaf modules out
   of the web compilation. *)
open Lui_elements

let performance_bar_height = 29

(* hidden by default — the cmdk "(Dev) Toggle performance debug bar"
   command flips the storage flag; any model update re-evaluates this *)
let performance_bar () =
  reactive
    (fun (_m : Model.t) ->
      match Ui_services.storage_get "dev-performance-bar" with
      | Some "true" | Some "1" ->
          column ~key:"native-performance-bar" ~accessibility_identifier:"native-performance-bar"
            ~height:performance_bar_height ~min_height:performance_bar_height ~gap:0 ~cross:`stretch
            ~background:"var(--ls-primary-background-color)"
            [ box ~key:"performance-rule" ~height:1 ~background:"var(--lx-gray-05, var(--ls-border-color))" []
            ; Ui_components.native_performance
                ~label:(I18n.t "profiler.native/metrics-dialog-label")
                ~unavailable:(I18n.t "profiler.native/fps-unavailable-label")
                ~idle:(I18n.t "profiler.native/fps-idle-label")
                ~measuring:(I18n.t "profiler.native/fps-measuring-label")
                ~format_fps:(I18n.t1 "profiler.native/fps-label") () ]
      | _ -> box ~key:"native-performance-bar-off" ~height:0 ~display:`none [])
    (Runtime.model_signal ())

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

let install () =
  Chrome.native_inset_clearance := inset_clearance;
  Chrome.native_pane_prefix := pdf_container;
  Chrome.native_pane_suffix := (fun () -> Host_metrics.panel ());
  Chrome.native_shell_bottom := performance_bar;
  Chrome.install_document_refresh := (fun refresh ->
    let refresh () = Menu_commands.refresh_labels (); refresh (); Runtime.flush () in
    Platform_native.document_refresh := Some refresh)
