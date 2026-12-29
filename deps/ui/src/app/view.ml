module Sidebar = Installed_plugins.Sidebar
(* Root view: shell + current route page. The view builds once; model
   changes flow through signal-driven props and reactive children. *)

open Lui_elements

let () =
  Ui_components.before_modal_mount := (fun () ->
    Properties_state.close_transient_view_overlays ();
    Editor_actions.blur_commit ())

let with_shell shell _context model_source _send : t =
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
  Settings_state.bind_journal_format ctx model_source;
  Editor_state.bind_edit_markup ctx.ui_scope model_source;
  Rtc_flows.bind_editor_presence ctx model_source;
  ignore (Outline_viewport_state.ensure ctx model_source);
  (Ui_parts.string_prop Lui_protocol.FontFamily
     ~value:(reactive (fun _ ->
       Settings_state.application_font_family ~apple:(Lui_ui.host ctx = Lui_protocol.SwiftUIHost) ())
       (Settings_state.signal ()))
     (Ui_components.with_props
        [
          Ui_components.Prop.foreground Ui_theme.application_foreground;
          Ui_components.Prop.background
            "var(--lx-gray-01, var(--ls-primary-background-color, hsl(var(--background))))";
          Ui_components.Prop.font_size "var(--ls-page-text-size)";
          Ui_components.Prop.font_weight Ui_theme.typography.weight_regular;
          Ui_components.Prop.line_height "var(--lx-line-height)";
        ]
        (shell model_source))))

let view context model send = with_shell Chrome.shell context model send

let settings context model send =
  let shell ms =
    Lui_elements.scoped (fun ctx ->
      Dialogs_state.ensure ctx;
      ignore (Sidebar.ensure ms);
      Ui_components.with_props [Ui_components.Prop.height_viewport 1.]
        (stack ~key:"settings-window"
           [ reactive ~equal:(fun (a : Model.t) b -> a.phase = b.phase)
               (fun (m : Model.t) -> match m.phase with
                | Booting | Ready -> Settings_page.window ms
                | Failed message -> text ~value:message []) ms
           ; Chrome.overlays ms ]))
  in
  with_shell shell context model send

let quick_capture context model send =
  let shell model_source =
    Lui_elements.scoped (fun ctx ->
      Dialogs_state.ensure ctx;
      Ui_components.with_props [ Ui_components.Prop.height_viewport 1. ]
        (stack ~key:"quick-capture-window"
           [ if_ ~test:(reactive (fun (state : Dialogs_state.t) ->
               List.mem "quick-add" state.dialogs) (Dialogs_state.signal ()))
               (Quick_add_view.body ~in_window:true model_source)
           ; Chrome.overlays ~quick_capture:true model_source ]))
  in
  with_shell shell context model send
