(* Inline read-only page Time Machine. The worker resolves page versions
   through its temporal projection; this view owns only version scrubbing and
   read-only rendering inside the current page. *)

open Promise_ext
open Lui_elements

module U = I18n
module S = Editor_state
module Sem = Ui_theme.Semantic

type target =
  { repo : string
  ; page_uuid : string
  ; page_title : string
  }

type version =
  { version_t : int
  ; created_at : float
  ; username : string option
  ; is_baseline : bool
  }

type versions_state =
  | Versions_loading
  | Versions_error
  | Versions_ready of version list

type detail_request_kind = Preview_request | Full_request

type detail_state =
  | Detail_empty
  | Detail_loading of version
  | Detail_error
  | Detail_ready of version * bool

let timeline_page_size = 4096

type session =
  { target : target option Signal.state
  ; versions_state : versions_state Signal.state
  ; timeline_versions : version list Signal.state
  ; scrubbed : int option Signal.state
  ; detail : detail_state Signal.state
  ; detail_blocks : Model.block list Signal.state
  ; detail_page_title : string Signal.state
  ; detail_revision : int Signal.state
  ; mutable detail_area_data : (string, Properties_state.area_data) Hashtbl.t
  ; historical : bool Signal.state
  ; generation : int ref
  ; load_generation : int ref
  ; blocks_cache : (int, Model.block list) Hashtbl.t
  ; preview_cache : (int, Model.block list) Hashtbl.t
  ; raw_cache : (int, Wire.t) Hashtbl.t
  ; areas_cache : (int, (string, Properties_state.area_data) Hashtbl.t) Hashtbl.t
  ; page_title_cache : (int, string) Hashtbl.t
  ; request_inflight : bool ref
  ; queued_version : (int * detail_request_kind * version * int) option ref
  ; request_serial : int ref
  ; last_requested : (detail_request_kind * int) option ref
  ; request_target : int option ref
  ; preview_not_before : float ref
  ; preview_timer_id : int option ref
  ; pending_preview : version option ref
  }

let session_ref : session option ref = ref None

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
                ; is_baseline =
                    (match Wire.get row "baseline?" with
                     | Some (Wire.Bool true) -> true
                     | _ -> false)
                }
          | None -> None)
        rows
  | _ -> []

let wire_args repo uuid extra =
  [ Wire.String repo; Wire.Uuid uuid ] @ extra

let fetch_versions ?before ?(limit = timeline_page_size) target =
  let before_wire = match before with
    | Some version -> Wire.Int version
    | None -> Wire.Nil
  in
  let* w =
    Runtime.invoke "thread-api/list-page-history"
      (wire_args target.repo target.page_uuid [ before_wire; Wire.Int limit ])
  in
  Js.Promise.resolve (versions_of_wire w)

let rec last_version = function
  | [] -> None
  | [ v ] -> Some v
  | _ :: rest -> last_version rest

let next_before_of_rows ?(expected_size = timeline_page_size) rows =
  match last_version rows with
  | Some v when v.is_baseline -> None
  | Some v when List.length rows >= expected_size -> Some (v.version_t - 1)
  | _ -> None

let fetch_all_versions target =
  let rec loop before acc_reversed =
    let* rows = fetch_versions ?before ~limit:timeline_page_size target in
    let acc_reversed = List.rev_append rows acc_reversed in
    match next_before_of_rows ~expected_size:timeline_page_size rows with
    | Some next_before -> loop (Some next_before) acc_reversed
    | None -> Js.Promise.resolve (List.rev acc_reversed)
  in
  loop None []

(* Historical entity ids are not valid live-client entity ids. Keep the
   structural/visual payload, but detach mutable live metadata that the
   production row would otherwise fetch or join by accident. *)
let rec sanitize_history_block (b : Model.block) : Model.block =
  { b with
    Model.block_db_id = None
  ; block_reactions = []
  ; block_reaction_users = []
  ; block_reactions_loaded = true
  ; block_has_reactions = false
  ; block_db_collapsable = false
  ; block_children = List.map sanitize_history_block b.Model.block_children
  ; block_embed_children = List.map sanitize_history_block b.Model.block_embed_children
  }

let sanitize_history_tree blocks = List.map sanitize_history_block blocks

type preview_node =
  { preview_level : int
  ; preview_uuid : string
  ; preview_title : string
  ; mutable preview_children : preview_node list
  }

