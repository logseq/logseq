(* Read-only page-history dialog. The worker resolves page versions through
   its temporal projection; this view only lists versions and renders trees. *)

open Promise_ext
open Lui_elements

module U = I18n

type target =
  { page_uuid : string
  ; page_title : string
  }

type version =
  { version_t : int
  ; created_at : float
  ; username : string option
  }

type versions_state =
  | Versions_loading
  | Versions_error
  | Versions_ready of version list

type more_state =
  | More_ready
  | More_loading
  | More_error

type detail_request_kind = Preview_request | Full_request

type detail_state =
  | Detail_empty
  | Detail_loading of version
  | Detail_error
  | Detail_ready of version * Model.block list * bool

let page_size = 100
let timeline_page_size = 4096

let current_target : target option ref = ref None

let open_dialog ~page_uuid ~page_title =
  current_target := Some { page_uuid; page_title };
  Dialogs_state.open_ "page-history"

let close_dialog () = Dialogs_state.close_named "page-history"

let int_of_wire = function
  | Wire.Int n -> Some n
  | Wire.Int64 n -> Some (Int64.to_int n)
  | Wire.Float n -> Some (int_of_float n)
  | _ -> None

let float_of_wire = function
  | Wire.Int n -> Some (float_of_int n)
  | Wire.Int64 n -> Some (Int64.to_float n)
  | Wire.Float n -> Some n
  | _ -> None

let string_of_wire = function
  | Wire.String s when String.trim s <> "" -> Some s
  | _ -> None

let versions_of_wire w =
  match w with
  | Wire.Array rows ->
      List.filter_map
        (fun row ->
          match int_of_wire (Option.value (Wire.get row "t") ~default:Wire.Nil) with
          | Some version_t ->
              Some
                { version_t
                ; created_at =
                    Option.value
                      (float_of_wire (Option.value (Wire.get row "created-at") ~default:Wire.Nil))
                      ~default:0.
                ; username =
                    Option.value (Wire.get row "username") ~default:Wire.Nil
                    |> string_of_wire
                }
          | None -> None)
        rows
  | _ -> []

let wire_args repo uuid extra =
  [ Wire.String repo; Wire.Uuid uuid ] @ extra

let fetch_versions ?before ?(limit = page_size) target =
  let before_wire = match before with
    | Some version -> Wire.Int version
    | None -> Wire.Nil
  in
  let* w =
    Runtime.invoke "thread-api/list-page-history"
      (wire_args (Runtime.repo ()) target.page_uuid
         [ before_wire; Wire.Int limit ])
  in
  Js.Promise.resolve (versions_of_wire w)

let rec last_version = function
  | [] -> None
  | [ v ] -> Some v
  | _ :: rest -> last_version rest

let next_before_of_rows ?(expected_size = page_size) rows =
  if List.length rows < expected_size then None
  else
    match last_version rows with
    | Some v -> Some (v.version_t - 1)
    | None -> None

let fetch_all_versions target =
  let rec loop before acc_reversed =
    let* rows = fetch_versions ?before ~limit:timeline_page_size target in
    let acc_reversed = List.rev_append rows acc_reversed in
    match next_before_of_rows ~expected_size:timeline_page_size rows with
    | Some next_before -> loop (Some next_before) acc_reversed
    | None -> Js.Promise.resolve (List.rev acc_reversed)
  in
  loop None []

type history_row_data =
  | Preview_row of string
  | Rich_row of Model.block

type history_flat_row =
  { history_depth : int
  ; history_key : string
  ; history_data : history_row_data
  }

let strip_history_block (b : Model.block) =
  { b with Model.block_children = []; block_embed_children = [] }

let history_block_key (b : Model.block) =
  match b.Model.block_uuid with
  | Some uuid -> uuid
  | None -> "db-" ^ string_of_int (Option.value b.Model.block_db_id ~default:(-1))

let same_history_data a b =
  match a, b with
  | Preview_row a, Preview_row b -> a = b
  | Rich_row a, Rich_row b -> a = b
  | _ -> false

let canonical_history_row cache depth key data =
  let candidate = { history_depth = depth; history_key = key; history_data = data } in
  match Hashtbl.find_opt cache key with
  | Some previous
    when previous.history_depth = depth && same_history_data previous.history_data data ->
      previous
  | _ ->
      Hashtbl.replace cache key candidate;
      candidate

