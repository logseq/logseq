(* Settings page (#/settings) and settings dialog shared panel.
   Mirrors components/settings.cljs `settings` defc: nav aside + article
   with .panel-wrap.is-<tab> panes. State lives in Settings_state;
   theme/language helpers in Settings_view; shared controls (rows,
   switches, kbd, buttons) in Settings_controls. *)

open Lui_elements
open Promise_ext

module T = I18n
module S = Settings_state
module V = Settings_view
module C = Settings_controls
module A = Settings_appearance
module N = Settings_navigation

let version = Version.app

(* config.edn-backed toggle row — folds the (config_bool, config_toggle)
   pair every config toggle repeats *)
let cfg_row ~key ~label ?label_extra ?detail ?density ?binding_hint ~cfg
    ~default () =
  C.toggle_row ~key ~label ?label_extra ?detail ?density ?binding_hint
    ~on:(S.config_bool cfg ~default)
    ~on_checked:(fun checked -> S.config_set_bool cfg checked)
    ()

(* localStorage-backed toggle row *)
let storage_row ~key ~label ?label_extra ?detail ?density ?binding_hint ~key_
    ~default ~on_checked () =
  C.toggle_row ~key ~label ?label_extra ?detail ?density ?binding_hint
    ~on:(S.storage_bool key_ ~default) ~on_checked ()

let shortcut_hint ~key id = Settings_shortcuts.shortcut_hint ~key id

(* show-brackets and wide-mode appear in both the editor pane and the
   appearance popup — same row spec, different DOM key *)
let brackets_row ~key ?density () =
  cfg_row ~key ?density ~label:(T.t "settings.editor/show-brackets")
    ~binding_hint:(shortcut_hint ~key:(key ^ "-ks") "ui/toggle-brackets")
    ~cfg:"ui/show-brackets?" ~default:true ()

let wide_mode_row ~key ?density () =
  storage_row ~key ?density ~label:(T.t "settings.editor/wide-mode")
    ~binding_hint:(shortcut_hint ~key:(key ^ "-ks") "ui/toggle-wide-mode")
    ~key_:"wide-mode" ~default:false ~on_checked:S.set_wide_mode ()

(* ---- general pane ---- *)

let revision = "dev" (* logseq.common.version/REVISION — goog-define default *)

type updater = { automatic : bool; check : unit -> unit; set_auto : bool -> unit }
let updater = ref None
let install_updater ~automatic ~check ~set_auto =
  updater := Some { automatic; check; set_auto }

let version_row () =
  C.action_row ~key:"ver" ~label:(T.t "settings.general/current-version")
    ~actions:[row ~key:"ver-i" ~style_class:"ls-ver-wrap" ~cross:`center ~gap:12 ~flex_wrap:`wrap
      ([text ~key:"ver-v" ~font_size:"0.875rem" ~style_class:"ls-ver-text" ~value:version []]
       @ (match !updater with
          | None -> []
          | Some service ->
              [Ui_components.button ~key:"check-updates" ~variant:`outline ~size:`sm
                 ~text:(T.t "settings.general/check-for-updates")
                 ~on_press:(fun _ -> service.check ()) []])
       @ [Ui_components.faded_link ~key:"ver-cl"
            ~url:"https://docs.logseq.com/#/page/changelog"
            ~text:(T.t "settings.general/changelog") ()])] ()

let language_row ctx =
  let lang_label =
    Signal.state ctx.Lui_ui.ui_scheduler
      (V.lang_label_for (V.current_lang ()))
  in
  C.action_row ~key:"lang"
    ~label:(T.t "settings.general/language")
    ~actions:
      [ V.lang_trigger ~ctx ~key:"lang-sel" ~height:C.field_height
          ~st:lang_label
      ]
    ()

let panel ~key ?(style_class = "panel-wrap") ?margin_bottom children =
  C.group ~key ~style_class ?margin_bottom ~dividers:false ~gap:14 children

let file_row ~key ~label ~button file =
  C.action_row ~key ~label
    ~actions:[Ui_components.button ~key:(key ^ "-open") ~variant:`outline ~size:`sm
       ~text:button ~on_press:(fun _ ->
         Dialogs_state.close_named "settings";
         !S.open_file file) []] ()

let titlebar = ref None
let install_titlebar ~get ~set = titlebar := Some (get, set)

type cli_platform = Macos | Linux | Windows

type cli_install_result =
  [ `Installed of string
  | `Bundle_missing
  | `App_translocated
  | `Conflict of string
  | `Write_failed of string ]

type cli_installer = {
  platform : cli_platform;
  install : unit -> cli_install_result;
}

type cli_feedback_kind = Cli_success | Cli_error

let cli_installer : cli_installer option ref = ref None
let install_cli service = cli_installer := Some service

let general_pane ctx =
  column ~key:"pane-general" ~style_class:"panel-wrap" ~gap:18 ~min_width:0
    [ C.group ~key:"about" ([version_row (); language_row ctx] @
        match !titlebar with
        | None -> []
        | Some (get, set) ->
            [C.toggle_row ~key:"native-titlebar" ~label:(T.t "settings.general/native-titlebar")
               ~detail:[Ui_components.form_desc ~key:"native-titlebar-detail"
                 ~value:(T.t "settings.general/native-titlebar-new-windows")]
               ~on:(get ()) ~on_checked:(fun on -> set on; S.poke ()) ()])
    ; A.group ~shortcut_hint ~compact:false ctx
    ; C.group ~key:"typography" [A.editor_font_row ()]
    ; C.group ~key:"configuration"
      [ file_row ~key:"cfg" ~label:(T.t "settings.general/custom-configuration")
          ~button:(T.t "settings.general/edit-config-edn") `Config
      ; file_row ~key:"css" ~label:(T.t "settings.general/custom-theme")
          ~button:(T.t "settings.general/edit-custom-css") `Css ] ]

(* ---- editor pane ---- *)

let journal_formatters =
  [ "do MMM yyyy"; "do MMMM yyyy"; "MMM do, yyyy"; "MMMM do, yyyy"
  ; "E, dd-MM-yyyy"; "E, dd.MM.yyyy"; "E, MM/dd/yyyy"; "E, yyyy/MM/dd"
  ; "EEE, dd-MM-yyyy"; "EEE, dd.MM.yyyy"; "EEE, MM/dd/yyyy"
  ; "EEE, yyyy/MM/dd"; "EEEE, dd-MM-yyyy"; "EEEE, dd.MM.yyyy"
  ; "EEEE, MM/dd/yyyy"; "EEEE, yyyy/MM/dd"; "dd-MM-yyyy"; "MM/dd/yyyy"
  ; "MM-dd-yyyy"; "MM_dd_yyyy"; "yyyy/MM/dd"; "yyyy-MM-dd"
  ; "yyyy-MM-dd EEE"; "yyyy-MM-dd EEEE"; "yyyy_MM_dd"; "yyyyMMdd"
  ; {js|yyyy年MM月dd日|js} ]

(* the cljs native <select> becomes a LUI select + anchored
   dropdown_menu, same shape as Settings_view.lang_trigger *)
let dfmt_menu_st : bool Signal.state option ref = ref None

let dfmt_menu_state ctx =
  match !dfmt_menu_st with
  | Some s -> s
  | None ->
      let s = Signal.state ctx.Lui_ui.ui_scheduler false in
      dfmt_menu_st := Some s;
      s

let dfmt_menu ~scope ~key mst options current =
  Ui_components.menu_card ~key:("dfmt-m-" ^ key) ~max_height:288
    ~anchor:`below ~anchor_alignment:`start
    ~cls:"ls-select-content"
    ~on_dismiss:(fun _ -> V.lang_menu_close mst)
    (List.mapi
       (fun i fmt ->
         Ui_components.dropdown_menu_item ~key:(Printf.sprintf "dfmt-mi-%d" i)
           ~text:fmt ~selection_placement:`leading ~min_height:32
           ~selected:(fmt = current)
           ~on_press:(fun _ ->
             let settings_current = S.capture_context () in
             let active () =
               Ui_effect.alive scope && settings_current ()
             in
             if fmt <> current && String.trim fmt <> "" && not (S.value ()).date_format_saving then
               ignore
                 ((let* saved = S.set_date_format fmt in
                   if saved && active () then begin
                     Toast.success (T.t "settings.general/refresh-required-feedback");
                     Dialogs_state.close_all ()
                   end;
                   Js.Promise.resolve ())
                  |> Js.Promise.catch (fun _ ->
                      if active () then Toast.error (T.t "ui/save-changes-error");
                      Js.Promise.resolve ()));
             V.lang_menu_close mst)
           [])
       options)

