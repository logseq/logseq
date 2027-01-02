(* Property value cells — declarative LUI components.

   Each cell is a semantic control per property type (web master's
   cell structure kept where it maps):
   - text:        the shared block editor, including autocomplete and
                  soft newlines and outline splits
   - url:         a link with an inline field for empty values
   - number:      same, commit parses Float
   - checkbox:    LUI checkbox; toggle writes Bool
   - date/datetime: ghost button opens an anchored popover with
                  a text_field (YYYY-MM-DD → journal-day ref;
                  datetime parses to ms epoch)
   - node/page/class/asset: chips of the current refs + a picker
                  button opening an anchored popover hosting
                  Properties_select.view (initial items + async search
                  + "New option")
   - closed-value: same picker dropdown over the row's closed values
   - logseq.property.class/extends: multi-toggle popover whose
                  menu_items carry ~checked (stays open across picks). Note: a
                  dropdown_menu only accepts menu-item children, so these
                  non-menu pickers use popover ~role:`menu instead

   Writes: create-property-text-block / save-block for text & url,
   set-block-property for direct edits, batch-set-property for picker values,
   remove-block-property /
   delete-property-value to clear. *)

open Promise_ext
open Lui_elements
module D = Properties_data
module S = Properties_state
module Sel = Properties_select
module W = Wire

let panel_column_gap = 12

(* The owner context a value cell is rendered for. *)
type ctx =
  { owner_key : string
  ; navigation_owner : Property_navigation.owner
  ; block_uuid : string
  ; block_id : int option
  ; refresh : unit -> unit
  ; is_page : bool
  ; class_schema : bool
  }

let property_control_id ctx ident =
  "property-nav-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident

let navigation_id ctx row = property_control_id ctx (Option.get (D.row_ident row))

let value_control ctx row ~enabled ~activate child =
  if enabled then Property_navigation.control ~id:(navigation_id ctx row) ~activate child
  else child

(* When the "add property" dialog creates a text/url value block it also
   marks the row for immediate editing — the next render shows the
   editor already open (cljs enters block editing right away). *)
let pending_edit : (string option * string * string * string) option ref = ref None

let set_pending_edit ?owner_key ~block_uuid ~ident ~value_uuid () =
  pending_edit := Some (owner_key, block_uuid, ident, value_uuid)

let has_pending_edit ~owner_key ~block_uuid ~ident ~value_uuid =
  match !pending_edit with
  | Some (owner, u, i, v) ->
      (owner = None || owner = Some owner_key)
      && u = block_uuid && i = ident && value_uuid = Some v
  | None -> false

let take_pending_edit ~owner_key ~block_uuid ~ident ~value_uuid =
  let matched = has_pending_edit ~owner_key ~block_uuid ~ident ~value_uuid in
  if matched then pending_edit := None;
  matched

(* A row may be mounted in the sidebar and multiple fitting candidates.
   Only the occurrence that opened the input should resume it after a save. *)
type active_edit = { occurrence : string * string * string; draft : string }
let active_editor : active_edit option ref = ref None

let row_key ctx row =
  ctx.owner_key, ctx.block_uuid, Option.get (D.row_ident row)

let active_edit ctx row =
  match !active_editor with
  | Some edit when edit.occurrence = row_key ctx row -> Some edit
  | _ -> None

let set_edit_buffer ctx row draft =
  active_editor := Some {occurrence = row_key ctx row; draft}

(* commit thunk of the currently open editor — bound inside
   scalar_edit_cell; editor_actions.enter_edit runs it via
   Editor_state.close_property_editor so a block editor opening commits
   the property editor (cljs single editing surface) *)
let close_editor : (unit -> unit) ref = ref (fun () -> ())

let () = Editor_state.close_property_editor := fun () -> !close_editor ()

(* ---------- writes ---------- *)

let set_scalar ctx ~ident ~value =
  ignore (let* _ = D.set_block_property ~block_uuid:ctx.block_uuid ~ident ~value in
    ctx.refresh ();
    Js.Promise.resolve ())

let set_picker_value ctx ~ident ~value =
  ignore (let* _ = D.batch_set_property ~block_uuids:[ctx.block_uuid] ~ident ~value in
    ctx.refresh ();
    Js.Promise.resolve ())

let select_reference ctx row id =
  let ident = D.row_ident row |> Option.value ~default:"" in
  if D.row_type row = "asset" then
    D.set_block_property ~block_uuid:ctx.block_uuid ~ident ~value:(W.Int id)
  else if List.mem (D.row_type row) [ "default"; "url" ] then
    (* Open text/url values are per-node copies. Do not mark the picker id
       as an already-resolved entity id: conversion must copy another
       node's value block instead of sharing it. *)
    D.batch_set_property ~block_uuids:[ctx.block_uuid] ~ident ~value:(W.Int id)
  else
    D.select_property_value ~block_uuids:[ctx.block_uuid] ~ident ~id

(* text/url: create a value block (or update the existing one) *)
let save_text_value ctx row new_title =
  let ident = D.row_ident row |> Option.value ~default:"" in
  let value = D.row_value row in
  let title = String.trim new_title in
  let write action =
    ignore (let* _ = action in
      ctx.refresh ();
      Js.Promise.resolve ()) in
  match title, D.ref_uuid value with
  | "", Some uuid ->
      write (D.delete_property_value ~block_uuid:ctx.block_uuid ~ident ~value:(W.Uuid uuid))
  | "", None when D.row_many row -> ()
  | "", None -> write (D.remove_block_property ~block_uuid:ctx.block_uuid ~ident)
  | _, Some uuid -> write (D.save_block ~uuid ~title)
  | _, None ->
      write (D.create_property_text_block ~block_uuid:ctx.block_uuid ~ident
        ~title ~new_block_id:(Ui_services.env_random_uuid ()) ())

let commit_or_cancel ctx row value =
  let ident = D.row_ident row |> Option.value ~default:"" in
  match D.row_type row with
  | "number" -> (
      if String.trim value = "" then (
        ignore (let* _ = D.remove_block_property ~block_uuid:ctx.block_uuid ~ident in
          ctx.refresh ();
          Js.Promise.resolve ());
        true)
      else
        match D.number_of_text value with
        | Some n -> set_scalar ctx ~ident ~value:(W.Float n); true
        | None -> false)
  | "string" | "json" ->
      ignore (let* _ =
        if String.trim value = "" then
          D.remove_block_property ~block_uuid:ctx.block_uuid ~ident
        else D.set_block_property ~block_uuid:ctx.block_uuid ~ident ~value:(W.String value)
        in
        ctx.refresh ();
        Js.Promise.resolve ());
      true
  | _ -> save_text_value ctx row value; true

(* ---------- date / datetime ---------- *)

(* parses "YYYY-MM-DD" -> journal day int YYYYMMDD *)
let parse_date s =
  let s = String.trim s in
  if String.length s <> 10 then None
  else Option.map (fun ms ->
    let f = Dates.fields ms in
    (f.year * 10000) + (f.month * 100) + f.day) (Dates.parse_local_datetime s)

let today_day () =
  let f = Ui_services.time_local_fields (Ui_services.time_now ()) in
  (f.year * 10000) + (f.month * 100) + f.day

let set_date ctx ident day =
  (let* id = D.resolve_journal_day day in
  set_picker_value ctx ~ident ~value:(W.Int id);
  Js.Promise.resolve ())
  |> ignore

let parse_ms = Dates.parse_local_datetime

let commit_date_text ctx ident ~is_datetime v =
  let v = String.trim v in
  if is_datetime then
    match if v = "" then Some (Ui_services.time_now ()) else parse_ms v with
    | Some ms -> set_picker_value ctx ~ident ~value:(W.Float ms)
    | None -> ()
  else
    let day =
      if v = "" then today_day ()
      else Option.value (parse_date v) ~default:(-1)
    in
    if day > 0 then set_date ctx ident day

(* ms epoch -> (y, m, d) *)
let ymd_of_ms ms =
  let f = Ui_services.time_local_fields ms in
  f.year, f.month, f.day

let ms_of_value = function
  | W.Date_ms i -> Some (Int64.to_float i)
  | W.Float f -> Some f
  | W.Int64 i -> Some (Int64.to_float i)
  | W.Int i -> Some (float_of_int i)
  | _ -> None

(* datetime values arrive as journal-page ref summaries — the day is
   block/journal-day (yyyymmdd); fall back to a raw ms number. The
   journal day must render as-is: routing it through a UTC-ms epoch
   and local getters would shift the day in timezones behind UTC *)
let ymd_of_datetime_value (v : W.t) : (int * int * int) option =
  match ms_of_value v with
  | Some ms -> Some (ymd_of_ms ms)
  | None -> (
      match W.get v "block/journal-day" with
      | Some (W.Int d) -> Some (d / 10000, d mod 10000 / 100, d mod 100)
      | _ -> None)

(* Only the label uses the configured format. The router recognizes the
   canonical Dates.journal_title_ymd when creating a missing journal. *)
let date_display value (settings : Settings_state.t) =
  match ymd_of_datetime_value value with
  | Some (y, m, d) ->
      let title = match D.entity_title_of value with
        | Some _ as title -> title
        | None -> Some (Journal_format.formatter_of_date settings.date_format (y, m, d)) in
      Render_inline.date_label ?title y m d
  | _ -> D.value_display value

(* ---------- select pickers (choices / node refs) ---------- *)

(* db/ids of the owner block's tags — the bare entity endpoint omits
   block/tags, so pull it explicitly like Pane_document.pull_entity *)
(* choice db/ids excluded by any of the owner's tags *)
let exclusions_for_tags tag_ids =
  let rec go acc = function
    | [] -> Js.Promise.resolve acc
    | id :: rest ->
        (let* ent =
          Runtime.invoke3 "thread-api/pull" (D.repo ())
            (W.String "[:db/id {:logseq.property/choice-exclusions [:db/id]}]")
            (W.Int id)
        in
        let excluded = match D.getf (D.untag ent) "logseq.property/choice-exclusions" with
          | Some xs -> List.filter_map D.entity_id_of (W.elems xs)
          | None -> [] in
        go (List.rev_append excluded acc) rest)
  in
  go [] tag_ids

(* choice shown for owner? — scoped choices need a tag intersection;
   exclusions apply only to unscoped global choices *)
let choice_visible choice tag_ids exclusions =
  let cid = D.entity_id_of choice in
  let scoped =
    match D.getf choice "logseq.property/choice-classes" with
    | Some w -> List.filter_map D.entity_id_of (W.elems w)
    | None -> []
  in
  let scoped_ok =
    scoped = [] || List.exists (fun t -> List.mem t tag_ids) scoped
  in
  let excluded =
    match cid with
    | Some c -> scoped = [] && List.mem c exclusions
    | None -> false
  in
  scoped_ok && not excluded

let closed_values_for_owner ~block_uuid values =
  let* block = Runtime.invoke3 "thread-api/pull" (D.repo ())
    (W.String "[:block/uuid {:block/tags [:db/id]}]") (D.uuid_ref block_uuid) in
  let tag_ids = Option.fold ~none:[] ~some:(fun w -> List.filter_map D.entity_id_of (W.elems w))
    (D.getf (D.untag block) "block/tags") in
  let* exclusions = exclusions_for_tags tag_ids in
  Js.Promise.resolve (List.filter (fun choice -> choice_visible choice tag_ids exclusions) values)

let choice_selected value choice =
  List.exists (fun current ->
    match D.untag current with
    | W.Int id -> D.entity_id_of choice = Some id
    | W.Keyword ident -> D.getk (D.untag choice) "db/ident" = Some ident
    | current ->
        (match D.entity_id_of current, D.entity_id_of choice with
         | Some a, Some b -> a = b
         | _ -> current = choice)) (D.value_elems value)

let choice_key choice =
  "entity-" ^ string_of_int (Option.get (D.entity_id_of choice))

let reference_keys value =
  let* ids = Js.Promise.all (Array.of_list (List.filter_map (fun value ->
    if D.empty_placeholder_p value then None
    else Some (match D.untag value with
      | W.Int id -> Js.Promise.resolve id
      | W.Keyword ident ->
          let* entity = D.entity (W.List [W.Keyword "db/ident"; W.Keyword ident]) in
          Js.Promise.resolve (Option.get (D.entity_id_of entity))
      | entity -> Js.Promise.resolve (Option.get (D.entity_id_of entity))))
    (D.value_elems value))) in
  Js.Promise.resolve (Array.to_list (Array.map (fun id -> "entity-" ^ string_of_int id) ids))

(* node-type value pickers: initial items come from
   get-property-node-selector-data, filtering re-queries the worker via
   search-blocks (cljs property-value-select-node). on_pick gets the
   chosen entity's db/id. *)
let node_items_source ~block_uuid ~prop ~on_pick =
  let choice_value row = Option.value (D.getf row "value") ~default:row in
  let to_item v =
    let value = choice_value v in
    match D.entity_id_of value with
    | Some id ->
        let title = Option.value (D.gets v "label") ~default:(D.ref_title value) in
        Some (Sel.item ~key:("entity-" ^ string_of_int id)
          title (fun () -> on_pick id))
    | None -> None
  in
  let items_of w = List.filter_map to_item (W.elems w) in
  let classes = Option.fold ~none:[] ~some:W.elems (D.getf prop "logseq.property/classes") in
  let classes_only = D.getk prop "logseq.property/type" = Some "class"
    || D.getk prop "db/ident" = Some "block/tags" in
  let is_tags = D.getk prop "db/ident" = Some "block/tags" in
  let node_picker = D.getk prop "logseq.property/type" = Some "node"
    && D.getk prop "db/ident" <> Some "logseq.property.class/extends"
    && not is_tags in
  let scoped = List.exists (fun c ->
    match D.getk c "db/ident" with
    | Some "logseq.class/Root" | Some "logseq.class/Page" -> false
    | _ -> true) classes in
  let property_id =
    match D.entity_id_of prop with
    | Some id -> Js.Promise.resolve (Some id)
    | None when D.getk prop "db/ident" = Some "block/tags" ->
        let* property =
          D.entity (W.List [ W.Keyword "db/ident"; W.Keyword "block/tags" ])
        in
        (match D.entity_id_of property with
         | Some id -> Js.Promise.resolve (Some id)
         | None -> failwith "Built-in block/tags property entity is missing db/id")
    | None -> Js.Promise.resolve None
  in
  let node_limit = if node_picker then Some 20 else None in
  let fetch_selector node_limit =
    let* property_id in
    match property_id with
    | Some property_id ->
        D.node_selector_data ?node_limit ~choices_only:(not classes_only) ~property_id
          ~block:(D.uuid_ref block_uuid) ()
    | None -> Js.Promise.resolve W.Nil
  in
  let selector_data = fetch_selector node_limit in
  let opening =
    let* data = selector_data in
    let* current =
      if data = W.Nil then D.entity_by_uuid block_uuid
      else Js.Promise.resolve (Option.get (D.getf data "block")) in
    let current = D.untag current in
    let ident = Option.value (D.getk prop "db/ident") ~default:"" in
    let value = Option.value (D.getf current ident) ~default:W.Nil in
    let* keys = reference_keys value in
    Js.Promise.resolve (current, value, keys)
  in
  let page_item data =
    let all_classes = Option.fold ~none:[] ~some:W.elems (D.getf data "all-classes") in
    match List.find_opt
            (fun c -> D.getk c "db/ident" = Some "logseq.class/Page") all_classes with
    | None -> failwith "Built-in Page class entity is missing from the class selector data"
    | Some entity ->
        (match to_item entity with
         | Some item -> entity, {item with Sel.it_has_header = false}
         | None -> failwith "Built-in Page class entity is missing db/id")
  in
  let dedupe_by_key items =
    let seen = Hashtbl.create (List.length items) in
    List.filter (fun item ->
      match item.Sel.it_key with
      | None -> true
      | Some key ->
          if Hashtbl.mem seen key then false
          else (Hashtbl.add seen key (); true)) items
  in
  let option_key value =
    Option.map (fun id -> "entity-" ^ string_of_int id)
      (D.entity_id_of (choice_value value))
  in
  let dedupe_options options =
    let seen = Hashtbl.create (List.length options) in
    List.filter (fun option ->
      match option_key option with
      | None -> true
      | Some key ->
          if Hashtbl.mem seen key then false
          else (Hashtbl.add seen key (); true)) options
  in
  let property_value_content entity =
    match D.getf entity "label", D.getf (choice_value entity) "block/title" with
    | Some (W.String _ as label), _ -> label
    | _, (Some (W.Nil | W.Bool false) | None) ->
        Option.value (D.getf (choice_value entity) "logseq.property/value") ~default:W.Nil
    | _, Some content -> content
  in
  let sort_options selected_keys options =
    let selected option =
      match option_key option with
      | Some key -> List.mem key selected_keys
      | None -> false
    in
    List.stable_sort (fun left right ->
      let selection_order = Bool.compare (not (selected left)) (not (selected right)) in
      if selection_order <> 0 then selection_order
      else Stdlib.compare (property_value_content left) (property_value_content right)) options
  in
  let page_first page items =
    let page_key = page.Sel.it_key in
    dedupe_by_key
      (page :: List.filter (fun item -> item.Sel.it_key <> page_key) items)
  in
  let initial_items selector_data =
    let* property_id in
    match property_id with
    | Some _ ->
        let* data = selector_data in
        let* current, _, selected_keys = opening in
        let options =
          match D.getf data (if classes_only then "class-options" else "initial-choices") with
          | Some v -> W.elems v
          | None -> []
        in
        let options = if classes_only then dedupe_options options else options in
        if not classes_only then
          let selected = Option.fold ~none:[] ~some:W.elems (D.getf data "selected-nodes") in
          let selected_keys = List.filter_map option_key selected @ selected_keys in
          let options = if selected = [] then options else dedupe_options (selected @ options) in
          Js.Promise.resolve (List.filter_map to_item (sort_options selected_keys options))
        else
          let page_entity, page = page_item data in
          let* block_tag_keys =
            reference_keys (Option.value (D.getf current "block/tags") ~default:W.Nil)
          in
          let page_id = Option.get (D.entity_id_of page_entity) in
          let page_key = "entity-" ^ string_of_int page_id in
          let has_class_tag ident =
            match List.find_opt
                    (fun c -> D.getk c "db/ident" = Some ident)
                    (Option.fold ~none:[] ~some:W.elems (D.getf data "all-classes")) with
            | Some entity ->
                (match D.entity_id_of entity with
                 | Some id -> List.mem ("entity-" ^ string_of_int id) block_tag_keys
                 | None -> false)
            | None -> false
          in
          let internal_page = List.mem page_key block_tag_keys in
          let block_is_page = internal_page
            || has_class_tag "logseq.class/Journal"
            || has_class_tag "logseq.class/Tag"
            || has_class_tag "logseq.class/Property" in
          let created_from_property =
            match D.getf current "logseq.property/created-from-property" with
            | None | Some W.Nil | Some (W.Bool false) -> false
            | Some _ -> true
          in
          let include_page =
            List.mem page_key selected_keys
            || not ((block_is_page && not internal_page) || created_from_property)
          in
          let options = List.filter (fun option -> option_key option <> Some page_key) options in
          let options =
            if not include_page then options
            else if is_tags then page_entity :: options
            else options @ [page_entity]
          in
          let items = List.filter_map to_item (sort_options selected_keys options) in
          let items = List.map (fun item ->
            if item.Sel.it_key = page.Sel.it_key then page else item) items in
          Js.Promise.resolve
            (if is_tags && include_page then page_first page items else items)
    | None -> Js.Promise.resolve []
  in
  let sub_of needle hay =
    let nl = String.length needle and hl = String.length hay in
    let rec go i =
      i + nl <= hl && (String.sub hay i nl = needle || go (i + 1))
    in
    nl <= hl && go 0
  in
  let scoped_class_ids data =
    let children_map = D.getf data "structured-children-by-class-id" in
    let add_class ids class_node =
      match D.entity_id_of class_node with
      | None -> ids
      | Some id ->
          let children =
            match children_map with
            | Some m ->
                (match D.int_map_get m id with
                 | Some child_ids -> List.filter_map W.as_int (W.elems child_ids)
                 | None -> [])
            | None -> []
          in
          ids @ (id :: children)
    in
    let ids = List.fold_left add_class [] classes in
    let seen = Hashtbl.create (List.length ids) in
    List.filter (fun id ->
      if Hashtbl.mem seen id then false
      else (Hashtbl.add seen id (); true)) ids
  in
  let initial = initial_items selector_data in
  let search limit q =
    let q' = String.trim q in
    if q' = "" then
      if node_picker && limit > 20 then initial_items (fetch_selector (Some limit))
      else initial
    else if node_picker then
      let* data = selector_data in
      let node_class_ids =
        if classes = [] then None else Some (scoped_class_ids data)
      in
      let* w = D.search_blocks ~limit ?node_class_ids q' in
      let found = items_of w in
      if not scoped then Js.Promise.resolve found
      else
        (* Newly tagged nodes can appear in the selector before search
           has indexed them. Keep matching suggestions selectable. *)
        let* suggestions = initial in
        let matches = Fuzzy.fuzzy_search ~extract:(fun it -> it.Sel.it_title)
            ~limit suggestions q' in
        Js.Promise.resolve (List.take limit (dedupe_by_key (found @ matches)))
    else if scoped || classes_only then
      let* items = initial in
      let results = Fuzzy.fuzzy_search ~extract:(fun it -> it.Sel.it_title) ~limit:100 items q' in
      if not is_tags then Js.Promise.resolve results
      else
        let* data = selector_data in
        let _, page = page_item data in
        Js.Promise.resolve
          (if sub_of (String.lowercase_ascii q')
               (String.lowercase_ascii page.Sel.it_title)
           then page_first page results else results)
    else
      let searched =
        (let* w = D.search_blocks q in
        Js.Promise.resolve (items_of w))
      in
      searched
  in
  (opening, initial, search 20, if node_picker then Some (search 100) else None)

(* icon id for a closed-choice value — the value's own
   logseq.property/icon map; "line-dashed" for the empty placeholder
   (cljs hardcodes it for empty closed-choice values) *)
let closed_value_icon_id value =
  match
    Option.bind (D.getf (D.untag value) "logseq.property/icon")
      (fun icon -> D.gets (D.untag icon) "id")
  with
  | Some id -> Some id
  | None -> if D.empty_placeholder_p value then Some "line-dashed" else None

(* cljs <create-page-if-not-exists!: class-type and block/tags values
   are classes *)
let create_node prop text =
  let classes = Option.fold ~none:[] ~some:W.elems (D.getf prop "logseq.property/classes") in
  let classes = List.filter (fun c -> D.getk c "db/ident" <> Some "logseq.class/Root") classes in
  let class_ = D.getk prop "logseq.property/type" = Some "class"
    || D.getk prop "db/ident" = Some "block/tags"
    || (classes <> [] && List.for_all (fun c -> D.getk c "db/ident" = Some "logseq.class/Tag") classes) in
  let tags = List.filter_map D.entity_uuid_of classes |> List.take 1 in
  D.apply "create-page"
    [ W.String (String.trim text)
    ; W.Map [ W.Keyword "class?", W.Bool class_
            ; W.Keyword "tags", W.Array (List.map (fun uuid -> W.Uuid uuid) tags) ] ]

let new_node ?(on_created = fun _ _ -> ()) ctx row ~close text =
  ignore
    (Worker_client.recover_notification_rejection
       (let* res =
          create_node (D.row_prop row) text
        in
        match D.create_result_uuid res with
          | Some uuid -> (
              let* id = D.db_id_of_uuid uuid in
              match id with
              | Some id ->
                  let* _ = select_reference ctx row id in
                  ctx.refresh ();
                  (* master value.cljs swaps the created entity into the
                     open picker's selected choices before closing *)
                  on_created id (String.trim text);
                  close ();
                  Js.Promise.resolve ()
              | None -> Js.Promise.resolve ())
          | None -> Js.Promise.resolve ()))

(* ---------- views ---------- *)

(* Fetch-backed chooser content mounted in an independent popup scope.
   The select (search field included) mounts immediately; [fetch]
   resolves into the items/loading/failed signals Sel.view renders, and
   [~on_retry] re-runs it. *)
let picker_content ?selected_keys ?(multiple_choices = false)
    ?(presentation = Sel.Standard)
    ?(clear_input_on_choice = false)
    ~placeholder ~new_option ~fetch ~on_search ()
    : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let scope = context.Lui_ui.ui_scope in
  let load_st =
    Signal.state sched (Ui_effect.Loading : Sel.item list Ui_effect.load)
  in
  let run () =
    if Ui_effect.alive scope then
      Runtime.signal_set load_st Ui_effect.Loading;
    ignore
      ((let* items = fetch () in
        if Ui_effect.alive scope then
          Runtime.signal_set load_st (Ui_effect.Ready items);
        Js.Promise.resolve ())
       |> Js.Promise.catch (fun _ ->
            if Ui_effect.alive scope then
              Runtime.signal_set load_st
                (Ui_effect.Failed (Failure "property picker load"));
            Js.Promise.resolve ()))
  in
  run ();
  let load_sig = Signal.value load_st in
  let content =
    column ~min_width:(if presentation = Sel.Node_picker then 224 else 240)
      [ Sel.view ~placeholder ~presentation ~clear_input_on_choice
          ~multiple_choices ?new_option ?selected_keys ~on_search:(Some on_search)
          ~items_st:
            (Logseq_el.own context
               (Signal.map
                  (function Ui_effect.Ready items -> items | _ -> []) load_sig))
          ~loading:
            (Logseq_el.own context
               (Signal.map
                  (function Ui_effect.Loading -> true | _ -> false) load_sig))
          ~failed:
            (Logseq_el.own context
               (Signal.map
                  (function Ui_effect.Failed _ -> true | _ -> false) load_sig))
          ~on_retry:run [] ]
  in
  let content =
    if presentation = Sel.Node_picker then
      Ui_components.with_props [Ui_components.Prop.max_height_viewport 0.75] content
    else content
  in
  content)

let open_value_picker ?(presentation = Sel.Standard) anchor_id build =
  Option.iter (fun anchor ->
    Properties_popup.toggle_value anchor_id (fun ~key ~generation ->
      let content = Lui_elements.scoped (fun context ->
        let closed = ref false in
        let alive () = not !closed && Ui_effect.alive context.Lui_ui.ui_scope in
        let close () =
          if alive () then begin
            closed := true;
            S.remove_view_overlay key
          end in
        build ~alive ~close) in
      let padding = if presentation = Sel.Node_picker then 4 else 0 in
      ignore (Properties_popup.open_anchored ~key ~generation ~keep_anchor:true
        ~padding anchor content))) (Ui_services.dom_by_id anchor_id)

(* Closed values share a searchable property chooser on both hosts. *)
let closed_value_popup ~on_dismiss content =
  Ui_components.with_props
    [Ui_components.card_shadow;Ui_components.Prop.max_width_viewport 1.;
     Ui_components.Prop.max_height_viewport 1.;Ui_components.Prop.overflow `auto]
    (popover ~role:`dialog ~target:(Anchor { side = `below; source = Parent;
                             align = `start; offset = (-3.); align_offset = 0. }) ~min_width:128 ~max_width:320 ~padding:0
       ~background:"hsl(var(--popover))" ~foreground:"hsl(var(--popover-foreground))"
       ~border_color:"hsl(var(--border))" ~border_width:1 ~corner_radius:6
       ~style_class:"ui__popover-content ls-property-select-popup"
       ~transition:Ui_components.popover_transition ~on_dismiss [content])

(* Keep scalar value buttons at the inline text's natural height. *)
(* The label names an editable value for assistive technology. The
   displayed text is already readable, including links and line breaks. *)
let value_attrs attrs = ("data-tooltip", "") :: attrs
let edit_attrs attrs = ("data-table-edit", "true") :: value_attrs attrs

let numeric_value_type ty = List.mem ty [ "number"; "raw-number" ]

let file_size_units = [| "B"; "KB"; "MB"; "GB"; "TB" |]

let trim_fixed_number s =
  if not (String.contains s '.') then s
  else
    let len = String.length s in
    let rec zeros i =
      if i > 0 && s.[i - 1] = '0' then zeros (i - 1) else i
    in
    let i = zeros len in
    let i = if i > 0 && s.[i - 1] = '.' then i - 1 else i in
    String.sub s 0 i

let format_file_size_value value =
  let number =
    match value with
    | W.Int n -> Some (float_of_int n)
    | W.Int64 n -> Some (Int64.to_float n)
    | W.Float n -> Some n
    | _ -> None
  in
  match number with
  | Some size when Float.is_finite size ->
      let rec unit_index index magnitude =
        if magnitude >= 1024. && index < Array.length file_size_units - 1
        then unit_index (index + 1) (magnitude /. 1024.)
        else index
      in
      let index = unit_index 0 (Float.abs size) in
      let scaled = size /. Float.pow 1024. (float_of_int index) in
      let precision =
        if index = 0 || Float.abs scaled >= 100. then 0
        else if Float.abs scaled >= 10. then 1
        else 2
      in
      trim_fixed_number (Printf.sprintf "%.*f" precision scaled)
      ^ " " ^ file_size_units.(index)
  | _ -> D.value_display value

let scalar_value_display ident value =
  if ident = "logseq.property.asset/size" then format_file_size_value value
  else D.value_display value

let value_button ?data_attrs ?(placeholder = false) ?(table_view = false) ?(panel = false) ?(align_end = false) ~text ~on_press () : t =
  (* an empty value yields text:"" — a button with neither text nor
     accessibility label is rejected by the store and kills the mount
     batch, so keep a label plus the cljs "Empty" placeholder *)
  let empty = text = "" in
  let text = if empty then I18n.t "ui/empty" else text in
  let content =
    if table_view then
      Lui_elements.text ~value:text ~min_width:0 ~white_space:`nowrap
        ~overflow:`hidden ~text_overflow:`ellipsis []
    else if placeholder then
      Lui_elements.text ~value:text ~font_size:"1rem" ~line_height:"1.5rem"
        ~foreground:"hsl(var(--muted-foreground))" []
    else Lui_elements.text ~value:text ~white_space:`pre_wrap []
  in
  Ui_components.with_props
    ([Ui_components.Prop.height_auto; Ui_components.Prop.font_weight 400]
     @ if panel then [Ui_components.Prop.font_size "1rem"; Ui_components.Prop.line_height "1.5rem"] else [])
    (Ui_components.button ~text:"" ~variant:`ghost ~grow:1.0
       ~text_alignment:(if align_end then `end_ else `start) ~label:text
       ~style_class:(if empty then "pv-scalar pdf-export-exclude" else "pv-scalar")
       ~main:(if align_end then `end_ else `start) ~min_height:0 ?min_width:(if table_view then Some 0 else None) ~padding:0
       ~foreground:"var(--ls-primary-text-color)"
       ~data_attrs:(edit_attrs (Option.value data_attrs ~default:[])) ~on_press [content])

