(* The toolbar indicator and details popup share one view on web and desktop. *)
open Lui_elements
open Promise_ext

let recent_controls_visible ~graphs ~resolved (model : Model.t) =
  Rtc_flows.logged_in () && Rtc_flows.rtc_group ()
  && List.exists (fun (graph : Graphs_ops.remote_graph) ->
       model.repo = Some (Graph.full_graph_name graph.name)
       && (resolved = model.repo || (graph.uuid <> "" &&
           Option.bind model.rtc (fun rtc -> rtc.rtc_graph_uuid) = Some graph.uuid))) graphs

let recent_slider (ms : Model.t Signal.signal) : t = Lui_elements.scoped (fun ctx ->
  Settings_state.ensure ctx;
  let preferences = Settings_state.signal () in
  let auth = Rtc_flows.auth_signal ctx in
  let requested = Logseq_el.own ctx (Signal.map2
    (fun state session -> state.Settings_state.highlight_recent, session) preferences auth) in
  ignore (Signal.own ctx.ui_scope
    (Signal.subscribe ~emit_initial:true requested (fun (enabled, _) ->
      if enabled && Rtc_flows.rtc_group () then Graphs_ops.ensure_remote_graphs ())));
  let label state =
    if state.Settings_state.recent_days = 0 then I18n.t "header/highlight-recent-blocks"
    else I18n.tf "header/highlight-recent-blocks-days-ago" [string_of_int state.recent_days]
  in
  if_ ~test:(reactive (fun state model graphs resolved _ ->
      state.Settings_state.highlight_recent && recent_controls_visible ~graphs ~resolved model)
      preferences ms (Graphs_ops.remote_graphs_signal ctx)
      (Rtc_flows.resolved_rtc_repo_signal ctx) auth)
    (keyed ~source:(reactive (fun model -> [model.Model.repo, model.route]) ms)
      ~key:Fun.id ~cmp:Stdlib.compare ~mount:(fun _ -> Lui_elements.scoped (fun context ->
        Signal.on_dispose context.Lui_ui.ui_scope Settings_state.clear_recent;
        let request = Ui_effect.request () in
        let refresh () =
          let ticket = Ui_effect.issue request in
          Settings_state.refresh_recent
            ~current:(fun () -> Ui_effect.alive context.ui_scope && Ui_effect.is_current request ticket)
            (Lazy_children.all_mounted_uuids context)
        in
        let mounted = Lazy_children.mounted_uuids ~scope:"main" context in
        ignore (Signal.own context.ui_scope
          (Signal.subscribe ~emit_initial:false mounted (fun _ -> refresh ())));
        ignore (Ui_effect.timeout ~scope:context.ui_scope 0 refresh);
        row ~key:"recent-slider" ~gap:4 ~cross:`center ~width:280
          [ Ui_parts.string_prop Lui_protocol.AccessibilityLabel
              ~value:(reactive label preferences)
              (slider ~key:"recent-days" ~grow:1. ~height:20 ~label:(I18n.t "header/highlight-recent-blocks")
                ~data_attrs:(reactive (fun state -> ["data-tooltip", label state]) preferences)
                ~value:(reactive (fun state -> float_of_int state.Settings_state.recent_days /. 100.) preferences)
                ~on_change:(fun value ->
                  Tooltip.hide ();
                  Settings_state.set_recent_days (int_of_float (Float.round (value *. 100.)));
                  refresh ()) [])
          ; Ui_components.icon_button ~key:"recent-close" ~variant:`ghost ~size:`icon
              ~icon:(`app "x") ~label:(I18n.t "header/quit-highlight-recent-blocks")
              ~on_press:(fun _ -> Settings_state.toggle_recent ()) [] ]))))

let count field = function Some rtc -> field rtc | None -> 0
let sync_open = function Some rtc -> rtc.Model.rtc_lock | None -> false

let status ~online rtc =
  if not online || not (sync_open rtc) then None
  else Some (count (fun rtc ->
    rtc.Model.rtc_pending_local + rtc.rtc_pending_asset + rtc.rtc_pending_server) rtc = 0)

let button_class ~online rtc =
  let open_ = online && sync_open rtc in
  let syncing = open_ && count (fun r -> r.Model.rtc_pending_server) rtc > 0 in
  let queuing = count (fun r -> r.Model.rtc_pending_local + r.rtc_pending_asset) rtc > 0 in
  "cloud" ^ (if open_ then " on" else "")
  ^ (if syncing then " syncing" else "")
  ^ (if status ~online rtc = Some true then " idle" else "")
  ^ (if queuing then " queuing" else "")