let flatten_history_rows cache blocks =
  let rows = ref [] in
  let rec walk depth items =
    List.iter
      (fun item ->
        let stripped = strip_history_block item in
        let key = history_block_key stripped in
        rows := canonical_history_row cache depth key (Rich_row stripped) :: !rows;
        walk (depth + 1) item.Model.block_children)
      items
  in
  walk 0 blocks;
  List.rev !rows

let preview_rows_of_blocks cache blocks =
  let rows = ref [] in
  let rec walk depth items =
    List.iter
      (fun item ->
        let key = history_block_key item in
        rows := canonical_history_row cache depth key (Preview_row item.Model.block_title) :: !rows;
        walk (depth + 1) item.Model.block_children)
      items
  in
  walk 0 blocks;
  List.rev !rows

let preview_rows_of_wire cache w =
  match Wire.get w "rows" with
  | Some (Wire.Array rows) ->
      List.filter_map
        (fun row ->
          let uuid =
            Option.value (Wire.get row "uuid") ~default:Wire.Nil
            |> function
            | Wire.String value when value <> "" -> value
            | _ ->
                "db-" ^ string_of_int
                  (Option.value
                     (int_of_wire (Option.value (Wire.get row "db/id") ~default:Wire.Nil))
                     ~default:(-1))
          in
          let title =
            match Option.value (Wire.get row "title") ~default:Wire.Nil with
            | Wire.String value -> value
            | _ -> ""
          in
          match int_of_wire (Option.value (Wire.get row "level") ~default:Wire.Nil) with
          | Some level -> Some (canonical_history_row cache (max 0 (level - 1)) uuid (Preview_row title))
          | None -> None)
        rows
  | _ -> []

let fetch_preview target version =
  Runtime.invoke "thread-api/get-page-history-preview"
    (wire_args (Runtime.repo ()) target.page_uuid [ Wire.Int version ])

let fetch_version target version =
  let* w =
    Runtime.invoke "thread-api/get-page-history-version"
      (wire_args (Runtime.repo ()) target.page_uuid [ Wire.Int version ])
  in
  match Wire.get w "tree" with
  | Some tree -> Js.Promise.resolve (Decode.blocks_of_wire tree)
  | None -> Js.Promise.reject (Invalid_argument "missing history tree")

let pad2 n = if n < 10 then "0" ^ string_of_int n else string_of_int n

let day_key ms =
  let f = Ui_services.time_local_fields ms in
  f.year, f.month, f.day

let same_day a b = day_key a = day_key b

let day_label ms =
  if ms <= 0. then ""
  else
    let now = Ui_services.time_now () in
    if same_day ms now then U.t "page.history/today"
    else if same_day ms (now -. 86_400_000.) then U.t "page.history/yesterday"
    else Ui_services.time_fmt_date ms

let time_label ms =
  if ms <= 0. then ""
  else
    let f = Ui_services.time_local_fields ms in
    pad2 f.hours ^ ":" ^ pad2 f.minutes ^ ":" ^ pad2 f.seconds

let version_label v =
  let time = time_label v.created_at in
  if time = "" then U.tf "page.history/version" [ string_of_int v.version_t ]
  else time

let version_tooltip v =
  U.tf "page.history/version" [ string_of_int v.version_t ]

let version_detail_title v =
  let day = day_label v.created_at and time = time_label v.created_at in
  if day = "" then version_tooltip v
  else if time = "" then day
  else day ^ {js| · |js} ^ time

type version_group =
  { group_key : string
  ; group_label : string
  ; group_versions : version list
  }

let group_versions rows =
  let rec take_same key acc = function
    | v :: rest when day_key v.created_at = key -> take_same key (v :: acc) rest
    | rest -> List.rev acc, rest
  in
  let rec loop acc = function
    | [] -> List.rev acc
    | v :: rest ->
        let key = day_key v.created_at in
        let items, rest = take_same key [ v ] rest in
        let year, month, day = key in
        loop
          ({ group_key = string_of_int year ^ "-" ^ string_of_int month ^ "-" ^ string_of_int day
           ; group_label = day_label v.created_at
           ; group_versions = items
           }
           :: acc)
          rest
  in
  loop [] rows

