(* Native cmdk host — thin shell over the shared Cmdk_host_core,
   supplying the native env: OCaml/regexp primitives, the portable
   theme backend, and the Ui_services keydown extraction (the host
   injects queryTextSelected into the event detail). *)

module Svs = Cmdk_services

let js_random () = Random.float 1.

(* native str_normalize is documented as identity (no ICU) *)
let str_normalize (s : string) = s

let url_pattern = Regexp.compile Svs.url_pattern
let first_url text =
  Option.bind (Regexp.exec url_pattern text) (fun result -> result.groups.(0))

(* Js.Promise -> Ui_task — native Promise.error is already exn *)
let task_of (p : 'a Js.Promise.t) : 'a Ui_task.t =
  Ui_task.create (fun ~resolve ~reject ->
      ignore
        (Js.Promise.catch
           (fun e ->
             reject e;
             Js.Promise.resolve ())
           (Js.Promise.then_
              (fun v ->
                resolve v;
                Js.Promise.resolve ())
              p)))

let display_theme_mode () =
  match Ui_services.theme_mode () with
  | "system" -> if Ui_services.theme_prefers_dark () then "dark" else "light"
  | mode -> mode

let installed_themes () =
  List.map
    (fun (info : Theme_host.info) ->
      Wire.Map
        [ Wire.Keyword "name", Wire.String info.name
        ; Wire.Keyword "pid", Wire.String info.id
        ; Wire.Keyword "mode", Wire.String (display_theme_mode ())
        ; Wire.Keyword "url", Wire.String ("portable:" ^ info.id) ])
    (Theme_host.list ())

let selected_theme_url () =
  Option.map (fun id -> "portable:" ^ id) (Ui_theme.active_theme_id ())

let select_theme theme =
  match Wire.get theme "url" with
  | Some Wire.Nil ->
      Theme_host.clear ();
      Ui_services.storage_remove "ui/custom-theme";
      Option.iter
        (fun mode ->
          Settings_view.apply_theme_dom mode;
          Ui_services.theme_set_pref mode)
        (Wire.map_get_string theme "mode")
  | Some (Wire.String url) when String.starts_with ~prefix:"portable:" url ->
      ignore (Theme_host.activate (String.sub url 9 (String.length url - 9)))
  | _ -> Plugin_host.report_unavailable "selectTheme"

let install_keydown scope key_handler =
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "keydown"
    (fun ev ->
      let a =
        key_handler
          { Svs.key = (match ev.Ui_services.key with Some k -> k | None -> "")
          ; meta = ev.Ui_services.meta
          ; ctrl = ev.Ui_services.ctrl; shift = ev.Ui_services.shift
          ; alt = ev.Ui_services.alt
          ; composing = ev.Ui_services.composing
              || ev.Ui_services.key = Some "Process"
          ; query_text_selected = ev.Ui_services.detail "queryTextSelected" = Some "true" }
      in
      if a.Svs.prevent then ev.Ui_services.prevent_default ();
      if a.Svs.stop then ev.Ui_services.stop_propagation ())

let env : Cmdk_host_core.env =
  { random = js_random
  ; normalize = str_normalize
  ; first_url
  ; publishing = Platform.publishing
  ; is_mac = Platform.is_mac
  ; dev_build = (fun () -> Platform.dev_build)
  ; console_error = (fun label e -> Platform.console_error (label, e))
  ; task_of
  ; commands_desktop = true
  ; installed_themes
  ; selected_theme_url
  ; select_theme
  ; install_keydown
  ; editor_command =
      (function
        | "window/close" -> Host.request_window_close ()
        | command -> Editor_keys.dispatch_command command)
  ; cycle_todo = List.iter Editor_commands.cycle_todo
  ; sidebar_scroller_selector = ".cp__right-sidebar-scrollable"
  }

let services = Cmdk_host_core.services_with_env env
