(* Settings page/dialog area state and localStorage-backed preferences.
   Graph configuration belongs to the reducer model. Storage keys use cljs storage.cljs
   `(name key)` semantics (namespace stripped). *)

open Promise_ext
module Recent_blocks = Set.Make (String)

type t =
  { tab : string
  ; query : string
  ; past : string list
  ; future : string list
  ; journal_uuid : string option
  ; date_format : string
  ; date_format_saving : bool
  ; tick : int
  ; highlight_recent : bool
  ; recent_days : int
  ; recent_blocks : Recent_blocks.t
  }

let initial =
  { tab = "general"
  ; query = ""
  ; past = []
  ; future = []
  ; journal_uuid = None
  ; date_format = "MMM do, yyyy"
  ; date_format_saving = false
  ; tick = 0
  ; highlight_recent = false
  ; recent_days = 3
  ; recent_blocks = Recent_blocks.empty
  }

include State_cell.Make (struct
  type nonrec t = t
  let name = "settings"
end)

let invalid_preference_warnings = Hashtbl.create 4

let report_invalid_preference key =
  if not (Hashtbl.mem invalid_preference_warnings key) then begin
    Hashtbl.add invalid_preference_warnings key ();
    Toast.warning_when_ready (I18n.tf "settings.preference/invalid-ignored" [ key ])
  end

let ensure ctx =
  if not (ready ()) then begin
    let recent_days =
      match Ui_services.storage_get "highlight-recent-days" with
      | Some value -> (
          match int_of_string_opt (Ui_services.storage_unquote value) with
          | Some days -> days
          | None ->
              report_invalid_preference "highlight-recent-days";
              3)
      | None -> 3
    in
    mount ctx {initial with recent_days}
  end

(* Data publications advance the model revision without ending settings. *)
let lifecycle_revision = ref 0

let capture_context () =
  let origin = Runtime.model () in
  let revision = !lifecycle_revision in
  let cell = state () in
  fun () ->
    ready () && state () == cell && !lifecycle_revision = revision
    && (Runtime.model ()).Model.repo = origin.Model.repo

(* storage-backed toggles bump tick so the pane
   reactive re-renders. Toggles are reachable without the pane mounted (cmdk
   "ui/toggle-wide-mode"), where there is nothing to re-render *)
let poke () =
  if ready () then set (fun s -> { s with tick = s.tick + 1 })

let repo = Runtime.repo

let navigate tab past future =
  (Ui_services.dom_body ()).Ui_services.set_attr "data-settings-tab" tab;
  set (fun s -> { s with tab; query = ""; past; future })

let set_query query = set (fun s -> {s with query})

let set_tab tab =
  let s = value () in
  if tab <> s.tab then navigate tab (s.tab :: s.past) []
  else if s.query <> "" then set_query ""

let back () =
  let s = value () in
  match s.past with [] -> () | tab :: rest -> navigate tab rest (s.tab :: s.future)

let forward () =
  let s = value () in
  match s.future with [] -> () | tab :: rest -> navigate tab (s.tab :: s.past) rest

(* cljs open-settings! <tab> — the tab the next activate applies.
   Consumed once; a plain open always lands on general like cljs's
   :ui/settings-open? = true *)
let pending_tab : string option ref = ref None
let prepare_window = ref (fun () -> ())
let open_window : (string option -> unit) option ref = ref None

let navigate_file (file : [ `Config | `Css ]) =
  let path = match file with `Config -> Sdk_config.config_path | `Css -> "logseq/custom.css" in
  Ui_services.nav_set_hash (Runtime.nav_hash ("#/file/" ^ Ui_services.uri_encode_component path))

let open_file = ref navigate_file

let open_detached () =
  match !open_window with
  | None -> false
  | Some show when repo () <> "" ->
      let tab = !pending_tab in
      pending_tab := None;
      show tab;
      true
  | Some _ -> false

let open_at tab = pending_tab := Some tab

let clear_pending_tab () = pending_tab := None