let date_format_row ctx =
  let current = (S.value ()).S.date_format in
  let options =
    List.sort_uniq String.compare (current :: journal_formatters)
  in
  let mst = dfmt_menu_state ctx in
  Ui_components.form_row ~key:"dfmt"
    ~label:
      (Ui_components.form_label ~key:"dfmt-l"
         ~text:(T.t "settings.editor/custom-date-format") ())
    ~control:
      (column ~key:"dfmt-w" ~max_width:320 ~cross:`stretch
         [ V.select_trigger ~key:"dfmt-s" ~label:(T.t "settings.editor/custom-date-format")
             ~width:C.field_width ~text:current ~opened:mst
             ~disabled:(reactive (fun (s : S.t) ->
               s.journal_uuid = None || s.date_format_saving) (S.signal ())) ()
         ; reactive ~equal:( == ) (fun open_ ->
             if open_ then dfmt_menu ~scope:ctx.ui_scope ~key:"dfmt" mst options current
             else spacer ~key:"dfmt-m-x" [])
             (Signal.value mst)
         ])
    ()

let toggle_detail ~key label = Ui_components.form_desc ~key ~value:(T.t label)

let editor_pane ctx =
  panel ~key:"pane-editor"
    [ date_format_row ctx
    ; brackets_row ~key:"brackets" ()
    ; wide_mode_row ~key:"wide" ()
    ; cfg_row ~key:"outdent"
        ~label:(T.t "settings.editor/preferred-outdenting")
        ~label_extra:
          [ C.info_icon ~key:"outdent-i" ~title:(T.t "settings.editor/preferred-outdenting-tip") ]
        ~cfg:"editor/logical-outdenting?" ~default:false ()
    ; cfg_row ~key:"fullb"
        ~label:(T.t "settings.editor/show-full-blocks")
        ~cfg:"ui/show-full-blocks?" ~default:false ()
    ; cfg_row ~key:"long-form-bullets"
        ~label:(T.t "settings.editor/show-long-form-bullets")
        ~cfg:"ui/show-long-form-bullets?" ~default:false ()
    ; C.toggle_row ~key:"task-history"
        ~label:(T.t "settings.editor/show-task-history")
        ~detail:[toggle_detail ~key:"task-history-desc" "settings.editor/show-task-history-desc"]
        ~on:(S.config_bool "ui/show-task-history?" ~default:false)
        ~on_checked:(S.config_set_bool "ui/show-task-history?")
        ()
    ; cfg_row ~key:"pasting"
        ~label:(T.t "settings.editor/preferred-pasting-file")
        ~label_extra:[ C.info_icon ~key:"pasting-i" ~title:(T.t "settings.editor/preferred-pasting-file-hint") ]
        ~cfg:"editor/preferred-pasting-file?" ~default:false ()
    ; cfg_row ~key:"autoexp"
        ~label:(T.t "settings.editor/auto-expand-block-refs")
        ~label_extra:
          [ C.info_icon ~key:"autoexp-i" ~title:(T.t "settings.editor/auto-expand-block-refs-tip") ]
        ~cfg:"ui/auto-expand-block-refs?" ~default:true ()
    ; storage_row ~key:"sttip"
        ~label:(T.t "settings.editor/enable-shortcut-tooltip") ~key_:"shortcut-tooltip?" ~default:true
        ~on_checked:S.set_shortcut_tooltip ()
    ; cfg_row ~key:"tooltips"
        ~label:(T.t "settings.editor/enable-tooltip") ~cfg:"ui/enable-tooltip?" ~default:true ()
    ; cfg_row ~key:"puball"
        ~label:(T.t "settings.editor/enable-all-pages-public") ~cfg:"publishing/all-pages-public?"
        ~default:false ()
    ]

(* ---- advanced pane ---- *)

let url_button ~key ~label ~on_open =
  Ui_components.button ~key ~variant:(C.btn_variant `Outline) ~size:`sm
    ~style_class:(C.btn_cls ~variant:`Outline ~size:`Sm ())
    ~icon:(`app "edit") ~icon_placement:`trailing ~text:label
    ~on_press:(fun _ -> on_open ()) []

(* cljs storage values are pr-str quoted — strip one pair of quotes *)
let storage_unquote v =
  let n = String.length v in
  if n >= 2 && v.[0] = '"' && v.[n - 1] = '"' then
    String.sub v 1 (n - 2)
  else v

let storage_url key default =
  match Ui_services.storage_get key with
  | Some v ->
      let v = storage_unquote v in
      if String.trim v = "" then default else v
  | None -> default

let advanced_pane ctx =
  panel ~key:"pane-advanced"
    [ (match !updater with
       | None -> Logseq_el.fragment []
       | Some service ->
           C.toggle_row ~key:"auto-update" ~label:(T.t "settings.advanced/auto-updater")
             ~on:service.automatic ~on_checked:(fun automatic ->
               service.set_auto automatic;
               updater := Some {service with automatic};
               S.poke ()) ())
    ; (if S.supports_automatic_backups () then
         C.toggle_row ~key:"automatic-backups" ~label:(T.t "settings.advanced/automatic-backups")
           ~detail:[toggle_detail ~key:"automatic-backups-desc" "settings.advanced/automatic-backups-desc"]
           ~on:(S.automatic_backups ()) ~on_checked:S.set_automatic_backups ()
       else Logseq_el.fragment [])
    ; C.action_row ~key:"syncurl"
        ~label:(T.t "settings.sync-server/url")
        ~actions:
          [ url_button ~key:"syncurl-b"
              ~label:(storage_url "sync-server-url" "Logseq Sync")
              ~on_open:(fun () -> Dialogs_state.open_ "sync-server")
          ]
        ()
    ; C.action_row ~key:"puburl"
        ~label:(T.t "settings-page/publish-server-url")
        ~actions:
          [ url_button ~key:"puburl-b"
              ~label:(storage_url "publish-server-url" (T.t "settings-page/publish-server-url-default"))
              ~on_open:(fun () -> Dialogs_state.open_ "publish-server")
          ]
        ()
    ; (match !cli_installer with
       | None -> Logseq_el.fragment []
       | Some service ->
           let feedback =
             Signal.state ctx.Lui_ui.ui_scheduler
               (None : (cli_feedback_kind * string) option)
           in
           let set_feedback kind message =
             Runtime.signal_set feedback (Some (kind, message))
           in
           let install () =
             match service.install () with
             | `Installed path ->
                 set_feedback Cli_success
                   (T.tf "settings.advanced/install-cli-success" [ path ])
             | `Bundle_missing ->
                 set_feedback Cli_error
                   (T.t "settings.advanced/install-cli-bundle-error")
             | `App_translocated ->
                 set_feedback Cli_error
                   (T.t "settings.advanced/install-cli-translocated-error")
             | `Conflict path ->
                 set_feedback Cli_error
                   (T.tf "settings.advanced/install-cli-conflict-error" [ path ])
             | `Write_failed path ->
                 set_feedback Cli_error
                   (T.tf "settings.advanced/install-cli-write-error" [ path ])
           in
           let description =
             match service.platform with
             | Macos -> T.t "settings.advanced/install-cli-desc-macos"
             | Linux -> T.t "settings.advanced/install-cli-desc-linux"
             | Windows -> T.t "settings.advanced/install-cli-desc-windows"
           in
           Ui_components.form_row ~key:"cli"
             ~label:(Ui_components.form_label ~key:"cli-l"
               ~text:(T.t "settings.advanced/command-line-interface") ())
             ~detail:
               [ Ui_components.form_desc ~key:"cli-desc" ~value:description
               ; reactive (function
                   | None -> spacer ~key:"cli-status-empty" []
                   | Some (kind, message) ->
                       text ~key:"cli-status" ~font_size:"0.8125rem"
                         ~line_height:"1.125rem" ~min_width:0
                         ~white_space:`pre_line
                         ~foreground:(match kind with
                           | Cli_success -> Ui_theme.Semantic.success
                           | Cli_error -> Ui_theme.Semantic.danger_text)
                         ~data_attrs:[ ("role", "status"); ("aria-live", "polite") ]
                         ~value:message [])
                   (Signal.value feedback) ]
             ~control:
               (Ui_components.button ~key:"cli-install"
                  ~variant:(C.btn_variant `Outline) ~size:`sm
                  ~style_class:(C.btn_cls ~variant:`Outline ~size:`Sm ())
                  ~text:(T.t "settings.advanced/install-cli")
                  ~on_press:(fun _ -> install ()) [])
             ())
    ]

(* ---- features pane ---- *)

let home_page_row ctx =
  let current =
    match S.config_get "default-home" with
    | Some (Wire.Map kvs) -> (
        match Wire.get (Wire.Map kvs) "page" with
        | Some (Wire.String s) -> s
        | _ -> "")
    | _ -> ""
  in
  let home_text =
    Signal.state ctx.Lui_ui.ui_scheduler current
  in
  let saving = Signal.state ctx.Lui_ui.ui_scheduler false in
  let saved = ref current in
  C.it_row ~key:"homep" ~label:(T.t "settings.features/home-default-page")
    [ box ~key:"homep-w" ~style_class:"ls-select-wrap" ~grow:1.
        [ Ui_components.with_props
            [ Ui_components.Prop.font_size "0.875rem" ]
          (Ui_components.form_input ~key:"homep-in"
            ~accessibility_identifier:"home-default-page" ~width:C.field_width
            ~height:C.field_height ~corner_radius:6
            ~submit_on_blur:true
            ~text:(reactive (fun value -> value) (Signal.value home_text))
            ~disabled:(reactive (fun value -> value) (Signal.value saving))
            ~on_input:(fun ev ->
              match ev with
              | q ->
                  Runtime.signal_set home_text q)
            ~on_submit:(fun _ ->
              let value = Runtime.signal_get home_text in
              if value <> !saved && not (Runtime.signal_get saving) then begin
                Runtime.signal_set saving true;
                let origin = Runtime.model () in
                S.set_home_page value (fun res ->
                  if res = S.Home_ok then saved := value;
                  if Ui_effect.alive ctx.Lui_ui.ui_scope then begin
                    Runtime.signal_set saving false;
                    let current = Runtime.model () in
                    if current.Model.repo = origin.Model.repo
                       && current.Model.context_revision = origin.Model.context_revision then
                      match res with
                      | S.Home_ok -> Toast.success (T.t "settings.features/home-default-page-update-success")
                      | S.Home_missing -> Toast.warning (T.page_not_found_msg value)
                      | S.Home_error -> Toast.error (T.t "ui/save-changes-error")
                  end)
              end)
            [])
        ]
    ]

let markdown_mirror_row ctx =
  let busy = Signal.state ctx.Lui_ui.ui_scheduler false in
  let regenerate _ =
    let repo = Runtime.repo () in
    let finish notify =
      if Ui_effect.alive ctx.Lui_ui.ui_scope then Runtime.signal_set busy false;
      if Runtime.repo () = repo then notify () in
    if not (Runtime.signal_get busy) then begin
      Runtime.signal_set busy true;
      ignore ((let* result = Runtime.invoke1 "thread-api/markdown-mirror-regenerate" (Wire.String repo) in
         if Wire.get result "status" <> Some (Wire.kw "completed") then
           failwith "Markdown mirror did not complete";
         finish (fun () -> Toast.success (T.t "settings.features/markdown-mirror-regenerate-success"));
         Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("Markdown Mirror regeneration failed", error);
          finish (fun () -> Toast.error (T.t "settings.features/markdown-mirror-error"));
          Js.Promise.resolve ()))
    end in
  cfg_row ~key:"markdown-mirror" ~label:(T.t "settings.features/markdown-mirror")
    ~cfg:"feature/markdown-mirror?" ~default:false
    ~detail:[column ~grow:1. ~min_width:0 ~cross:`start ~gap:6
       [ toggle_detail ~key:"mirror-desc" "settings.features/markdown-mirror-desc"
       ; Ui_components.button ~key:"mirror-regenerate" ~variant:`outline ~size:`sm
           ~accessibility_identifier:"markdown-mirror-regenerate"
           ~disabled:(reactive (fun v -> v) (Signal.value busy))
           ~text:(T.t "settings.features/markdown-mirror-regenerate") ~on_press:regenerate [] ]] ()

