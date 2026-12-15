(* Read-only page-history dialog. The worker reconstructs historical DB
   values in memory; this view only lists versions and renders their trees. *)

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

type detail_state =
  | Detail_empty
  | Detail_loading of version
  | Detail_error
  | Detail_ready of version * Model.block list

let page_size = 100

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

let fetch_versions ?before target =
  let before_wire = match before with
    | Some version -> Wire.Int version
    | None -> Wire.Nil
  in
  let* w =
    Runtime.invoke "thread-api/list-page-history"
      (wire_args (Runtime.repo ()) target.page_uuid
         [ before_wire; Wire.Int page_size ])
  in
  Js.Promise.resolve (versions_of_wire w)

let fetch_version target version =
  let* w =
    Runtime.invoke "thread-api/get-page-history-version"
      (wire_args (Runtime.repo ()) target.page_uuid [ Wire.Int version ])
  in
  match Wire.get w "tree" with
  | Some tree -> Js.Promise.resolve (Decode.blocks_of_wire tree)
  | None -> Js.Promise.reject (Invalid_argument "missing history tree")

let rec last_version = function
  | [] -> None
  | [ v ] -> Some v
  | _ :: rest -> last_version rest

let next_before_of_rows rows =
  if List.length rows < page_size then None
  else
    match last_version rows with
    | Some v -> Some (v.version_t - 1)
    | None -> None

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
  reactive
    (fun selected_version ->
      let selected = selected_version = Some v.version_t in
      Ui_components.button ~key:("phv-" ^ string_of_int v.version_t)
        ~accessibility_identifier:("page-history-version-" ^ string_of_int v.version_t)
        ~size:`sm ~height:(if v.username = None then 36 else 48) ~width:250
        ~main:`start ~cross:`center ~gap:8
        ~padding_horizontal:10 ~padding_vertical:4
        ~variant:(if selected then `secondary else `ghost)
        ~text:"" ~label:(version_label v) ~tooltip:(version_tooltip v)
        ~on_press:(fun _ -> on_select v)
        [ row ~key:"content" ~cross:`center ~gap:8 ~min_width:0 ~grow:1.
            [ text ~key:"dot" ~font_size:"8px"
                ~foreground:(if selected then "hsl(var(--primary))" else "hsl(var(--muted-foreground))")
                ~value:{js|●|js} []
            ; column ~key:"meta" ~gap:1 ~grow:1. ~min_width:0
                [ row ~key:"time-row" ~cross:`center ~gap:6 ~min_width:0
                    [ text ~key:"time" ~font_size:"0.8125rem" ~font_weight:(if selected then 600 else 500)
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
                   | None -> Logseq_el.nothing) ] ] ])
    (Signal.value selected_signal)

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

let rec history_block depth index (b : Model.block) : t =
  let uuid = Option.value b.Model.block_uuid ~default:("row-" ^ string_of_int depth ^ "-" ^ string_of_int index) in
  column ~key:("hb-" ^ uuid ^ "-" ^ string_of_int index) ~min_width:0
    [ row ~key:("hbr-" ^ uuid) ~cross:`start ~gap:8 ~min_width:0
        [ text ~key:("hbb-" ^ uuid) ~foreground:"hsl(var(--muted-foreground))" ~font_size:"8px" ~value:{js|●|js} []
        ; column ~key:("hbc-" ^ uuid) ~grow:1. ~min_width:0
            (Render.title_block ~self:uuid ~editable:false ~resolved:b.Model.block_title b) ]
    ; (match b.Model.block_children with
       | [] -> Logseq_el.nothing
       | children ->
           column ~key:("hbs-" ^ uuid) ~margin_left:18 ~min_width:0
             (List.mapi (history_block (depth + 1)) children)) ]

let detail_header v =
  row ~key:"ph-detail-head" ~main:`space_between ~cross:`center ~gap:12
    ~padding_horizontal:16 ~padding_vertical:12 ~border_width:1
    ~border_color:"hsl(var(--border))" ~background:"hsl(var(--background))" ~corner_radius:8
    [ row ~key:"ph-detail-title" ~cross:`center ~gap:8 ~min_width:0
        [ Icons.icon ~key:"clock" ~size:16. "clock"
        ; column ~key:"titles" ~gap:1 ~min_width:0
            [ text ~key:"title" ~font_size:"0.875rem" ~font_weight:600 ~value:(version_detail_title v) []
            ; text ~key:"version" ~font_size:"0.75rem" ~foreground:"hsl(var(--muted-foreground))"
                ~value:(version_tooltip v) []
            ; (match v.username with
               | Some username ->
                   row ~key:"author" ~cross:`center ~gap:4 ~min_width:0
                     [ Icons.icon ~key:"author-icon" ~size:12. "user"
                     ; text ~key:"author-name" ~font_size:"0.75rem"
                         ~foreground:"hsl(var(--muted-foreground))" ~min_width:0
                         ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
                         ~value:username [] ]
               | None -> Logseq_el.nothing) ] ]
    ; pill ~key:"readonly" ~icon_name:"lock" ~label:(U.t "page.history/read-only") ]

let detail_view detail =
  match detail with
  | Detail_empty ->
      centered_state ~key:"ph-detail-empty" ~icon_name:"history"
        ~label:(U.t "page.history/select-version") ()
  | Detail_loading v ->
      column ~key:"ph-detail-loading" ~gap:12 ~padding:12
        [ detail_header v
        ; centered_state ~key:"ph-detail-loading-state" ~icon_name:"history" ~label:(U.t "ui/loading") () ]
  | Detail_error ->
      centered_state ~key:"ph-detail-error" ~icon_name:"alert-triangle"
        ~label:(U.t "page.history/load-error") ~destructive:true ()
  | Detail_ready (v, blocks) ->
      column ~key:"ph-detail-ready" ~gap:8 ~padding:12
        ([ detail_header v ]
         @ (match blocks with
            | [] ->
                [ centered_state ~key:"ph-version-empty" ~icon_name:"file-off"
                    ~label:(U.t "page.history/empty-version") () ]
            | _ ->
                [ column ~key:"ph-blocks" ~gap:0 ~padding_vertical:8 ~padding_horizontal:8
                    (List.mapi (history_block 0) blocks) ]))

let body (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  match !current_target with
  | None -> column ~key:"ph-no-target" []
  | Some target ->
      let versions = Signal.state ctx.Lui_ui.ui_scheduler Versions_loading in
      let next_before = Signal.state ctx.Lui_ui.ui_scheduler None in
      let more_state = Signal.state ctx.Lui_ui.ui_scheduler More_ready in
      let selected = Signal.state ctx.Lui_ui.ui_scheduler None in
      let detail = Signal.state ctx.Lui_ui.ui_scheduler Detail_empty in
      let alive = ref true in
      Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> alive := false);
      let select_version v =
        Runtime.signal_set selected (Some v.version_t);
        Runtime.signal_set detail (Detail_loading v);
        ignore
          ((let* blocks = fetch_version target v.version_t in
            if !alive && Runtime.signal_get selected = Some v.version_t then
              Runtime.signal_set detail (Detail_ready (v, blocks));
            Js.Promise.resolve ())
           |> Js.Promise.catch (fun _ ->
                  if !alive then Runtime.signal_set detail Detail_error;
                  Js.Promise.resolve ()))
      in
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
            ; scroll ~key:"ph-detail-scroll" ~orientation:`vertical ~grow:1. ~min_width:0 ~height:528
                [ reactive detail_view (Signal.value detail) ] ] ])