let pill ~key ~icon_name ~label =
  row ~key ~cross:`center ~gap:4 ~padding_horizontal:8 ~padding_vertical:3
    ~corner_radius:999 ~background:"hsl(var(--secondary) / 0.65)"
    ~foreground:"hsl(var(--secondary-foreground))"
    [ Icons.icon ~key:(key ^ "-icon") ~size:12. icon_name
    ; text ~key:(key ^ "-text") ~font_size:"0.75rem" ~font_weight:500 ~value:label [] ]

let centered_state ~key ~icon_name ~label ?(destructive = false) () =
  column ~key ~height:180 ~grow:1. ~main:`center ~cross:`center ~gap:8 ~padding:16
    [ Icons.icon ~key:(key ^ "-icon") ~size:24. icon_name
    ; text ~key:(key ^ "-text") ~font_size:"0.875rem"
        ~foreground:(if destructive then "hsl(var(--destructive))" else "hsl(var(--muted-foreground))")
        ~value:label [] ]

let version_button ~selected_signal ~on_select ~is_current v =
  Ui_components.button ~key:("phv-" ^ string_of_int v.version_t)
    ~accessibility_identifier:("page-history-version-" ^ string_of_int v.version_t)
    ~size:`sm ~height:(if v.username = None then 36 else 48) ~width:250
    ~main:`start ~cross:`center ~gap:8
    ~padding_horizontal:10 ~padding_vertical:4
    ~variant:`ghost
    ~background:(reactive
      (fun selected_version ->
        if selected_version = Some v.version_t then "hsl(var(--secondary) / 0.7)" else "transparent")
      (Signal.value selected_signal))
    ~text:"" ~label:(version_label v) ~tooltip:(version_tooltip v)
    ~on_press:(fun _ -> on_select v)
    [ row ~key:"content" ~cross:`center ~gap:8 ~min_width:0 ~grow:1.
        [ text ~key:"dot" ~font_size:"8px"
            ~foreground:(reactive
              (fun selected_version ->
                if selected_version = Some v.version_t then "hsl(var(--primary))" else "hsl(var(--muted-foreground))")
              (Signal.value selected_signal))
            ~value:{js|●|js} []
        ; column ~key:"meta" ~gap:1 ~grow:1. ~min_width:0
            [ row ~key:"time-row" ~cross:`center ~gap:6 ~min_width:0
                [ text ~key:"time" ~font_size:"0.8125rem" ~font_weight:500
                    ~value:(version_label v) []
                ; (if is_current then
                     pill ~key:"current" ~icon_name:"check" ~label:(U.t "page.history/current")
                   else Logseq_el.nothing) ]
            ; (match v.username with
               | Some username ->
                   row ~key:"author" ~cross:`center ~gap:4 ~min_width:0
                     [ Icons.icon ~key:"author-icon" ~size:11. "user"
                     ; text ~key:"author-name" ~font_size:"0.6875rem"
                         ~foreground:"hsl(var(--muted-foreground))" ~grow:1. ~min_width:0
                         ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
                         ~value:username [] ]
               | None -> Logseq_el.nothing) ] ] ]