let preview_tree_of_wire w =
  match Wire.get w "rows" with
  | Some (Wire.Array rows) ->
      let items =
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
            | Some level -> Some (max 1 level, uuid, title)
            | None -> None)
          rows
      in
      let roots = ref [] and stack = ref [] in
      List.iter
        (fun (level, uuid, title) ->
          let node = { preview_level = level; preview_uuid = uuid; preview_title = title; preview_children = [] } in
          let rec unwind = function
            | parent :: rest when parent.preview_level >= level -> unwind rest
            | stack -> stack
          in
          stack := unwind !stack;
          (match !stack with
           | parent :: _ -> parent.preview_children <- node :: parent.preview_children
           | [] -> roots := node :: !roots);
          stack := node :: !stack)
        items;
      let rec finish node =
        { (Model.empty_block ~uuid:node.preview_uuid ~title:node.preview_title ~is_page:false) with
          Model.block_level = node.preview_level
        ; block_children = List.map finish (List.rev node.preview_children)
        }
      in
      List.rev_map finish !roots
  | _ -> []

let fetch_preview target version =
  Runtime.invoke "thread-api/get-page-history-preview"
    (wire_args target.repo target.page_uuid [ Wire.Int version ])

let rec collect_area_data table wire =
  let uuid =
    match Wire.get wire "block/uuid" with
    | Some (Wire.Uuid uuid) | Some (Wire.String uuid) -> uuid
    | _ -> ""
  in
  if uuid <> "" then begin
    let data = Properties_state.area_data_of_block_wire wire in
    if data <> Properties_state.empty_area_data then Hashtbl.replace table uuid data
  end;
  (match Wire.get wire "block/children" with
   | Some children -> List.iter (collect_area_data table) (Wire.elems children)
   | None -> ())

let area_data_of_tree ?page tree =
  let table = Hashtbl.create 64 in
  List.iter (collect_area_data table) (Wire.elems tree);
  (match page with
   | Some page_wire -> collect_area_data table page_wire
   | None -> ());
  table

let page_title_of_wire wire =
  match Wire.get wire "block/title" with
  | Some (Wire.String title) when title <> "" -> Some title
  | _ -> None

let fetch_version target version =
  let* w =
    Runtime.invoke "thread-api/get-page-history-version"
      (wire_args target.repo target.page_uuid [ Wire.Int version ])
  in
  match Wire.get w "tree" with
  | Some tree ->
      let page_wire = Wire.get w "page" in
      let page_title = Option.bind page_wire page_title_of_wire in
      Js.Promise.resolve
        ( Decode.blocks_of_wire tree
        , area_data_of_tree ?page:page_wire tree
        , page_title
        , tree )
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

let version_tooltip v =
  U.tf "page.history/version" [ string_of_int v.version_t ]

