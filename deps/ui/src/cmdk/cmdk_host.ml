(* Web cmdk host — thin shell over the shared Cmdk_host_core, supplying
   the browser env: JS primitives, plugin-runtime themes, and the
   Web_dom keydown extraction (which needs keyCode and selection
   positions the portable event record does not carry). *)

module Svs = Cmdk_services
module D = Web_dom

external js_random : unit -> float = "random" [@@mel.scope "Math"]

(* String.prototype.normalize() — NFC *)
external str_normalize : string -> string = "normalize" [@@mel.send]

let url_pattern = Js.Re.fromString Svs.url_pattern
let first_url text =
  Option.bind (Js.Re.exec ~str:text url_pattern)
    (fun result -> Js.Nullable.toOption (Js.Re.captures result).(0))

(* Js.Promise -> Ui_task *)
let task_of (p : 'a Js.Promise.t) : 'a Ui_task.t =
  Ui_task.create (fun ~resolve ~reject ->
      ignore
        (Js.Promise.catch
           (fun e ->
             reject
               (Failure
                  (Option.value (Js.Json.stringifyAny e)
                     ~default:"worker invoke failed"));
             Js.Promise.resolve ())
           (Js.Promise.then_
              (fun v ->
                resolve v;
                Js.Promise.resolve ())
              p)))

let install_keydown scope key_handler =
  let add_document_listener name listener capture =
    D.add_document_listener name listener capture;
    Signal.on_dispose scope (fun () -> D.remove_document_listener name listener capture)
  in
  add_document_listener "keydown"
    (fun ev ->
      let key = D.ev_key ev in
      let query_text_selected = key = "c" &&
        Option.exists (fun target ->
          D.el_closest target ".cp__cmdk-search-input" <> None
          && D.el_selection_start target <> D.el_selection_end target)
          (D.ev_target ev) in
      let a =
        key_handler
          { Svs.key; meta = D.ev_meta ev
          ; ctrl = D.ev_ctrl ev; shift = D.ev_shift ev
          ; alt = D.ev_alt ev
          ; composing = D.ev_composing ev || D.ev_key_code ev = 229
              || key = "Process"
          ; query_text_selected }
      in
      if a.Svs.prevent then D.ev_prevent_default ev;
      if a.Svs.stop then D.ev_stop_propagation ev)
    true

let env : Cmdk_host_core.env =
  { random = js_random
  ; normalize = str_normalize
  ; first_url
  ; publishing = Ui_services.env_publishing
  ; is_mac = Ui_services.env_is_mac
  ; dev_build = (fun () -> Ui_services.env_dev_build ())
  ; console_error = (fun label e -> Ui_services.log_error (label, e))
  ; task_of
  ; commands_desktop = false
  ; installed_themes =
      (fun () ->
        List.map
          (fun theme -> Sdk_convert.wire_of_json (Sdk_json.of_js theme))
          !Plugin_host.installed_themes)
  ; selected_theme_url = (fun () -> !Plugin_host.selected_theme)
  ; select_theme =
      (fun theme ->
        Plugin_host.core_select_theme
          (Sdk_json.to_js (Sdk_convert.json_of_wire ~camel:false theme)))
  ; install_keydown
  ; editor_command = Editor_keys.dispatch_command
  ; cycle_todo = Editor_cmds.cycle_todos
  ; sidebar_scroller_selector = ".cp__right-sidebar-scrollable .sidebar-item-list"
  }

let services = Cmdk_host_core.services_with_env env