(* The macOS menu owns Cmd+comma, while SDL can deliver the same physical
   key to the in-app keymap immediately afterwards. Remember only a very
   recent menu open so that duplicate key delivery can be suppressed
   without affecting direct menu clicks or later shortcuts. *)
let menu_opened_at = ref (-1.)

let note_menu_open () = menu_opened_at := Js.Date.now ()

let consume_menu_open_shortcut () =
  let recent = !menu_opened_at >= 0. && Js.Date.now () -. !menu_opened_at < 500. in
  menu_opened_at := -1.;
  recent

(* common-util/page-name-sanity-lc approximation: lowercase + strip boundary
   slashes (path normalization is not needed for the settings lookups) *)
let page_name_lc s =
  let s = String.trim s in
  let n = String.length s in
  let i = ref 0 and j = ref n in
  while !i < !j && s.[!i] = '/' do
    incr i
  done;
  while !j > !i && s.[!j - 1] = '/' do
    decr j
  done;
  String.lowercase_ascii (String.sub s !i (!j - !i))

let pull repo q lookup =
  Runtime.invoke3 "thread-api/pull" (Wire.String repo) (Wire.String q)
    lookup

let pull_journal repo =
  let* w =
    pull repo "[:block/uuid :logseq.property.journal/title-format]"
      (Wire.Keyword "logseq.class/Journal")
  in
  Js.Promise.resolve
    (match w with
     | Wire.Map _ -> (
         match Wire.map_get_uuid w "block/uuid" with
         | Some u ->
             let fmt =
               match
                 Wire.get w "logseq.property.journal/title-format"
               with
               | Some (Wire.String s) -> Some s
               | _ -> None
             in
             Some (u, fmt)
         | None -> None)
     | _ -> None)

(* The journal format belongs to the open graph, including when settings
   are closed or edited from a separate window. *)
let journal_request = ref 0

let journal_context r =
  incr journal_request;
  let request = !journal_request in
  let cell = state () in
  fun () -> ready () && state () == cell && request = !journal_request && r = repo ()

let load_journal_format r =
  let current = journal_context r in
  ignore
    ((let* journal = pull_journal r in
    let uuid, fmt =
      match journal with
      | Some (u, f) ->
          (Some u, Option.value f ~default:initial.date_format)
      | None -> (None, initial.date_format)
    in
    if current () then begin
      let s = value () in
      if s.journal_uuid <> uuid || s.date_format <> fmt then
        set (fun s -> {s with journal_uuid = uuid; date_format = fmt})
    end;
    Js.Promise.resolve ())
    |> Js.Promise.catch (fun error ->
      if current () then Ui_services.log_error ("Journal format load failed", error);
      Js.Promise.resolve ()))