let version_detail_title v =
  let day = day_label v.created_at and time = time_label v.created_at in
  if day = "" then
    if v.is_baseline then U.t "page.history/oldest" else version_tooltip v
  else if time = "" then day
  else day ^ {js| · |js} ^ time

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
  row ~key:"tm-current" ~cross:`center ~gap:6 ~min_width:0
    [ text ~key:"time" ~font_size:"0.8125rem" ~font_weight:600
        ~foreground:Sem.text_primary
        ~value:(reactive
                  (fun value ->
                    match version_of value with
                    | Some v -> version_detail_title v
                    | None -> "")
                  scrubbed_signal)
        []
    ; text ~key:"version" ~font_size:"0.75rem"
        ~foreground:Sem.text_muted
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
            ~foreground:Sem.text_muted ~min_width:0
            ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
            ~value:(reactive
                      (fun value ->
                        match Option.bind (version_of value) (fun v -> v.username) with
                        | Some username -> username
                        | None -> "")
                      scrubbed_signal)
            [] ] ]

let cancel_preview_timer session =
  match !(session.preview_timer_id) with
  | Some id ->
      session.preview_timer_id := None;
      Ui_services.timers_clear_timeout id
  | None -> ()

let is_latest_version session version_t =
  match Runtime.signal_get session.timeline_versions with
  | latest :: _ -> version_t = latest.version_t
  | [] -> false

let refresh_historical session =
  let target = Runtime.signal_get session.target in
  let scrubbed = Runtime.signal_get session.scrubbed in
  let versions = Runtime.signal_get session.timeline_versions in
  let next =
    match target, scrubbed, versions with
    | Some _, Some selected, latest :: _ -> selected <> latest.version_t
    | _ -> false
  in
  if Runtime.signal_get session.historical <> next then
    Runtime.signal_set session.historical next

let bump_detail_revision session =
  Runtime.signal_set session.detail_revision
    (Runtime.signal_get session.detail_revision + 1)

let reset_request_state session =
  cancel_preview_timer session;
  session.request_inflight := false;
  session.queued_version := None;
  session.last_requested := None;
  session.request_target := None;
  session.preview_not_before := 0.;
  session.pending_preview := None

let reset_session session next_target =
  incr session.generation;
  session.load_generation := -1;
  reset_request_state session;
  History_selection.reset ();
  Hashtbl.reset session.blocks_cache;
  Hashtbl.reset session.preview_cache;
  Hashtbl.reset session.raw_cache;
  Hashtbl.reset session.areas_cache;
  Hashtbl.reset session.page_title_cache;
  session.detail_area_data <- Hashtbl.create 1;
  Runtime.signal_set session.detail_page_title
    (match next_target with
     | Some target -> target.page_title
     | None -> "");
  Runtime.signal_set session.target next_target;
  Runtime.signal_set session.versions_state Versions_loading;
  Runtime.signal_set session.timeline_versions [];
  Runtime.signal_set session.scrubbed None;
  Runtime.signal_set session.detail Detail_empty;
  Runtime.signal_set session.detail_blocks [];
  bump_detail_revision session;
  refresh_historical session

let close_session session =
  match Runtime.signal_get session.target with
  | None -> ()
  | Some _ -> reset_session session None

let open_session session ~page_uuid ~page_title =
  reset_session session (Some { repo = Runtime.repo (); page_uuid; page_title })

let toggle_inline ~page_uuid ~page_title =
  match !session_ref with
  | None -> ()
  | Some session ->
      (match Runtime.signal_get session.target with
       | Some current when current.repo = Runtime.repo () && current.page_uuid = page_uuid ->
           close_session session
       | _ -> open_session session ~page_uuid ~page_title)

let close_inline () =
  match !session_ref with
  | Some session -> close_session session
  | None -> ()

let () =
  History_selection.escape_handler :=
    (fun () ->
      match !session_ref with
      | Some session when Runtime.signal_get session.target <> None ->
          close_session session;
          true
      | _ -> false)

let hash_targets_page uuid =
  let hash = Ui_services.nav_hash () in
  let prefix = "#/page/" ^ uuid in
  let prefix_length = String.length prefix in
  String.length hash >= prefix_length
  && String.sub hash 0 prefix_length = prefix
  && (String.length hash = prefix_length
      || hash.[prefix_length] = '?'
      || hash.[prefix_length] = '&')

let create_session owner =
  { target = Signal.state owner None
  ; versions_state = Signal.state owner Versions_loading
  ; timeline_versions = Signal.state owner []
  ; scrubbed = Signal.state owner None
  ; detail = Signal.state owner Detail_empty
  ; detail_blocks = Signal.state owner []
  ; detail_page_title = Signal.state owner ""
  ; detail_revision = Signal.state owner 0
  ; historical = Signal.state owner false
  ; generation = ref 0
  ; load_generation = ref (-1)
  ; detail_area_data = Hashtbl.create 1
  ; blocks_cache = Hashtbl.create 16
  ; preview_cache = Hashtbl.create 64
  ; raw_cache = Hashtbl.create 16
  ; areas_cache = Hashtbl.create 16
  ; page_title_cache = Hashtbl.create 64
  ; request_inflight = ref false
  ; queued_version = ref None
  ; request_serial = ref 0
  ; last_requested = ref None
  ; request_target = ref None
  ; preview_not_before = ref 0.
  ; preview_timer_id = ref None
  ; pending_preview = ref None
  }

let ensure (ms : Model.t Signal.signal) =
  match !session_ref with
  | Some session -> session
  | None ->
      let session = create_session (Signal.signal_owner ms) in
      session_ref := Some session;
      ignore
        (Signal.subscribe ~emit_initial:false ms (fun (_ : Model.t) ->
             match Runtime.signal_get session.target with
             | None -> ()
             | Some target ->
                 let route_uuid =
                   match (Runtime.model ()).Model.route_page with
                   | Some page -> page.Model.page_uuid
                   | None -> None
                 in
                 if target.repo <> Runtime.repo ()
                    || (route_uuid <> Some target.page_uuid
                        && not (hash_targets_page target.page_uuid)) then
                   close_session session));
      session

let remember_blocks session version blocks =
  if Hashtbl.length session.blocks_cache >= 16 then begin
    Hashtbl.reset session.blocks_cache;
    Hashtbl.reset session.raw_cache;
    Hashtbl.reset session.areas_cache
  end;
  Hashtbl.replace session.blocks_cache version blocks

let remember_preview session version rows =
  if Hashtbl.length session.preview_cache >= 64 then Hashtbl.reset session.preview_cache;
  Hashtbl.replace session.preview_cache version rows

let inline_heading session =
  Ui_components.with_props [ Ui_components.Prop.padding_bottom 48 ]
    (column ~key:"time-machine-page-heading" ~min_width:0
    [ reactive
        (fun target title _revision ->
          match target with
          | Some target ->
              let area_data =
                Option.value
                  (Hashtbl.find_opt session.detail_area_data target.page_uuid)
                  ~default:Properties_state.empty_area_data
              in
              column ~key:"tm-heading-content" ~min_width:0
                [ row ~key:"tm-page-title-row" ~cross:`start ~gap:4 ~min_width:0
                    [ Properties_area.static_block_left_chips ~page_title:true
                        ~first_line:None ~scope:"history" ~uuid:target.page_uuid area_data
                    ; box ~key:"tm-page-title-cell" ~grow:1. ~min_width:0
                        [ heading ~level:`h1 ~key:"tm-page-title" ~margin:0
                            ~font_size:"var(--ls-page-title-size, 32px)"
                            ~font_weight:500 ~line_height:"1.38"
                            ~foreground:Sem.text_strong
                            ~data_attrs:
                              [ "data-testid", "page title"
                              ; "data-page-uuid", target.page_uuid ]
                            ~value:title [] ]
                    ; Properties_area.static_block_right_chips ~scope:"history"
                        ~uuid:target.page_uuid area_data ]
                ; Properties_area.static_page_area ~scope:"history"
                    ~uuid:target.page_uuid area_data ]
          | None -> Logseq_el.nothing)
        (Signal.value session.target)
        (Signal.value session.detail_page_title)
        (Signal.value session.detail_revision) ])

let time_machine_track rows ~scope ~alive ~scrubbed_signal ~historical_signal ~on_scrub ~on_escape =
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
    ignore
      (Ui_task.catch
         (Ui_task.bind
            (Ui_services.dom_measure_rect "page-history-time-machine-track")
            (fun rect ->
              if !alive then begin
                track_rect := Some rect;
                f ()
              end;
              Ui_task.resolve ()))
         (fun _ -> Ui_task.resolve ()))
  in
  let count = Array.length index.timeline_array in
  let current_row_index () =
    match Runtime.signal_get scrubbed_signal with
    | Some target -> Option.value (Hashtbl.find_opt index.timeline_positions target) ~default:0
    | None -> 0
  in
  let select_row_index row_index =
    if count > 0 then begin
      let row_index = max 0 (min (count - 1) row_index) in
      on_scrub index.timeline_array.(row_index) ~final:true
    end
  in
  let on_navigation_key (event : Lui_elements.navigation_key) =
    let step = if event.shift then 10 else 1 in
    let current = current_row_index () in
    match event.key with
    | "ArrowLeft" | "ArrowDown" -> select_row_index (current + step)
    | "ArrowRight" | "ArrowUp" -> select_row_index (current - step)
    | "PageDown" -> select_row_index (current + 10)
    | "PageUp" -> select_row_index (current - 10)
    | "Home" -> select_row_index (count - 1)
    | "End" -> select_row_index 0
    | "Escape" -> on_escape ()
    | _ -> ()
  in
  let slider_data_attrs value =
    let row_index =
      match value with
      | Some target -> Option.value (Hashtbl.find_opt index.timeline_positions target) ~default:0
      | None -> 0
    in
    let position = if count <= 0 then 0 else count - row_index in
    let value_text =
      match find_version index value with
      | Some v -> version_detail_title v
      | None -> ""
    in
    [ "style", "touch-action:none"
    ; "role", "slider"
    ; "tabindex", "0"
    ; "aria-label", U.t "page.history/time-machine"
    ; "aria-orientation", "horizontal"
    ; "aria-valuemin", "1"
    ; "aria-valuemax", string_of_int (max 1 count)
    ; "aria-valuenow", string_of_int (max 1 position)
    ; "aria-valuetext", value_text ]
  in
  let ratio_signal =
    Signal.own_signal scope
      (Signal.map (fun value -> ratio_of_version index value) (Signal.value scrubbed_signal))
  in
  let track_visual =
    row ~key:"tm-track-visual" ~cross:`center ~grow:1. ~min_width:0
      [ box ~key:"elapsed" ~height:3
          ~data_attrs:(reactive
            (fun ratio -> [ "style", "flex-grow:" ^ Printf.sprintf "%.6f" (max 0.001 ratio) ])
            ratio_signal)
          ~background:Sem.accent ~corner_radius:2 []
      ; box ~key:"knob" ~width:14 ~height:14 ~corner_radius:999
          ~background:Sem.accent ~border_width:2
          ~border_color:Sem.surface_elevated []
      ; box ~key:"remaining" ~height:3
          ~data_attrs:(reactive
            (fun ratio -> [ "style", "flex-grow:" ^ Printf.sprintf "%.6f" (max 0.001 (1. -. ratio)) ])
            ratio_signal)
          ~background:Sem.border_default ~corner_radius:2 [] ]
  in
  column ~key:"time-machine" ~gap:6
    [ Ui_components.with_props
        [ Ui_components.Prop.cursor `pointer; Ui_components.Prop.user_select `none ]
        (row ~key:"tm-track" ~accessibility_identifier:"page-history-time-machine-track"
           ~cross:`center ~height:28 ~min_width:0
           ~data_attrs:(reactive slider_data_attrs (Signal.value scrubbed_signal))
           ~on_navigation_key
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
    ; row ~key:"tm-ends" ~main:`space_between ~cross:`center
        [ Ui_parts.pressable
            ~on_press:(fun _ -> select_row_index (count - 1))
            (text ~key:"oldest" ~font_size:"0.6875rem"
               ~foreground:Sem.text_muted ~value:(U.t "page.history/oldest") [])
        ; Ui_parts.pressable
            ~on_press:(fun _ -> select_row_index 0)
            (text ~key:"latest" ~font_size:"0.6875rem"
               ~foreground:(reactive
                 (fun historical -> if historical then Sem.accent else Sem.text_muted)
                 historical_signal)
               ~value:(U.t "page.history/latest") []) ] ]

(* Browser copy accelerators need a real document selection. This invisible
   mirror supplies it; History_selection keeps focus on the visible Copy button
   because an invisible focused element is not accepted as a copy target. *)
let copy_source () : t =
  Ui_components.with_props
    [ Ui_components.Prop.position `fixed
    ; Ui_components.Prop.inset_left 0.
    ; Ui_components.Prop.inset_top 0.
    ; Ui_components.Prop.width 1
    ; Ui_components.Prop.height 1
    ; Ui_components.Prop.opacity 0.
    ; Ui_components.Prop.user_select `text
    ; Ui_components.Prop.pointer_enabled false ]
    (box ~key:"tm-copy-source"
       ~data_attrs:[ "data-history-copy-source", "true"; "aria-hidden", "true"; "tabindex", "-1" ]
       [ text ~key:"tm-copy-source-text"
           ~value:(reactive
             (fun (_state : S.t) -> History_selection.selected_markdown ())
             (S.signal ()))
           [] ])

let panel session : t =
 Lui_elements.scoped (fun ctx ->
  let scope = ctx.Lui_ui.ui_scope in
  let alive = ref true in
  Signal.on_dispose scope (fun () ->
    alive := false;
    cancel_preview_timer session);
  let valid target generation =
    !alive
    && !(session.generation) = generation
    && Runtime.signal_get session.target = Some target
  in
  let publish_page_title target v title_opt =
    let title =
      match title_opt with
      | Some title -> title
      | None ->
          Option.value
            (Hashtbl.find_opt session.page_title_cache v.version_t)
            ~default:target.page_title
    in
    Runtime.signal_set session.detail_page_title title
  in
  let publish_preview_rows target generation request_id v blocks title_opt =
    if valid target generation then begin
      remember_preview session v.version_t blocks;
      (match title_opt with
       | Some title -> Hashtbl.replace session.page_title_cache v.version_t title
       | None -> ());
      if request_id = !(session.request_serial)
         && !(session.request_target) = Some v.version_t then begin
        (* Preview rows do not carry property snapshots. Keep the previous
           version's areas mounted while scrubbing; the trailing rich request
           replaces them with exact temporal data instead of flickering empty. *)
        publish_page_title target v title_opt;
        Runtime.signal_set session.detail_blocks blocks;
        Runtime.signal_set session.detail (Detail_ready (v, false));
        bump_detail_revision session;
        History_selection.set_context ~version:v.version_t ~rich:false blocks
      end
    end
  in
  let publish_ready target generation request_id v raw_blocks area_data title_opt raw_tree =
    if valid target generation then begin
      (match title_opt with
       | Some title -> Hashtbl.replace session.page_title_cache v.version_t title
       | None -> ());
      let blocks = sanitize_history_tree raw_blocks in
      remember_blocks session v.version_t blocks;
      Hashtbl.replace session.raw_cache v.version_t raw_tree;
      Hashtbl.replace session.areas_cache v.version_t area_data;
      if request_id = !(session.request_serial)
         && !(session.request_target) = Some v.version_t then begin
        session.detail_area_data <- area_data;
        publish_page_title target v title_opt;
        Runtime.signal_set session.detail_blocks blocks;
        Runtime.signal_set session.detail (Detail_ready (v, true));
        bump_detail_revision session;
        History_selection.set_context ~version:v.version_t ~rich:true ~raw_blocks:(Wire.elems raw_tree) blocks
      end
    end
  in
  let rec start_request target generation request_id kind v =
    session.request_inflight := true;
    (match Runtime.signal_get session.detail with
     | Detail_empty | Detail_error -> Runtime.signal_set session.detail (Detail_loading v)
     | Detail_loading _ | Detail_ready _ -> ());
    (match kind with
     | Preview_request ->
         ignore
           ((let* w = fetch_preview target v.version_t in
             if valid target generation then begin
               let rows = preview_tree_of_wire w in
               let title_opt =
                 Option.bind (Wire.get w "page-title") string_of_wire
               in
               publish_preview_rows target generation request_id v rows title_opt
             end;
             finish_request target generation request_id;
             Js.Promise.resolve ())
            |> Js.Promise.catch (fun _ ->
                   if valid target generation then begin
                     if !(session.last_requested) = Some (kind, v.version_t) then
                       session.last_requested := None;
                     if request_id = !(session.request_serial)
                        && !(session.request_target) = Some v.version_t then
                       Runtime.signal_set session.detail Detail_error
                   end;
                   finish_request target generation request_id;
                   Js.Promise.resolve ()))
     | Full_request ->
         ignore
           ((let* blocks, area_data, title_opt, raw_tree = fetch_version target v.version_t in
             publish_ready target generation request_id v blocks area_data title_opt raw_tree;
             finish_request target generation request_id;
             Js.Promise.resolve ())
            |> Js.Promise.catch (fun _ ->
                   if valid target generation then begin
                     if !(session.last_requested) = Some (kind, v.version_t) then
                       session.last_requested := None;
                     if request_id = !(session.request_serial)
                        && !(session.request_target) = Some v.version_t then
                       Runtime.signal_set session.detail Detail_error
                   end;
                   finish_request target generation request_id;
                   Js.Promise.resolve ())))
  and finish_request target generation request_id =
    if !(session.generation) = generation then begin
      session.request_inflight := false;
      match !(session.queued_version) with
      | Some (queued_generation, next_kind, next, next_id)
        when queued_generation = generation && next_id > request_id && !alive ->
          session.queued_version := None;
          start_request target generation next_id next_kind next
      | _ -> session.queued_version := None
    end
  in
  let issue_request target kind v =
    let generation = !(session.generation) in
    session.request_target := Some v.version_t;
    if !(session.last_requested) <> Some (kind, v.version_t) then begin
      session.last_requested := Some (kind, v.version_t);
      incr session.request_serial;
      let request_id = !(session.request_serial) in
      (match kind, Hashtbl.find_opt session.blocks_cache v.version_t,
             Hashtbl.find_opt session.preview_cache v.version_t with
       | _, Some blocks, _ when valid target generation ->
           session.queued_version := None;
           (match kind with
            | Full_request ->
                if valid target generation then begin
                  session.detail_area_data <-
                    Option.value
                      (Hashtbl.find_opt session.areas_cache v.version_t)
                      ~default:session.detail_area_data;
                  publish_page_title target v None;
                  Runtime.signal_set session.detail_blocks blocks;
                  Runtime.signal_set session.detail (Detail_ready (v, true));
                  bump_detail_revision session;
                  (match Hashtbl.find_opt session.raw_cache v.version_t with
                   | Some raw_tree ->
                       History_selection.set_context ~version:v.version_t ~rich:true
                         ~raw_blocks:(Wire.elems raw_tree) blocks
                   | None ->
                       History_selection.set_context ~version:v.version_t ~rich:false blocks)
                end
            | Preview_request ->
                if valid target generation then begin
                  publish_page_title target v None;
                  Runtime.signal_set session.detail_blocks blocks;
                  Runtime.signal_set session.detail (Detail_ready (v, false));
                  bump_detail_revision session;
                  History_selection.set_context ~version:v.version_t ~rich:false blocks
                end)
       | Preview_request, None, Some rows when valid target generation ->
           session.queued_version := None;
           publish_page_title target v None;
           Runtime.signal_set session.detail_blocks rows;
           Runtime.signal_set session.detail (Detail_ready (v, false));
           bump_detail_revision session;
           History_selection.set_context ~version:v.version_t ~rich:false rows
       | _ ->
           if !(session.request_inflight) then
             session.queued_version := Some (generation, kind, v, request_id)
           else if valid target generation then
             start_request target generation request_id kind v)
    end
  in
  let preview_interval_ms = 32. in
  let dispatch_preview target v =
    let now = Ui_services.time_now () in
    if now >= !(session.preview_not_before) then begin
      session.preview_not_before := now +. preview_interval_ms;
      issue_request target Preview_request v
    end else begin
      session.pending_preview := Some v;
      if !(session.preview_timer_id) = None then begin
        let delay = max 1 (int_of_float (!(session.preview_not_before) -. now)) in
        let generation = !(session.generation) in
        let id =
          Ui_services.timers_timeout
            (fun () ->
              session.preview_timer_id := None;
              if valid target generation then
                match !(session.pending_preview) with
                | Some pending ->
                    session.pending_preview := None;
                    session.preview_not_before := Ui_services.time_now () +. preview_interval_ms;
                    issue_request target Preview_request pending
                | None -> ())
            delay
        in
        session.preview_timer_id := Some id
      end
    end
  in
  let request_version target kind v =
    Runtime.signal_set session.scrubbed (Some v.version_t);
    refresh_historical session;
    if is_latest_version session v.version_t then begin
      (* Latest version renders the live page directly; cancel any in-flight
         scrubbing preview or queued historical fetch to prevent thrashing. *)
      cancel_preview_timer session;
      session.pending_preview := None;
      session.queued_version := None;
      session.request_target := None;
      session.last_requested := None;
      History_selection.clear_selection ()
    end else
      match kind with
      | Full_request ->
          cancel_preview_timer session;
          session.pending_preview := None;
          issue_request target Full_request v
      | Preview_request -> dispatch_preview target v
  in
  let scrub_version target v ~final =
    request_version target (if final then Full_request else Preview_request) v
  in
  let start_loading target =
    let generation = !(session.generation) in
    if !(session.load_generation) <> generation then begin
      session.load_generation := generation;
      Runtime.signal_set session.versions_state Versions_loading;
      ignore
        ((let* rows = fetch_all_versions target in
          if valid target generation then begin
            Runtime.signal_set session.timeline_versions rows;
            Runtime.signal_set session.versions_state (Versions_ready rows);
            (match rows with
             | latest :: _ -> Runtime.signal_set session.scrubbed (Some latest.version_t)
             | [] -> ());
            refresh_historical session
          end;
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ ->
                if valid target generation then
                  Runtime.signal_set session.versions_state Versions_error;
                Js.Promise.resolve ()))
    end
  in
  let target_subscription =
    Signal.subscribe ~emit_initial:true (Signal.value session.target)
      (function
        | Some target -> start_loading target
        | None -> ())
  in
  Signal.on_dispose scope (fun () -> Signal.dispose_subscription target_subscription);
  let viewport = Ui_services.viewport_width_signal ~scheduler:ctx.Lui_ui.ui_scheduler ~scope in
  let geometry =
    Signal.own_signal scope
      (Signal.map
         (fun viewport_width ->
           let width = Float.min 760. (Float.max 280. (viewport_width -. 32.)) in
           let left = Float.max 16. ((viewport_width -. width) /. 2.) in
           int_of_float width, left)
         viewport)
  in
  let width_signal = Signal.own_signal scope (Signal.map fst geometry) in
  let left_signal = Signal.own_signal scope (Signal.map snd geometry) in
  let target_versions =
    Signal.own_signal scope
      (Signal.map2
         (fun target versions -> target, versions)
         (Signal.value session.target) (Signal.value session.versions_state))
  in
  reactive
    (fun (target_opt, versions_state) ->
      match target_opt with
      | None -> Logseq_el.nothing
      | Some target ->
          let content =
            match versions_state with
            | Versions_loading ->
                row ~key:"tm-loading" ~cross:`center ~gap:8 ~height:48
                  [ Icons.icon ~key:"loading-icon" ~size:14. "history"
                  ; text ~key:"loading-text" ~font_size:"0.8125rem"
                      ~foreground:Sem.text_muted ~value:(U.t "ui/loading") [] ]
            | Versions_error ->
                row ~key:"tm-error" ~cross:`center ~gap:8 ~height:48
                  [ Icons.icon ~key:"error-icon" ~size:14. "alert-triangle"
                  ; text ~key:"error-text" ~font_size:"0.8125rem"
                      ~foreground:Sem.danger_text ~value:(U.t "page.history/load-error") [] ]
            | Versions_ready [] ->
                row ~key:"tm-empty" ~cross:`center ~gap:8 ~height:48
                  [ Icons.icon ~key:"empty-icon" ~size:14. "history"
                  ; text ~key:"empty-text" ~font_size:"0.8125rem"
                      ~foreground:Sem.text_muted ~value:(U.t "page.history/no-versions") [] ]
            | Versions_ready rows ->
                let index = timeline_index rows in
                column ~key:"tm-loaded" ~gap:6
                  [ row ~key:"tm-head" ~main:`space_between ~cross:`center ~gap:10 ~min_width:0
                      [ row ~key:"tm-label" ~cross:`center ~gap:6
                          [ Icons.icon ~key:"icon" ~size:14. "history"
                          ; text ~key:"label" ~font_size:"0.75rem" ~font_weight:600
                              ~foreground:Sem.text_muted
                              ~value:(U.t "page.history/time-machine") [] ]
                      ; time_machine_metadata index (Signal.value session.scrubbed)
                      ; if_
                          ~test:(reactive
                            (fun (state : S.t) ->
                              state.S.selection_scope = "history"
                              && not (S.String_set.is_empty state.S.selected))
                            (S.signal ()))
                          (Ui_components.button ~key:"tm-copy" ~variant:`ghost
                             ~accessibility_identifier:"time-machine-copy"
                             ~label:(U.t "ui/copy") ~text:(U.t "ui/copy")
                             ~height:28 ~padding_horizontal:8 ~padding_vertical:0
                             ~data_attrs:[ "data-keep-selection", "true"; "data-history-copy-button", "true" ]
                             ~on_press:(fun _ -> ignore (History_selection.copy_selected ()))
                             [ Icons.icon ~key:"copy-icon" ~size:13. "copy" ])
                      ; Ui_components.button ~key:"tm-close" ~text:"" ~variant:`ghost
                          ~accessibility_identifier:"time-machine-close"
                          ~label:(U.t "ui/close") ~width:28 ~height:28 ~min_width:28 ~padding:0 ~gap:0
                          ~on_press:(fun _ -> close_inline ())
                          [ Icons.icon ~key:"close-icon" ~size:14. "x" ] ]
                  ; time_machine_track rows ~scope ~alive
                      ~scrubbed_signal:session.scrubbed
                      ~historical_signal:(Signal.value session.historical)
                      ~on_scrub:(scrub_version target)
                      ~on_escape:close_inline ]
          in
          Ui_components.with_props
            [ Ui_components.Prop.position `fixed
            ; Ui_components.Prop.inset_bottom 12.
            ; Ui_components.Prop.z_index 40
            ; Ui_components.Prop.shadow "0 10px 30px rgb(0 0 0 / 0.18)" ]
            (Ui_components.with_signal_props
               [ Ui_components.Prop.s_inset_left left_signal
               ; Ui_components.Prop.s_width width_signal ]
               (column ~key:"time-machine-panel" ~accessibility_identifier:"time-machine-panel"
                  ~gap:6 ~padding_horizontal:12 ~padding_vertical:10
                  ~border_width:1 ~border_color:Sem.border_default ~corner_radius:10
                  ~background:Sem.surface_elevated [ copy_source (); content ])))
    target_versions)
