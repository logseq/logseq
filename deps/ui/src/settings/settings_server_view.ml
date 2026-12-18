(* Desktop HTTP API/MCP server settings and chrome controls.
   Mirrors frontend/components/server.cljs and the MCP row in
   components/settings.cljs. The server implementation is supplied by the
   native host through Ui_services.desktop_server; browser builds render
   no desktop-only rows. *)

open Lui_elements

module T = I18n
module C = Settings_controls

let empty_patch : Ui_services.server_config_patch =
  { patch_host = None
  ; patch_port = None
  ; patch_tokens = None
  ; patch_autostart = None
  ; patch_mcp_enabled = None
  }

let server_service_state ctx : (Ui_services.desktop_server * Ui_services.server_state Signal.signal) option =
  match Ui_services.desktop_server () with
  | None -> None
  | Some service ->
      let state = Signal.state ctx.Lui_ui.ui_scheduler (service.Ui_services.server_get_state ()) in
      let cancel =
        service.Ui_services.server_subscribe (fun value -> Runtime.signal_set state value)
      in
      Signal.on_dispose ctx.Lui_ui.ui_scope cancel;
      Some (service, Signal.value state)

let notify_error error =
  Toast.error (I18n.sub (T.t "server/error-notification") [ error ])

let apply_result = function
  | Ok () -> true
  | Error error ->
      notify_error error;
      false

let running (state : Ui_services.server_state) = state.server_status = "running"

let status_label status =
  let key =
    match status with
    | "starting" -> "server.status/starting"
    | "running" -> "server.status/running"
    | "closing" -> "server.status/closing"
    | "closed" -> "server.status/closed"
    | "error" -> "server.status/error"
    | _ -> "server.status/stopped"
  in
  String.uppercase_ascii (T.t key)

(* Advanced pane feature switch. Electron requires an application restart
   because the header reads storage once; native state is live, so the
   indicator appears/disappears immediately while using the same storage key. *)
let http_server_row ctx =
  match server_service_state ctx with
  | None -> Logseq_el.nothing
  | Some (service, state) ->
      C.action_row ~key:"httpsrv" ~label:(T.t "server/title")
        ~actions:
          [ C.switch_el_signal ~key:"httpsrv-sw"
              ~on_signal:(reactive (fun (state : Ui_services.server_state) ->
                  state.server_feature_enabled) state)
              ~on_checked:(fun checked -> service.Ui_services.server_set_feature_enabled checked)
          ]
        ()

let set_mcp_enabled service state_signal checked =
  if checked then service.Ui_services.server_set_feature_enabled true;
  let result =
    service.Ui_services.server_set_config
      { empty_patch with patch_mcp_enabled = Some checked }
  in
  if apply_result result then
    match Signal.get state_signal with
    | state when running state -> ignore (service.Ui_services.server_restart ())
    | _ -> ()

let ai_pane ctx =
  match server_service_state ctx with
  | None -> box ~key:"pane-ai-off" ~display:`none []
  | Some (service, state) ->
      column ~key:"pane-ai" ~style_class:"panel-wrap" ~gap:16 ~padding:4
        ~min_width:0 ~max_width:600
        [ C.toggle_row_signal ~key:"mcp"
            ~label:(T.t "settings.ai/enable-mcp-server")
            ~detail:
              [ Ui_components.with_props [ Ui_components.Prop.opacity 0.75 ]
                  (text ~key:"mcp-d" ~grow:1. ~min_width:0 ~font_size:"0.875rem"
                     ~line_height:"1.25rem"
                     ~value:(T.t "settings.ai/enable-mcp-server-desc") [])
              ]
            ~on_signal:(reactive (fun (state : Ui_services.server_state) ->
                state.server_mcp_enabled) state)
            ~on_checked:(fun checked -> set_mcp_enabled service state checked)
            ()
        ]

let form_field ~key ~label input =
  column ~key ~gap:4 ~cross:`stretch ~min_width:0
    [ text ~key:(key ^ "-l") ~font_size:"0.875rem" ~font_weight:600 ~value:label []
    ; input
    ]

let validate_port text =
  match int_of_string_opt (String.trim text) with
  | Some port when port >= 1 && port <= 65535 -> Some port
  | _ -> None