let asset_names repo assets =
  Lui_elements.scoped (fun context ->
    let names = Signal.state context.ui_scheduler [] in
    let requests = List.map (fun (asset : Asset_progress.t) ->
      Wire.Map [ Wire.Keyword "id", Wire.Uuid asset.ap_id
               ; Wire.Keyword "opts", Wire.Map [Wire.Keyword "children?", Wire.Bool false] ])
      assets in
    ignore (let* result = Runtime.invoke2 "thread-api/get-blocks"
        (Wire.String repo) (Wire.List requests) in
      if Ui_effect.alive context.ui_scope then
        Runtime.signal_set names (List.filter_map (fun entry ->
          let block = Wire.get entry "block" in
          match Option.bind block (fun b -> Option.bind (Wire.get b "block/uuid") Wire.as_uuid),
                Option.bind block (fun b -> Wire.map_get_string b "block/title") with
          | Some id, Some title when title <> "" -> Some (id, title)
          | _ -> None) (Wire.elems result));
      Js.Promise.resolve ());
    reactive (fun names ->
      let title (asset : Asset_progress.t) =
        Option.value (List.assoc_opt asset.ap_id names) ~default:asset.ap_id in
      column ~gap:4
        (List.sort (fun a b -> String.compare (title a) (title b)) assets
         |> List.map (fun asset ->
             row ~key:asset.Asset_progress.ap_id ~gap:6 ~cross:`center
               (Option.fold ~none:[] ~some:(fun p ->
                  [ text ~font_size:"0.75rem" ~value:(Printf.sprintf "%d%%" (int_of_float (p *. 100.))) [] ])
                  (Asset_progress.fraction asset)
                @ [text ~min_width:0 ~overflow:`hidden ~white_space:`nowrap
                     ~text_overflow:`ellipsis ~value:(title asset) []]))))
      (Signal.value names))

let detail_toggle ~key ~label content =
  Lui_elements.scoped (fun context ->
    let opened = Signal.state context.ui_scheduler false in
    let label_icon = function true -> `app "chevron-down" | false -> `app "chevron-right" in
    column ~key ~gap:4
      [ Ui_components.button ~text:label ~variant:`ghost ~size:`sm ~padding_horizontal:0
          ~main:`start ~text_alignment:`start
          ~icon:(reactive label_icon (Signal.value opened))
          ~on_press:(fun _ -> Signal.update opened not) []
      ; if_ ~test:(Signal.value opened) content ])

let debug_text rtc =
  let option = Option.fold ~none:"nil" ~some:string_of_int in
  let field getter = Option.bind rtc getter in
  let pending = count (fun rtc -> rtc.Model.rtc_pending_local) rtc in
  let graph = Option.fold ~none:"nil" ~some:Fun.id (field (fun rtc -> rtc.Model.rtc_graph_uuid)) in
  let logs name log = Option.fold ~none:"" ~some:(fun value ->
    "\n :" ^ name ^ " " ^ Transit.to_string value) log in
  Printf.sprintf "{:pending-local-ops %d\n :graph-uuid %s\n :local-tx %s\n :remote-tx %s\n :rtc-state %s%s%s%s}"
    pending graph (option (field (fun rtc -> rtc.Model.rtc_local_tx)))
    (option (field (fun rtc -> rtc.Model.rtc_remote_tx)))
    (if sync_open rtc then ":open" else ":close")
    (logs "download" !Rtc_flows.download_log) (logs "upload" !Rtc_flows.upload_log)
    (logs "misc" !Rtc_flows.misc_log)

let missing_asset_delete_error () =
  Toast.error (I18n.t "sync/missing-asset-delete-error")