let bind_journal_format ctx model =
  let scope = ctx.Lui_ui.ui_scope in
  let cell = state () in
  (* A model publication on the same graph must preserve the settings
     pane's controls and any save already in flight. *)
  let repo_signal = Signal.own_signal scope (Signal.map (fun m -> m.Model.repo) model) in
  let graph = Signal.own_signal scope (Signal.cutoff ( = ) repo_signal) in
  let refresh () =
    if not (Ui_services.env_publishing ()) then
      Option.iter load_journal_format (Signal.get graph)
  in
  ignore (Signal.own scope (Signal.subscribe ~emit_initial:true graph (fun _ ->
    Signal.update cell (fun s -> {s with journal_uuid = None;
      date_format = initial.date_format; date_format_saving = false });
    refresh ())));
  let watch = { Subs_state.w_all = false; w_tags = [];
    w_keys = [Subs_state.watch_key "attr" (Wire.Keyword "logseq.property.journal/title-format")] } in
  let sub = Runtime.on_sync ~watch (fun _ ->
    if ready () && state () == cell && not (value ()).date_format_saving then refresh ()) in
  Signal.on_dispose scope (fun () -> Runtime.off_sync sub)

let activate () =
  let tab =
    match !pending_tab with
    | Some t -> pending_tab := None; t
    | None -> "general"
  in
  (Ui_services.dom_body ()).Ui_services.set_attr "data-settings-tab" tab;
  if ready () then begin
    Signal.set (state ()) { (value ()) with tab; query = ""; past = []; future = [] };
    if (value ()).journal_uuid = None then
      Option.iter load_journal_format (Runtime.model ()).Model.repo
  end

let deactivate () =
  incr lifecycle_revision;
  Ui_services.doc_rm_data "settingsTab"

(* ---- config.edn accessors ---- *)

let config_get key = Wire.get (Runtime.model ()).Model.graph_config key

let config_bool key ~default =
  match config_get key with Some (Wire.Bool b) -> b | _ -> default

let map_assoc key v kvs =
  let rec go acc = function
    | [] -> List.rev ((Wire.Keyword key, v) :: acc)
    | ((k, _) as kv) :: rest -> (
        match k with
        | Wire.Keyword s when s = key ->
            List.rev_append acc ((k, v) :: rest)
        | _ -> go (kv :: acc) rest)
  in
  go [] kvs

let map_dissoc key kvs =
  List.filter
    (fun (k, _) ->
      match k with Wire.Keyword s -> s <> key | _ -> true)
    kvs

let save_config ?(on_saved = fun () -> ())
    ?(on_error = fun () -> Toast.error (I18n.t "ui/save-changes-error")) origin transform =
  match Sdk_config.mutate_config origin transform with
  | write ->
      ignore
        ((let* () = write in
          on_saved ();
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ -> on_error (); Js.Promise.resolve ()))
  | exception _ -> on_error ()

let set_config ?on_saved key v =
  save_config ?on_saved (repo ()) (fun cfg ->
    match cfg with
    | Wire.Map kvs -> Wire.Map (map_assoc key v kvs)
    | _ -> invalid_arg "Graph configuration must be an EDN map")

let config_set_bool key b = set_config key (Wire.Bool b)

let config_toggle key ~default =
  config_set_bool key (not (config_bool key ~default))

(* cljs update-home-page: blank clears :default-home/:page; a name is only
   stored when a :block/name match exists *)
type home_result =
  | Home_ok
  | Home_missing
  | Home_error

let set_home_page name k =
  let r = repo () in
  let write page_opt =
    save_config ~on_saved:(fun () -> k Home_ok) ~on_error:(fun () -> k Home_error)
      r (fun cfg ->
        let home =
          match Wire.get cfg "default-home" with
          | Some (Wire.Map kvs) -> kvs
          | _ -> []
        in
        let home' =
          match page_opt with
          | Some n -> map_assoc "page" (Wire.String n) home
          | None -> map_dissoc "page" home
        in
        match cfg with
        | Wire.Map kvs -> Wire.Map (map_assoc "default-home" (Wire.Map home') kvs)
        | _ -> invalid_arg "Graph configuration must be an EDN map")
  in
  if String.trim name = "" then write None
  else
    match pull r "[:db/id]"
      (Wire.Array [ Wire.Keyword "block/name"; Wire.String (page_name_lc name) ]) with
    | lookup ->
        ignore
          ((let* w = lookup in
            Js.Promise.resolve
              (match w with
               | Wire.Map _ -> write (Some name)
               | Wire.Nil -> k Home_missing
               | _ -> k Home_error))
           |> Js.Promise.catch (fun _ -> k Home_error; Js.Promise.resolve ()))
    | exception _ -> k Home_error

(* ---- storage-backed prefs ---- *)

(* cljs storage/get reads values with reader/read-string and storage/set
   writes pr-str, so cljs-written booleans appear quoted ("true"/"false");
   accept both quoted and raw forms. *)
let storage_bool key ~default =
  match Ui_services.storage_get key with
  | Some "true" | Some "\"true\"" -> true
  | Some "false" | Some "\"false\"" -> false
  | Some _ -> default
  | None -> default

let storage_set_bool key b =
  Ui_services.storage_set key (if b then "\"true\"" else "\"false\"")

let supports_automatic_backups () =
  String.starts_with ~prefix:"Logseq Native/" (Ui_services.env_user_agent ())

let automatic_backups () = storage_bool "automatic-backups" ~default:true
let set_automatic_backups on =
  storage_set_bool "automatic-backups" on;
  poke ()

let document_mode () = storage_bool "mode?" ~default:false

let toggle_document_mode () =
  storage_set_bool "mode?" (not (document_mode ()));
  poke ()

let doc_mode_newline () =
  document_mode () && not (config_bool "shortcut/doc-mode-enter-for-new-block?" ~default:false)

let toggle_recent () =
  set (fun state -> {state with highlight_recent = not state.highlight_recent;
    recent_blocks = Recent_blocks.empty})

let set_recent_days days =
  Ui_services.storage_set "highlight-recent-days" (string_of_int days);
  set (fun state -> {state with recent_days = days})

let clear_recent () =
  if ready () then set (fun state -> {state with recent_blocks = Recent_blocks.empty})

let refresh_recent ~current:is_latest uuids =
  let state = value () in
  let current = capture_context () in
  let route = (Runtime.model ()).Model.route in
  let threshold = Ui_services.time_now () -. float_of_int state.recent_days *. 86400000. in
  let items = List.map (fun uuid -> Wire.Map [
      Wire.kw "id", Wire.Uuid uuid;
      Wire.kw "opts", Wire.Map [Wire.kw "children?", Wire.Bool false]]) uuids in
  ignore (let* result = Runtime.invoke2 "thread-api/get-blocks"
      (Wire.String (Runtime.repo ())) (Wire.Array items) in
    if is_latest () && current () && (Runtime.model ()).Model.route = route
       && (value ()).highlight_recent && (value ()).recent_days = state.recent_days then begin
      let rows = match result with Wire.Array rows | Wire.List rows -> rows
        | _ -> invalid_arg "recent blocks: invalid get-blocks response" in
      let recent_blocks = List.fold_left (fun recent row ->
          match Wire.get row "block" with
          | Some block ->
              let updated = match Wire.get block "block/updated-at" with
                | Some (Wire.Int n) -> Some (float_of_int n)
                | Some (Wire.Int64 n) -> Some (Int64.to_float n)
                | Some (Wire.Float n) -> Some n
                | _ -> None in
              (match Wire.map_get_uuid block "block/uuid", updated with
               | Some uuid, Some updated when updated > threshold -> Recent_blocks.add uuid recent
               | _ -> recent)
          | None -> recent) Recent_blocks.empty rows in
      set (fun state -> {state with recent_blocks})
    end;
    Js.Promise.resolve ())

(* cljs ui-handler/toggle-wide-mode!: storage + ls-wide-mode on
   main#app-container-wrapper *)
let apply_wide_mode on =
  match Ui_services.dom_query "#app-container-wrapper" with
  | Some el ->
      (if on then el.Ui_services.add_class else el.Ui_services.remove_class)
        "ls-wide-mode"
  | None -> ()

let set_wide_mode on =
  storage_set_bool "wide-mode" on;
  poke ();
  apply_wide_mode on

let toggle_wide_mode () =
  set_wide_mode (not (storage_bool "wide-mode" ~default:false))

let set_shortcut_tooltip on =
  storage_set_bool "shortcut-tooltip?" on;
  poke ()


let developer_mode () = storage_bool "developer-mode" ~default:false
let set_developer_mode on =
  storage_set_bool "developer-mode" on;
  poke ()


let plugin_system () = storage_bool "lsp-core-enabled" ~default:true
let set_plugin_system on =
  storage_set_bool "lsp-core-enabled" on;
  poke ()


(* Plugin activation is decided once at startup (cljs defonce
   lsp-enabled?): setup/autoload gates read this snapshot, and the
   features pane compares the live pref against it to offer a restart.
   Forced by the boot gates before any UI toggle can run. *)
let plugin_system_boot = ref None

let plugin_system_boot () =
  match !plugin_system_boot with
  | Some value -> value
  | None ->
      let value = plugin_system () in
      plugin_system_boot := Some value;
      value

let plugin_restart_required () = plugin_system () <> plugin_system_boot ()

(* macOS Quick Capture OS registration failure reported by the native
   host: RegisterEventHotKey rejected the preferred binding and the
   previous OS binding was kept. The keymap row surfaces this until a
   later registration succeeds or the binding is cleared. *)
let quick_capture_failure : Keymap_data.global_hotkey option ref = ref None

let note_quick_capture_failure target =
  quick_capture_failure := Some target;
  poke ()

let clear_quick_capture_failure () =
  match !quick_capture_failure with
  | None -> ()
  | Some _ ->
      quick_capture_failure := None;
      poke ()

let quick_capture_failed () = !quick_capture_failure

(* ---- accent color (theme.cljs accent-color effect) ---- *)

let current_accent () =
  match Ui_services.storage_get "radix-color" with
  | Some v -> (
      let v = Ui_services.storage_unquote v in
      let name = if String.starts_with ~prefix:":" v then
        String.sub v 1 (String.length v - 1) else v in
      if Ui_theme.valid_accent name then name else begin
        Ui_services.log_error_message ("Unknown stored theme accent: " ^ name);
        Ui_services.storage_remove "radix-color";
        "logseq"
      end)
  | None -> "logseq"

let set_accent name =
  Ui_theme.apply_accent name;
  Ui_services.storage_set "radix-color" (Ui_services.storage_quote (":" ^ name))

(* ---- editor font (state/set-editor-font! + theme.cljs effect) ---- *)

type font_cfg =
  { ftype : string
  ; fglobal : bool
  }

let default_font_cfg = { ftype = "default"; fglobal = false }

(* Native text backends build their cascade after the first installed
   named face. Keep generic families last, including on minimal Linux
   installs where only the distribution's fonts may be present. *)
let cjk_font_family ~lang kind =
  let platform windows apple linux =
    if Sys.win32 then windows else if Ui_services.env_is_mac () then apple else linux
  in
  let serif = kind = "serif" in
  let companion region sans roman =
    let windows, apple, linux = if serif then roman else sans in
    let style = if serif then "Serif" else "Sans" in
    let noto = "Noto " ^ style in
    let fallback =
      [noto ^ " CJK " ^ region; noto ^ " " ^ region; "Source Han " ^ style ^ " " ^ region; linux] in
    let fallback =
      if kind = "mono" then ("Noto Sans Mono CJK " ^ region) :: fallback else fallback in
    let western, generic =
      match kind with
      | "serif" -> "Lyon-Text, Georgia, Times New Roman, Noto Serif, Liberation Serif, DejaVu Serif", "serif"
      | "mono" ->
          platform "Consolas, Courier New" "Menlo" "Noto Sans Mono, DejaVu Sans Mono, Liberation Mono",
          "monospace"
      | "system" -> platform "Segoe UI" "Helvetica Neue" "Noto Sans, DejaVu Sans", "system-ui, sans-serif"
      | _ -> "var(--ls-font-family, var(--lx-font-family)), Inter", "sans-serif"
    in
    Some (String.concat ", " (western :: platform [windows] [apple] [] @ fallback @ [generic]))
  in
  if not (Ui_services.env_native_block_controls ()) then None else
  match String.split_on_char '-' (String.lowercase_ascii lang) with
  | "zh" :: tags when List.exists (fun tag -> List.mem tag ["hant"; "tw"; "hk"; "mo"]) tags ->
      companion "TC"
        ("Microsoft JhengHei UI, Microsoft JhengHei", "PingFang TC", "WenQuanYi Zen Hei")
        ("PMingLiU, MingLiU", "Songti TC", "AR PL UMing TW")
  | "zh" :: _ ->
      companion "SC"
        ("Microsoft YaHei UI, Microsoft YaHei", "PingFang SC", "WenQuanYi Zen Hei")
        ("SimSun", "Songti SC", "AR PL UMing CN")
  | "ja" :: _ ->
      companion "JP"
        ("Yu Gothic UI, Meiryo UI", "Hiragino Sans", "IPAGothic")
        ("Yu Mincho, MS Mincho", "Hiragino Mincho ProN", "IPAMincho")
  | "ko" :: _ ->
      companion "KR"
        ("Malgun Gothic", "Apple SD Gothic Neo", "NanumGothic")
        ("Batang", "AppleMyungjo", "NanumMyeongjo")
  | _ -> None

let editor_font_family ?(apple = false) kind =
  match cjk_font_family ~lang:(Ui_services.doc_preferred_lang ()) kind with
  | Some family -> family
  | None ->
      match kind with
      | "serif" -> if apple then "Georgia" else "Lyon-Text, Georgia, ui-serif, serif"
      | "mono" -> if apple then "Menlo" else "iawriter-mono, Nitti, Menlo, Courier, monospace"
      | "system" -> "system-ui, sans-serif"
      | _ -> if apple then "Inter" else "var(--lx-font-stack)"

let current_editor_font () =
  match Ui_services.storage_get "editor-font" with
  | Some v -> (
      let parsed =
        try Some (Edn.parse (Ui_services.storage_unquote v))
        with Edn.Parse_error _ -> None
      in
      match parsed with
      | Some (Wire.Map kvs) ->
          let m = Wire.Map kvs in
          let invalid = ref false in
          let ftype =
            match Wire.get m "type" with
            | Some (Wire.String s) -> s
            | None -> "default"
            | Some _ ->
                invalid := true;
                "default"
          in
          let fglobal =
            match Wire.get m "global" with
            | Some (Wire.Bool b) -> b
            | None -> false
            | Some _ ->
                invalid := true;
                false
          in
          if !invalid then report_invalid_preference "editor-font";
          { ftype; fglobal }
      | _ ->
          report_invalid_preference "editor-font";
          default_font_cfg)
  | None -> default_font_cfg

let application_font_family ~apple () =
  let font = current_editor_font () in
  editor_font_family ~apple (if font.fglobal then font.ftype else "default")

let interface_font_family ~apple () =
  let font = current_editor_font () in
  editor_font_family ~apple (if font.fglobal then font.ftype else "system")

let write_editor_font cfg =
  Ui_services.storage_set "editor-font"
    (Ui_services.storage_quote
       (Edn.to_string
          (Wire.Map
             [ (Wire.Keyword "type", Wire.String cfg.ftype)
             ; (Wire.Keyword "global", Wire.Bool cfg.fglobal)
             ])));
  Ui_services.doc_set_data "font" cfg.ftype;
  Ui_services.doc_set_data "font-global"
    (if cfg.fglobal then "true" else "false");
  poke ()

let set_editor_font_type t =
  let cur = current_editor_font () in
  write_editor_font { cur with ftype = t }

let set_editor_font_global b =
  let cur = current_editor_font () in
  write_editor_font { cur with fglobal = b }

(* ---- date format (Journal class title-format property) ---- *)

let set_date_format fmt =
  let current = capture_context () in
  match (value ()).journal_uuid with
  | Some uuid ->
      let same_graph = journal_context (repo ()) in
      let owns_save () = same_graph () && (current () || (value ()).journal_uuid = Some uuid) in
      set (fun s -> { s with date_format_saving = true });
      (let* _ = Sdk_util.apply_op_for_repo ~origin:User_edit (repo ()) "set-block-property"
           [ Wire.Uuid uuid
           ; Wire.Keyword "logseq.property.journal/title-format"
           ; Wire.String fmt
           ] in
       let saved = current () && owns_save () in
       if owns_save () then set (fun s -> { s with date_format = fmt; date_format_saving = false });
       Js.Promise.resolve saved)
      |> Js.Promise.catch (fun error ->
          if owns_save () then set (fun s -> { s with date_format_saving = false });
          Ui_services.log_error ("Journal format save failed", error);
          Js.Promise.reject (Failure "Journal format save failed"))
  | None -> Js.Promise.reject (Failure "Journal settings have not loaded")

let focus_keymap_search () =
  match Ui_services.dom_query ".cp__shortcut-page-x input" with
  | Some input -> input.Ui_services.focus ()
  | None -> ()