let features_pane ctx =
  panel ~key:"pane-features" ~style_class:"panel-wrap ls-mb" ~margin_bottom:32
    [ home_page_row ctx
    ; C.toggle_row ~key:"plugs" ~label:(T.t "settings/plugins")
        ~detail:(if S.plugin_restart_required () then
            [Ui_components.form_desc ~key:"restart" ~value:(T.t "settings.features/plugins-restart-required")]
          else [])
        ~on:(S.plugin_system ()) ~on_checked:S.set_plugin_system ()
    ; (if Worker_client.supports_markdown_mirror () && Runtime.repo () <> "" then markdown_mirror_row ctx else Logseq_el.fragment [])
    ]

let core_plugins_pane () =
  let row (plugin : Core_plugins.plugin) =
    cfg_row ~key:plugin.key ~label:(T.t plugin.label)
      ~detail:[toggle_detail ~key:(plugin.key ^ "-description") plugin.description]
      ~cfg:plugin.config ~default:true () in
  panel ~key:"pane-core-plugins" (List.map row (Core_plugins.available ()))

module Account_settings = struct
  let enabled = false

  let caption value = text ~font_size:"0.875rem" ~value []
  let title value = heading ~level:`h2 ~font_size:"1rem" ~font_weight:600 ~value []
  let button ?(variant = `outline) value action =
    Ui_components.button ~variant ~size:`sm ~text:value ~on_press:(fun _ -> action ()) []

  let run ctx request ~ok ~error =
    Ui_effect.task ~scope:ctx.Lui_ui.ui_scope (Subs_state.task_of_promise request)
      ~ok ~error:(fun _ -> error ())

  let json_response method_ response =
    if not (Fetch.Response.ok response) then failwith "Account request failed";
    if method_ = Fetch.Delete then Js.Promise.resolve Js.Json.null
    else Fetch.Response.json response

  let request ?body method_ url =
    match Collaborators.auth_init ?body ~method_ () with
    | None -> failwith "Account settings require authentication"
    | Some init ->
        let* response = Fetch.fetchWithInit url init in
        json_response method_ response

  let graph_token_request ?body method_ url =
    let* fetch = Rtc_ops.authenticated_fetch () in
    let* response = fetch ?body ~method_ url in
    json_response method_ response

  let body pairs =
    Fetch.BodyInit.make (Daemon_client.json_stringify (Daemon_client.jobj pairs))

  let field label value =
    column ~gap:4 ~grow:1. ~min_width:0
      [caption label; Ui_components.form_input ~label ~height:36 ~text:value []]

  let account : t =
   Lui_elements.scoped (fun ctx ->
    let info = Signal.state ctx.Lui_ui.ui_scheduler None in
    let logged_in = Option.fold ~none:false ~some:(fun v -> String.trim v <> "")
        (Ui_services.storage_get "refresh-token") in
    if logged_in then
      run ctx (request ~body:(body []) Fetch.Post "https://api.logseq.com/file-sync/user_info")
        ~ok:(fun data -> Runtime.signal_set info (Some data))
        ~error:(fun () -> Runtime.signal_set info (Some Js.Json.null));
    let login () =
      Dialogs_state.close_named "settings";
      Dialogs_state.open_ "login"
    in
    let line label content =
      row ~gap:24 ~cross:`start
        [box ~width:144 [caption (T.t ("account/" ^ label))];
         column ~grow:1. ~min_width:0 ~gap:12 content]
    in
    let plan label price summary features =
      card ~grow:1. ~min_width:0 ~padding:16 ~corner_radius:8
        ~background:"var(--lx-gray-03)"
        [column ~gap:8 (title (T.t ("account/" ^ label)) :: title price
          :: caption (T.t ("account/" ^ summary))
          :: List.map (fun key -> caption (T.t ("account/" ^ key))) features)]
    in
    let view =
      if not logged_in then
        [line "authentication"
           [caption (T.t "account/benefits-desc");
            row ~gap:16 [button ~variant:`primary (T.t "account/sign-up") login;
                         button (T.t "ui/login") login]];
         card ~background:"var(--lx-gray-02)" ~padding:16 ~corner_radius:8
           [column ~gap:16
              [row ~gap:16 [title (T.tf "account/discover-sync-desc" ["Logseq Sync"]);
                            caption (T.t "account/synced-status")];
               row ~gap:16
                 [plan "plan-free" "$0" "plan-free-summary"
                    ["unlimited-unsynced-graphs"; "free-plan-sync-limit";
                     "no-asset-syncing"; "core-features"];
                  plan "plan-pro" ("$10 / " ^ T.t "account/month") "plan-pro-summary"
                    ["unlimited-unsynced-graphs"; "pro-plan-sync-limit"; "sync-assets-limit";
                     "early-access-alpha-beta"; "upcoming-cloud-features"]]]]]
      else
        [reactive (function
           | None -> caption (T.t "ui/loading")
           | Some info ->
               let status = Collaborators.jstr info "LemonStatus" in
               let pro = Option.fold ~none:false
                   ~some:(fun s -> List.mem s ["active"; "on_trial"; "cancelled"]) status
                 || (match Collaborators.jfield info "UserGroups" with
                     | Some groups ->
                         Option.fold ~none:false ~some:(Array.exists (fun group ->
                             Js.Json.decodeString group = Some "pro")) (Js.Json.decodeArray groups)
                     | None -> false) in
               let disabled value = Ui_components.button ~variant:`outline ~size:`sm ~disabled:true ~text:value [] in
               let upgrade () =
                 let url = "https://logseqdemo.lemonsqueezy.com/checkout/buy/13e194b5-c927-41a8-af58-ed1a36d6000d" in
                 Ui_services.env_open_url
                   (match Rtc_flows.user_uuid () with None -> url | Some uuid ->
                     url ^ "?checkout[custom][user_uuid]=" ^ Ui_services.uri_encode_component uuid)
               in
               let billing =
                 match status with
                 | None -> []
                 | Some _ ->
                     let date k = Option.bind (Collaborators.jstr info k) Dates.parse in
                     let billed = match date "LemonEndsAt", date "LemonRenewsAt" with
                       | Some d, _ when d > Ui_services.time_now () -> Some ("billing-expires-on-label", d)
                       | Some d, _ -> Some ("billing-expired-on-label", d)
                       | None, Some d -> Some ("billing-next-date-label", d)
                       | _ -> None in
                     [line "billing"
                        (Option.to_list (Option.map (fun (key, d) ->
                            caption (T.tf ("account/" ^ key) [Dates.short_date_of_ts d])) billed)
                         @ [disabled (T.t "account/open-invoices")])]
               in
               column ~gap:20
                 ([line "current-plan"
                     [card ~padding:16 ~corner_radius:8 ~background:"var(--lx-gray-03)"
                        [column ~gap:12
                           ([row ~gap:12 ~main:`space_between ~cross:`center
                               (title (T.t (if pro then "account/plan-pro" else "account/plan-free")) ::
                                (if status <> None then [disabled (T.t "account/manage-plan")]
                                 else if not pro then [button (T.t "account/upgrade-plan") upgrade]
                                 else []))]
                            @ (if pro then [caption (T.tf "settings.account/synced-graphs" ["0"; "10"; "0%"])] else [])
                            @ [caption (T.tf "settings.account/storage-usage"
                                 ["0.0"; (if pro then "100" else "0.05"); "0.0%"])])]]]
                  @ billing
                  @ [line "profile"
                       [row ~gap:12 [field (T.t "account/first-name") ""; field (T.t "account/last-name") ""];
                        caption (T.t "account/username");
                        caption (Option.value ~default:"" (Rtc_flows.email ()))];
                     line "authentication"
                       [row ~gap:12
                          [button (T.t "ui/logout") (fun () ->
                               run ctx (Rtc_flows.sign_out ())
                                 ~ok:(fun () -> Dialogs_state.close_named "settings")
                                 ~error:(fun () -> Toast.error (T.t "account/sign-out-error")));
                           disabled (T.t "account/reset-password")];
                        disabled (T.t "account/delete-account")]]))
           (Signal.value info)]
    in
    (column ~padding_vertical:8 ~gap:24 view))

  let menu ~key label selected options on_select : t =
   Lui_elements.scoped (fun ctx ->
    let opened = Signal.state ctx.Lui_ui.ui_scheduler false in
    let close () = Runtime.signal_set opened false in
    (column ~key ~min_width:0 ~gap:4
      [caption label;
       V.select_trigger ~label ~opened
         ~text:(reactive (fun id -> Option.value ~default:"" (List.assoc_opt id options)) selected) ();
       if_ ~test:(Signal.value opened)
          (Ui_components.menu_card ~key:(key ^ "-menu") ~anchor:`below ~anchor_alignment:`start
             ~max_height:288 ~on_dismiss:(fun _ -> close ())
             (List.map (fun (id, name) -> Ui_components.dropdown_menu_item ~key:id ~text:name
                ~selected:(reactive ((=) id) selected)
                ~on_press:(fun _ -> close (); on_select id) []) options))]))

  let pat key = T.t ("sync.personal-access-token/" ^ key)
  let permission = function
    | ("read" | "write" | "both") as value -> T.t ("sync.personal-access-token.permission/" ^ value)
    | other -> other

  let latest_pat_expiration now = Dates.add_days now 365

  let expiry value =
    if String.length value <> 10 then None
    else match Dates.parse_local_datetime value with
      | None -> None
      | Some day ->
          let end_ = Dates.shift_day day 1 -. 1. in
          let now = Ui_services.time_now () in
          (* End-of-day in the picker's timezone may run up to a day past
             one year; the token API allows that buffer but rejects later
             expirations. *)
          if end_ > now && day <= latest_pat_expiration now then Some end_ else None

  let local_date value =
    let date = Dates.fields value in
    Printf.sprintf "%04d-%02d-%02d" date.year date.month date.day

  let expiration_picker value : t =
   Lui_elements.scoped (fun ctx ->
    let opened = Signal.state ctx.Lui_ui.ui_scheduler false in
    let set = Runtime.signal_set in
    let close () = set opened false in
    let label = pat "expiration" in
    let trigger = "pat-expiration-trigger" in
    let picker =
      reactive (fun date ->
        popover ~key:"pat-expiration-calendar" ~target:(Anchor { side = `below; source = Target trigger;
                                                 align = `start; offset = 0.; align_offset = 0. })
          ~background:"hsl(var(--popover))" ~corner_radius:8 ~border_width:1
          ~border_color:"hsl(var(--border))" ~on_dismiss:(fun _ -> close ())
          [Ui_components.calendar ?initial:(Dates.parse_local_datetime date)
             ~week_starts_on:(Sdk_config.calendar_week_starts_on ())
             ~month_label:T.calendar_month_label ~day_label:T.calendar_day_label
             ~translate:T.t ~initial_focus_day:true
             ~on_pick:(fun ts ->
               (* Browser date inputs commit the chosen value and let form
                  validation decide; silently rejecting the pick leaves a
                  stale valid date and the wrong Create state. *)
               close (); set value (local_date ts)) ()])
        (Signal.value value)
    in
    (column ~key:"pat-expiration" ~min_width:0 ~gap:4
      [caption label;
       column ~cross:`stretch
         [Ui_components.button ~variant:`outline ~size:`sm ~height:C.field_height ~label
            ~accessibility_identifier:trigger
            ~icon:(`app "calendar") ~icon_placement:`trailing
            ~data_attrs:(reactive (fun expanded ->
                ["aria-expanded", string_of_bool expanded]) (Signal.value opened))
            ~text:(reactive Fun.id (Signal.value value))
            ~on_press:(fun _ -> set opened (not (Signal.get (Signal.value opened)))) [];
          if_ ~test:(Signal.value opened) picker]]))

  let tokens : t =
   Lui_elements.scoped (fun ctx ->
    let owner = ctx.Lui_ui.ui_scheduler in
    let list_state = Signal.state owner (`Loading : [`Loading | `Error | `Tokens of Js.Json.t list]) in
    let graphs = Signal.state owner None and graph = Signal.state owner ""
    and access = Signal.state owner "both" and pending = Signal.state owner false
    and created = Signal.state owner None in
    let end_date = Signal.state owner (local_date (latest_pat_expiration (Ui_services.time_now ()))) in
    let viewport = Ui_services.viewport_width_signal ~scheduler:owner ~scope:ctx.ui_scope in
    let get s = Signal.get (Signal.value s) and set = Runtime.signal_set in
    let url = Rtc_ops.http_base () ^ "/api/v1/personal-access-tokens" in
    let failed () = set pending false; Toast.error (pat "request-error") in
    let set_graphs ~owned items =
      if not (List.mem_assoc (get graph) items) then
        set graph (Option.fold ~none:"" ~some:fst (List.nth_opt items 0));
      set graphs (Some (owned, items))
    in
    let graph_option id name e2ee = id, (name ^ if e2ee then " (E2EE)" else "") in
    let reload () =
      set list_state `Loading;
      set graphs None;
      run ctx (graph_token_request Fetch.Get url)
        ~ok:(fun json ->
          match Option.bind (Collaborators.jfield json "tokens") Js.Json.decodeArray with
          | Some data ->
              set list_state (`Tokens (Array.to_list data));
              (match Option.bind (Collaborators.jfield json "creatable-graphs") Js.Json.decodeArray with
               | Some owned ->
                   Array.to_list owned |> List.filter_map (fun item ->
                       match Collaborators.jstr item "graph-id", Collaborators.jstr item "graph-name" with
                       | Some id, Some name ->
                           let e2ee = Option.bind (Collaborators.jfield item "graph-e2ee?")
                               Js.Json.decodeBoolean = Some true in
                           Some (graph_option id name e2ee)
                       | _ -> None)
                   |> set_graphs ~owned:true
               | None ->
                   run ctx (Graphs_ops.list_remote_graphs ())
                     ~ok:(fun rows ->
                       List.filter_map (fun (remote : Graphs_ops.remote_graph) ->
                           if remote.ready then Some (graph_option remote.uuid remote.name remote.e2ee)
                           else None) rows
                       |> set_graphs ~owned:false)
                     ~error:(fun () -> set list_state `Error))
          | None -> set list_state `Error)
        ~error:(fun () -> set list_state `Error)
    in
    let create () =
      match get graph, expiry (get end_date) with
      | id, Some expires when Option.exists (fun (_, items) -> List.mem_assoc id items) (get graphs)
                             && not (get pending) ->
          set pending true;
          run ctx
            (graph_token_request Fetch.Post url ~body:(body
               ["graph-id", Js.Json.string id; "permission", Js.Json.string (get access);
                "expires-at", Js.Json.number expires]))
            ~ok:(fun json ->
              match Collaborators.jstr json "token" with
              | Some token -> set pending false; set created (Some token); reload ()
              | None -> failed ())
            ~error:failed
      | _ -> ()
    in
    let revoke id =
      Dialogs_state.ask ~title:(pat "revoke") ~desc:(pat "revoke-confirm")
        ~destructive:true ~confirm_label:(pat "revoke")
        ~on_confirm:(fun () ->
          set pending true;
          run ctx (graph_token_request Fetch.Delete (url ^ "/" ^ Ui_services.uri_encode_component id))
            ~ok:(fun _ -> set pending false; reload ()) ~error:failed) ()
    in
    reload ();
    let token_row item =
      let get key = Option.value ~default:"" (Collaborators.jstr item key) in
      let date key =
        match Collaborators.jfield item key with
        | Some v ->
            Option.fold ~none:"" ~some:Dates.short_date_of_ts
              (match Js.Json.decodeNumber v with
               | Some n -> Some n
               | None -> Option.bind (Js.Json.decodeString v) Dates.parse)
        | None -> ""
      in
      row ~key:(get "id") ~gap:12 ~cross:`center ~padding_vertical:10
        [column ~grow:1. ~min_width:0 ~gap:4
           [row ~gap:8 [text ~as_:`Code ~value:(get "token-prefix" ^ "...") [];
                        caption (if get "graph-name" = "" then pat "deleted-graph" else get "graph-name");
                        caption (permission (get "permission"))];
            caption (T.tf "sync.personal-access-token/date-summary" [date "created-at"; date "expires-at"])];
         Ui_components.button ~variant:`ghost ~size:`sm ~text:(pat "revoke") ~icon:(`app "trash")
           ~disabled_signal:(Signal.value pending) ~on_press:(fun _ -> revoke (get "id")) []]
    in
    (column ~gap:24 ~max_width:592
      [row ~gap:4 ~cross:`center ~flex_wrap:`wrap [caption (pat "description");
         link ~url:"https://api.logseq.io/api-docs" ~target:`blank ~text:(pat "api-docs") []];
       column ~gap:12
         [title (pat "create-title");
          reactive (fun options width -> match options with
            | None -> Logseq_el.nothing
            | Some (owned, []) -> caption (pat (if owned then "no-owned-graphs" else "no-graphs"))
            | Some (_, options) ->
                grid ~gap:12 ~columns:(if width >= 768. then 3 else 1)
                  [menu ~key:"pat-graph" (pat "graph") (Signal.value graph) options (set graph);
                   menu ~key:"pat-permission" (pat "permission") (Signal.value access)
                     (List.map (fun p -> (p, permission p)) ["read"; "write"; "both"]) (set access);
                   expiration_picker end_date])
            (Signal.value graphs) viewport;
          row [Ui_components.button ~variant:`primary ~size:`sm ~icon:(`app "key") ~text:(pat "create")
            ~disabled:(reactive (fun id options date busy ->
                not (Option.exists (fun (_, items) -> List.mem_assoc id items) options)
                || expiry date = None || busy)
              (Signal.value graph) (Signal.value graphs) (Signal.value end_date) (Signal.value pending))
            ~on_press:(fun _ -> create ()) []]];
       reactive (function None -> Logseq_el.nothing | Some token ->
         card ~padding:12 ~border_width:1 ~border_color:"var(--lx-gray-06)" ~corner_radius:6
           [column ~gap:8 [title (pat "created-title"); caption (pat "created-warning");
              row ~gap:8 [text ~grow:1. ~min_width:0 ~as_:`Code ~value:token [];
                button (T.t "ui/copy") (fun () ->
                  Ui_services.clipboard_copy token; Toast.success (pat "copied"))]]])
         (Signal.value created);
       column ~gap:8
         [title (pat "existing-title");
          reactive (function
            | `Loading -> caption (T.t "ui/loading")
            | `Error -> column ~gap:8
                [caption (pat "request-error"); row [button (pat "retry-list") reload]]
            | `Tokens [] -> caption (pat "empty")
            | `Tokens xs -> column (List.map token_row xs)) (Signal.value list_state)]]))

  let encryption_key value = T.t ("encryption/" ^ value)

  let key_base64 bytes =
    let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" in
    let len = String.length bytes in
    String.init (((len + 2) / 3) * 4) (fun index ->
      let b = index / 4 * 3 in
      let byte i = if i < len then Char.code bytes.[i] else 0 in
      match index mod 4 with
      | 0 -> alphabet.[byte b lsr 2]
      | 1 -> alphabet.[((byte b land 3) lsl 4) lor (byte (b + 1) lsr 4)]
      | 2 -> if b + 1 >= len then '=' else alphabet.[((byte (b + 1) land 15) lsl 2) lor (byte (b + 2) lsr 6)]
      | _ -> if b + 2 >= len then '=' else alphabet.[byte (b + 2) land 63])

  let encryption : t =
   Lui_elements.custom (fun ctx parent ->
    let owner = ctx.Lui_ui.ui_scheduler in
    let keys = Signal.state owner `Loading and mode = Signal.state owner `Default
    and status = Signal.state owner None and private_key = Signal.state owner None
    and current = Signal.state owner "" and password = Signal.state owner ""
    and reveal_open = Signal.state owner false and pending = Signal.state owner false in
    let set = Runtime.signal_set and get s = Signal.get (Signal.value s) in
    let key = encryption_key in
    let secret label state =
      column ~gap:6 [caption label;
        Ui_components.secure_field ~height:36 ~label ~text_signal:(Signal.value state)
          ~on_input:(function value -> set state value) []]
    in
    let view =
      match Ui_services.storage_get "id-token", Rtc_flows.user_uuid () with
      | Some token, Some user ->
          let s v = Wire.String v in
          let refresh = Option.value ~default:"" (Ui_services.storage_get "refresh-token") in
          let load () =
            run ctx (Runtime.invoke "thread-api/get-user-rsa-key-pair" [s token; s user])
              ~ok:(fun result -> set keys (if result = Wire.Nil then `Absent else `Pair result))
              ~error:(fun () -> set keys `Error)
          in
          let auth_args = [s token; s refresh; s user] in
          let start () =
            let open Promise_ext in
            let* _ = Rtc_ops.sync_app_state (Runtime.model ()).Model.repo in
            Js.Promise.resolve ()
          in
          run ctx (start ()) ~ok:(fun () ->
            load ();
            run ctx (Runtime.invoke1 "thread-api/get-e2ee-password" (s refresh))
              ~ok:(fun w -> Option.iter (set current) (Wire.map_get_string w "password"))
              ~error:ignore) ~error:(fun () -> set keys `Error);
          let change next =
            set status None; set password ""; set mode next
          in
          let submit mode =
            let force = mode = `Forgot in
            let message name = set status (Some (key name)) in
            if not (get pending) && String.trim (get password) <> "" then begin
              set pending true;
              let command, args, progress, success, error =
                if force then ("reset-user-rsa-key-pair", [s (get password)], "force-resetting-password",
                  "force-reset-password-successfully", "failed-to-force-reset-password")
                else ("change-e2ee-password", [s (get current); s (get password)], "updating-password",
                  "password-updated-successfully", "failed-to-update-password")
              in
              let fail () = set pending false; message error in
              message progress;
              run ctx (Runtime.invoke ("thread-api/" ^ command) (auth_args @ args))
                ~ok:(fun result ->
                  if Rtc_error.is_error result then fail ()
                  else begin
                    set current (get password); set password ""; set pending false;
                    if force then (set private_key None; load ());
                    message success
                  end)
                ~error:fail
            end
          in
          let key_line key_value =
            row ~gap:8 ~cross:`start
              [text ~as_:`Code ~grow:1. ~min_width:0 ~value:key_value
                 ~font_family:"MonoLisa, 'Fira Code', Monaco, Menlo, Consolas, 'COURIER NEW', monospace"
                 ~font_size:"0.75rem" ~line_height:"1.45"
                 ~background:"var(--lx-gray-06, var(--ls-page-inline-code-bg-color, var(--rx-gray-05)))"
                 ~foreground:"var(--lx-gray-11, var(--ls-page-inline-code-color, var(--rx-gray-11)))"
                 ~padding_vertical:3 ~padding_horizontal:5 ~corner_radius:3
                 ~data_attrs:["style", "overflow-wrap:anywhere;word-break:break-all"] [];
               Ui_components.button ~variant:`outline ~size:`sm ~text:(key "copy-key")
                 ~on_press:(fun _ -> Ui_services.clipboard_copy key_value) []]
          in
          let action_link value action = button value action in
          let reveal_dialog : t =
           Lui_elements.scoped (fun dialog_ctx ->
            let unlock = Signal.state owner "" and busy = Signal.state owner false
            and feedback = Signal.state owner None in
            let close () = set reveal_open false in
            let submit () =
              if not (get busy) && String.trim (get unlock) <> "" then begin
                set busy true;
                run dialog_ctx
                  (Runtime.invoke1 "thread-api/reveal-user-rsa-private-key" (s (get unlock)))
                  ~ok:(fun w ->
                    set busy false;
                    match w with
                    | Wire.Binary bytes ->
                        set private_key (Some (key_base64 bytes)); close ()
                    | _ -> set feedback (Some (key "key-unavailable")))
                  ~error:(fun () -> set busy false; set feedback (Some (key "wrong-password")))
              end
            in
            let title = key "enter-password-title" in
            (Ui_components.dialog ~key:"reveal-private-key" ~width:(fun _ -> 472.)
              ~data_attrs:["aria-labelledby", "ls-reveal-private-key-title"]
              ~padding_vertical:40 ~padding_horizontal:32 ~gap:32
              ~on_dismiss:(fun _ -> close ())
              [column ~gap:32
                 [text ~font_size:"1.5rem" ~font_weight:500 ~line_height:"2rem"
                    ~accessibility_identifier:"ls-reveal-private-key-title" ~value:title [];
                  column ~gap:16
                    [column ~gap:4
                       [Ui_requests.pw_input ~height:40 ~label:title dialog_ctx ~key:"reveal-password"
                          ~placeholder:"" ~autofocus:true ~value:unlock
                          ~on_enter:submit;
                        reactive (function
                          | None -> spacer []
                          | Some value ->
                              text ~font_size:"0.875rem"
                                ~foreground:"var(--lx-yellow-10)" ~value [])
                          (Signal.value feedback)];
                     Ui_components.button ~variant:`primary ~size:`sm ~text:(T.t "ui/submit")
                       ~disabled:(reactive (fun value busy -> String.trim value = "" || busy)
                         (Signal.value unlock) (Signal.value busy))
                       ~on_press:(fun _ -> submit ()) []]];
               Ui_components.dialog_close ~key:"reveal-close" ~label:(T.t "ui/close")
                 ~on_press:(fun _ -> close ())]))
          in
          let status_line = reactive (function None -> spacer [] | Some msg -> caption msg) (Signal.value status) in
          reactive (function
            | `Loading -> caption (key "fetching-key-pair")
            | `Error -> caption (T.tf "encryption/fetch-key-pair-error" [key "key-unavailable"])
            | `Absent ->
                column ~gap:8 [status_line;
                  Ui_components.button ~variant:`primary ~size:`sm ~text:(key "init-key-pair")
                    ~disabled_signal:(Signal.value pending)
                    ~on_press:(fun _ ->
                      set pending true;
                      run ctx (Runtime.invoke "thread-api/init-user-rsa-key-pair" auth_args)
                        ~ok:(fun _ -> set status None; set pending false; load ())
                        ~error:(fun () -> set pending false;
                          set status (Some (T.tf "encryption/init-key-pair-error" [key "key-unavailable"])))) []]
            | `Pair pair ->
                let public = Option.bind (Wire.map_get_string pair "public-key") (fun encoded ->
                  try match Transit.of_string encoded with
                    | Wire.Binary bytes -> Some (key_base64 bytes)
                    | _ -> None
                  with _ -> None) in
                column ~gap:16
                  [column ~gap:4 [caption (key "public-key");
                     Option.fold ~none:(caption (key "key-unavailable")) ~some:key_line public];
                   column ~gap:4 [caption (key "private-key");
                     reactive (function Some value -> key_line value | None ->
                         row [button (key "show-private-key") (fun () -> set reveal_open true)])
                       (Signal.value private_key)];
                   if_ ~test:(Signal.value reveal_open) reveal_dialog;
                   reactive (fun mode ->
                     let explanatory =
                       if mode = `Forgot then [caption (key "forgot-password-warning")]
                       else [caption (T.t "encryption/remember-password");
                             caption (T.t "encryption/cloud-password")] in
                     column ~gap:12 (explanatory @
                       (match mode with
                        | `Default -> [row [action_link (key "reset-password") (fun () -> change `Reset)]; status_line]
                        | `Reset | `Forgot ->
                            (if mode = `Reset then [secret (key "current-password") current] else [])
                            @ [secret (key "set-new-password") password; status_line;
                               Ui_components.button ~variant:`primary ~size:`sm
                                 ~text:(key (if mode = `Forgot then "force-reset-password" else "reset-password"))
                                 ~disabled:(reactive (fun value busy -> String.trim value = "" || busy)
                                     (Signal.value password) (Signal.value pending))
                                 ~on_press:(fun _ -> submit mode) []]
                            @ (if mode = `Reset then [row [action_link (key "forgot-password-question")
                                 (fun () -> change `Forgot)]] else [])))) (Signal.value mode)])
            (Signal.value keys)
      | _ -> spacer []
    in
    Lui_elements.mount ctx ?parent (column ~padding_vertical:8 [view]))
end

let developer_pane () =
  column ~key:"pane-developer" ~style_class:"panel-wrap" ~min_width:0 ~gap:18
    ([ C.group ~key:"developer-tools"
         [ C.toggle_row ~key:"devm" ~label:(T.t "settings.advanced/developer-mode")
             ~detail:[toggle_detail ~key:"devm-d" "settings.advanced/developer-mode-desc"]
             ~on:(S.developer_mode ()) ~on_checked:S.set_developer_mode () ] ]
     @ (if Option.is_some (Ui_services.desktop_server ()) then [Settings_server_view.server_rows] else [])
     @ (if N.tokens_available () then
          [column ~accessibility_identifier:"settings-tokens" ~gap:8 ~min_width:0
             [ heading ~level:`h2 ~font_size:"0.9375rem" ~font_weight:600
                 ~value:(T.t "settings/personal-access-tokens") []
             ; C.group ~key:"personal-access-tokens" [Account_settings.tokens] ]]
        else []))

(* ---- shell ---- *)

let nav_items () =
  let item id icon color = id, T.t ("settings/" ^ id), icon, color in
  (if Account_settings.enabled then [item "account" "user-circle" "#bb5486"] else [])
  @ [ item "general" "adjustments" "#757e8c"
    ; item "editor" "writing" "#287bd3"
    ; item "keymap" "keyboard" "#7354c6"
    ; item "advanced" "bulb" "#b58a15"
    ; item "features" "app-feature" "#d76a22"
    ; item "core-plugins" "puzzle" "#287bd3" ]
  @ (if Rtc_flows.logged_in () then
       [ item "collaboration" "users" "#159486"; item "encryption" "lock" "#36934e" ]
     else [])
  @ (if Plugins_view.settings_plugins () <> [] then
       [("plugins-setting", T.t "settings/plugins", "puzzle", "#c5514f")] else [])
  @ [item "developer" "code" "#456586"]

let pane_of ~keymap ms ctx tab =
  match tab with
  | "editor" -> editor_pane ctx
  | "keymap" ->
      Settings_shortcuts.keymap_pane ~state:keymap ~placement:`Settings ()
  | "advanced" -> advanced_pane ctx
  | "features" -> features_pane ctx
  | "core-plugins" -> core_plugins_pane ()
  | "developer" -> developer_pane ()
  | "account" when Account_settings.enabled -> Account_settings.account
  | "encryption" when Rtc_flows.logged_in () -> Account_settings.encryption
  | "collaboration" -> Collaborators.settings_body ms
  | _ -> general_pane ctx

let same_config ((s : S.t),(a : Model.t)) ((t : S.t),(b : Model.t)) =
  s == t && a.repo = b.repo && a.context_revision = b.context_revision
  && a.graph_config = b.graph_config

let article ~window ~items ~keymap ~query ~results ms ctx =
  let content (s : S.t) _ =
    let is_keymap = s.tab = "keymap" in
    let pane = pane_of ~keymap ms ctx s.tab in
    let children =
      if window then [pane]
      else [N.header ~items ~window:false ~keymap:is_keymap; pane]
    in
    let body =
      column ~key:"settings-article-body" ~padding:(if is_keymap then 0 else 16)
        ~min_width:0 ?min_height:(if is_keymap then None else Some 0) children
    in
    if is_keymap then Ui_components.with_props [Ui_components.Prop.height_auto] body
    else if window then Ui_components.with_props [Ui_components.Prop.padding_top 8] body
    else body
  in
  let scroller =
    scroll ~key:"settings-article" ~style_class:"settings-article" ~orientation:`vertical
      ~data_attrs:["role", "article"] ~grow:1. ~min_width:0
      ~min_height:(if window then 0 else N.article_min_height)
      [reactive (fun value ->
         if String.trim value = "" then reactive ~equal:same_config content (S.signal ()) ms
         else if window then results value
         else column ~min_width:0
           [row ~padding_horizontal:16 [N.history ()]; results value]) query]
  in
  if window then scroller
  else Ui_parts.float_prop Lui_protocol.HeightViewport
      ~value:(reactive (fun (s : S.t) -> if s.tab = "keymap" then 0.7 else 0.75)
        (S.signal ())) scroller

let inner ?(window = false) ms : t =
 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  (* The native window can lay out General before a graph is attached.
     Only consume the requested tab and read journal settings once ready. *)
  if not window || (Runtime.model ()).Model.phase = Model.Ready then S.activate ();
  let items = nav_items () in
  let field, query, clear, results =
    N.search_settings ~updates:(Option.is_some !updater)
      ~titlebar:(Option.is_some !titlebar)
      ~cli:(Option.is_some !cli_installer) items ctx
  in
  let keymap = Signal.state ctx.Lui_ui.ui_scheduler (Settings_shortcuts.initial_keymap ()) in
  let viewport=Ui_services.viewport_width_signal ~scheduler:ctx.Lui_ui.ui_scheduler
    ~scope:ctx.Lui_ui.ui_scope in
  let children =
    [ N.aside ~window ~items ~field ~clear ~viewport
    ; article ~window ~items ~keymap ~query ~results ms ctx ]
  in
  let max_height_viewport = 0.75 in
  let inner_box children =
    scroll ~key:"settings-inner" ~style_class:"cp__settings-inner"
      ~orientation:`vertical ~min_width:0
      [ Ui_parts.int_prop Lui_protocol.MinHeight
          ~value:(reactive (fun viewport ->
            if viewport>=768. then 0
            else N.nav_aside_height items + N.article_min_height) viewport)
          (Ui_components.with_props
            [Ui_components.Prop.max_height_viewport max_height_viewport]
            (row ~key:"settings-columns" ~min_width:0
              ~orientation:(reactive (fun viewport -> if viewport>=768. then `horizontal else `vertical) viewport)
              ~cross:`stretch children)) ]
  in
  let root children =
    Ui_parts.string_prop Lui_protocol.FontFamily
      ~value:(reactive (fun _ ->
        S.interface_font_family ~apple:(Lui_ui.host ctx = Lui_protocol.SwiftUIHost) ()) (S.signal ()))
      (column ~key:"settings" ~accessibility_identifier:"settings"
         ~foreground:Ui_components.control_foreground children)
  in
  if window then
    Ui_components.with_props [Ui_components.Prop.height_viewport 1.]
      (root [N.header ~items ~window:true ~keymap:false;
             row ~key:"settings-columns" ~grow:1. ~min_height:0 ~cross:`stretch children])
  else
    root [Ui_components.with_props
          [ Ui_components.Prop.min_height_viewport 0.55
          ; Ui_components.Prop.max_height_viewport max_height_viewport ]
          (inner_box children)])

(* page entry: #/settings *)
let view ms : t = inner ms
let window ms : t = inner ~window:true ms

let modal_body (ms : Model.t Signal.signal) : t =
  column ~key:"settings-modal" ~style_class:"settings-modal"
    ~corner_radius:12 [inner ms]

let appearance_rows ctx =
  [ A.group ~shortcut_hint ~compact:true ctx
  ; A.editor_font_row ~density:`compact ()
  ; wide_mode_row ~key:"app-wide" ~density:`compact ()
  ; brackets_row ~key:"app-brackets" ~density:`compact ()
  ]

let appearance_body ms : t =
 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  let node =
    Ui_components.menu_surface
      (popover ~transition:Ui_components.popover_transition ~key:"appearance-wrap"
          ~target:(Anchor { side = `below; source = Target "toolbar-dots-btn";
            align = `end_; offset = 0.; align_offset = (-5.5) })
          (* The reference point anchor's one-pixel width and five-pixel
             arrow inset put its end edge 5.5 points beyond the trigger. *) ~width:622 ~role:`dialog
          ~on_dismiss:(fun _ ->
            Runtime.dismiss_appearance ())
          ~style_class:"ui__dropdown-menu-content appearance-popup"
          ~min_width:192
          [ column ~key:"appearance_settings"
              ~accessibility_identifier:"appearance_settings"
              ~style_class:"cp__settings-appearance-dialog-inner"
              ~padding:20
              [ reactive ~equal:same_config (fun _ _ ->
                    (* cljs cp__settings-appearance-dialog-inner:
                       flex-col gap-4 between the .it rows *)
                    column ~key:"app-rows" ~gap:16 (appearance_rows ctx))
                  (S.signal ()) ms
              ; Ui_components.dialog_close ~key:"appearance-close" ~label:(T.t "ui/close")
                  ~on_press:(fun _ -> Runtime.send (Action.Appearance_set false)) ]
          ])
  in
  node)