let config_body (_ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
      match server_service_state ctx with
      | None -> box ~key:"server-config-off" []
      | Some (service, server_state) ->
          let initial = Signal.get server_state in
          let host_text = Signal.state ctx.Lui_ui.ui_scheduler initial.server_host in
          let port_text =
            Signal.state ctx.Lui_ui.ui_scheduler (string_of_int initial.server_port)
          in
          let autostart = Signal.state ctx.Lui_ui.ui_scheduler initial.server_autostart in
          let host_dirty = ref false in
          let port_dirty = ref false in
          let autostart_dirty = ref false in
          let reset () =
            let current = Signal.get server_state in
            Runtime.signal_set host_text current.server_host;
            Runtime.signal_set port_text (string_of_int current.server_port);
            Runtime.signal_set autostart current.server_autostart;
            host_dirty := false;
            port_dirty := false;
            autostart_dirty := false
          in
          let save () =
            let host = String.trim (Runtime.signal_get host_text) in
            match validate_port (Runtime.signal_get port_text) with
            | None -> Toast.error (T.t "ui/save-changes-error")
            | Some _ when host = "" -> Toast.error (T.t "ui/save-changes-error")
            | Some port ->
                let before = Signal.get server_state in
                let result =
                  service.Ui_services.server_set_config
                    { empty_patch with
                      patch_host = (if !host_dirty then Some host else None)
                    ; patch_port = (if !port_dirty then Some port else None)
                    ; patch_autostart =
                        (if !autostart_dirty then Some (Runtime.signal_get autostart) else None)
                    }
                in
                if apply_result result then begin
                  Dialogs_state.close_named "server-config";
                  if before.server_host <> host || before.server_port <> port then
                    ignore (service.Ui_services.server_restart ())
                end
          in
          column ~key:"server-config" ~gap:16 ~cross:`stretch ~min_width:420
            [ row ~key:"sc-hp" ~gap:12 ~cross:`end_
                [ box ~key:"sc-host-box" ~grow:1. ~min_width:0
                    [ form_field ~key:"sc-host" ~label:(T.t "ui/host")
                        (Ui_components.form_input ~key:"sc-host-in" ~height:34
                           ~style_class:"form-input"
                           ~text_signal:(Signal.value host_text)
                           ~on_input:(fun value ->
                             host_dirty := true;
                             Runtime.signal_set host_text value)
                           ~on_submit:(fun _ -> save ()) [])
                    ]
                ; box ~key:"sc-port-box" ~width:150
                    [ form_field ~key:"sc-port" ~label:(T.t "server.config/port-label")
                        (Ui_components.form_input ~key:"sc-port-in" ~height:34
                           ~style_class:"form-input"
                           ~text_signal:(Signal.value port_text)
                           ~on_input:(fun value ->
                             port_dirty := true;
                             Runtime.signal_set port_text value)
                           ~on_submit:(fun _ -> save ()) [])
                    ]
                ]
            ; row ~key:"sc-auto" ~gap:8 ~cross:`center
                [ Ui_components.checkbox ~key:"sc-auto-cb"
                    ~checked_signal:(Signal.value autostart)
                    ~on_toggle:(fun checked ->
                      autostart_dirty := true;
                      Runtime.signal_set autostart checked)
                    []
                ; text ~key:"sc-auto-l" ~font_weight:600
                    ~value:(T.t "server.config/auto-start-label") []
                ]
            ; row ~key:"sc-actions" ~gap:8 ~main:`end_ ~cross:`center
                [ Ui_components.button ~key:"sc-reset" ~variant:`outline ~size:`sm
                    ~text:(T.t "server.config/reset") ~on_press:(fun _ -> reset ()) []
                ; Ui_components.button ~key:"sc-save" ~variant:`primary ~size:`sm
                    ~text:(T.t "server.config/save-and-apply")
                    ~on_press:(fun _ -> save ()) []
                ]
            ])

type token_row =
  { token_row_id : int
  ; token_row_name : string
  ; token_row_value : string
  }

let rows_of_tokens tokens =
  List.mapi
    (fun index (token : Ui_services.server_token) ->
      { token_row_id = index
      ; token_row_name = token.server_token_name
      ; token_row_value = token.server_token_value
      })
    tokens

let patch_rows rows =
  List.map
    (fun row ->
      { Ui_services.server_token_name = row.token_row_name
      ; server_token_value = row.token_row_value
      })
    rows

let tokens_body (_ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
      match server_service_state ctx with
      | None -> box ~key:"server-tokens-off" []
      | Some (service, server_state) ->
          let rows =
            Signal.state ctx.Lui_ui.ui_scheduler
              (rows_of_tokens (Signal.get server_state).server_tokens)
          in
          let next_id = ref (List.length (Runtime.signal_get rows)) in
          let update_row id f =
            Runtime.signal_set rows
              (List.map
                 (fun row -> if row.token_row_id = id then f row else row)
                 (Runtime.signal_get rows))
          in
          let remove_row id =
            Runtime.signal_set rows
              (List.filter
                 (fun row -> row.token_row_id <> id)
                 (Runtime.signal_get rows))
          in
          let row_view row_signal =
            let initial = Signal.get row_signal in
            let id = initial.token_row_id in
            row ~key:("token-" ^ string_of_int id) ~gap:8 ~cross:`center
              [ Ui_components.form_input ~key:"token-name" ~width:150 ~height:34
                  ~style_class:"form-input"
                  ~placeholder:(T.t "server.token/name-placeholder")
                  ~text_signal:(reactive (fun row -> row.token_row_name) row_signal)
                  ~on_input:(fun value ->
                    update_row id (fun row -> { row with token_row_name = value }))
                  []
              ; Ui_components.form_input ~key:"token-value" ~grow:1. ~height:34
                  ~style_class:"form-input"
                  ~placeholder:(T.t "server.token/value-placeholder")
                  ~text_signal:(reactive (fun row -> row.token_row_value) row_signal)
                  ~on_input:(fun value ->
                    update_row id (fun row -> { row with token_row_value = value }))
                  []
              ; Ui_components.icon_button ~key:"token-regen" ~variant:`ghost ~size:`icon
                  ~icon:(`app "refresh") ~label:(T.t "server.token/regenerate-value")
                  ~tooltip:(T.t "server.token/regenerate-value")
                  ~on_press:(fun _ ->
                    update_row id (fun row ->
                        { row with token_row_value = Ui_services.env_random_uuid () }))
                  []
              ; Ui_components.icon_button ~key:"token-delete" ~variant:`ghost ~size:`icon
                  ~icon:(`app "trash-x") ~label:(T.t "ui/delete")
                  ~on_press:(fun _ -> remove_row id) []
              ]
          in
          let save () =
            let result =
              service.Ui_services.server_set_config
                { empty_patch with
                  patch_tokens = Some (patch_rows (Runtime.signal_get rows))
                }
            in
            if apply_result result then begin
              Toast.success (T.t "server.token/update-success");
              Dialogs_state.close_named "server-tokens"
            end
          in
          column ~key:"server-tokens" ~gap:14 ~cross:`stretch ~min_width:520
            [ column ~key:"st-rows" ~gap:8 ~cross:`stretch
                [ keyed ~source:(Signal.value rows)
                    ~key:(fun row -> row.token_row_id)
                    ~cmp:Int.compare ~mount:row_view
                ]
            ; row ~key:"st-actions" ~gap:8 ~main:`end_ ~cross:`center
                [ Ui_components.button ~key:"st-add" ~variant:`outline ~size:`sm
                    ~text:(T.t "server.token/add-new")
                    ~on_press:(fun _ ->
                      let id = !next_id in
                      incr next_id;
                      Runtime.signal_set rows
                        (Runtime.signal_get rows
                         @ [ { token_row_id = id; token_row_name = ""; token_row_value = "" } ]))
                    []
                ; Ui_components.button ~key:"st-save" ~variant:`primary ~size:`sm
                    ~text:(T.t "ui/save") ~on_press:(fun _ -> save ()) []
                ]
            ])