(* Empty block-backed text properties are still click targets, but their
   visible contents are blank outside the class-schema description
   placeholder. Keep "Empty" as the accessibility label only. *)
let blank_value_button ?data_attrs ~on_press () : t =
  Ui_components.with_props [Ui_components.Prop.height_auto]
    (Ui_components.button ~text:"" ~variant:`ghost ~grow:1.0 ~text_alignment:`start
       ~label:(I18n.t "ui/empty")
       ~style_class:"pv-scalar pdf-export-exclude" ~main:`start ~min_height:20 ~padding:0
       ~foreground:"var(--ls-primary-text-color)"
       ~data_attrs:(edit_attrs (Option.value data_attrs ~default:[])) ~on_press [Lui_elements.text ~value:"" []])

(* cljs property-empty-text-value shows only the property icon or
   line-dashed glyph; "Empty" is an accessibility label, not text. *)
let empty_value_button ?data_attrs row ~on_press () : t =
  let icon_el =
    match Node_icon.own (D.row_prop row) with
    | Some node_icon -> Icon_picker.icon_el ~size:14. node_icon
    | None ->
        icon ~name:(`app "line-dashed") ~point_size:14
          ~foreground:Ui_theme.Semantic.text_muted []
  in
  Ui_components.with_props [Ui_components.Prop.height_auto]
    (Ui_components.button ~text:"" ~variant:`ghost ~grow:1.0 ~text_alignment:`start
       ~label:(I18n.t "ui/empty")
       ~style_class:"pv-scalar empty-text-btn pdf-export-exclude" ~main:`start ~min_height:0 ~min_width:0 ~padding:0
       ~foreground:"var(--ls-primary-text-color)"
       ~data_attrs:(edit_attrs (Option.value data_attrs ~default:[])) ~on_press [icon_el])

(* text/number cell: ghost button <-> autofocused text_field *)
let scalar_edit_cell ?bind_edit ?(panel = false) ?(register_control = true) ?(bottom_pill = false) ?(table_view = false) ctx row : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let ident = D.row_ident row |> Option.value ~default:"" in
  let row' = D.row_with_effective_value row in
  let value = D.row_value row' in
  let scalar = List.mem (D.row_type row') ["number"; "string"; "json"] in
  let initial =
    if scalar then (if D.value_empty_p value then "" else D.value_display value)
    else if List.mem (D.row_type row') ["map"] then D.value_display value
    else D.ref_title value
  in
  (* Saving the block can remount this cell before the block editor exits. *)
  let active = active_edit ctx row in
  let pending = take_pending_edit ~owner_key:ctx.owner_key ~block_uuid:ctx.block_uuid
      ~ident ~value_uuid:(D.ref_uuid value) in
  let editing = Signal.state sched
      (Option.is_some active || (pending && Editor_state.editing () = None)) in
  let buffer = Signal.state sched (match active with Some edit -> edit.draft | None -> initial) in
  let finish () =
    if Option.is_some (active_edit ctx row) then active_editor := None;
    Runtime.signal_set editing false
  in
  let cancel () =
    Runtime.signal_set buffer initial;
    finish ()
  in
  (* Native text fields deliver their value through on_input. The focused
     element may already have lost its backing field by submit time. *)
  let submit () =
    let draft = Runtime.signal_get buffer in
    (* Native display formatting can round a stored number. Never write an
       untouched display string back over the original value. *)
    if (D.row_type row = "number" && draft = initial) || commit_or_cancel ctx row draft
    then (finish (); true)
    else (S.toast_error (I18n.t "property/invalid-number"); false)
  in
  let commit () =
    if Runtime.signal_get editing && not (submit ()) then cancel ()
  in
  let open_editor ~steal () =
    !close_editor ();
    if steal then !(Editor_state.close_block_editor) ();
    set_edit_buffer ctx row (Runtime.signal_get buffer);
    Runtime.signal_set editing true;
    close_editor := commit
  in
  Option.iter (fun bind -> bind context.Lui_ui.ui_scope (open_editor ~steal:true)) bind_edit;
  if Runtime.signal_get editing then (
    set_edit_buffer ctx row (Runtime.signal_get buffer);
    close_editor := commit);
  let display =
    let on_press _ = open_editor ~steal:true () in
    if initial = "" then empty_value_button row ~on_press ()
    else value_button ~panel ~table_view ~align_end:(numeric_value_type (D.row_type row'))
        ~text:initial ~on_press ()
  in
  let display = if bottom_pill then
      Ui_components.with_props [Ui_components.Prop.height 20;
        Ui_components.Prop.padding_horizontal 0; Ui_components.Prop.padding_vertical 0;
        Ui_components.Prop.font_weight 400] display
    else display in
  (column ~gap:0 ~grow:1.0
     [ if_ ~test:(Logseq_el.own context (Signal.map (fun e -> not e) (Signal.value editing)))
         (value_control ctx row ~enabled:register_control ~activate:(fun () -> open_editor ~steal:true ())
            display)
     ; if_ ~test:(Signal.value editing)
         (Lui_elements.scoped (fun edit_context ->
          let live = ref true in
          let field_id = "property-scalar-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid
            ^ "-" ^ ident ^ "-" ^ Properties_popup.next_key () in
          let on_key (ev : Ui_services.ev) =
            if !live && Runtime.signal_get editing && Option.is_some (active_edit ctx row)
               && (ev.key = Some "Escape"
                   || (not table_view && List.mem (D.row_type row) ["number"; "string"]
                       && List.mem ev.key [Some "ArrowUp"; Some "ArrowDown"]))
               && not (ev.composing || ev.repeat || ev.default_prevented
                 || ev.shift || ev.ctrl || ev.meta || ev.alt)
               && not (S.overlay_open ()) then
              match ev.target, Ui_services.dom_active_element () with
              | Some target, Some focused when target.connected () && target.editable ()
                  && target.attr "id" = Some field_id
                  && target.contains focused && focused.contains target ->
                  ev.prevent_default ();
                  ev.stop_immediate ();
                  let origin = target.closest "[data-table-keyboard-nav], [data-property-nav]" in
                  if ev.key = Some "Escape" then begin
                    if scalar && (table_view || D.row_type row <> "number") then cancel ()
                    else commit ();
                    Option.iter (fun (el : Ui_services.el) -> el.focus ()) origin
                  end else if submit () then
                    ignore (Editor_actions.move_boundary ~horizontal:false
                      ~up:(ev.key = Some "ArrowUp") ~caret:0
                      (`Control (ctx.navigation_owner, navigation_id ctx row)))
              | _ -> ()
          in
          let off = (Ui_services.get ()).dom.subscribe_window_event "keydown" on_key in
          Signal.on_unmount edit_context.Lui_ui.ui_scope (fun () -> live := false);
          Signal.on_dispose edit_context.Lui_ui.ui_scope off;
          (Ui_components.text_field ~height:(if bottom_pill then 20 else 28) ~padding_vertical:0
            ?min_width:(if bottom_pill then Some 48 else None)
            ?padding_horizontal:(if bottom_pill then Some 4 else None)
            ~data_attrs:(if numeric_value_type (D.row_type row') then [ "style", "text-align:right" ] else [])
            ~autofocus:true ~submit_on_blur:true
            ~accessibility_identifier:field_id
            ~text:(reactive Fun.id (Signal.value buffer))
            ~on_input:(fun t ->
              Signal.set buffer t;
              if Option.is_some (active_edit ctx row) then set_edit_buffer ctx row t)
            ~on_submit:(fun _ ->
              if Runtime.signal_get editing then
                match Ui_services.dom_active_element () with
                | Some field when scalar && field.attr "id" = Some field_id ->
                    let origin = field.closest "[data-table-keyboard-nav], [data-property-nav]" in
                    if submit () then
                      Option.iter (fun (el : Ui_services.el) -> el.focus ()) origin
                | _ -> commit ())
            [])))
     ]))