let delete_missing_asset_block repo (file : Model.rtc_missing_file) =
  match file.rmf_block_uuid, file.rmf_asset_type with
  | Some uuid, Some asset_type when uuid <> "" && asset_type <> "" ->
      Dialogs_state.ask
        ~title:(I18n.t "sync/missing-asset-delete-title")
        ~desc:(I18n.t "sync/missing-asset-delete-description")
        ~destructive:true
        ~confirm_label:(I18n.t "sync/missing-asset-delete-action")
        ~on_confirm:(fun () ->
          if repo = Runtime.repo () then begin
            let request =
              Wire.Map
                [ Wire.Keyword "id", Wire.Uuid uuid
                ; Wire.Keyword "opts"
                , Wire.Map [ Wire.Keyword "children?", Wire.Bool false ] ]
            in
            ignore
              ((let* result =
                  Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
                    (Wire.Array [ request ])
                in
                if repo <> Runtime.repo () then Js.Promise.resolve ()
                else
                  let block =
                    match Wire.elems result with
                    | [ entry ] -> Wire.get entry "block"
                    | _ -> None
                  in
                  let current_asset =
                    match block with
                    | Some block ->
                        Wire.map_get_string block "logseq.property.asset/type"
                        = Some asset_type
                        && (match Wire.get block "logseq.property.asset/external-url" with
                            | None | Some Wire.Nil | Some (Wire.String "") -> true
                            | _ -> false)
                    | None -> false
                  in
                  if not current_asset then Js.Promise.resolve ()
                  else
                    Outliner_ops.apply_and_refresh
                      [ Outliner_ops.delete_blocks [ uuid ] ])
               |> Js.Promise.catch (fun error ->
                    Ui_services.log_error ("missing asset delete failed", error);
                    missing_asset_delete_error ();
                    Js.Promise.resolve ()))
          end)
        ()
  | _ -> ()

let missing_file_row repo (file : Model.rtc_missing_file) =
  let title = Option.value file.rmf_block_title ~default:"" in
  let main_text = if title <> "" then title else file.rmf_file in
  row ~cross:`center ~gap:4
    ([ Icons.raw ~size:14. "alert-triangle"
     ; column ~gap:0 ~min_width:0
         ([ text ~min_width:0 ~overflow:`hidden ~white_space:`nowrap
              ~text_overflow:`ellipsis ~value:main_text [] ]
          @ if title <> "" then
              [ text ~font_size:"0.75rem" ~min_width:0 ~overflow:`hidden
                  ~white_space:`nowrap ~text_overflow:`ellipsis
                  ~foreground:"hsl(var(--muted-foreground))"
                  ~value:file.rmf_file [] ]
            else []) ]
     @ (match file.rmf_block_uuid with
        | Some _ ->
            [ Ui_components.icon_button ~variant:`ghost ~size:`icon
                ~icon:(`app "trash")
                ~label:(I18n.t "sync/missing-asset-delete-action")
                ~on_press:(fun _ -> delete_missing_asset_block repo file) [] ]
        | None -> []))

let details ~online ~repo rtc =
  let pending = count (fun rtc -> rtc.Model.rtc_pending_asset) rtc in
  let missing = Option.fold ~none:[] ~some:(fun rtc -> rtc.Model.rtc_missing_files) rtc in
  let missing_count = List.length missing in
  let assets = Asset_progress.in_flight repo in
  let by_direction dir = List.filter (fun p -> p.Asset_progress.ap_direction = dir) assets in
  let downloads = by_direction "download" and uploads = by_direction "upload" in
  let count_row key n =
    row ~key ~gap:4 ~cross:`center
      [text ~font_weight:500 ~value:(string_of_int n) []; text ~value:(I18n.t key) []] in
  let positive key n = if n > 0 then [count_row key n] else [] in
  let transfers key = function
    | [] -> []
    | assets -> [detail_toggle ~key ~label:(I18n.t1 key (string_of_int (List.length assets)))
                   (asset_names repo assets)]
  in
  Ui_components.with_props [Ui_components.Prop.font_size "0.875rem"]
  (column ~key:"rtc-details" ~padding:8 ~gap:4 ~min_width:230 ~max_width:320
    ~foreground:"var(--lx-gray-11, hsl(var(--muted-foreground)))"
    ([ text ~font_weight:500 ~margin_bottom:8
         ~value:(I18n.t (if online then "sync/online" else "sync/offline")) []
     ; count_row "sync/pending-local-changes" (count (fun r -> r.Model.rtc_pending_local) rtc) ]
     @ positive "sync/missing-asset-files" missing_count
     @ positive "sync/pending-asset-uploads" (max 0 (pending - missing_count))
     @ positive "sync/assets-uploading" (List.length uploads)
     @ positive "sync/assets-downloading" (List.length downloads)
     @ [ count_row "sync/pending-server-changes" (count (fun r -> r.Model.rtc_pending_server) rtc) ]
     @ (if missing = [] then [] else
          [detail_toggle ~key:"missing-files"
             ~label:(I18n.t1 "sync/missing-asset-files-count" (string_of_int missing_count))
             (column ~gap:4
                (text ~font_size:"0.75rem"
                   ~foreground:"hsl(var(--muted-foreground))"
                   ~value:(I18n.t "sync/missing-asset-files-description") []
                 :: List.map (missing_file_row repo) missing))])
     @ transfers "sync/assets-downloading-count" downloads
     @ transfers "sync/assets-uploading-count" uploads
     @ Option.fold ~none:[] ~some:(fun ms ->
         [text ~value:(I18n.t1 "sync/last-synced-time-label"
           (Ui_services.time_fmt_date (Int64.to_float ms))) []]) !Rtc_flows.last_sync_ms
     @ [detail_toggle ~key:"rtc-debug" ~label:(I18n.t "sync/more-debug-info")
          (Ui_components.with_props [Ui_components.Prop.user_select `text]
             (text ~as_:`Pre ~margin:0 ~white_space:`pre_wrap ~value:(debug_text rtc) []))]
     @ (if sync_open rtc then [] else
          [row ~margin_top:16 [Ui_components.button ~variant:`primary ~size:`sm
             ~text:(I18n.t "sync/start-sync") ~on_press:(fun _ -> Rtc_ops.start repo) []]])))

