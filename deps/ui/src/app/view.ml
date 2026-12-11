(* Root view: shell + current route page. The view builds once; model
   changes flow through signal-driven props and reactive children. *)

open Lui_elements

let font_family ~apple () =
  let font = Settings_state.current_editor_font () in
  Settings_state.editor_font_family ~apple
    (if font.fglobal then font.ftype else "default")

let view _context model_source _send : t =
 Lui_elements.scoped (fun ctx ->
  Runtime.model_source := Some model_source;
  Runtime.app_scheduler := Some ctx.Lui_ui.ui_scheduler;
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    match !Runtime.model_source with
    | Some source when source == model_source ->
        Runtime.model_source := None;
        Runtime.app_scheduler := None
    | _ -> ());
  Runtime.install_appearance_guard ~scope:ctx.Lui_ui.ui_state_scope;
  Settings_state.ensure ctx;
  Rtc_flows.bind_editor_presence ctx model_source;
  ignore (Outline_viewport_state.ensure ctx model_source);
  (Ui_parts.string_prop Lui_protocol.FontFamily
     ~value:(reactive (fun _ -> font_family ~apple:(Lui_ui.host ctx = Lui_protocol.SwiftUIHost) ()) (Settings_state.signal ()))
     (Ui_components.with_props
        [
          Ui_components.Prop.foreground Ui_theme.application_foreground;
          Ui_components.Prop.background
            "var(--lx-gray-01, var(--ls-primary-background-color, hsl(var(--background))))";
          Ui_components.Prop.font_size "var(--ls-page-text-size)";
          Ui_components.Prop.font_weight Ui_theme.typography.weight_regular;
          Ui_components.Prop.line_height "var(--lx-line-height)";
        ]
        (Chrome.shell model_source))))