let menu_separator ~key = Menu_item.separator ~mv:4 ~mh:(-4) ~key ()

let server_menu_item ~key ~icon_name ~label on_click =
  Menu_item.el ~key ~label ~icon:(`app icon_name) ~on_click ()

let server_menu ~service ~(state : Ui_services.server_state) close =
  let href = "http://" ^ state.server_host ^ ":" ^ string_of_int state.server_port in
  column ~key:"server-menu" ~gap:0 ~cross:`stretch ~min_width:230
    [ box ~key:"sm-status" ~padding_horizontal:12 ~padding_vertical:8
        [ if running state then
            column ~key:"sm-links" ~gap:4 ~cross:`stretch
              [ row ~key:"sm-url" ~gap:4 ~cross:`center
                  [ link ~key:"sm-link" ~url:href ~text:href
                      ~style_class:"font-mono" []
                  ; icon ~key:"sm-ext" ~name:(`app "external-link") ~point_size:12 []
                  ]
              ; if state.server_mcp_enabled then
                  row ~key:"sm-mcp" ~gap:4 ~cross:`center
                    [ text ~key:"sm-mcp-url" ~font_size:"0.75rem" ~style_class:"font-mono"
                        ~value:(href ^ "/mcp")
                        ~on_press:(fun _ ->
                          Ui_services.clipboard_copy (href ^ "/mcp");
                          Toast.success (T.t "server/mcp-url-copied"))
                        []
                    ; icon ~key:"sm-copy" ~name:(`app "copy") ~point_size:12 []
                    ]
                else Logseq_el.nothing
              ]
          else
            Ui_components.with_props [ Ui_components.Prop.opacity 0.7 ]
              (text ~key:"sm-state" ~font_size:"0.875rem"
                 ~value:(status_label state.server_status) [])
        ]
    ; menu_separator ~key:"sm-sep"
    ; (if running state then
         server_menu_item ~key:"sm-stop" ~icon_name:"player-stop"
           ~label:(T.t "server/stop") (fun () ->
             close ();
             ignore (service.Ui_services.server_stop ()))
       else
         server_menu_item ~key:"sm-start" ~icon_name:"player-play"
           ~label:(T.t "server/start") (fun () ->
             close ();
             ignore (service.Ui_services.server_restart ())))
    ; server_menu_item ~key:"sm-tokens" ~icon_name:"key"
        ~label:(T.t "server.token/title") (fun () ->
          close ();
          Dialogs_state.open_ "server-tokens")
    ; server_menu_item ~key:"sm-config" ~icon_name:"server-cog"
        ~label:(T.t "server.config/title") (fun () ->
          close ();
          Dialogs_state.open_ "server-config")
    ]

let server_indicator () : t =
  Lui_elements.scoped (fun ctx ->
      match server_service_state ctx with
      | None -> box ~key:"server-indicator-off" ~display:`none []
      | Some (service, state) ->
          let open_ = Signal.state ctx.Lui_ui.ui_scheduler false in
          let close () = Runtime.signal_set open_ false in
          if_ ~test:(reactive (fun (state : Ui_services.server_state) ->
              state.server_feature_enabled) state)
            (box ~key:"server-indicator"
            [ Ui_components.chrome_button
                (Ui_components.icon_button ~key:"server-indicator-btn" ~variant:`ghost
                   ~size:`icon ~width:32 ~height:32
                   ~accessibility_identifier:"server-indicator"
                   ~label:(T.t "server/title")
                   ~icon:(`app "api")
                   ~icon_signal:
                     (reactive (fun (state : Ui_services.server_state) ->
                          if running state then `app "api" else `app "api-off") state)
                   ~data_attrs:
                     (reactive
                        (fun is_open state ->
                          [ ("aria-haspopup", "menu")
                          ; ("aria-expanded", string_of_bool is_open)
                          ; ("data-server-status", state.Ui_services.server_status)
                          ])
                        (Signal.value open_) state)
                   ~on_press:(fun _ ->
                     Runtime.signal_set open_ (not (Runtime.signal_get open_)))
                   [])
            ; if_ ~test:(Signal.value open_)
                (Ui_components.popover_card ~key:"server-menu-card" ~anchor:`below
                   ~anchor_alignment:`end_ ~on_dismiss:(fun _ -> close ())
                   [ reactive
                       (fun (state : Ui_services.server_state) ->
                         server_menu ~service ~state close)
                       state
                   ])
            ]))