let toolbar_button ~key ?accessibility_identifier ~icon ~label ~on_press children =
  let control =
    Ui_components.button ~key ?accessibility_identifier ~text:"" ~label
      ~variant:`ghost ~size:`sm ~style_class:"ui__button as-ghost"
      ~width:32 ~height:32 ~padding:0 ~main:`center ~cross:`center
      ~on_press (Icons.raw ~size:20. icon :: children)
  in
  (* Web header styles set the resting and hover opacity for each theme. *)
  if Sys.backend_type = Sys.Native then Ui_components.chrome_button control else control

let button repo (rtc : Model.rtc option Signal.signal) =
  Lui_elements.scoped (fun ctx ->
    let opened = Signal.state ctx.ui_scheduler false in
    let assets = Asset_progress.signal ~scheduler:ctx.ui_scheduler in
    let logs = Rtc_flows.log_signal ~scheduler:ctx.ui_scheduler in
    let online = Signal.state ctx.ui_scheduler (Ui_services.env_online ()) in
    let subscribe = (Ui_services.get ()).dom.subscribe_window_event in
    List.iter (fun (name, value) ->
      Signal.on_dispose ctx.ui_scope (subscribe name (fun _ -> Runtime.signal_set online value)))
      ["online", true; "offline", false];
    let status_signal = Logseq_el.own ctx
      (Signal.map2 (fun online rtc -> online, rtc) (Signal.value online) rtc) in
    let status_dot =
      if Ui_services.env_css_animations () then [] else
        [ reactive (fun (online, rtc) ->
            match status ~online rtc with
            | None -> Logseq_el.nothing
            | Some idle ->
                Ui_components.with_props
                  [ Ui_components.Prop.position `absolute
                  ; Ui_components.Prop.inset_bottom 10.
                  ; Ui_components.Prop.inset_right 7. ]
                  (box ~width:7 ~height:7 ~corner_radius:4
                     ~background:(if idle then "var(--color-green-600, #16a34a)"
                                  else "var(--color-yellow-600, #ca8a04)") [])) status_signal ]
    in
    box ~key:repo ~style_class:"cp__rtc-sync-indicator"
      [ Ui_parts.class_signal status_signal
          (fun (online, rtc) -> "ui__button as-ghost " ^ button_class ~online rtc)
          (Ui_components.with_props [Ui_components.Prop.position `relative]
             (toolbar_button ~key:"rtc-sync" ~accessibility_identifier:"rtc-sync"
                ~icon:"cloud" ~label:(I18n.t "sync/status-label")
                ~on_press:(fun () -> Signal.update opened not) status_dot))
      ; if_ ~test:(Signal.value opened)
          (Ui_components.popover_card ~key:"rtc-popup" ~anchor:`below ~anchor_alignment:`end_
             ~on_dismiss:(fun _ -> Signal.set opened false)
             [scroll ~orientation:`vertical ~max_height:360
                [reactive (fun (online, rtc) _ _ -> details ~online ~repo rtc)
                   status_signal assets logs]]) ])