let versions_list ~selected_signal ~on_select rows =
  column ~key:"ph-vlist" ~gap:10 ~padding_vertical:4
    (List.concat
       (List.mapi
          (fun group_index group ->
            [ row ~key:("phg-label-" ^ group.group_key) ~cross:`center ~gap:6
                ~padding_horizontal:4 ~padding_vertical:4
                [ Icons.icon ~key:"icon" ~size:13. "calendar"
                ; text ~key:"label" ~font_size:"0.75rem" ~font_weight:600
                    ~foreground:"hsl(var(--muted-foreground))" ~value:group.group_label [] ]
            ; column ~key:("phg-" ^ group.group_key) ~gap:1
                (List.mapi
                   (fun index v ->
                      version_button ~selected_signal ~on_select
                        ~is_current:(group_index = 0 && index = 0) v)
                   group.group_versions)
            ])
          (group_versions rows)))

let history_flat_row (item : history_flat_row) : t =
  let uuid = item.history_key in
  let title, rich_block =
    match item.history_data with
    | Preview_row title -> title, None
    | Rich_row block -> block.Model.block_title, Some block
  in
  row ~key:("hfr-" ^ uuid) ~cross:`start ~gap:8 ~min_width:0
    ~margin_left:(item.history_depth * 18)
    ([ text ~key:("hfb-" ^ uuid) ~foreground:"hsl(var(--muted-foreground))" ~font_size:"8px" ~value:{js|●|js} [] ]
     @
     match rich_block with
     | Some block ->
         [ column ~key:("hfc-" ^ uuid) ~grow:1. ~min_width:0
             (Render.title_block ~self:uuid ~editable:false ~resolved:block.Model.block_title block) ]
     | _ ->
         [ text ~key:("hft-" ^ uuid) ~grow:1. ~min_width:0 ~font_size:"0.875rem"
             ~value:title [] ])

let clamp_ratio value = max 0. (min 1. value)

type timeline_index =
  { timeline_array : version array
  ; timeline_positions : (int, int) Hashtbl.t
  }

let timeline_index rows =
  let arr = Array.of_list rows in
  let positions = Hashtbl.create (max 16 (Array.length arr * 2)) in
  Array.iteri (fun index v -> Hashtbl.replace positions v.version_t index) arr;
  { timeline_array = arr; timeline_positions = positions }

let ratio_of_version index target =
  let count = Array.length index.timeline_array in
  if count <= 1 then 1.
  else
    match target with
    | None -> 1.
    | Some target ->
        (match Hashtbl.find_opt index.timeline_positions target with
         | None -> 1.
         | Some row_index ->
             float_of_int (count - 1 - row_index) /. float_of_int (count - 1))

let version_at_ratio index ratio =
  let count = Array.length index.timeline_array in
  if count = 0 then None
  else
    let oldest_index = count - 1 in
    let position =
      int_of_float ((clamp_ratio ratio *. float_of_int oldest_index) +. 0.5)
    in
    let position = max 0 (min oldest_index position) in
    let row_index = oldest_index - position in
    if row_index >= 0 && row_index < count then Some index.timeline_array.(row_index) else None

let find_version index target =
  match target with
  | None -> None
  | Some target ->
      Option.bind (Hashtbl.find_opt index.timeline_positions target)
        (fun row_index ->
          if row_index >= 0 && row_index < Array.length index.timeline_array then
            Some index.timeline_array.(row_index)
          else None)

let time_machine_metadata index scrubbed_signal =
  let version_of value = find_version index value in
  row ~key:"ph-tm-current" ~cross:`center ~gap:6 ~min_width:0
    [ text ~key:"time" ~font_size:"0.8125rem" ~font_weight:600
        ~value:(reactive
                  (fun value ->
                    match version_of value with
                    | Some v -> version_detail_title v
                    | None -> "")
                  scrubbed_signal)
        []
    ; text ~key:"version" ~font_size:"0.75rem"
        ~foreground:"hsl(var(--muted-foreground))"
        ~value:(reactive
                  (fun value ->
                    match version_of value with
                    | Some v -> version_tooltip v
                    | None -> "")
                  scrubbed_signal)
        []
    ; row ~key:"author" ~cross:`center ~gap:4 ~min_width:0
        ~opacity:(reactive
                    (fun value ->
                      match Option.bind (version_of value) (fun v -> v.username) with
                      | Some _ -> 1.
                      | None -> 0.)
                    scrubbed_signal)
        [ Icons.icon ~key:"author-icon" ~size:11. "user"
        ; text ~key:"author-name" ~font_size:"0.6875rem"
            ~foreground:"hsl(var(--muted-foreground))" ~min_width:0
            ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
            ~value:(reactive
                      (fun value ->
                        match Option.bind (version_of value) (fun v -> v.username) with
                        | Some username -> username
                        | None -> "")
                      scrubbed_signal)
            [] ] ]

let time_machine_panel rows ~scope ~scrubbed_signal ~on_scrub =
  let index = timeline_index rows in
  let track_rect = ref None in
  let dragging = ref false in
  let scrub detail ~final =
    match !track_rect with
    | Some (x, _, width, _) when width > 0. ->
        let ratio = clamp_ratio ((detail.Lui_protocol.x -. x) /. width) in
        (match version_at_ratio index ratio with
         | Some v -> on_scrub v ~final
         | None -> ())
    | _ -> ()
  in
  let measure_track f =
    Ui_effect.task ~scope
      (Ui_services.dom_measure_rect "page-history-time-machine-track")
      ~ok:(fun rect ->
        track_rect := Some rect;
        f ())
      ~error:(fun _ -> ())
  in
  let ratio_signal = Signal.map (fun value -> ratio_of_version index value) (Signal.value scrubbed_signal) in
  let track_visual =
    row ~key:"ph-tm-track-visual" ~cross:`center ~grow:1. ~min_width:0
      [ box ~key:"elapsed" ~height:3
          ~data_attrs:(reactive
            (fun ratio -> [ "style", "flex-grow:" ^ Printf.sprintf "%.6f" (max 0.001 ratio) ])
            ratio_signal)
          ~background:"hsl(var(--primary))" ~corner_radius:2 []
      ; box ~key:"knob" ~width:14 ~height:14 ~corner_radius:999
          ~background:"hsl(var(--primary))" ~border_width:2
          ~border_color:"hsl(var(--background))" []
      ; box ~key:"remaining" ~height:3
          ~data_attrs:(reactive
            (fun ratio -> [ "style", "flex-grow:" ^ Printf.sprintf "%.6f" (max 0.001 (1. -. ratio)) ])
            ratio_signal)
          ~background:"hsl(var(--border))" ~corner_radius:2 [] ]

  in
  column ~key:"ph-time-machine" ~gap:6 ~padding_horizontal:12 ~padding_vertical:10
    ~border_width:1 ~border_color:"hsl(var(--border))" ~corner_radius:8
    ~background:"hsl(var(--background))"
    [ row ~key:"ph-tm-head" ~main:`space_between ~cross:`center ~gap:10 ~min_width:0
        [ row ~key:"ph-tm-label" ~cross:`center ~gap:6
            [ Icons.icon ~key:"icon" ~size:14. "history"
            ; text ~key:"label" ~font_size:"0.75rem" ~font_weight:600
                ~foreground:"hsl(var(--muted-foreground))"
                ~value:(U.t "page.history/time-machine") [] ]
        ; time_machine_metadata index (Signal.value scrubbed_signal) ]
    ; Ui_components.with_props
        [ Ui_components.Prop.cursor `pointer; Ui_components.Prop.user_select `none ]
        (row ~key:"ph-tm-track" ~accessibility_identifier:"page-history-time-machine-track"
           ~cross:`center ~height:28 ~min_width:0
           ~data_attrs:[ "style", "touch-action:none" ]
           ~pointer_capture:true
           ~on_pointer_down:(fun detail ->
             if detail.Lui_protocol.button = 0 then begin
               dragging := true;
               measure_track (fun () -> scrub detail ~final:false)
             end)
           ~on_pointer_move:(fun detail ->
             if !dragging then scrub detail ~final:false)
           ~on_pointer_up:(fun detail ->
             if detail.Lui_protocol.button = 0 then begin
               dragging := false;
               scrub detail ~final:true
             end)
           ~on_pointer_cancel:(fun _ ->
             dragging := false;
             match find_version index (Runtime.signal_get scrubbed_signal) with
             | Some v -> on_scrub v ~final:true
             | None -> ())
           [ track_visual ])
    ; row ~key:"ph-tm-ends" ~main:`space_between ~cross:`center
        [ text ~key:"oldest" ~font_size:"0.6875rem"
            ~foreground:"hsl(var(--muted-foreground))" ~value:(U.t "page.history/oldest") []
        ; text ~key:"latest" ~font_size:"0.6875rem"
            ~foreground:"hsl(var(--muted-foreground))" ~value:(U.t "page.history/latest") [] ] ]

let detail_state_version = function
  | Detail_loading v | Detail_ready (v, _, _) -> Some v
  | Detail_empty | Detail_error -> None

let detail_header detail_signal =
  row ~key:"ph-detail-head" ~main:`space_between ~cross:`center ~gap:12
    ~padding_horizontal:16 ~padding_vertical:12 ~border_width:1
    ~border_color:"hsl(var(--border))" ~background:"hsl(var(--background))" ~corner_radius:8
    [ row ~key:"ph-detail-title" ~cross:`center ~gap:8 ~min_width:0
        [ Icons.icon ~key:"clock" ~size:16. "clock"
        ; column ~key:"titles" ~gap:1 ~min_width:0
            [ text ~key:"title" ~font_size:"0.875rem" ~font_weight:600
                ~value:(reactive
                          (fun detail ->
                            match detail_state_version detail with
                            | Some v -> version_detail_title v
                            | None -> "")
                          detail_signal)
                []
            ; text ~key:"version" ~font_size:"0.75rem" ~foreground:"hsl(var(--muted-foreground))"
                ~value:(reactive
                          (fun detail ->
                            match detail_state_version detail with
                            | Some v -> version_tooltip v
                            | None -> "")
                          detail_signal)
                []
            ; row ~key:"author" ~cross:`center ~gap:4 ~min_width:0
                ~opacity:(reactive
                            (fun detail ->
                              match Option.bind (detail_state_version detail) (fun v -> v.username) with
                              | Some _ -> 1.
                              | None -> 0.)
                            detail_signal)
                [ Icons.icon ~key:"author-icon" ~size:12. "user"
                ; text ~key:"author-name" ~font_size:"0.75rem"
                    ~foreground:"hsl(var(--muted-foreground))" ~min_width:0
                    ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
                    ~value:(reactive
                              (fun detail ->
                                match Option.bind (detail_state_version detail) (fun v -> v.username) with
                                | Some username -> username
                                | None -> "")
                              detail_signal)
                    [] ] ] ]
    ; pill ~key:"readonly" ~icon_name:"lock" ~label:(U.t "page.history/read-only") ]

let detail_status detail_signal =
  let status_of = function
    | Detail_empty -> U.t "page.history/select-version", false
    | Detail_loading _ -> U.t "ui/loading", false
    | Detail_error -> U.t "page.history/load-error", true
    | Detail_ready (_, [], true) -> U.t "page.history/empty-version", false
    | Detail_ready _ -> "", false
  in
  text ~key:"ph-detail-status" ~font_size:"0.875rem" ~padding_horizontal:16
    ~foreground:(reactive (fun detail -> if snd (status_of detail) then "hsl(var(--destructive))" else "hsl(var(--muted-foreground))") detail_signal)
    ~data_attrs:(reactive
      (fun detail ->
        let label, _ = status_of detail in
        [ "style", if label = "" then "display:none" else "display:block" ])
      detail_signal)
    ~value:(reactive (fun detail -> fst (status_of detail)) detail_signal)
    []

let body (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  match !current_target with
  | None -> column ~key:"ph-no-target" []
  | Some target ->
      let versions = Signal.state ctx.Lui_ui.ui_scheduler Versions_loading in
      let next_before = Signal.state ctx.Lui_ui.ui_scheduler None in
      let more_state = Signal.state ctx.Lui_ui.ui_scheduler More_ready in
      let selected = Signal.state ctx.Lui_ui.ui_scheduler None in
      let scrubbed = Signal.state ctx.Lui_ui.ui_scheduler None in
      let timeline_versions = Signal.state ctx.Lui_ui.ui_scheduler [] in
      let detail = Signal.state ctx.Lui_ui.ui_scheduler Detail_empty in
      let detail_rows = Signal.state ctx.Lui_ui.ui_scheduler [] in
      let row_cache : (string, history_flat_row) Hashtbl.t = Hashtbl.create 256 in
      let alive = ref true in
      let request_inflight = ref false in
      let queued_version = ref None in
      let request_serial = ref 0 in
      let last_requested = ref None in
      let request_target = ref None in
      let blocks_cache : (int, Model.block list) Hashtbl.t = Hashtbl.create 16 in
      let preview_cache : (int, history_flat_row list) Hashtbl.t = Hashtbl.create 64 in
      let remember_blocks version blocks =
        if Hashtbl.length blocks_cache >= 16 then Hashtbl.reset blocks_cache;
        Hashtbl.replace blocks_cache version blocks
      in
      let remember_preview version rows =
        if Hashtbl.length preview_cache >= 64 then Hashtbl.reset preview_cache;
        Hashtbl.replace preview_cache version rows
      in
      let publish_ready v blocks =
        remember_blocks v.version_t blocks;
        Runtime.signal_set detail_rows (flatten_history_rows row_cache blocks);
        Runtime.signal_set detail (Detail_ready (v, blocks, true))
      in
      Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> alive := false);
      let rec start_request request_id kind v =
        request_inflight := true;
        (match Runtime.signal_get detail with
         | Detail_empty | Detail_error -> Runtime.signal_set detail (Detail_loading v)
         | Detail_loading _ | Detail_ready _ -> ());
        (match kind with
         | Preview_request ->
             ignore
               ((let* w = fetch_preview target v.version_t in
                 if !alive then begin
                   let rows = preview_rows_of_wire row_cache w in
                   remember_preview v.version_t rows;
                   if request_id = !request_serial
                      && !request_target = Some v.version_t then begin
                     Runtime.signal_set detail_rows rows;
                     Runtime.signal_set detail (Detail_ready (v, [], false))
                   end
                 end;
                 finish_request request_id;
                 Js.Promise.resolve ())
                |> Js.Promise.catch (fun _ ->
                       if !last_requested = Some (kind, v.version_t) then last_requested := None;
                       if !alive && request_id = !request_serial
                          && !request_target = Some v.version_t then
                         Runtime.signal_set detail Detail_error;
                       finish_request request_id;
                       Js.Promise.resolve ()))
         | Full_request ->
             ignore
               ((let* blocks = fetch_version target v.version_t in
                 if !alive && request_id = !request_serial
                    && !request_target = Some v.version_t then
                   publish_ready v blocks;
                 finish_request request_id;
                 Js.Promise.resolve ())
                |> Js.Promise.catch (fun _ ->
                       if !last_requested = Some (kind, v.version_t) then last_requested := None;
                       if !alive && request_id = !request_serial
                          && !request_target = Some v.version_t then
                         Runtime.signal_set detail Detail_error;
                       finish_request request_id;
                       Js.Promise.resolve ())))
      and finish_request request_id =
        request_inflight := false;
        match !queued_version with
        | Some (next_kind, next, next_id) when next_id > request_id && !alive ->
            queued_version := None;
            start_request next_id next_kind next
        | _ -> queued_version := None
      in
      let issue_request kind v =
        request_target := Some v.version_t;
        (match kind with
         | Full_request -> Runtime.signal_set selected (Some v.version_t)
         | Preview_request -> ());
        if !last_requested <> Some (kind, v.version_t) then begin
          last_requested := Some (kind, v.version_t);
          incr request_serial;
          let request_id = !request_serial in
          (match kind, Hashtbl.find_opt blocks_cache v.version_t, Hashtbl.find_opt preview_cache v.version_t with
           | _, Some blocks, _ when !alive ->
               queued_version := None;
               (match kind with
                | Full_request -> publish_ready v blocks
                | Preview_request ->
                    Runtime.signal_set detail_rows (preview_rows_of_blocks row_cache blocks);
                    Runtime.signal_set detail (Detail_ready (v, [], false)))
           | Preview_request, None, Some rows when !alive ->
               queued_version := None;
               Runtime.signal_set detail_rows rows;
               Runtime.signal_set detail (Detail_ready (v, [], false))
           | _ ->
               if !request_inflight then queued_version := Some (kind, v, request_id)
               else if !alive then start_request request_id kind v)
        end
      in
      let preview_interval_ms = 32. in
      let preview_not_before = ref 0. in
      let preview_timer_pending = ref false in
      let pending_preview = ref None in
      let dispatch_preview v =
        let now = Js.Date.now () in
        if now >= !preview_not_before then begin
          preview_not_before := now +. preview_interval_ms;
          issue_request Preview_request v
        end else begin
          pending_preview := Some v;
          if not !preview_timer_pending then begin
            preview_timer_pending := true;
            let delay = max 1 (int_of_float (!preview_not_before -. now)) in
            ignore
              (Ui_effect.timeout ~scope:ctx.Lui_ui.ui_scope delay
                 (fun () ->
                   preview_timer_pending := false;
                   if !alive then
                     match !pending_preview with
                     | Some pending ->
                         pending_preview := None;
                         preview_not_before := Js.Date.now () +. preview_interval_ms;
                         issue_request Preview_request pending
                     | None -> ()))
          end
        end
      in
      let request_version kind v =
        Runtime.signal_set scrubbed (Some v.version_t);
        (match kind with
         | Full_request ->
             pending_preview := None;
             issue_request Full_request v
         | Preview_request -> dispatch_preview v)
      in
      let scrub_version v ~final = request_version (if final then Full_request else Preview_request) v in
      let select_version v = request_version Full_request v in
      let load_more before =
        Runtime.signal_set more_state More_loading;
        ignore
          ((let* rows = fetch_versions ~before target in
            if !alive then begin
              (match Runtime.signal_get versions with
               | Versions_ready existing ->
                   Runtime.signal_set next_before (next_before_of_rows rows);
                   Runtime.signal_set versions (Versions_ready (existing @ rows))
               | _ ->
                   Runtime.signal_set next_before (next_before_of_rows rows);
                   Runtime.signal_set versions (Versions_ready rows));
              Runtime.signal_set more_state More_ready
            end;
            Js.Promise.resolve ())
           |> Js.Promise.catch (fun _ ->
                  if !alive then Runtime.signal_set more_state More_error;
                  Js.Promise.resolve ()))
      in
      ignore
        ((let* rows = fetch_versions target in
          if !alive then begin
            Runtime.signal_set next_before (next_before_of_rows rows);
            Runtime.signal_set versions (Versions_ready rows);
            match rows with
            | first :: _ -> select_version first
            | [] -> ()
          end;
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ ->
                if !alive then Runtime.signal_set versions Versions_error;
                Js.Promise.resolve ()));
      ignore
        ((let* rows = fetch_all_versions target in
          if !alive then Runtime.signal_set timeline_versions rows;
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()));
      let load_more_button before =
        reactive
          (fun state ->
            match state with
            | More_loading ->
                Ui_components.button ~key:"ph-more-loading" ~size:`sm ~variant:`ghost ~disabled:true
                  ~text:(U.t "ui/loading") ~on_press:(fun _ -> ()) []
            | More_ready | More_error ->
                column ~key:"ph-more-wrap" ~cross:`center ~gap:4 ~padding_vertical:8
                  [ (match state with
                     | More_error ->
                         text ~key:"ph-more-error" ~font_size:"0.75rem" ~foreground:"hsl(var(--destructive))"
                           ~value:(U.t "page.history/load-error") []
                     | _ -> Logseq_el.nothing)
                  ; Ui_components.button ~key:"ph-more" ~size:`sm ~variant:`outline
                      ~text:(U.t "page.history/load-more")
                      ~on_press:(fun _ -> load_more before) [] ])
          (Signal.value more_state)
      in
      column ~key:"page-history" ~gap:12 ~min_width:0
        [ row ~key:"ph-head" ~main:`space_between ~cross:`center
            [ row ~key:"ph-title" ~cross:`center ~gap:10 ~min_width:0
                [ Icons.icon ~key:"ph-icon" ~size:20. "history"
                ; column ~key:"ph-title-text" ~gap:2 ~min_width:0
                    [ heading ~key:"ph-h" ~level:`h3 ~font_size:"1rem" ~font_weight:600
                        ~value:target.page_title []
                    ; text ~key:"ph-subtitle" ~font_size:"0.8125rem"
                        ~foreground:"hsl(var(--muted-foreground))"
                        ~value:(U.t "page/history") [] ] ]
            ; pill ~key:"ph-readonly" ~icon_name:"lock" ~label:(U.t "page.history/read-only") ]
        ; reactive
            (fun timeline_rows ->
              if List.length timeline_rows < 2 then Logseq_el.nothing
              else time_machine_panel timeline_rows ~scope:ctx.Lui_ui.ui_scope ~scrubbed_signal:scrubbed ~on_scrub:scrub_version)
            (Signal.value timeline_versions)
        ; row ~key:"ph-main" ~gap:14 ~cross:`start ~min_width:0
            [ column ~key:"ph-side" ~gap:6 ~width:284 ~padding_horizontal:6
                ~border_width:1 ~border_color:"hsl(var(--border))" ~corner_radius:8
                [ text ~key:"ph-versions-title" ~font_size:"0.75rem" ~font_weight:600
                    ~foreground:"hsl(var(--muted-foreground))" ~padding_horizontal:6 ~margin_top:10
                    ~value:(U.t "page.history/versions") []
                ; scroll ~key:"ph-versions-scroll" ~orientation:`vertical ~width:282 ~height:528
                    [ reactive
                        (fun state ->
                          match state with
                          | Versions_loading ->
                              centered_state ~key:"ph-vloading" ~icon_name:"history" ~label:(U.t "ui/loading") ()
                          | Versions_error ->
                              centered_state ~key:"ph-verror" ~icon_name:"alert-triangle"
                                ~label:(U.t "page.history/load-error") ~destructive:true ()
                          | Versions_ready [] ->
                              centered_state ~key:"ph-vempty" ~icon_name:"history"
                                ~label:(U.t "page.history/no-versions") ()
                          | Versions_ready rows ->
                              column ~key:"ph-vrows" ~gap:0 ~padding_horizontal:6
                                [ versions_list ~selected_signal:selected ~on_select:select_version rows
                                ; reactive
                                    (fun next_before_value ->
                                      match next_before_value with
                                      | Some before -> load_more_button before
                                      | None -> Logseq_el.nothing)
                                    (Signal.value next_before) ])
                        (Signal.value versions) ] ]
            ; scroll ~key:"ph-detail-scroll" ~accessibility_identifier:"page-history-detail-scroll"
                ~orientation:`vertical ~grow:1. ~min_width:0 ~height:528
                [ column ~key:"ph-detail-content" ~gap:8 ~padding:12 ~min_width:0
                    [ detail_header (Signal.value detail)
                    ; detail_status (Signal.value detail)
                    ; column ~key:"ph-blocks" ~gap:0 ~padding_vertical:8 ~padding_horizontal:8 ~min_width:0
                        [ Virt_list.list ~key_of:(fun row -> row.history_key)
                            ~scroll_parent_id:"page-history-detail-scroll" ~overscan:8
                            ~estimate_size:(fun _ -> 28.)
                            ~data_sig:(fun dctx ->
                              Some
                                (Signal.map Array.of_list (Signal.value detail_rows)
                                 |> Signal.own_signal dctx.Lui_ui.ui_scope))
                            ~same_item:(fun a b -> a == b)
                            ~render:history_flat_row
                            (Array.of_list (Signal.get_state detail_rows)) ] ] ] ] ])