let url_warning title =
  let value = String.trim title in
  if value = "" || (String.starts_with ~prefix:"{{" value && String.ends_with ~suffix:"}}" value)
     || Platform.parses_url value then []
  else [icon ~name:(`app "alert-triangle") ~point_size:15 ~foreground:"hsl(var(--destructive))"
          ~tooltip:(I18n.t "block/invalid-url") []]

let multi_url_warning row =
  if D.row_type row <> "url" then [] else
    D.text_value_blocks (D.row_value row)
    |> List.find_map (fun (_, value) -> List.nth_opt (url_warning (D.ref_title value)) 0)
    |> Option.to_list

let contains_substring s pat =
  let n = String.length s and m = String.length pat in
  let rec matches i j =
    j = m || (String.unsafe_get s (i + j) = String.unsafe_get pat j && matches i (j + 1))
  in
  let rec scan i =
    i + m <= n && (matches i 0 || scan (i + 1))
  in
  scan 0

let text_editor_scope ctx ident =
  "property-value-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident

let occurrence ctx uuid = {ctx with owner_key=ctx.owner_key ^ "-" ^ uuid}

(* Display and cursor movement use the same depth-first order. A value
   can have child blocks even when the property is single-valued. *)
let text_outline ctx row =
  let many = D.row_many row in
  let rec walk ancestors acc (uuid, value) =
    let owner = if ancestors = [] && not many then ctx else occurrence ctx uuid in
    let acc = (owner, uuid, value, ancestors) :: acc in
    match D.getf (D.untag value) "block/children" with
    | None -> acc
    | Some children ->
        let parent = uuid, D.getb (D.untag value) "block/collapsed?" in
        List.fold_left (walk (parent :: ancestors)) acc (D.text_value_blocks children)
  in
  List.rev (List.fold_left (walk []) [] (D.text_value_blocks (D.row_value row)))

let text_outline_enabled ctx ident =
  not ctx.class_schema && ident <> "logseq.property/default-value"

let text_row_visible scope ancestors collapse =
  not (List.exists (fun (uuid, persisted) ->
    Editor_state.effective_collapsed_in_view ~scope uuid persisted collapse) ancestors)

let navigation_stops ctx row =
  let open Property_navigation in
  let ident = Option.get (D.row_ident row) in
  let ty = D.row_type row and many = D.row_many row in
  let control edit = [Control {id = navigation_id ctx row; edit}] in
  if D.row_closed_values row <> [] then control false
  else if D.ref_is_page (D.row_value row) || ident = Publish_view.published_url_ident then control false
  else if ty = "default" || ty = "url" then
    match text_outline ctx row with
    | [] -> control (D.value_empty_p (D.row_value row))
    | values -> List.filter_map (fun (owner, uuid, _, ancestors) ->
        let scope = text_editor_scope (if text_outline_enabled ctx ident then ctx else owner) ident in
        if ancestors = [] || text_row_visible scope ancestors (Signal.get (Editor_state.collapse_sig ()))
        then Some (Field {scope; uuid}) else None) values
  else control (ty = "number" && not many)

let editable_press ~scope detail =
  match Ui_services.dom_element_at detail.Lui_protocol.x detail.Lui_protocol.y with
  | Some target ->
      let inside_cell =
        match target.Ui_services.closest "[data-field-editor-scope]" with
        | Some owner -> owner.Ui_services.attr "data-field-editor-scope" = Some scope
        | None -> false
      in
      if not inside_cell then true
      else
        (match target.Ui_services.closest Editor_selectors.block_edit_exclusions with
         | Some control -> control.Ui_services.attr "data-field-editor-scope" <> None
         | None -> true)
  | None -> true

(* The dialog can hand off focus before the next Appear event. Both
   fields and outlines consume only the matching, still-mounted value. *)
let pending_activation context ctx ident value_uuid activate =
  let owner_key = ctx.owner_key and block_uuid = ctx.block_uuid in
  let current = Runtime.repo (), Runtime.route () in
  fun () ->
    if Ui_effect.alive context.Lui_ui.ui_scope
       && current = (Runtime.repo (), Runtime.route ())
       && take_pending_edit ~owner_key ~block_uuid ~ident ~value_uuid
    then activate ()

let table_reference_label context title =
  let ranges text =
    let protected = Title_refs.source_ranges text in
    let rec code start acc =
      match String.index_from_opt text start '`' with
      | None -> acc
      | Some i when Title_refs.in_source protected i -> code (i + 1) acc
      | Some i ->
          match String.index_from_opt text (i + 1) '`' with
          | None -> acc
          | Some j -> code (j + 1) ((i, j + 1) :: acc) in
    code 0 protected in
  let references text =
    let refs, _, _ = Title_refs.scan_title ~ranges text in
    List.filter W.is_uuid_string refs in
  match references title with
  | [] -> None
  | ids ->
      let label = Signal.state context.Lui_ui.ui_scheduler title in
      let seen = Hashtbl.create 4 and entries = ref [] in
      (* Reuse the inline renderer's batched metadata pulls. Bound fan-out and
         follow each target once, even when blocks refer back to one another. *)
      let rec visit uuid =
        if Hashtbl.length seen < 128 && not (Hashtbl.mem seen uuid) then begin
          Hashtbl.add seen uuid ();
          let meta = Render_inline.uuid_meta_state context uuid
              ~fallback:(Render_inline.plain_ref_meta "" false false) () in
          let update (target : Render_inline.ref_meta) =
            if target.title <> "" && not (Str_util.contains_ci target.title "{{cloze") then begin
              let name = Render_inline.first_line target.title in
              entries := (W.Uuid uuid, W.String name) :: !entries;
              Signal.set label (Title_refs.breadcrumb_display ~ranges ~refs:(Some (W.Map !entries)) title);
              if String.contains name '[' then List.iter visit (references name)
            end in
          ignore (Signal.own context.ui_scope
            (Signal.subscribe ~emit_initial:true (Signal.value meta) update))
        end in
      List.iter visit ids;
      Some (Signal.value label)

let text_edit_cell ?(register_control = true) ?(compact = false) ctx row : t =
 Lui_elements.scoped (fun context ->
  Editor_state.ensure context;
  let ident = Option.get (D.row_ident row) in
  let scope = text_editor_scope ctx ident in
  Property_navigation.register_field context.ui_scope scope ctx.navigation_owner;
  let value = D.row_value row in
  let initial = match D.row_effective_value row with
    | W.String s -> s
    | v when D.empty_placeholder_p v -> ""
    | v -> D.ref_title v in
  let uuid = if D.empty_placeholder_p value then None else D.ref_uuid value in
  let latest_block =
    Option.map (fun source_uuid ->
       let latest_block = ref (Decode.block_of_wire (D.row_effective_value row)) in
       Signal.on_dispose context.Lui_ui.ui_scope
         (Editor_state.on_committed_title source_uuid (fun title ->
            latest_block := {!latest_block with Model.block_title = title}));
       Signal.on_dispose context.Lui_ui.ui_scope
         (Editor_state.register_block_source ~scope ~kind:Editor_state.Field_editor
            (fun () -> [!latest_block]));
       latest_block) uuid
  in
  let creating = ref false in
  (* Mouse activation emits PressDetail before its paired Press. Keep only
     interactive hits until that Press; the timer clears orphaned details when
     no primary press follows. *)
  let interactive_mouse_press = ref false in
  let note_mouse_press detail =
    interactive_mouse_press := not (editable_press ~scope detail);
    if !interactive_mouse_press then
      ignore
        (Ui_services.timers_timeout
           (fun () -> interactive_mouse_press := false) 0)
  in
  let activate () =
    match uuid with
    | Some uuid ->
        Editor_actions.enter_edit ~scope ~submit_on_enter:true uuid (-1)
    | None when not !creating ->
        creating := true;
        let uuid = Ui_services.env_random_uuid () in
        (* Match the owner that text_outline will mount during the write. *)
        let owner_key = if D.row_many row then (occurrence ctx uuid).owner_key else ctx.owner_key in
        set_pending_edit ~owner_key ~block_uuid:ctx.block_uuid
          ~ident ~value_uuid:uuid ();
        ignore ((let* _ = D.create_property_text_block ~block_uuid:ctx.block_uuid
                    ~ident ~title:initial ~new_block_id:uuid () in
          Js.Promise.resolve ())
          |> Js.Promise.catch (fun error ->
            creating := false;
            ignore (take_pending_edit ~owner_key ~block_uuid:ctx.block_uuid
              ~ident ~value_uuid:(Some uuid));
            Ui_services.log_error ("Property editor activation failed", error);
            Js.Promise.resolve ()))
    | None -> ()
  in
  let press () =
    if !interactive_mouse_press then interactive_mouse_press := false
    else activate ()
  in
  let activate_pending = pending_activation context ctx ident uuid activate in
  if has_pending_edit ~owner_key:ctx.owner_key ~block_uuid:ctx.block_uuid ~ident ~value_uuid:uuid then
    ignore (Ui_services.timers_timeout activate_pending 0);
  (column ~gap:0 ~grow:1. ~min_width:0
     ~on_appear:(fun _ -> activate_pending ())
     [ reactive (fun target ->
         match uuid, target with
         | Some uuid, Some (editing_uuid, editing_scope)
           when editing_uuid = uuid && editing_scope = scope ->
             Editor_surface.mount uuid scope
         | _ ->
             let data_attrs =
               ("data-field-editor-scope", scope) ::
               (match uuid with
                | Some id -> ["data-field-editor-uuid", id]
                | None -> []) in
             let title = match latest_block with
               | Some block -> !block.Model.block_title
               | None -> initial in
             let content =
               if title <> "" then scoped (fun preview ->
                   (* Cloze answers are hidden visually; never expose the raw
                      answer as the button's accessible label. *)
                   let label, label_signal =
                     if Str_util.contains_ci title "{{cloze" then None, None
                     else match if compact && String.contains title '[' then
                         table_reference_label preview title else None with
                       | Some _ as resolved -> None, resolved
                       | None -> Some title, None in
                   let content =
                     match Render_inline.plain_text ~allow_newlines:true title with
                     | Some value when compact ->
                         text ~value ~min_width:0 ~white_space:`nowrap
                           ~overflow:`hidden ~text_overflow:`ellipsis []
                     | Some value -> text ~value ~white_space:`pre_wrap []
                     | None when compact ->
                         paragraph ~as_:`Span ~truncate:true
                           (Render_inline.parse ?self:uuid ~table:true title)
                     | None ->
                         Render_inline.title_span ~style_class:"property-value-title"
                           (Render_inline.parse ?self:uuid
                              ~display_math_row:`Text_width ~hard_breaks:true title)
                   in
                   Ui_components.with_props
                     [Ui_components.Prop.height_auto; Ui_components.Prop.font_weight 400;
                      Ui_components.Prop.font_size "inherit"; Ui_components.Prop.line_height "1.5";
                      Ui_components.Prop.hover_background "transparent";
                      Ui_components.Prop.white_space `pre_wrap; Ui_components.Prop.user_select `text;
                      Ui_components.Prop.cursor `text]
                     (Ui_components.button ?label ?label_signal ?tooltip_signal:label_signal
                        ?tooltip:(if compact then label else None)
                        ~text:"" ~variant:`ghost ~grow:1.0
                        ~text_alignment:`start ~style_class:"pv-scalar"
                        ~main:`start ~min_height:24 ~min_width:0 ~padding:0
                        ~foreground:"var(--ls-primary-text-color)" ~data_attrs:(edit_attrs data_attrs)
                        ~on_press_detail:note_mouse_press
                        ~on_press:(fun _ -> press ())
                        ((if D.row_type row = "url" then url_warning title else [])
                         @ [ column ~grow:1.0 ~min_width:0 [ content ] ])))
               else if ident = D.description_ident && ctx.class_schema then
                   value_button ~placeholder:true ~data_attrs ~text:(I18n.t "property/add-description")
                     ~on_press:(fun _ -> activate ()) ()
               else blank_value_button ~data_attrs ~on_press:(fun _ -> activate ()) ()
             in
             value_control ctx row ~enabled:register_control ~activate content)
         (Editor_state.editing_target_sig ()) ]))

let write_checkbox ctx row checked =
  let ident = D.row_ident row |> Option.value ~default:"" in
  set_picker_value ctx ~ident ~value:(W.Bool checked)

let checkbox_view ?bind_toggle ~table_view ~register_control ctx row ~checked ~on_toggle : t =
  let activate () = on_toggle (not checked) in
  scoped (fun context ->
    Option.iter (fun bind -> bind context.ui_scope activate) bind_toggle;
    value_control ctx row ~enabled:register_control ~activate (Ui_components.checkbox ~checked
      ?border_color:(if table_view then Some "hsl(var(--muted-foreground))" else None)
      ~label:(D.row_title row) ~data_attrs:["data-table-edit", "true"]
      ~on_toggle []))

let choice_view ?bind_toggle ~table_view ~register_control ctx row picker =
  let choices = D.row_closed_values row in
  let state choice = D.getf (D.untag choice) "logseq.property/choice-checkbox-state" in
  let selected = if D.row_many row then None
    else List.find_opt (choice_selected (D.row_value row)) choices in
  match D.entity_id_of (D.row_prop row), Option.bind selected state with
  | Some property_id, Some (W.Bool checked) ->
      scoped (fun context ->
        let version = S.choice_display_version context property_id in
        reactive (fun _ -> scoped (fun scope ->
          let target = Signal.state scope.ui_scheduler None in
          ignore (let* display = D.choice_checkbox_scope ctx.block_uuid property_id in
            let opposite = Option.bind display (fun (tags, exclusions) ->
              List.find_map (fun choice ->
                if state choice = Some (W.Bool (not checked)) && choice_visible choice tags exclusions
                then D.entity_id_of choice else None) choices) in
            if Ui_effect.alive scope.ui_scope then Runtime.signal_set target opposite;
            Js.Promise.resolve ());
          reactive (function
            | None -> picker
            | Some id -> checkbox_view ?bind_toggle ~table_view ~register_control ctx row ~checked
                ~on_toggle:(fun _ -> set_scalar ctx ~ident:(Option.get (D.row_ident row)) ~value:(W.Int id)))
            (Signal.value target))) version)
  | _ -> picker

(* ---------- repeat column (cljs repeat-setting) ----------

   The right column of the date popover: persisted as hidden
   logseq.property.repeat/* properties on the block — repeated? bool,
   recur-frequency int, recur-unit / repeat-type / checked-property
   refs to closed-value or property entities, temporal-property ref
   to this date property's entity while repeating is on. *)
type rep_choice =
  { c_id : int; c_title : string; c_ident : string; c_done_title : string option }

type rep =
  { repeated : bool
  ; freq : int
  ; unit_id : int
  ; type_id : int
  ; when_id : int
  ; prop_dbid : int
  ; units : rep_choice list
  ; types : rep_choice list
  ; whens : rep_choice list
  ; done_title : string
  ; status_done_title : string
  }

let repeat_choice_title ident title =
  I18n.built_in_display_title ~ident ~fallback:title ()

let repeat_done_title values =
  List.find_map (fun value ->
    let value=D.untag value in
    if D.getb value "logseq.property/choice-checkbox-state" then
      Option.map (repeat_choice_title (Option.value (D.getk value "db/ident") ~default:""))
        (D.entity_title_of value)
    else None) values

let choice_of_w wire =
  let value=D.untag wire in
  let ident=Option.value (D.getk value "db/ident") ~default:"" in
  Option.map (fun id ->
    let title=Option.value (D.entity_title_of value) ~default:ident in
    {c_id=id;c_title=repeat_choice_title ident title;c_ident=ident;
     c_done_title=Option.bind (D.getf value "property/closed-values")
       (fun values -> repeat_done_title (W.elems values))}) (D.entity_id_of value)

let builtin_prop_p ident =
  String.length ident > 7 && String.sub ident 0 7 = "logseq."

let rep_set ctx ~ident ~value =
  (if ident = "logseq.property.repeat/repeated?" then
     D.batch_set_property ~block_uuids:[ctx.block_uuid] ~ident ~value
   else D.set_block_property ~block_uuid:ctx.block_uuid ~ident ~value) |> ignore;
  S.refresh_all ()

let fetch_repeat ctx ~ident ~is_datetime (k : rep -> unit) =
  let arr_p =
    Js.Promise.all
      [| Sdk_util.get_by_id (W.Uuid ctx.block_uuid)
       ; D.closed_values (W.Keyword "logseq.property.repeat/recur-unit")
       ; D.closed_values (W.Keyword "logseq.property.repeat/repeat-type")
       ; D.closed_values (W.Keyword "logseq.property/status")
       ; D.entity (W.List [ W.Keyword "db/ident"; W.Keyword ident ])
       ; D.entity
           (W.List [ W.Keyword "db/ident"
                   ; W.Keyword "logseq.property/status" ])
       ; D.all_properties (D.uuid_ref ctx.block_uuid) |]
  in
  ignore
    (let* arr = arr_p in
     let blk = arr.(0) in
     (* The block endpoint resolves property refs to display summaries;
        numeric and checkbox scalars live inside their value entities. *)
     let scalar key = Option.map (fun value ->
       Option.value (D.getf value "logseq.property/value") ~default:value)
       (D.getf blk key) in
     let ref_id key =
       match D.getf blk key with
       | Some value when not (D.value_empty_p value) ->
           Option.value (D.entity_id_of value) ~default:0
       | _ -> 0 in
     let current_unit=ref_id "logseq.property.repeat/recur-unit" in
     let units_all = List.filter_map choice_of_w (W.elems arr.(1)) in
     let units =
       (* :date props drop the sub-day units (cljs removes
          minute/hour unless one is already picked) *)
       if is_datetime then units_all
       else
         List.filter
           (fun c ->
             c.c_id=current_unit || (c.c_ident <> "logseq.property.repeat/recur-unit.minute"
             && c.c_ident <> "logseq.property.repeat/recur-unit.hour"))
           units_all
     in
     let types = List.filter_map choice_of_w (W.elems arr.(2)) in
     let prop_dbid = Option.value (D.entity_id_of arr.(4)) ~default:0 in
     let status_id = Option.value (D.entity_id_of arr.(5)) ~default:0 in
     (* "When" options: the status property plus every non-built-in
        property carrying at least two closed values *)
     let whens =
       List.filter_map
         (fun pe ->
           match choice_of_w pe with
           | None -> None
           | Some c ->
               let n_closed =
                 match D.getf pe "property/closed-values" with
                 | Some cv -> List.length (W.elems cv)
                 | None -> 0
               in
               if c.c_ident = "logseq.property/status"
                  || (n_closed >= 2 && not (builtin_prop_p c.c_ident))
               then Some c
               else None)
         (W.elems arr.(6))
     in
     let whens =
       if List.exists (fun c -> c.c_id = status_id) whens then whens
       else
         (match choice_of_w arr.(5) with
          | Some c -> c :: whens
          | None -> whens)
     in
     let find_ident suffix cs =
       match List.find_opt (fun c -> c.c_ident = suffix) cs with
       | Some c -> c.c_id
       | None -> ( match cs with c :: _ -> c.c_id | [] -> 0 )
     in
     let freq =
       match scalar "logseq.property.repeat/recur-frequency" with
       | Some w -> (
           match w with
           | W.Float f -> int_of_float f
           | _ -> Option.value (W.as_int w) ~default:1)
       | None -> 1
     in
     let status_done_title=Option.value (repeat_done_title (W.elems arr.(3)))
       ~default:(I18n.t "property.status/done") in
     let when_id=let selected=ref_id "logseq.property.repeat/checked-property" in
       if selected=0 then status_id else selected in
     let done_title=List.find_map (fun choice ->
       if choice.c_id=when_id then choice.c_done_title else None) whens
       |> Option.value ~default:status_done_title in
     k
       { repeated =
           (match scalar "logseq.property.repeat/repeated?" with
            | Some w -> Option.value (W.as_bool w) ~default:false
            | None -> false)
       ; freq
       ; unit_id =
           (let u = ref_id "logseq.property.repeat/recur-unit" in
            if u <> 0 then u
            else find_ident "logseq.property.repeat/recur-unit.day" units)
       ; type_id = ref_id "logseq.property.repeat/repeat-type"
       ; when_id
       ; prop_dbid
       ; units
       ; types
       ; whens
       ; done_title;status_done_title };
     Js.Promise.resolve ())

(* Repeat controls use the same bounded menu recipe as other application selects. *)
let rep_select ~key ~label ~selected_signal ~options ~on_pick : t =
 Lui_elements.scoped (fun context ->
  let open_ = Signal.state context.Lui_ui.ui_scheduler false in
  let title id = if id=0 then I18n.t "ui/empty" else List.assoc id options in
  (column ~key ~style_class:"ls-select-wrap ls-rep-wrap" ~grow:1. ~min_width:0
    [Ui_components.with_props
       [Ui_components.Prop.font_size "0.875rem";Ui_components.Prop.line_height "1.25rem"]
       (select ~key:(key ^ "-trigger") ~label ~text:(reactive title selected_signal)
         ~container_relative_frame:`horizontal ~min_width:0 ~height:32
         ~padding_horizontal:8 ~padding_vertical:0 ~corner_radius:6
         ~background:"hsl(var(--background))" ~border_width:1
         ~border_color:"hsl(var(--border))" ~style_class:"ls-select-trigger ls-rep-trigger"
         ~on_press:(fun _ -> Runtime.signal_set open_ (not (Signal.get_state open_))) []);
     if_ ~test:(Signal.value open_)
       (Ui_components.menu_card ~key:(key ^ "-options") ~max_height:288
          ~cls:"ls-select-content ls-rep-menu" ~anchor:`below ~anchor_alignment:`start
          ~on_dismiss:(fun _ -> Runtime.signal_set open_ false)
          (List.map (fun (id,title) ->
            Ui_components.dropdown_menu_item ~key:(string_of_int id) ~text:title ~selection_placement:`leading
                 ~selected:(reactive ((=) id) selected_signal) ~min_height:32
                 ~padding_horizontal:8 ~padding_vertical:6 ~gap:8 ~corner_radius:4
                 ~on_press:(fun _ -> on_pick id;Runtime.signal_set open_ false) []) options))]))

let repeat_type_picker ~selected_signal ~options ~on_pick ~on_clear : t =
 Lui_elements.scoped (fun context ->
  let open_ = Signal.state context.Lui_ui.ui_scheduler false in
  let close () = Runtime.signal_set open_ false in
  let title id = if id=0 then I18n.t "ui/empty" else List.assoc id options in
  (column ~grow:1. ~min_width:0 ~gap:0
    [Ui_components.with_props
       [Ui_components.Prop.white_space `normal;Ui_components.Prop.font_weight 400;
        Ui_components.Prop.font_size "0.875rem";Ui_components.Prop.line_height "1.375";
        Ui_components.Prop.cursor `pointer]
       (button ~key:"repeat-type-trigger" ~variant:`ghost ~label:(I18n.t "property.repeat/next-date")
          ~text:(reactive title selected_signal) ~grow:1. ~min_width:0 ~min_height:0
          ~padding_horizontal:8 ~padding_vertical:4 ~main:`start ~text_alignment:`start
          ~background:"transparent" ~foreground:"hsl(var(--foreground))"
          ~border_width:1 ~border_color:"hsl(var(--border))" ~corner_radius:4
          ~style_class:"ls-rep-trigger"
          ~on_press:(fun _ -> Runtime.signal_set open_ (not (Signal.get_state open_))) []);
     if_ ~test:(Signal.value open_)
       (reactive (fun selected ->
         let items=List.map (fun (id,title) ->
           Sel.item ~checked:(id=selected) title (fun () -> on_pick id;close ())) options in
         let items=if selected=0 then items else items @
           [Sel.item ~icon:"x" (I18n.t "property/clear-value") (fun () -> on_clear ();close ())] in
         closed_value_popup ~on_dismiss:(fun _ -> close ())
           (Sel.view ~compact:true ~show_empty_result:false
              ~placeholder:(I18n.t1 "property/set-placeholder"
                (I18n.t "property.built-in/repeat-repeat-type")) items)) selected_signal)]))

let repeat_column ctx ~ident ~is_datetime ~rep : t =
  reactive ~equal:(fun before after -> Option.is_some before=Option.is_some after)
    (function
      | None -> box ~key:"rep-x" []
      | Some initial -> Lui_elements.scoped (fun context ->
          let buffer=Signal.state context.Lui_ui.ui_scheduler (string_of_int initial.freq) in
          let current ()=Option.get (Signal.get_state rep) in
          let update change=Signal.set rep (Some (change (current ()))) in
          let save property value=rep_set ctx ~ident:property ~value in
          let commit_frequency ()=
            let raw=String.trim (Signal.get_state buffer) in
            let digits=String.length raw>0 && String.for_all (fun c -> c>='0' && c<='9') raw in
            let parsed=if digits then int_of_string_opt raw else None in
            match parsed with
            | Some frequency when frequency>0 ->
                Signal.set buffer (string_of_int frequency);
                if frequency<>(current ()).freq then (
                  update (fun value -> {value with freq=frequency});
                  save "logseq.property.repeat/recur-frequency" (W.Int frequency))
            | _ -> Signal.set buffer (string_of_int (current ()).freq)
          in
          let choices values=List.map (fun value -> value.c_id,value.c_title) values in
          let when_changed id =
            let selected=List.find (fun choice -> choice.c_id=id) initial.whens in
            update (fun value -> {value with when_id=id;
              done_title=Option.value selected.c_done_title ~default:value.status_done_title});
            save "logseq.property.repeat/checked-property" (W.Int id)
          in
          (Ui_components.with_props
             [Ui_components.Prop.font_size "0.875rem";Ui_components.Prop.line_height "1.25rem"]
             (column ~key:"rep" ~style_class:"ls-repeat-col" ~gap:16 ~padding:16 ~width:256
               [row ~key:"rpt" ~cross:`center ~gap:4 ~margin_bottom:16
                  [Ui_components.checkbox ~key:"repeat" ~width:16 ~min_width:16 ~height:16
                     ~style_class:"ls-rep-cb" ~label:(I18n.t
                       (if List.mem ident ["logseq.property/deadline";"logseq.property/scheduled"] then "property.repeat/task"
                        else if is_datetime then "property.repeat/datetime" else "property.repeat/date"))
                     ~checked:(reactive (fun value -> (Option.get value).repeated) (Signal.value rep))
                     ~on_toggle:(function
                       | checked ->
                           update (fun value -> {value with repeated=checked});
                           save "logseq.property.repeat/repeated?" (W.Bool checked);
                           if checked then save "logseq.property.repeat/temporal-property" (W.Int initial.prop_dbid)
                           else (D.remove_block_property ~block_uuid:ctx.block_uuid
                             ~ident:"logseq.property.repeat/temporal-property" |> ignore;S.refresh_all ())) [];
                   text ~value:(I18n.t
                     (if List.mem ident ["logseq.property/deadline";"logseq.property/scheduled"] then "property.repeat/task"
                      else if is_datetime then "property.repeat/datetime" else "property.repeat/date")) []];
                row ~key:"every" ~cross:`center ~gap:8
                  [text ~foreground:"hsl(var(--muted-foreground))" ~value:(I18n.t "property.repeat/every") [];
                   Ui_components.text_field ~key:"frequency" ~width:56 ~min_width:56 ~height:32
                     ~padding_horizontal:8 ~padding_vertical:0 ~style_class:"ls-rep-num"
                     ~label:(I18n.t "property.repeat/every") ~submit_on_blur:true
                     ~text:(reactive Fun.id (Signal.value buffer))
                     ~on_input:(function value -> Signal.set buffer value)
                     ~on_submit:(fun _ -> commit_frequency ()) [];
                   rep_select ~key:"repeat-unit" ~label:(I18n.t "property.repeat/every")
                     ~selected:(reactive (fun value -> (Option.get value).unit_id) (Signal.value rep))
                     ~options:(choices initial.units) ~on_pick:(fun id ->
                       update (fun value -> {value with unit_id=id});
                       save "logseq.property.repeat/recur-unit" (W.Int id))];
                column ~key:"next" ~gap:4
                  [text ~foreground:"hsl(var(--muted-foreground))" ~value:(I18n.t "property.repeat/next-date") [];
                   repeat_type_picker
                     ~selected:(reactive (fun value -> (Option.get value).type_id) (Signal.value rep))
                     ~options:(choices initial.types) ~on_pick:(fun id ->
                       update (fun value -> {value with type_id=id});
                       save "logseq.property.repeat/repeat-type" (W.Int id))
                     ~on_clear:(fun () ->
                       update (fun value -> {value with type_id=0});
                       D.remove_block_property ~block_uuid:ctx.block_uuid
                         ~ident:"logseq.property.repeat/repeat-type" |> ignore;
                       S.refresh_all ())];
                column ~key:"when" ~gap:8
                  [text ~foreground:"hsl(var(--muted-foreground))" ~value:(I18n.t "property.repeat/when") [];
                   rep_select ~key:"repeat-when" ~label:(I18n.t "property.repeat/when")
                     ~selected:(reactive (fun value -> (Option.get value).when_id) (Signal.value rep))
                     ~options:(choices initial.whens) ~on_pick:when_changed;
                   row ~key:"is" ~gap:4
                     [text ~foreground:"hsl(var(--muted-foreground))" ~value:(I18n.t "property.repeat/is-label") [];
                      text ~value:(reactive (fun value -> (Option.get value).done_title) (Signal.value rep)) []]]]))))
    (Signal.value rep)

(* Property entry points share the same calendar, time input and commit rules. *)
let date_picker_content ctx ~ident ~is_datetime ~value ~on_value ~on_clear ~register_flush ~on_dismiss : t =
 Lui_elements.scoped (fun context ->
  let alive = ref true in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> alive:=false);
  let rep = Signal.state context.Lui_ui.ui_scheduler None in
  fetch_repeat ctx ~ident ~is_datetime (fun value ->
    if !alive then Runtime.signal_set rep (Some value));
  let initial =
    if D.value_empty_p value then
      let now=Dates.fields (Dates.date_now ()) in
        Dates.make ~year:now.year ~month:now.month ~day:now.day ()
    else if is_datetime then Option.get (ms_of_value value)
    else
      let day=Option.get (D.geti (D.untag value) "block/journal-day") in
      Dates.make ~year:(day / 10000) ~month:(day mod 10000 / 100) ~day:(day mod 100) ()
  in
  let pick ms =
    if is_datetime then on_value (W.Float ms)
    else ignore (let* id=D.resolve_journal_day (Dates.journal_day_of ms) in
      if !alive then (
        on_value (W.Int id);on_dismiss ());
      Js.Promise.resolve ())
  in
  (row ~key:"property-date-content" ~width:564 ~gap:8 ~cross:`start
     ~style_class:"ls-property-date-picker"
     [ Ui_components.calendar ~week_starts_on:(Sdk_config.calendar_week_starts_on ()) ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~initial ~datetime:is_datetime ~initial_focus_day:true
         ~register_flush ~translate:I18n.t ~on_pick:pick
         ?on_clear:(if D.value_empty_p value then None else Some on_clear) ();
       repeat_column ctx ~ident ~is_datetime ~rep ]))

let date_picker_pop ~anchor_target ctx ~ident ~is_datetime ~value ~on_dismiss : t =
 Lui_elements.scoped (fun context ->
  let source = match Properties_popup.virtual_anchor_for_id anchor_target with
    | Some (x, y, width, height) -> Rect {x; y; width; height}
    | None -> Target anchor_target in
  let alive = ref true in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> alive := false);
  let dismiss = on_dismiss in
  let on_dismiss () = if !alive then (alive := false; dismiss ()) in
  let flush_time = ref (fun () -> ()) in
  (Ui_components.with_props [Ui_components.Prop.overflow `auto;Ui_components.card_shadow]
  (popover ~target:(Anchor {side = `below; source; align = `start; offset = 0.; align_offset = 0.})
    ~max_height:(max 0 (int_of_float (Ui_services.dom_viewport_height ())-16))
    ~background:"hsl(var(--popover))"
    ~foreground:"hsl(var(--popover-foreground))" ~border_width:1
    ~border_color:"hsl(var(--border))" ~corner_radius:6
    ~transition:Ui_components.popover_transition
    ~on_dismiss:(fun _ ->
      !flush_time ();
      on_dismiss ())
    [date_picker_content ctx ~ident ~is_datetime ~value
       ~on_value:(fun value -> set_picker_value ctx ~ident ~value)
       ~register_flush:(fun flush -> flush_time := flush)
       ~on_clear:(fun () ->
         ignore (let* _ = D.batch_set_property ~block_uuids:[ctx.block_uuid] ~ident
           ~value:(W.Keyword "logseq.property/empty-placeholder") in
           S.refresh_all ();
           on_dismiss ();
           Js.Promise.resolve ())) ~on_dismiss])))

let table_date_link =
  Ui_components.with_props
    [ Ui_components.Prop.foreground Ui_theme.Semantic.text_body
    ; Ui_components.Prop.hover_foreground Ui_theme.Semantic.text_link ]

let date_view ?panel_active ?(register_control = true) ?(table_view = false)
    ?(bottom_pill = false) ?(bottom_expanded = false) ?raw_value
    ~(hover : bool Signal.state option) ctx row : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in

  let value = D.row_value row in
  let raw_value = Option.value raw_value ~default:value in
  (* The pill excludes identity-map placeholders, not bare keywords. *)
  let has_pill_value =
    match raw_value with
    | W.Nil -> false
    | W.Map _ as v ->
        D.getk v "db/ident" <> Some "logseq.property/empty-placeholder"
    | _ -> true
  in
  Settings_state.ensure context;
  let label = date_display value in
  let is_datetime = D.row_type row = "datetime" in
  let ident = D.row_ident row |> Option.value ~default:"" in
  let anchor_id = "property-date-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident in
  let owner_repeated = Option.bind (W.get row "block.temp/owner-repeated?") W.as_bool in
  let repeated = Signal.state sched (owner_repeated = Some true) in
  let now = Signal.state sched (Dates.date_now ()) in
  let alive = ref true in
  let compare_date =
    match D.untag value with
    | W.Int n -> Some (float_of_int n)
    | W.Int64 n -> Some (Int64.to_float n)
    | W.Float n when Float.is_finite n -> Some n
    | W.Map _ as date ->
        Option.bind (D.geti date "block/journal-day") (fun day ->
          Ui_services.time_parse
            (Printf.sprintf "%04d-%02d-%02dT23:59:59Z"
               (day / 10000) (day mod 10000 / 100) (day mod 100)))
    | _ -> None
  in
  let overdue time repeated =
    (repeated || List.mem ident ["logseq.property/deadline"; "logseq.property/scheduled"])
    && Option.fold ~none:false ~some:(fun date -> time > date +. 59000.) compare_date
  in
  let foreground color time repeated =
    if overdue time repeated then "var(--lx-property-overdue-fg)" else color
  in
  let resting_color = if table_view then Ui_theme.Semantic.text_body else Ui_theme.Semantic.text_link in
  let overdue_attrs time repeated =
    if overdue time repeated then
      let label = I18n.t "property/overdue" in
      ["data-tooltip", label; "aria-description", label]
    else []
  in
  if not (D.value_empty_p value) then (
    let timer = Ui_services.timers_interval (fun () ->
      if !alive then Runtime.signal_set now (Dates.date_now ())) 180000 in
    Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
      alive := false;
      Ui_services.timers_clear_interval timer);
    if Option.is_none owner_repeated then
      ignore (Js.Promise.catch (fun error ->
        if !alive then Ui_services.log_error ("property date owner failed", error);
        Js.Promise.resolve ())
        (let* block = D.entity_by_uuid ctx.block_uuid in
         if !alive then Runtime.signal_set repeated
           (D.getb (D.untag block) "logseq.property.repeat/repeated?");
         Js.Promise.resolve ())))
  else Signal.on_dispose context.Lui_ui.ui_scope (fun () -> alive := false);
  let open_picker () =
    Properties_popup.toggle_value anchor_id (fun ~key ~generation:_ ->
      let dismiss () = S.remove_view_overlay key in
      S.push_view_overlay ~transient:true context ~key
        ~view:(date_picker_pop ~anchor_target:anchor_id ctx ~ident ~is_datetime ~value
          ~on_dismiss:dismiss) ~on_escape:(fun () -> ()));
    Runtime.flush ()
  in
  (* Bottom pills share hover with their label. Panel dates use
     the value container's hover and keyboard focus. *)
  let cell_hover = bottom_pill && Option.is_none hover in
  let date_label element =
    if not table_view then element
    else
      let open Ui_components.Prop in
      Ui_components.with_props
        [min_width 0; white_space `nowrap; overflow `hidden; text_overflow `ellipsis]
        element
  in
  let hover =
    match hover with Some h -> h | None -> Signal.state sched false
  in
  (value_control ctx row ~enabled:register_control ~activate:open_picker
  (Lui_elements.row ~gap:4 ~cross:`center ~grow:1.0 ~accessibility_identifier:anchor_id
     ?min_height:(if bottom_expanded && not (D.value_empty_p value) then Some 24 else None)
     ~style_class:"ls-datetime"
     ~on_pointer_enter:(fun _ ->
       if cell_hover then (
         Signal.set hover true;
         Runtime.flush ()))
     ~on_pointer_leave:(fun _ ->
       if cell_hover && Runtime.signal_get hover then (
         Signal.set hover false;
         Runtime.flush ()))
     [ if_ ~test:(Signal.value repeated)
         (Ui_components.with_props [Ui_components.Prop.opacity 0.4]
            (icon ~name:(`app "repeat") ~point_size:14 ~foreground:"inherit"
               ~style_class:"property-date-repeat" []));
       (if D.value_empty_p value then
          (* empty date has no journal link — keep the ghost button so
             a click opens the picker *)
          if D.row_many row then
            Ui_components.icon_button ~variant:`ghost ~size:`icon
             ~icon:(`app "calendar-plus") ~label:(I18n.t "property/set-value")
              ~style_class:"pdf-export-exclude"
              ~on_press:(fun _ -> open_picker ()) []
          else if bottom_pill && D.empty_placeholder_p raw_value then
            Ui_components.icon_button ~variant:`ghost ~icon:(`app "line-dashed")
              ~height:20 ~padding:0 ~style_class:"empty-btn pdf-export-exclude"
              ~label:(I18n.t "property/set-value")
              ~on_press:(fun _ -> open_picker ()) []
          else empty_value_button row ~on_press:(fun _ -> open_picker ()) ()
        else
          Ui_parts.string_prop Lui_protocol.StyleClass
            ~value:(reactive (fun time repeated ->
              if overdue time repeated then "overdue" else "")
              (Signal.value now) (Signal.value repeated))
          (Lui_elements.row ~cross:`center ~gap:4
            ~data_attrs:(reactive overdue_attrs (Signal.value now) (Signal.value repeated))
            ~foreground:(reactive (foreground "inherit") (Signal.value now) (Signal.value repeated))
            [date_label (match ymd_of_datetime_value value with
           | Some _ when Ui_services.env_publishing () && D.ref_uuid value = None ->
               text ~value:(reactive label (Settings_state.signal ())) []
           | Some (y, m, d) ->
               let target = match D.ref_uuid value with
                 | Some uuid -> uuid
                 | None -> Ui_services.uri_encode_component (Dates.journal_title_ymd ~y ~m ~d)
               in
               let url = "#/page/" ^ target in
               Ui_parts.string_prop Lui_protocol.HoverForeground
                 ~value:(reactive (foreground Ui_theme.Semantic.text_link) (Signal.value now) (Signal.value repeated))
               (link ~style_class:"page-ref"
                 ~data_attrs:(reactive overdue_attrs (Signal.value now) (Signal.value repeated))
                 ~foreground:(reactive (foreground resting_color) (Signal.value now) (Signal.value repeated))
                 ~url
                 ~target:`self_
                 ~on_press:(fun _ ->
                   Runtime.mark_nav ();
                   Ui_services.nav_set_hash (Runtime.nav_hash url))
                 ~text:(reactive label (Settings_state.signal ())) [])
           | None ->
               value_button
                 ~text:(D.value_display value)
                 ~on_press:(fun _ -> open_picker ()) ());
             (match is_datetime, ms_of_value value with
              | true, Some ms ->
                  let date = Dates.fields ms in
                  if date.hours = 0 && date.minutes = 0 then Logseq_el.nothing
                  else
                    let value = Printf.sprintf "%02d:%02d" date.hours date.minutes in
                    if table_view then text ~value ~min_width:44 ~white_space:`nowrap []
                    else text ~value []
              | _ -> Logseq_el.nothing)]))
     ; (if (if bottom_pill then not has_pill_value else D.value_empty_p value)
        then Logseq_el.nothing
        else if not bottom_pill then
          Ui_components.with_props
            [Ui_components.Prop.hover_background "transparent"]
            (Ui_components.button ~text:"" ~variant:`ghost ~height:24 ~padding:0 ~grow:1.
               ~background:"transparent" ~label:(I18n.t "ui/edit")
               ~data_attrs:["data-table-edit", "true"] ~style_class:"pdf-export-exclude"
               ~main:`end_ ~on_press:(fun _ -> open_picker ())
               (match panel_active with
                | None -> []
                | Some active ->
                    [Ui_parts.float_prop Lui_protocol.Opacity
                      ~value:(reactive (fun show -> if show then 1. else 0.) active)
                      (Lui_elements.row ~width:18 ~height:18 ~main:`center ~cross:`center
                        ~background:"var(--ls-primary-background-color)"
                        ~border_width:1 ~border_color:"var(--ls-border-color)" ~corner_radius:9
                        [icon ~name:(`app "edit") ~point_size:12 []])]))
        else
          Ui_parts.float_prop Lui_protocol.Opacity
            ~value:(reactive
                      (fun h -> if h then 1. else if bottom_pill then 0.5 else 0.)
                      (Signal.value hover))
            (Ui_components.icon_button ~variant:`ghost ~size:`icon ~icon:(`app "edit")
                ~style_class:"prop-edit-ico pdf-export-exclude"
                ~width:18 ~height:18
                ~min_width:0 ~padding:0
                ~label:(I18n.t "ui/edit")
                ~on_press:(fun _ -> open_picker ()) []))

     ])))

let table_ref_values chips =
  match chips with
  | [] -> []
  | _ ->
      [text ~min_width:0 ~line_clamp:1 ~text_overflow:`ellipsis ~overflow:`hidden
         (List.concat (List.mapi (fun index chip ->
              if index = 0 then [chip] else [text ~value:", " []; chip]) chips))]

let many_dates_view ~table_view ~register_control ~hover ctx row : t =
 Lui_elements.scoped (fun context ->
  Settings_state.ensure context;
  let date_link = if table_view then table_date_link else Fun.id in
  let render value =
    let label = date_display value in
    let plain () = text ~value:(reactive label (Settings_state.signal ())) [] in
    match D.ref_uuid value with
    | Some uuid ->
        date_link @@ link ~url:("#/page/" ^ uuid) ~target:`self_
          ~text:(reactive label (Settings_state.signal ())) []
    | None when Ui_services.env_publishing () -> plain ()
    | None -> (match ymd_of_datetime_value value with
        | None -> plain ()
        | Some (y, m, d) ->
            let url = "#/page/" ^ Ui_services.uri_encode_component
              (Dates.journal_title_ymd ~y ~m ~d) in
            date_link @@ link ~url ~target:`self_ ~style_class:"page-ref"
              ~text:(reactive label (Settings_state.signal ()))
              ~on_press:(fun _ -> Runtime.mark_nav (); Ui_services.nav_set_hash (Runtime.nav_hash url)) [])
  in
  let dates = D.value_elems (D.row_value row)
    |> List.filter (fun value -> not (D.value_empty_p value))
    |> List.map render in
  let labels =
    if table_view then table_ref_values dates
    else List.concat (List.mapi (fun index date ->
      if index = 0 then [date]
      else [text ~value:"," ~foreground:Ui_theme.Semantic.text_muted []; date]) dates) in
  Lui_elements.row ~gap:4 ~cross:`center ~flex_wrap:(if table_view then `nowrap else `wrap) ~min_width:0
    (labels @ [date_view ~register_control ~hover ctx (D.row_with_value row W.Nil)]))

(* chips of the current refs — click navigates to the page *)
let asset_value uuid ext value =
  let block = Decode.block_of_wire value in
  if Asset_dom.is_image ext then
    Ui_components.with_props [Ui_components.Prop.overflow `hidden]
      (Lui_elements.row ~width:80 ~height:80 ~corner_radius:4 ~shrink:0.
        ~style_class:"asset-value-thumb"
        [Asset_dom.gallery_cover ~width:80 ~height:80 value])
  else if Asset_dom.video_extension ext then
    Lui_elements.scoped (fun context ->
      let showing = Signal.state context.ui_scheduler false in
      let close _ = Runtime.signal_set showing false in
      column ~min_width:0
        [Ui_components.button ~variant:`outline ~size:`sm ~gap:4
           ~icon:(`app "movie") ~text:block.Model.block_title
           ~data_attrs:["data-asset-preview-trigger", "true"]
           ~on_press:(fun _ -> Runtime.signal_set showing true) [];
         reactive (fun shown ->
           if not shown then Logseq_el.nothing
           else box ~style_class:"cp__overlay-layer cp__dialog-shell"
             [Ui_components.dialog ~on_dismiss:close
               [Asset_dom.block_view uuid block;
                Ui_components.dialog_close ~key:"asset-close" ~label:(I18n.t "ui/close") ~on_press:close]])
           (Signal.value showing)])
  else Asset_dom.block_view uuid block

let ref_chips ?(table_view = false) ?(plain = false) ?(bottom_pill = false)
    ?(bottom_expanded = false) ?(asset_panel = false) ?on_activate row : t list =
  let value = D.row_value row in
  let picker_chip = Option.is_some on_activate in
  let tag = table_view && D.row_type row = "class" && D.row_many row in
  let chips = List.filter_map
    (fun r ->
      let title = D.ref_title r in
      match asset_panel, D.ref_uuid r, D.gets (D.untag r) "logseq.property.asset/type" with
      | true, Some uuid, Some ext -> Some (asset_value uuid ext (D.untag r))
      | _ when title = "" || D.empty_placeholder_p r -> None
      | _ ->
        let class_p = D.ref_is_class r in
        (* modifiers travel on the press detail, which fires before the
           plain press (the pointer-events click listener attaches at
           element construction, the kind-specific one at sync time). *)
        let mods = ref 0 in
        let note_press (d : pointer_detail) = mods := d.modifiers in
        let navigate _ =
          let m = !mods in
          mods := 0;
          let ctrl = m land 1 <> 0 in
          let meta = m land 4 <> 0 in
          let shift = m land 2 <> 0 in
          let modified = ctrl || shift || meta in
          match on_activate with
          | Some activate when bottom_pill || not modified -> activate ()
          | _ -> (match D.ref_uuid r with
            | Some u ->
                if modified then
                  !Render_inline.page_ref_gesture_press ~ctrl ~shift ~meta u
                else begin
                  Runtime.mark_nav ();
                  Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ u))
                end
            | None -> ()) in
        (* chips own their press handling — the marker tells the
           document-level ref delegation to skip them, or a mod-click
           would dispatch twice (both handlers open a workspace tab) *)
        let menu_attrs =
          ("data-property-chip", "true")
          :: (if D.ref_has_page_menu r then
                [ "data-property-ref-title", title ]
                @ (match D.ref_uuid r with
                   | Some uuid -> [ "data-property-ref-uuid", uuid ]
                   | None -> [])
              else [])
        in
        Some (if plain && not bottom_pill && D.row_type row = "node"
                 && not (class_p || D.ref_is_page r) then
          let label = if contains_substring title "{{cloze" then None else Some title in
          Ui_components.with_props
            [Ui_components.Prop.height_auto; Ui_components.Prop.font_weight 400;
             Ui_components.Prop.hover_background "transparent"]
            (Ui_components.button ~text:"" ?label ~variant:`ghost ~padding:0 ~min_height:20
              ~min_width:0 ~style_class:"block-ref" ~data_attrs:(value_attrs menu_attrs) ~on_press_detail:note_press ~on_press:navigate
              ~main:`start ~text_alignment:`start
              [Render_inline.title_span ~style_class:"property-value-title"
                (Render_inline.parse ?self:(D.ref_uuid r) ~display_math_row:`Text_width
                  ~hard_breaks:true title)])
        else if plain then
          let is_tag = D.row_ident row = Some "block/tags"
            || (class_p && D.row_ident row <> Some "logseq.property.class/extends") in
          let foreground = if is_tag then Ui_components.tag_link_foreground
            else "var(--lx-accent-11, var(--ls-link-text-color, hsl(var(--primary)/.8)))" in
          let display = (if is_tag then "#" else "") ^ title in
          let ref_attrs =
            if bottom_pill then menu_attrs
            else
              let target = match D.ref_uuid r with
                | Some uuid when picker_chip -> ["data-uuid",uuid; "data-lp-ref",uuid]
                | Some uuid -> ["data-uuid",uuid]
                | None -> [] in
              ["tabindex","0"; "draggable","true"; "data-ref",String.lowercase_ascii title]
              @ target @ menu_attrs in
          let chip = Ui_components.with_props
            [ Ui_components.Prop.font_size (if is_tag || picker_chip then "0.875rem" else "1rem")
            ; Ui_components.Prop.line_height "1.25rem"
            ; Ui_components.Prop.font_weight 400
            ; Ui_components.Prop.hover_foreground
                "var(--lx-accent-11, var(--ls-link-text-color, hsl(var(--primary))))" ]
            (if picker_chip then
               Ui_components.with_props [Ui_components.Prop.height_auto]
                 (Lui_elements.button ~text:"" ~variant:`ghost
                    ?style_class:(if bottom_pill then Some "bottom-property-node-value" else None)
                    ~min_width:0 ~min_height:20 ~padding_horizontal:0 ~padding_vertical:0
                    ~border_width:0 ~gap:0 ~main:`start ~background:"transparent"
                    ~foreground ~text_alignment:`start ~label:title ~on_press_detail:note_press ~on_press:navigate
                    ~data_attrs:(value_attrs ref_attrs)
                    [text ~value:display ~min_width:0 ~font_size:"0.875rem" ~line_height:"20px"
                       ?line_clamp:(if bottom_expanded then None else Some 1)
                       ~white_space:(if bottom_expanded then `normal else `nowrap)
                       ~text_overflow:`ellipsis ~overflow:`hidden []])
             else
               link ~style_class:(if is_tag then "tag" else "page-ref") ~min_width:0
                 ~foreground ~text:display ~on_press_detail:note_press ~on_press:navigate
                 ~data_attrs:ref_attrs []) in
          if is_tag then Ui_components.tag_link_appearance chip else chip
        else if tag then
          let uuid_attrs = match D.ref_uuid r with
            | Some uuid -> ["data-uuid",uuid]
            | None -> [] in
          Lui_elements.row ~cross:`center
            ~style_class:"select-item block-tag"
            ~data_attrs:(["data-tag-title",title]
              @ (match D.ref_uuid r with Some uuid -> ["data-tag-uuid",uuid] | None -> []))
            [Ui_components.chrome_button ~hover_foreground:Ui_components.tag_link_foreground @@
             Ui_components.with_props [Ui_components.Prop.white_space `nowrap] @@
             (link ~style_class:"tag" ~text:("#" ^ title) ~on_press_detail:note_press ~on_press:navigate
              ~data_attrs:(["tabindex","0";"draggable","true";
                "data-ref",String.lowercase_ascii title] @ uuid_attrs @ menu_attrs) [])]
        else if table_view && not (D.row_many row) then
          let display = (if class_p then "#" else "") ^ title in
          Ui_components.button ~variant:`secondary ~size:`sm ~text:"" ~label:display
            ~style:(Slot_style.make ~hover_foreground:Ui_theme.Semantic.text_link ())
            ~min_width:0 ~tooltip:display ~on_press_detail:note_press ~on_press:navigate
            ~data_attrs:menu_attrs [text ~value:display ~min_width:0 ~truncate:true []]
        else if table_view then
          Ui_components.with_props [Ui_components.Prop.hover_foreground Ui_theme.Semantic.text_link] @@
          link ~style_class:"page-ref" ~foreground:"var(--lx-gray-11, var(--ls-secondary-text-color))"
            ~text:((if class_p then "#" else "") ^ title)
            ~on_press_detail:note_press ~on_press:navigate ~data_attrs:(("tabindex", "0") :: menu_attrs) []
        else
          let chip = Ui_components.button ~variant:`secondary ~size:`sm
            ~text:((if class_p then "#" else "") ^ title)
            ~on_press_detail:note_press ~on_press:navigate ~data_attrs:menu_attrs [] in
          if D.row_ident row = Some "block/tags" then
            Ui_components.tag_link_appearance chip
          else chip))
    (D.value_elems value)
  in
  let rec separated = function
    | [] -> []
    | [chip] -> [chip]
    | chip :: rest ->
        chip :: box ~opacity:0.5 ~margin_left:(-4) [text ~value:"," []] :: separated rest
  in
  if table_view && D.row_many row then table_ref_values chips
  else if D.row_many row && D.row_type row <> "asset" then separated chips
  else chips

(* multi-toggle extends picker — stays open across picks *)
let extends_view ?(table_view = false) ~register_control ctx row : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let open_ = Signal.state sched false in
  let ident = D.row_ident row |> Option.value ~default:"" in
  (* (option wire value, selected bool) — rebuilt on each toggle *)
  let picker_st =
    Signal.state sched
      (None
        : (W.t list * int list) option)
  in
  let load_failed = Signal.state sched false in
  let load () =
    match D.entity_id_of (D.row_prop row) with
    | None -> ()
    | Some property_id ->
        Runtime.signal_set load_failed false;
        ignore
          ((let* data =
             D.node_selector_data ~choices_only:false ~property_id
               ~block:(D.uuid_ref ctx.block_uuid) ()
           in
           let selected =
             List.filter_map D.entity_id_of
               (D.value_elems (D.row_value row))
           in
           let ids_of m id =
             match D.int_map_get m id with
             | Some w -> List.filter_map D.entity_id_of (W.elems w)
             | None -> []
           in
           let children =
             match
               ( ctx.block_id
               , D.getf data "structured-children-by-class-id" )
             with
             | Some id, Some m -> (
                 match D.int_map_get m id with
                 | Some w ->
                     List.filter_map (fun v -> W.as_int v) (W.elems w)
                 | None -> [])
             | _ -> []
           and grandparents =
             match D.getf data "extends-by-class-id" with
             | Some m ->
                 List.concat_map (fun pid -> ids_of m pid) selected
             | None -> []
           in
           let excluded =
             (match ctx.block_id with Some id -> [ id ] | None -> [])
             @ children @ grandparents
           in
           let options =
             (match D.getf data "extends-class-options" with
              | Some w -> W.elems w
              | None -> [])
             |> List.filter (fun o ->
                    match D.entity_id_of o with
                    | Some id -> not (List.mem id excluded)
                    | None -> false)
           in
           Runtime.signal_set picker_st (Some (options, selected));
           Js.Promise.resolve ())
          |> Js.Promise.catch (fun _ ->
               Runtime.signal_set load_failed true;
               Js.Promise.resolve ()))
  in
  let toggle id =
    match Runtime.signal_get picker_st with
    | None -> ()
    | Some (options, selected) ->
        let selected' =
          if List.mem id selected then (
            ignore
              (D.delete_property_value ~block_uuid:ctx.block_uuid ~ident
                 ~value:(W.Int id));
            List.filter (fun x -> x <> id) selected)
          else (
            ignore
              (select_reference ctx row id);
            id :: selected)
        in
        S.refresh_all ();
        Runtime.signal_set picker_st (Some (options, selected'))
  in
  let chips = ref_chips ~table_view ~plain:(not table_view) row in
  (value_control ctx row ~enabled:register_control ~activate:(fun () -> load (); Runtime.signal_set open_ true)
  (column ~gap:2 ~grow:1.0 ~min_width:0
     [ Lui_elements.row ?grow:(if table_view then None else Some 1.)
         ~gap:4 ~cross:`center ~min_width:0 ~flex_wrap:`wrap
         (chips
         @ [ Ui_components.button ~variant:`ghost ?icon:(if table_view then Some (`app "plus") else None)
               ?grow:(if table_view then None else Some 1.)
               ?height:(if table_view then None else Some 24)
               ?min_width:(if table_view then None else Some 0)
               ?padding_horizontal:(if table_view then None else Some 0)
               ?padding_vertical:(if table_view then None else Some 0) ~text:""
               ~label:(I18n.t "property/select-property-placeholder")
               ~on_press:(fun _ ->
                 load ();
                 Runtime.signal_set open_ true)
               (if not table_view && chips=[] then [text ~value:(I18n.t "ui/empty") []] else [])
           ])
     ; if_ ~test:(Signal.value open_)
         (popover ~role:`menu ~target:(Anchor { side = `below; source = Parent;
                                align = `start; offset = 4.0; align_offset = 0. }) ~min_width:220
            ~transition:Ui_components.popover_transition
            ~on_dismiss:(fun _ -> Runtime.signal_set open_ false)
            [ reactive
                ~equal:(fun (a, fa) (b, fb) ->
                  fa = fb
                  && (match a, b with
                      | None, None -> true
                      | Some (_, s1), Some (_, s2) -> s1 = s2
                      | _ -> false))
                (fun m failed ->
                   match m with
                   | Some (options, selected) ->
                       column
                         (List.filter_map
                            (fun o ->
                              match D.entity_id_of o with
                              | None -> None
                              | Some id ->
                                  Some
                                    (menu_item ~text:(D.ref_title o)
                                       ~checked:(List.mem id selected)
                                       ~on_press:(fun _ -> toggle id)
                                       []))
                            options)
                   | None ->
                       if failed then
                         Lui_elements.row ~gap:8 ~cross:`center ~padding_horizontal:8
                           ~padding_vertical:4
                           [ text ~grow:1. ~min_width:0
                               ~value:(I18n.t "search/select-error")
                               ~foreground:"hsl(var(--destructive, #b91c1c))" []
                           ; Ui_components.button ~size:`sm ~variant:`ghost
                               ~text:(I18n.t "ui/retry")
                               ~on_press:(fun _ -> load ()) [] ]
                       else
                         text ~value:(I18n.t "ui/loading")
                           ~foreground:"var(--ls-secondary-text-color, hsl(var(--foreground) / 0.6))"
                           ~padding_horizontal:8 ~padding_vertical:4 [])
                (Signal.value picker_st) (Signal.value load_failed)
            ])
     ])))

let positioned_icon_target row icons =
  let module P = Ui_components.Prop in
  [ P.min_width 24; P.hover_background "transparent"; P.pressed_background "transparent" ]
  @ match icons with
    | `Group ->
        (* A group can contain several status colors. Keep each glyph's own color. *)
        [ P.opacity 0.7; P.hover_opacity 1. ]
    | `Single (id, size, empty) ->
        let rest, hover = Option.value (Icons.choice_colors id)
          ~default:("var(--lx-gray-11, var(--rx-gray-11))", "var(--lx-gray-12, var(--rx-gray-12))") in
        (* Right-side rows have only a 2px gap. Keep the target clear of adjacent glyphs. *)
        let max_inset = if D.row_position row = "block-right" then 1 else 3 in
        let inset = min max_inset (max 0 ((24 - int_of_float size) / 2)) in
        [ P.margin_left (-inset); P.margin_right (-inset)
        ; P.foreground rest; P.hover_foreground hover ]
        @ if empty then [ P.opacity 0.5; P.hover_opacity 1. ] else []

let closed_value_view ~panel ?(register_control = true) ?(icon_size = 18.) ~positioned ~table_view
    ~bottom_pill ctx row : t =
 Lui_elements.scoped (fun _ ->
  let value = D.row_value row in
  let many = D.row_many row in
  let ident = D.row_ident row |> Option.value ~default:"" in
  let empty = D.value_empty_p value in
  let anchor_id = "property-closed-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident in
  let items =
    if many && not empty then
      List.map (fun item -> closed_value_icon_id item, D.choice_label item) (D.value_elems value)
    else
      let icon_id = match closed_value_icon_id value with
        | None when empty && not table_view ->
            Some (Option.value (closed_value_icon_id (D.row_prop row)) ~default:"line-dashed")
        | id -> id in
      [icon_id, (if empty then "" else D.choice_label value)] in
  let label = if empty then I18n.t "ui/empty" else String.concat ", " (List.map snd items) in
  let icons =
    if not positioned || bottom_pill || table_view then None
    else match items with
      | [Some id, _] -> Some (`Single (id, icon_size, empty))
      | _ when List.for_all (fun (id, _) -> Option.is_some id) items -> Some `Group
      | _ -> None in
  let interaction = match icons with
    | Some target -> positioned_icon_target row target
    | None -> [ Ui_components.Prop.hover_background "var(--lx-gray-03)"
              ; Ui_components.Prop.hover_foreground "inherit" ] in
  let render_item index (icon_id, title) =
    (if index = 0 then [] else [text ~value:"," ~foreground:Ui_theme.Semantic.text_muted []])
    @ (match icon_id, icons with
       | None, _ -> []
       | Some id, Some (`Single _) ->
           [icon ~name:(Icons.app_ref_of_id id) ~point_size:(int_of_float icon_size) []]
       | Some id, _ when table_view ->
           [box ~shrink:0. [Icons.icon ~size:icon_size id]]
       | Some id, _ -> [Icons.icon ~size:icon_size id])
    @ if title = "" || (positioned && Option.is_some icon_id) then []
      else if table_view then
        [Ui_components.with_props [Ui_components.Prop.overflow `hidden] (box ~min_width:0
           [text ~value:title ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis []])]
      else [text ~value:title []] in
  let height = if bottom_pill then 20 else 24 in
  let activate () =
    open_value_picker anchor_id
             (fun ~alive ~close -> Lui_elements.scoped (fun popup_context ->
             let sched = popup_context.Lui_ui.ui_scheduler in
             let selected = Signal.state sched [] in
             let items_st = Signal.state sched [] in
             let loading_st = Signal.state sched true in
             let failed_st = Signal.state sched false in
             let alive_popup () = alive ()
               && Ui_effect.alive popup_context.Lui_ui.ui_scope in
             let load () =
               ignore
                 ((let* w =
                     Runtime.invoke3 "thread-api/pull" (D.repo ())
                       (W.String "[:block/uuid {:block/tags [:db/id]}]")
                       (W.Array [ W.Keyword "block/uuid"; W.Uuid ctx.block_uuid ])
                   in
                   let tag_ids =
                     match D.getf w "block/tags" with
                     | Some xs -> List.filter_map D.entity_id_of (W.elems xs)
                     | None -> []
                   in
                   let* exclusions = exclusions_for_tags tag_ids in
                   let* block = D.entity_by_uuid ctx.block_uuid in
                   let current = Option.value (D.getf (D.untag block) ident) ~default:W.Nil in
                   let all_choices = D.row_closed_values row in
                   let selected_keys value = List.filter_map (fun choice ->
                     if choice_selected value choice then Some (choice_key choice) else None)
                     all_choices in
                   let keys = selected_keys current in
                   let items =
                     List.filter_map
                       (fun c ->
                         match choice_visible c tag_ids exclusions with
                         | false -> None
                         | true -> (
                             let title = D.choice_label c in
                             match D.entity_id_of c with
                             | Some id ->
                                 Some
                                   (Sel.item ~key:(choice_key c) ?icon:(closed_value_icon_id c) title (fun () ->
                                      ignore (let* block = D.entity_by_uuid ctx.block_uuid in
                                        let current = Option.value (D.getf (D.untag block) ident) ~default:W.Nil in
                                        let remove = many && choice_selected current c in
                                        let* _ =
                                          if remove then D.delete_property_value
                                            ~block_uuid:ctx.block_uuid ~ident ~value:(W.Int id)
                                          else select_reference ctx row id in
                                        let keys = selected_keys current in
                                        let key = choice_key c in
                                        let keys = if remove then List.filter ((<>) key) keys
                                          else if many then key :: List.filter ((<>) key) keys else [key] in
                                        if alive_popup () then Runtime.signal_set selected keys;
                                        ctx.refresh ();
                                        if not many || keys = [] then close ();
                                        Js.Promise.resolve ())))
                             | None -> None))
                       (D.row_closed_values row)
                   in
                   let items = if many || D.value_empty_p current then items else items @ [ Sel.item ~icon:"x" (I18n.t "property/clear-value")
                       (fun () ->
                          ignore (let* _ = D.remove_block_property ~block_uuid:ctx.block_uuid ~ident in
                                  ctx.refresh ();
                                  Js.Promise.resolve ());
                          close ()) ] in
                   if alive_popup () then (
                     Runtime.signal_set selected keys;
                     Runtime.signal_set items_st items;
                     Runtime.signal_set loading_st false);
                   Js.Promise.resolve ())
                 |> Js.Promise.catch (fun _ ->
                      if alive_popup () then (
                        Runtime.signal_set loading_st false;
                        Runtime.signal_set failed_st true);
                      Js.Promise.resolve ()))
             in
             load ();
             (column ~min_width:128 ~max_width:320
               [ Sel.view ~compact:true ~show_empty_result:false
                   ~selected_keys:(Signal.value selected)
                   ~placeholder:(I18n.t1 "property/set-placeholder" (D.row_title row))
                   ~items_st:(Signal.value items_st)
                   ~loading:(Signal.value loading_st)
                   ~failed:(Signal.value failed_st)
                   ~on_retry:load [] ]))) in
  (value_control ctx row ~enabled:register_control ~activate
  (column ~gap:0 ~grow:1.0
     [ Ui_components.with_props
         ([ Ui_components.Prop.font_weight 400 ]
          @ (if panel then [ Ui_components.Prop.font_size "1rem"; Ui_components.Prop.line_height "1.5rem" ]
             else [ Ui_components.Prop.line_height "20px" ])
          @ interaction)
         (Ui_components.button ~text:"" ~variant:`ghost ~label
            ~accessibility_identifier:anchor_id
            ?height:(if many then None else Some height) ~min_height:height
            ~padding_horizontal:0 ~padding_vertical:0 ~main:(if Option.is_some icons then `center else `start)
            ~cross:`center ~style_class:"pv-closed-value" ~data_attrs:["data-table-edit", "true"]
         ~on_press:(fun _ -> activate ())
         [ Lui_elements.row ~gap:4 ~cross:`center ~min_width:0
             ~flex_wrap:(if table_view then `nowrap else `wrap)
             (List.concat (List.mapi render_item items)) ])
     ])))

let table_picker_style = Slot_style.make ~hover_background:"transparent" ()

let asset_thumbnail ~size asset =
  let ext = Option.value (D.gets asset "logseq.property.asset/type")
      ~default:(I18n.t "asset/picker-fallback-type") in
  if Asset_dom.is_image ext then
    Asset_dom.gallery_cover ~preview_image:false ~width:size ~height:size asset
  else
    let name =
      if Asset_dom.video_extension ext then "movie"
      else if Asset_dom.is_media ext then "music"
      else if ext = "pdf" then "file-type-pdf"
      else "file" in
    column ~width:size ~height:size ~cross:`center ~main:`center ~gap:4
      ~foreground:"hsl(var(--muted-foreground))"
      [icon ~name:(`app name) ~point_size:40 [];
       text ~font_size:"0.75rem" ~value:(String.uppercase_ascii ext) []]

let asset_title asset =
  match String.trim (D.ref_title asset) with
  | "" -> I18n.t "ui/untitled"
  | title -> title

let asset_tile ~size ~checked ~partial ~pick (id, asset) =
  let title = asset_title asset in
  let accent = "hsl(var(--primary))" in
  let marker = if partial then "square-minus" else if checked then "square-check" else "square" in
  Ui_components.button ~key:(string_of_int id) ~text:"" ~label:title ~tooltip:title
    ~variant:`ghost ~selected:checked ~width:size ~height:size ~padding:0
    ~border_color:(if checked then accent else "hsl(var(--border))")
    ~border_width:(if checked then 2 else 1) ~corner_radius:6
    ~on_press:(fun _ -> pick id)
    [Ui_components.with_props [Ui_components.Prop.pointer_enabled false; Ui_components.Prop.overflow `hidden]
       (column ~width:(size - 8) ~cross:`center ~gap:4
          [row ~width:(size - 8) ~gap:4 ~cross:`center
             [Ui_components.with_props [Ui_components.Prop.text_overflow `ellipsis; Ui_components.Prop.overflow `hidden]
                (text ~value:title ~grow:1. ~min_width:0 ~white_space:`nowrap ~font_size:"0.75rem" []);
              icon ~name:(`app marker) ~point_size:16
                ~foreground:(if checked then accent else "hsl(var(--muted-foreground))") []];
           asset_thumbnail ~size:(size - 34) asset])]

let asset_picker ~block_uuids ~ident ~many ~close ~refresh =
  Lui_elements.scoped (fun context ->
    let sched = context.Lui_ui.ui_scheduler in
    let repo = Runtime.repo () and route = Runtime.route () in
    let current () = repo = Runtime.repo () && route = Runtime.route () in
    let alive () = current () && Ui_effect.alive context.ui_scope in
    let items = Signal.state sched `Loading and selected = Signal.state sched [] in
    let query = Signal.state sched "" in
    let saving = Signal.state sched false in
    let set_saving busy = if alive () then Runtime.signal_set saving busy in
    let mixed = Signal.state sched [] in
    let key id = "entity-" ^ string_of_int id in
    let read_selection () =
      let* values = Js.Promise.all (Array.of_list (List.map (fun uuid ->
        let* block = D.entity_by_uuid uuid in
        reference_keys (Option.value (D.getf (D.untag block) ident) ~default:W.Nil))
        block_uuids)) in
      let lists = Array.to_list values in
      let union = List.sort_uniq compare (List.concat lists) in
      let checked, partial = List.partition
          (fun k -> List.for_all (List.mem k) lists) union in
      if alive () then (
        Runtime.signal_set selected checked;
        Runtime.signal_set mixed partial);
      Js.Promise.resolve ()
    in
    let finish () =
      if alive () && not many then close ();
      if current () then refresh ()
    in
    let pick id =
      ignore ((let* () = read_selection () in
        if not (alive ()) then Js.Promise.resolve () else
        let* _ =
          if List.mem (key id) (Runtime.signal_get selected) then
            if many then D.batch_delete_property_value ~block_uuids ~ident ~value:(W.Int id)
            else D.batch_remove_property ~block_uuids ~ident
          else D.select_property_value ~block_uuids ~ident ~id in
        finish ();
        if many && alive () then read_selection () else Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("Could not set asset property", error);
          if current () then Toast.error (I18n.t "asset/picker-set-failed");
          Js.Promise.resolve ()))
    in
    let load () =
      Runtime.signal_set items `Loading;
      ignore ((let* assets = Runtime.invoke2 "thread-api/q" (W.String repo)
          (W.Array [W.String
            ("[:find [(pull ?b [:db/id :block/uuid :block/title :logseq.property.asset/type :logseq.property.asset/external-url]) ...] \
              :where " ^ Editor_actions.active_asset_clauses ^ "]")]) in
        let* () = read_selection () in
        if alive () then (
          Runtime.signal_set items (`Ready (List.filter_map (fun asset ->
            Option.map (fun id -> id, asset) (D.entity_id_of asset)) (W.elems assets))));
        Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("Could not load assets", error);
          if alive () then Runtime.signal_set items `Failed;
          Js.Promise.resolve ()))
    in
    let select_uploaded uuids =
      let uuids = if many then uuids else List.take 1 uuids in
      let* ops = Js.Promise.all (Array.of_list (List.map (fun uuid ->
        let* asset = D.entity_by_uuid uuid in
        let id = Option.get (D.entity_id_of asset) in
        Js.Promise.resolve (Outliner_ops.batch_set_property block_uuids ident
          (W.Int id) ~entity_id:true)) uuids)) in
      if not (current ()) || Array.length ops = 0 then Js.Promise.resolve () else
      let* () = Outliner_ops.apply (Array.to_list ops) in
      finish ();
      if many && alive () then (
        Runtime.signal_set query "";
        load ());
      Js.Promise.resolve ()
    in
    let upload _ =
      ignore ((let* page = Runtime.invoke3 "thread-api/pull" (W.String repo)
          (W.String "[:block/uuid]") (W.Keyword "logseq.class/Asset") in
        if alive () then
          Asset_dom.pick_property_files ~multiple:many
            { Editor_actions.upload_repo = repo; upload_route = route;
              upload_target = Option.get (D.entity_uuid_of page);
              upload_edit = None; upload_sibling = false; upload_empty = false;
              upload_confirmed = false; upload_property = Some (select_uploaded, set_saving) };
        Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("Could not open asset upload", error);
          if alive () then Toast.error (I18n.t "asset/picker-set-failed");
          Js.Promise.resolve ()))
    in
    load ();
    let width = min 640 (int_of_float (Ui_services.dom_viewport_width ()) - 32) in
    let height = min 480 (int_of_float (Ui_services.dom_viewport_height ()) - 96) in
    let columns = max 1 ((width - 16) / 148) in
    let size = (width - 16) / columns - 8 in
    column ~width ~max_height:height ~padding:12 ~gap:8
        [row ~cross:`center ~gap:8
          [Ui_components.text_field ~grow:1. ~placeholder:(I18n.t "asset/picker-search")
             ~text:(reactive Fun.id (Signal.value query))
             ~on_input:(Runtime.signal_set query) [];
           Ui_components.button ~variant:`outline ~size:`sm ~gap:4
           ~disabled:(reactive Fun.id (Signal.value saving)) ~autofocus:true ~icon:(`app "upload") ~text:(I18n.t "asset/add-assets") ~on_press:upload []];
         reactive (fun items selected mixed query ->
           match items with
           | `Failed -> Ui_components.button ~variant:`outline ~text:(I18n.t "ui/retry") ~on_press:(fun _ -> load ()) []
           | `Loading -> text ~value:(I18n.t "ui/loading") []
           | `Ready [] ->
             column ~padding:16 ~gap:4
               [text ~value:(I18n.t "asset/picker-empty") [];
                text ~font_size:"0.875rem" ~foreground:"hsl(var(--muted-foreground))"
                  ~value:(I18n.t "asset/picker-empty-hint") []]
           | `Ready items ->
             let term = String.lowercase_ascii (String.trim query) in
             let items = if term = "" then items else
               List.filter (fun (_, asset) ->
                 contains_substring (String.lowercase_ascii (asset_title asset)) term) items in
             if items = [] then text ~value:(I18n.t "search/no-result") [] else
             let checked (id, _) = List.mem (key id) selected in
             let first, rest = List.partition checked items in
             Ui_components.with_props [Ui_components.Prop.overflow `auto]
               (row ~max_height:(max 1 (height - 68)) ~flex_wrap:`wrap ~gap:8
               (List.map (fun ((id, _) as item) ->
                 asset_tile ~size ~checked:(checked item) ~partial:(List.mem (key id) mixed)
                   ~pick item) (first @ rest))))
           (Signal.value items)
           (Signal.value selected) (Signal.value mixed) (Signal.value query)])

let open_node_picker ~context ~anchor_id ~ident ~many ~table_view ctx row =
  if D.row_type row = "asset" then
    open_value_picker anchor_id (fun ~alive:_ ~close ->
      asset_picker ~block_uuids:[ctx.block_uuid] ~ident
        ~many ~close ~refresh:ctx.refresh)
  else
  Option.iter (fun anchor ->
    Properties_popup.toggle_value anchor_id (fun ~key ~generation ->
      let origin = Runtime.repo (), Runtime.route () in
      (* Request the anchor rect while the worker prepares the choices. *)
      ignore (anchor.Ui_services.rect_pending ());
      let current () =
        Ui_effect.alive context.Lui_ui.ui_scope
        && origin = (Runtime.repo (), Runtime.route ())
        && generation = !S.overlay_generation in
      ignore (
        (let content = Lui_elements.scoped (fun popup ->
           let sched = popup.Lui_ui.ui_scheduler in
           let selected = Signal.state sched [] in
           let items_st = Signal.state sched [] in
           let loading_st = Signal.state sched true in
           let failed_st = Signal.state sched false in
           let opening_value = ref W.Nil in
           let on_pick = ref ignore in
           let search_nodes = ref (fun _q -> Js.Promise.resolve []) in
           let load_more = ref None in
           let alive () = Ui_effect.alive popup.Lui_ui.ui_scope
             && origin = (Runtime.repo (), Runtime.route ()) in
           let close () = if alive () then S.remove_view_overlay key in
           on_pick := (fun id ->
             ignore
               (Worker_client.recover_notification_rejection
                  (let* block = D.entity_by_uuid ctx.block_uuid in
                   let value = Option.value (D.getf (D.untag block) ident) ~default:W.Nil in
                   let* keys = reference_keys value in
                   if not (alive ()) then Js.Promise.resolve () else
                     let id_key = "entity-" ^ string_of_int id in
                     let remove = many && List.mem id_key keys in
                     let* _ = if remove then
                       D.delete_property_value ~block_uuid:ctx.block_uuid ~ident ~value:(W.Int id)
                     else select_reference ctx row id in
                     if alive () then (
                       Runtime.signal_set selected (if remove then List.filter ((<>) id_key) keys
                         else if many then id_key :: keys else [id_key]);
                       if not many || (table_view && remove
                         && List.length (D.value_elems !opening_value) <= 1)
                       then close ());
                     ctx.refresh ();
                     Js.Promise.resolve ())));
           let load () =
             let opening, initial_choices, on_search, expand =
               node_items_source ~block_uuid:ctx.block_uuid
                 ~prop:(D.row_prop row) ~on_pick:(fun id -> !on_pick id)
             in
             search_nodes := on_search;
             load_more := expand;
             if alive () then (
               Runtime.signal_set failed_st false;
               Runtime.signal_set loading_st true);
             ignore
               ((let* _, value, keys = opening in
                 let* fetched = initial_choices in
                 let prop = D.row_prop row in
                 let same_default key = D.getf prop key = Some value in
                 let items =
                   if many || D.value_empty_p value
                      || ident = "logseq.property.class/extends"
                      || ident = "logseq.property.view/type"
                      || same_default "logseq.property/default-value"
                      || same_default "logseq.property/scalar-default-value"
                   then fetched
                   else List.take 99 fetched @
                     [Sel.item ~key:"clear-value" ~icon:"x" (I18n.t "property/clear-value")
                        (fun () ->
                          ignore (let* _ = D.remove_block_property ~block_uuid:ctx.block_uuid ~ident in
                            close ();
                            ctx.refresh ();
                            Js.Promise.resolve ()))]
                 in
                 opening_value := value;
                 if alive () then (
                   Runtime.signal_set selected keys;
                   Runtime.signal_set items_st items;
                   Runtime.signal_set loading_st false);
                 Js.Promise.resolve ())
                |> Js.Promise.catch (fun _ ->
                     if alive () then (
                       Runtime.signal_set loading_st false;
                       Runtime.signal_set failed_st true);
                     Js.Promise.resolve ()))
           in
           load ();
           Ui_components.with_props [Ui_components.Prop.max_height_viewport 0.75]
             (column ~min_width:224 ~max_width:600
                [Sel.view ~selected_keys:(Signal.value selected) ~multiple_choices:many
                   ~presentation:Sel.Node_picker ~clear_input_on_choice:true
                   ~search_delay_ms:(if Option.is_some !load_more then 25 else 0)
                   ~placeholder:(I18n.t1 "property/set-placeholder" (D.row_title row))
                   ?new_option:(if List.mem (D.row_type row) ["node"; "page"; "class"] then
                     Some (new_node ctx row
                       ~close:(if many then ignore else close)
                       ~on_created:(fun id title ->
                         if alive () then begin
                           let created_key = "entity-" ^ string_of_int id in
                           let current_items = Runtime.signal_get items_st in
                           if not (List.exists
                                   (fun it -> it.Sel.it_key = Some created_key)
                                   current_items) then
                             Runtime.signal_set items_st
                               (current_items @
                                [Sel.item ~key:created_key title
                                   (fun () -> !on_pick id)]);
                           Runtime.signal_set selected
                             (created_key
                              :: List.filter ((<>) created_key)
                                   (Runtime.signal_get selected))
                         end))
                     else None)
                   ~items_st:(Signal.value items_st)
                   ~loading:(Signal.value loading_st)
                   ~failed:(Signal.value failed_st)
                   ~on_retry:load
                   ?on_load_more:!load_more
                   ~on_search:(Some (fun query ->
                     if String.trim query = "" then
                       Js.Promise.resolve (Runtime.signal_get items_st)
                     else !search_nodes query)) []]))
         in
         ignore (Properties_popup.open_anchored ~key ~generation ~keep_anchor:true
           ~padding:4 anchor content);
         Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
          if current () then begin
            S.remove_view_overlay key;
            Ui_services.log_error ("Could not open property value picker", error)
          end;
          Js.Promise.resolve ())))) (Ui_services.dom_by_id anchor_id)

let filter_table_tag_values row =
  List.filter (fun value ->
    D.getk (D.untag value) "db/ident" <> Some "logseq.class/Page")
    (D.value_elems (D.row_value row))

(* node/page/class/asset: ref chips + picker button *)
let node_view ~positioned ?(register_control = true) ?(surface = `Default) ?(bottom_pill = false)
    ?(bottom_expanded = false) ctx row : t =
 Lui_elements.scoped (fun context ->
  let ident = D.row_ident row |> Option.value ~default:"" in
  let many = D.row_many row in
  let table_view = match surface with `Default -> false | `Table | `Tag_cell -> true in
  let asset_panel = D.row_type row = "asset" && not (bottom_pill || table_view) in
  let plain = asset_panel || (not table_view && List.mem (D.row_type row) ["node";"page";"class";"property"]) in
  let table_many = table_view && many in
  let table_tags = table_many && ident = "block/tags" in
  let row = if table_tags then
    D.row_with_value row (W.Array (filter_table_tag_values row))
    else row in
  let anchor_id = "property-node-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident in
  let activate () = open_node_picker ~context ~anchor_id ~ident ~many ~table_view ctx row in
  let positioned_node = positioned && D.row_type row = "node" in
  let chips = ref_chips ~asset_panel ~table_view ~plain ~bottom_pill ~bottom_expanded
    ?on_activate:(if bottom_pill || positioned_node then Some activate else None) row in
  let table_value_height = if table_tags && chips <> [] then 20 else 24 in
  let picker_button =
    if plain then
      let icon_only = positioned && not bottom_pill && chips = [] in
      Ui_components.with_props
        ([ Ui_components.Prop.font_size "1rem"; Ui_components.Prop.line_height "1.5rem"
         ; Ui_components.Prop.font_weight 400 ]
         @ if icon_only then positioned_icon_target row (`Single ("line-dashed", 14., true))
           else [ Ui_components.Prop.min_width 0; Ui_components.Prop.hover_background "transparent" ])
        (Ui_components.button ~text:"" ~variant:`ghost ~grow:1.
           ~accessibility_identifier:(anchor_id ^ "-picker")
           ~label:(I18n.t "property/select-property-placeholder")
           ~height:(if bottom_pill then 20 else 24) ~min_height:(if bottom_pill then 20 else 24)
           ~padding_horizontal:0 ~padding_vertical:0 ~main:(if icon_only then `center else `start)
           ~style_class:"pdf-export-exclude"
           ~on_press:(fun _ -> activate ())
           (* cljs property-empty-btn-value uses line-dashed, not "Empty" *)
           (if chips=[] then
              [icon ~name:(`app "line-dashed") ~point_size:14
                 ~foreground:(if icon_only then "inherit" else "var(--lx-gray-09)") []]
            else []))
    else if table_many then
      Ui_components.button ~text:"" ~variant:`ghost ~grow:1.0
        ~accessibility_identifier:(anchor_id ^ "-picker")
        ~label:(I18n.t "property/select-property-placeholder")
        ~height:table_value_height ~min_height:table_value_height ~min_width:0
        ~padding:0 ~main:`start ~style:table_picker_style
        ~style_class:"empty-text-btn pdf-export-exclude"
        ~data_attrs:["data-table-edit", "true"]
        ~on_press:(fun _ -> activate ()) []
    else
      Ui_components.button ~text:"" ~variant:`ghost
        ~accessibility_identifier:anchor_id
        ?icon:(if many then Some (`app "plus")
               else if chips = [] then Some (`app "line-dashed")
               else None)
        ?style_class:(if many || chips = [] then Some "pdf-export-exclude" else None)
        ~label:(I18n.t "property/select-property-placeholder")
        ~main:`start ~min_height:24 ~min_width:24
        ?padding_horizontal:(if table_view then Some 0 else None)
        ~on_press:(fun _ -> activate ())
        (if many || chips = [] then [] else chips)
  in
  let trigger_row =
    if positioned_node && chips <> [] then
      let right = D.row_position row = "block-right" in
      let module P = Ui_components.Prop in
      Ui_components.with_props
        ([ P.font_size "0.875rem"; P.line_height "1.25rem"; P.font_weight 400 ]
         @ if right then [ P.opacity 0.7; P.hover_opacity 1. ] else [])
        (Lui_elements.row ~gap:4 ~cross:`center ~height:24 ~min_width:0
           ~padding_horizontal:(if right then 4 else 0)
           ~accessibility_identifier:anchor_id chips)
    else if plain then
      Ui_components.with_props
        [Ui_components.Prop.font_size (if bottom_pill then "0.875rem" else "1rem");
         Ui_components.Prop.line_height (if bottom_pill then "20px" else "1.5rem");
         Ui_components.Prop.font_weight 400]
        (Lui_elements.row ~grow:1. ~gap:4 ~cross:`center ~min_width:0
           ~flex_wrap:(if bottom_pill then `nowrap else `wrap)
           ~accessibility_identifier:anchor_id
           ((if bottom_pill && chips <> [] then
               [Lui_elements.row ~grow:1. ~min_width:0 ~gap:4 ~cross:`center
                 ~flex_wrap:(if bottom_expanded then `wrap else `nowrap) chips]
             else chips @ [picker_button])))
    else if surface = `Tag_cell then
      (* The picker anchor also owns the tag cell's hover area. *)
      Ui_components.with_props
        [ Ui_components.Prop.cursor `pointer
        ; Ui_components.Prop.hover_background
            "var(--lx-gray-02,var(--ls-secondary-background-color,var(--rx-gray-02)))" ]
        (Lui_elements.row ~grow:1. ~gap:4 ~cross:`center ~min_width:0
           ~height:table_value_height ~accessibility_identifier:anchor_id
           ~corner_radius:4 ~transition:"background-color 300ms"
           ~style_class:"property-value-inner" (chips @ [picker_button]))
    else if table_many then
      Lui_elements.row ~grow:1.0 ~gap:4 ~cross:`center ~min_width:0
        ~height:table_value_height
        ~accessibility_identifier:anchor_id
        ~flex_wrap:`nowrap (chips @ [picker_button])
    else
      Lui_elements.row ~gap:4 ~cross:`center ~min_width:0 ~flex_wrap:`wrap
        ((if many then chips else []) @ [picker_button])
  in
  if surface = `Tag_cell then trigger_row
  else value_control ctx row ~enabled:register_control ~activate
    (column ~gap:2 ~grow:1.0 ~min_width:0 [trigger_row]))

let recycled_tag_cell (cell_sig : (ctx * D.W.t) Signal.signal) : t =
  Lui_elements.scoped (fun context ->
    let anchor_id_of (ctx, row) =
      let ident = D.row_ident row |> Option.value ~default:"" in
      "property-node-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident
    in
    let tags_sig =
      Lui_ui.map context (fun (_, row) -> filter_table_tag_values row) cell_sig
    in
    let height_sig =
      Lui_ui.map context (fun values -> if values <> [] then 20 else 24) tags_sig
    in
    let activate () =
      let ctx, row = Signal.get cell_sig in
      let ident = D.row_ident row |> Option.value ~default:"" in
      let row = D.row_with_value row (W.Array (filter_table_tag_values row)) in
      open_node_picker ~context ~anchor_id:(anchor_id_of (ctx, row)) ~ident
        ~many:true ~table_view:true ctx row
    in
    let chips =
      reactive ~equal:(=)
        (fun values ->
          if values = [] then Logseq_el.nothing
          else
            let _, row = Signal.get cell_sig in
            let row = D.row_with_value row (W.Array values) in
            Logseq_el.fragment
              (ref_chips ~asset_panel:false ~table_view:true ~plain:false
                 ~bottom_pill:false ~bottom_expanded:false row))
        tags_sig
    in
    let picker_button =
      Ui_parts.int_prop Lui_protocol.HeightValue ~value_signal:height_sig
        (Ui_parts.int_prop Lui_protocol.MinHeight ~value_signal:height_sig
           (Ui_components.button ~text:"" ~variant:`ghost ~grow:1.0
              ~accessibility_identifier:(reactive (fun cell -> anchor_id_of cell ^ "-picker") cell_sig)
              ~label:(I18n.t "property/select-property-placeholder")
              ~min_width:0 ~padding:0 ~main:`start ~style:table_picker_style
              ~style_class:"empty-text-btn pdf-export-exclude"
              ~data_attrs:["data-table-edit", "true"]
              ~on_press:(fun _ -> activate ()) []))
    in
    Ui_parts.int_prop Lui_protocol.HeightValue ~value_signal:height_sig
      (Ui_components.with_props
         [ Ui_components.Prop.cursor `pointer
         ; Ui_components.Prop.hover_background
             "var(--lx-gray-02,var(--ls-secondary-background-color,var(--rx-gray-02)))" ]
         (Lui_elements.row ~grow:1. ~gap:4 ~cross:`center ~min_width:0
            ~accessibility_identifier:(reactive anchor_id_of cell_sig)
            ~corner_radius:4 ~transition:"background-color 300ms"
            ~style_class:"property-value-inner" [ chips; picker_button ])))

(* ---------- dispatch ---------- *)

let many_number_values_view ~panel ~register_control ctx row : t =
  let ident = Option.get (D.row_ident row) in
  let anchor_id = "property-number-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident in
  let activate () =
    let origin = Runtime.repo (), Runtime.route () in
    open_value_picker anchor_id (fun ~alive ~close:_ -> Lui_elements.scoped (fun context ->
      let owned () = alive () && origin = (Runtime.repo (), Runtime.route ()) in
      let selected = Signal.state context.Lui_ui.ui_scheduler [] in
      let read_selected () =
        let* block = D.entity_by_uuid ctx.block_uuid in
        let* keys = reference_keys
            (Option.value (D.getf (D.untag block) ident) ~default:W.Nil) in
        if owned () then Runtime.signal_set selected keys;
        Js.Promise.resolve keys
      in
      let after_write action =
        ignore (Js.Promise.then_ (fun _ ->
          if not (owned ()) then Js.Promise.resolve () else
          let* _ = read_selected () in
          if owned () then ctx.refresh ();
          Js.Promise.resolve ()) action)
      in
      let pick id =
        ignore (Js.Promise.then_ (fun keys ->
          if not (owned ()) then Js.Promise.resolve () else
          let key = "entity-" ^ string_of_int id in
          let action = if List.mem key keys then
            D.delete_property_value ~block_uuid:ctx.block_uuid ~ident ~value:(W.Int id)
          else D.select_property_value ~block_uuids:[ctx.block_uuid] ~ident ~id in
          after_write action;
          Js.Promise.resolve ()) (read_selected ()))
      in
      let load () =
        let* _ = read_selected () in
        let* values = D.property_values ~property_ident:ident ~block:(W.Uuid ctx.block_uuid) in
        Js.Promise.resolve (List.map (fun (id, title) ->
          Sel.item ~key:("entity-" ^ string_of_int id) title (fun () -> pick id))
          (D.property_value_options (W.elems values)))
      in
      let on_new text =
        match D.number_of_text text with
        | Some number when owned () ->
            after_write (D.add_number_value ~block_uuids:[ctx.block_uuid] ~ident ~number)
        | _ -> ()
      in
      (picker_content ~selected_keys:(Signal.value selected)
        ~new_option:(Some on_new)
        ~placeholder:(I18n.t1 "property/set-placeholder" (D.row_title row))
        ~fetch:(fun () -> load ()) ~on_search:(fun _ -> load ()) ())))
  in
  let values = D.value_elems (D.row_value row)
    |> List.filter_map (fun value ->
      let value = Option.value (D.getf value "logseq.property/value") ~default:value in
      if D.value_empty_p value then None else Some (D.value_display value)) in
  value_control ctx row ~enabled:register_control ~activate
    (Lui_elements.row ~grow:1. ~min_width:0 ~accessibility_identifier:anchor_id
      [if values = [] then empty_value_button row ~on_press:(fun _ -> activate ()) ()
       else value_button ~panel ~text:(String.concat ", " values) ~on_press:(fun _ -> activate ()) ()])

let read_only_in_table property =
  Ui_services.env_publishing () || W.get property "logseq.property/public?" = Some (W.Bool false)

let with_refresh ~table_view ctx =
  let refresh () =
    S.refresh_entity ctx.block_uuid;
    if table_view then ctx.refresh ()
  in
  { ctx with refresh }

(* Panel and pill controls have different hover boundaries. *)
let rec view ?bind_edit ?bind_toggle ?panel_active ?(register_control = true) ?(positioned = false) ?(table_view = false)
    ?(compact = false)
    ?(bottom_pill = false) ?(bottom_expanded = false) ?(positioned_icon_size = 18.)
    ?(panel_indent = false) ~(hover : bool Signal.state option)
    ctx row : t =
  let ctx = with_refresh ~table_view ctx in
  let row' = D.row_with_effective_value row in
  let ty = D.row_type row' in
  let ident = D.row_ident row' |> Option.value ~default:"" in
  let register_control = register_control && not positioned && not table_view in
  (* Internal properties remain queryable, but their values are owned by
     the worker. Do not mount an editor for these cells in tables or galleries. *)
  let read_only =
    if table_view then read_only_in_table (D.row_prop row') else Ui_services.env_publishing () in
  if read_only then
    let rec display value =
      match value with
      | W.Set values | W.List values | W.Array values ->
          Lui_elements.row ~gap:6 (List.map display values)
      | W.Map _ -> (match D.ref_uuid value with
          | Some uuid -> link ~url:("#/page/" ^ uuid) ~target:`self_
              ~text:(D.ref_title value) []
          | None -> Logseq_el.fragment (Render_inline.parse (D.value_display value)))
      | _ -> Logseq_el.fragment (Render_inline.parse (D.value_display value))
    in
    let value = D.row_effective_value row' in
    if numeric_value_type ty then
      Lui_elements.row ~grow:1. ~min_width:0 ~main:`end_
        [ text ~value:(scalar_value_display ident (D.untag value)) ~white_space:`nowrap
            ~overflow:`hidden ~text_overflow:`ellipsis [] ]
    else display value
  else
    let cell =
    if ident = "logseq.property/icon" then icon_view ~register_control ctx row'
  else if D.row_many row' && List.mem ty ["date"; "datetime"] then
    many_dates_view ~table_view ~register_control ~hover ctx row'
  else if D.row_closed_values row' <> [] then
    choice_view ?bind_toggle ~table_view ~register_control ctx row'
      (closed_value_view ~panel:panel_indent ~register_control ~icon_size:positioned_icon_size
         ~positioned ~table_view ~bottom_pill ctx row')
  else if D.row_many row' && List.mem ty ["default";"url"] then
    if table_view then table_many_text_values_view ~compact ctx row
    else many_text_values_view ~register_control ~panel_indent ctx row
  else if ty = "default" && D.ref_is_page (D.row_value row) then
    let target = Option.get (D.ref_uuid (D.row_value row)) in
    let activate () = Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ target)) in
    value_control ctx row ~enabled:register_control ~activate
      (Lui_elements.row ~grow:1. ~min_width:0 (ref_chips ~plain:true row))
  else if panel_indent && ty = "default" && D.ref_uuid (D.row_value row) <> None then
    many_text_values_view ~register_control ~panel_indent ctx row
  else
    match ty with
    | "checkbox" -> checkbox_view ?bind_toggle ~table_view ~register_control ctx row'
        ~checked:(D.row_value row' = W.Bool true) ~on_toggle:(write_checkbox ctx row')
    | "number" ->
        if D.row_many row then many_number_values_view ~panel:panel_indent ~register_control ctx row'
        else scalar_edit_cell ?bind_edit ~panel:panel_indent ~register_control ~bottom_pill ~table_view ctx row'
    | "date" | "datetime" ->
        date_view ?panel_active ~register_control ~table_view ~bottom_pill ~bottom_expanded
          ~raw_value:(D.row_value row) ~hover ctx row'
    | "url" when ident <> Publish_view.published_url_ident
                 && D.ref_uuid (D.row_value row) <> None ->
        let cell = text_edit_cell ~compact ~register_control ctx row in
        if panel_indent then block_value_wrap ~panel_indent cell else cell
    | "url" -> url_view ~register_control ~panel_indent ctx row'
    | "node" | "asset" | "page" | "class" | "property" ->
        if ident = "logseq.property.class/extends" then
          extends_view ~register_control ~table_view ctx row'
        else node_view ~positioned ~register_control ~surface:(if table_view then `Table else `Default)
          ~bottom_pill ~bottom_expanded ctx row'
    | "keyword" ->
        let value = D.row_value row' in
        let display = match value with
          | W.Keyword s -> ":" ^ s
          | _ -> D.value_display value
        in
        text ~value:display ~white_space:`pre_wrap []
    | _ ->
        let cell = if ty = "default" && not (D.row_many row)
          then text_edit_cell ~compact ~register_control ctx row
          else scalar_edit_cell ~register_control ~bottom_pill ~table_view ctx row' in
        (* cljs embeds every non-closed scalar value in a
           .property-block-container .ls-block row — control-wrap bullet
           + content; empty values show only .property-panel-bullet *)
        if not compact && ty = "default" && not (D.value_empty_p (D.row_value row))
        then block_value_wrap ~panel_indent cell
        else cell
    in
    if table_view || panel_indent || (positioned && D.value_empty_p (D.row_value row')) then cell
    else Properties_popup.with_value_hover ~property_type:ty cell

and many_text_values_view ~register_control ~panel_indent ctx row : t =
  let ident = Option.get (D.row_ident row) in
  match text_outline ctx row with
  | [] -> text_edit_cell ~register_control ctx (D.row_with_value row W.Nil)
  | values when not (text_outline_enabled ctx ident) ->
      (* Schema descriptions and configured defaults are fields. *)
      let field (owner, _, value, ancestors) =
        let cell = block_value_wrap ~panel_indent
            (text_edit_cell ~register_control owner (D.row_with_value row value)) in
        match ancestors with
        | [] -> cell
        | _ -> column ~margin_left:(List.length ancestors * 30) ~min_width:0 [cell] in
      (match values with
       | [single] -> field single
       | _ -> column ~grow:1. ~min_width:0 (List.map field values))
  | ((_, first_uuid, _, _) :: _ as values) -> Lui_elements.scoped (fun context ->
      Editor_state.ensure context;
      let scope = text_editor_scope ctx ident in
      let decode (_, value) =
        let collapsed = Outliner_ops.collect_collapsed Editor_state.String_set.empty value in
        let rec mark (block : Model.block) =
          { block with
            block_default_collapsed = Option.exists
              (fun uuid -> Editor_state.String_set.mem uuid collapsed) block.block_uuid;
            block_children = List.map mark block.block_children }
        in
        mark (Decode.block_of_wire value) in
      let blocks = Signal.state context.ui_scheduler
          (List.map decode (D.text_value_blocks (D.row_value row))) in
      let focused_root = if D.row_many row then None else Some first_uuid in
      Property_navigation.register_field ~text_outline:(D.row_type row = "default")
        ?many_property:(if D.row_many row then Some ident else None)
        context.ui_scope scope ctx.navigation_owner;
      Signal.on_dispose context.ui_scope
        (Editor_state.register_block_source ~scope ~kind:Editor_state.Outliner
           ?focused_root
           ~publish_blocks:(Runtime.signal_set blocks) (fun () -> Runtime.signal_get blocks));
      let activate uuid = Editor_actions.enter_edit ~scope uuid (-1) in
      List.iter (fun (owner, uuid, _, _) ->
        if has_pending_edit ~owner_key:owner.owner_key ~block_uuid:ctx.block_uuid
            ~ident ~value_uuid:(Some uuid) then
          let run = pending_activation context owner ident (Some uuid) (fun () -> activate uuid) in
          ignore (Ui_services.timers_timeout run 0)) values;
      value_control ctx row ~enabled:register_control
        ~activate:(fun () -> activate first_uuid)
        (* The fold control can use the column gap, but must leave the
           property name and its click target unobstructed. *)
        (column ~style_class:"property-block-container content" ~grow:1. ~min_width:0
           ~margin_left:(if panel_indent then -panel_column_gap else 0)
           ~data_attrs:["data-cid", scope]
           (multi_url_warning row @ [!Render_state.property_blocks ~scope (Signal.value blocks)])))

(* Master renders many-valued text properties as one inline, comma-separated
   table cell. The full vertical block editors live in the cell editor popup;
   mounting them directly in the fixed-height row overflows and overlaps. *)
and table_many_text_values_view ~compact ctx row : t =
 Lui_elements.scoped (fun _ ->
  let ident = D.row_ident row |> Option.value ~default:"" in
  let anchor_id =
    "property-table-text-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid ^ "-" ^ ident
  in
  let values = D.text_value_blocks (D.row_value row) in
  let close_popup_edit () =
    let prefix = "property-value-" ^ ctx.owner_key ^ "-" in
    match Editor_state.editing () with
    | Some editing when String.starts_with ~prefix editing.Editor_state.scope ->
        Editor_actions.exit_edit ~select:false
    | _ ->
        (match !active_editor with
         | Some {occurrence = (_, block_uuid, active_ident); _}
           when block_uuid = ctx.block_uuid && active_ident = ident ->
             (* The modal host consumes the outside press before the scalar
                input can blur. Closing this popup is the commit boundary. *)
             !close_editor ()
         | _ -> ())
  in
  let activate () =
    Option.iter (fun anchor ->
      Properties_popup.toggle_value anchor_id (fun ~key ~generation ->
        (match values with
         | (value_uuid, _) :: _ ->
             set_pending_edit ~owner_key:(ctx.owner_key ^ "-" ^ value_uuid)
               ~block_uuid:ctx.block_uuid ~ident ~value_uuid ()
         | [] -> ());
        let (_, _, anchor_width, _) = anchor.Ui_services.rect () in
        let width = max 160 (int_of_float anchor_width - 18) in
        ignore
          (Properties_popup.open_anchored ~key ~generation ~keep_anchor:true
             ~modal:true ~padding:4 ~width:(width + 16) anchor
             (Lui_elements.scoped (fun popup_context ->
                Signal.on_dispose popup_context.Lui_ui.ui_scope close_popup_edit;
                let area = S.block_data popup_context ctx.block_uuid in
                let current_row (data : S.area_data) =
                  List.find_opt (fun item -> D.row_ident item = Some ident)
                    (data.rows @ data.hidden @ data.left @ data.right @ data.below)
                  |> Option.value ~default:row in
                column ~width ~max_width:width ~min_width:0 ~padding_vertical:2
                  ~style_class:"ls-table-block"
                  [ (reactive (fun data -> view ~table_view:false ~hover:None ctx (current_row data))
                       (Signal.value area.a_state)) ])))))
      (Ui_services.dom_by_id anchor_id)
  in
  let comma () =
    Ui_components.with_props [ Ui_components.Prop.margin_right 4 ]
      (Lui_elements.text ~value:"," [])
  in
  let value_parts =
    match values with
    | (_, first) :: rest when compact ->
        paragraph ~as_:`Span ~truncate:true ~grow:1.
          (Render_inline.parse ~table:true (D.ref_title first))
        :: (if rest = [] then [] else
            [Lui_elements.text ~value:("+" ^ string_of_int (List.length rest))
               ~foreground:"muted-foreground" ~white_space:`nowrap []])
    | _ -> List.concat
      (List.mapi
         (fun index (_, value) ->
            let rendered =
              paragraph ~as_:`Span ~truncate:true
                (Render_inline.parse ~table:true (D.ref_title value))
            in
            if index = 0 then [ rendered ] else [ comma (); rendered ])
         values)
  in
  let value_parts =
    if value_parts = [] then [ Lui_elements.text ~value:"" [] ] else value_parts
  in
  Ui_parts.pressable ~on_press:(fun _ -> activate ())
    (Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
       (Lui_elements.row ~grow:1. ~min_width:0 ~height:32 ~cross:`center
          ~flex_wrap:`nowrap ~accessibility_identifier:anchor_id
          ~data_attrs:["data-table-edit", "true"] (multi_url_warning row @ value_parts))))

(* :logseq.property/icon's editing cell is the icon picker, not a
   text/closed-value editor — the {:type :id} map value can't be
   produced by the generic write paths. The cell shows the current
   icon (or Empty) and pressing it opens the picker anchored on
   itself; choices write the map the icon schema requires. *)
and icon_view ?(register_control = true) ctx row : t =
 Lui_elements.scoped (fun _ ->
  let anchor_id = "pv-icon-" ^ ctx.owner_key ^ "-" ^ ctx.block_uuid in
  let icon = Node_icon.decode (D.row_value row) in
  let activate () =
    match Ui_services.dom_query ("#" ^ anchor_id) with
           | Some anchor ->
               Icon_picker.open_picker ~anchor ~del:(icon <> None)
                 ~on_chosen:(fun c ->
                   (match c with
                    | Icon_picker.Remove ->
                        D.remove_block_property ~block_uuid:ctx.block_uuid
                          ~ident:"logseq.property/icon"
                    | Icon_picker.Emoji id ->
                        D.batch_set_property ~block_uuids:[ctx.block_uuid]
                          ~ident:"logseq.property/icon"
                          ~value:
                            (W.Map
                               [ (W.Keyword "type", W.Keyword "emoji")
                               ; (W.Keyword "id", W.String id) ])
                    | Icon_picker.Tabler (id, color) ->
                        D.batch_set_property ~block_uuids:[ctx.block_uuid]
                          ~ident:"logseq.property/icon"
                          ~value:
                            (W.Map
                               ([ (W.Keyword "type", W.Keyword "tabler-icon")
                                ; (W.Keyword "id", W.String id) ]
                                @
                                match color with
                                | Some c -> [ (W.Keyword "color", W.String c) ]
                                | None -> [])))
                   |> ignore;
                   S.refresh_all ())
           | None -> () in
  (value_control ctx row ~enabled:register_control ~activate
  (Lui_elements.row ~gap:0 ~grow:1.0
     [ Ui_components.button ~variant:`ghost ~grow:1.0 ~text_alignment:`start
         ~accessibility_identifier:anchor_id ~style_class:"pv-scalar"
         ~label:(I18n.t "property.built-in/icon")
         ~foreground:"var(--ls-primary-text-color)"
         ~text:(match icon with Some _ -> "" | None -> I18n.t "ui/empty")
         ~data_attrs:
           [ ("data-table-edit", "true")
           ; ( "style"
             , "height:auto;min-height:0;padding:0;line-height:20px;\
                justify-content:flex-start" ) ]
         ~on_press:(fun _ -> activate ())
         (match icon with
          | Some value -> [ Icon_picker.icon_el value ]
          | None -> []) ])))

(* cljs embeds non-closed values in
   .property-block-container > .ls-block > .block-main-container —
   control-wrap (hidden fold arrow + bullet) + a non-flex content wrap
   so inline values (links) keep inline layout and line-box height.
   In panels, the nested block hangs 20px left under the bullet column. *)
and block_value_wrap ?(panel_indent = false) (inner : t) : t =
  Ui_components.with_props
    [ Ui_components.Prop.font_weight 400 ]
  (Lui_elements.column ~min_width:0 ~grow:1. ~padding_vertical:2
    ~style_class:"property-block-container content"
    [ Lui_elements.column ~min_width:0 ~grow:1. ~style_class:"ls-block"
        ~transition:Ui_components.block_transition
        [ Lui_elements.row ~gap:4 ~cross:`start ~grow:1.0 ~min_width:0
            ~style_class:"block-main-container"
            [ Lui_elements.row ~gap:0 ~cross:`center ~height:24
                ?width:(if panel_indent then Some 16 else None) ~main:`center ~shrink:0.
                ~style_class:"block-control-wrap"
                ((if panel_indent then [] else [ Ui_components.with_props
                    [ Ui_components.Prop.pressed_opacity 0.3 ]
                    (box ~style_class:"block-control"
                       ~width:22 ~height:24 ~opacity:0.4
                       []) ])
                @ [
                  Ui_components.bullet_link_wrap ~height:24
                    [ Ui_components.with_props
                        [ Ui_components.Prop.hover_background Ui_components.block_bullet_ring ]
                        (Lui_elements.row ~width:15 ~min_width:15 ~height:15 ~corner_radius:8
                          ~main:`center ~cross:`center ~style_class:"bullet-container"
                          [ Ui_components.block_bullet ~font_size:14. () ]) ] ])
            ; Lui_elements.column ~grow:1.0 ~min_width:0
                [ inner ] ] ] ])

and url_view ~register_control ~panel_indent ctx row : t =
  let value = D.row_value row in
  let url = String.trim (D.value_display value) in
  if url = "" then scalar_edit_cell ~register_control ctx row
  else
    let url_link = value_control ctx row ~enabled:register_control ~activate:(fun () -> Ui_services.env_open_url url)
    (Ui_components.with_props
         [ Ui_components.Prop.text_decoration "none";
           Ui_components.Prop.white_space `normal; Ui_components.Prop.min_width 0 ]
         (link ~url ~target:`blank ~style_class:"external-link"
         ~data_attrs:[ ("data-type", "url") ]
         ~text:url [])) in
    let url_link = match url_warning url with
      | [] -> url_link
      | warning -> Lui_elements.row ~gap:4 ~cross:`center ~min_width:0 (url_link :: warning) in
    if D.row_ident row = Some Publish_view.published_url_ident && not (Ui_services.env_publishing ()) then
      Lui_elements.row ~gap:8
        [url_link; Ui_components.button ~variant:`ghost ~size:`sm
            ~text:(I18n.t "publish/unpublish")
            ~on_press:(fun _ -> Publish_view.unpublish ~page_uuid:ctx.block_uuid url) []]
    else if panel_indent then block_value_wrap ~panel_indent url_link
    else url_link
