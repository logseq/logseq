(* Per-instance view state. A `view` is a mounted LUI element subtree;
   its data lives in a single immutable `vstate` carried by a Signal.state
   — every mutation publishes through `update` so the declarative tree
   repaints. Instances are created by Views_view.view at mount time and
   disposed with their mount scope. *)

open Promise_ext
module W = Wire
module Sset = Set.Make (String)
module Smap = Map.Make (String)

type feature = string (* "all-pages" | "class-objects" | "query-result" ... *)

type sort_item = { s_id : string; s_asc : bool }

let default_sorting = [ { s_id = "block/updated-at"; s_asc = false } ]

type filter_clause =
  { c_prop : string (* property ident or built-in column id *)
  ; c_op : string
  ; c_val : W.t option
  }

type table_resize =
  { resize_owner : int
  ; resize_view : string
  ; resize_column : string
  ; resize_x : float
  ; resize_width : int
  ; resize_prefix : int Smap.t
  ; resize_preview : int
  }

(* column descriptor — mirrors views.cljs build-columns entries *)
type column =
  { c_id : string (* kw string: "block/title", property ident, "id", "select" *)
  ; c_name : string
  ; c_type : string (* logseq.property/type name *)
  ; c_prop : W.t option (* underlying property entity map, if any *)
  ; c_disable_hide : bool
  ; c_many : bool
  }

(* Built-in tag, page and title columns already carry display labels. *)
let node_property column =
  column.c_type = "node" && Option.is_some column.c_prop &&
  not (List.mem column.c_id ["block/tags"; "block/page"; "block/title"])

type inst_kind =
  | KAllPages
  | KTagPage of string (* owner tag page uuid *)
  | KPropertyPage of string (* owner property page uuid *)
  | KQuery of { block_uuid : string }
  | KLinkedRefs (* owner is the viewed page *)
  | KUnlinkedRefs

(* All view data + view-local UI state. Whole-record updates publish a new
   snapshot; collections that load wholesale (blocks, all_props,
   ref_titles) swap in a fresh table so renders see a consistent map. *)
type vstate =
  { view_uuid : string (* selected view entity uuid *)
  ; views : Views_wire.view_ent list
  ; view_ent : Views_wire.view_ent option
  ; sorting : sort_item list
  ; filters_or : bool
  ; filters : filter_clause list
  ; filters_open : bool option (* None follows the view's title *)
  ; input : string
  ; search_open : bool
  ; new_row_title : string option
  ; group_by : string option
  ; group_sort_by : string option
  ; group_desc : bool option
  ; display_type : string (* ident tail: "table" | "list" | "gallery" *)
  ; selected : Sset.t
  ; table_select_all : bool
  ; table_excluded : Sset.t
  ; table_selection_epoch : int
  ; table_action_pending : int option
  ; table_anchor : string option
  ; edited_row : (string * int) option (* UUID and absolute position in the filtered order *)
  ; table_cell_focus : (string option * string * string) option
    (* Group key, row UUID, column ID. A row can appear in multiple groups. *)
  ; table_resize : table_resize option
  ; table_flex_widths : int Smap.t
  ; hidden : Sset.t
  ; hidden_explicit : bool
  ; ordered : string list
  ; pinned : Sset.t
  ; sized : int Smap.t
  ; columns : column list
  ; data : Views_wire.view_data
  ; table_offset : int option
  ; view_error : string option
  ; blocks : (string, W.t) Hashtbl.t (* uuid -> block map *)
  ; list_models : (string, Model.block) Hashtbl.t
    (* visible list row uuid -> decoded row with embed targets hydrated *)
  ; loading : bool
  ; collapsed_groups : Sset.t
  ; query_rows : string list (* query-result feature input *)
  ; query_error : string option
  ; asset_class : bool (* KTagPage owner ident is logseq.class/Asset *)
  ; pdf_annotations : W.t Smap.t (* annotation image uuid -> annotation entity *)
  ; pdf_annotation_children : string list Smap.t (* PDF asset uuid -> ordered annotation image uuids *)
  ; pdf_expanded : Sset.t
  ; query_idents : string list (* property idents from view-data *)
  ; is_advanced : bool (* datalog query source *)
  ; query_scalar_rows : W.t list (* non-block query rows *)
  ; query_view : (W.t, string) result option (* :view output (including nil) or error *)
  ; qsrc : string (* query source text (value block title) *)
  ; query_builder_revision : int
  ; query_block_uuid : string
        (* logseq.property/query value block uuid — query writes target it *)
  ; query_page_title : string option (* page containing the query block *)
  ; query_has_settings : bool (* owner Model has the built-in Query tag *)
  ; query_editor_open : bool (* query settings visible *)
  ; props_loaded : bool
  ; all_props : (string, W.t) Hashtbl.t (* ident -> property entity *)
  ; node_filter_labels : (string, string) Hashtbl.t
  ; ref_titles : (string, string) Hashtbl.t (* referenced uuid -> title *)
  ; fetch_limit : int
        (* all-pages/class-objects: server window, 0 means one screen.
           linked/unlinked refs: how many decoded row uuids have block
           entities yet. 0 means the first batch has not landed, so the
           body mounts nothing while the header still shows the full
           count. Linked references also send this (or ref_window) as
           initial-row-count. Unlinked must not. *)
  ; items_count : int
        (* Wire "count" when the payload is a window, not the whole
           result. 0 means [data] already holds every row. *)
  ; ref_pages_count : (string * int) list
        (* view-data :ref-pages-count — [[title count]...] for the
           linked-refs filter dialog *)
  ; ref_includes : (int * string) list
        (* (db/id, block/title) of pages in
           logseq.property.linked-references/includes *)
  ; ref_excludes : (int * string) list
  ; refs_total : int (* [:block-ref-count owner] — the unfiltered total *)

  }

type resource_watch =
  { rw_keys : W.t list
  ; rw_all : bool
  }

type query_functions =
  { expressions : (string, int) Hashtbl.t
  ; results : W.t Signal.state
  ; refreshers : (unit -> unit) list ref
  ; refresh_pending : bool ref
  }

type inst =
  { id : int
  ; collapse_scope : string
  ; virtualize : bool
  ; kind : inst_kind
  ; query_host_page_title : string option
  ; feature : feature
  ; owner : W.t (* [:views] resource owner lookup *)
  ; st : vstate Signal.state
  ; staging_current : (unit -> bool) option
  ; data_gen : int ref
  ; mounted_repo : string
  ; pending_data : int option ref
  ; pending_selection : int option ref
  ; pending_query_source : string option ref
  ; query_functions : query_functions option
  ; reconfigure_request : Ui_effect.request
        (* bumped at every data fetch issue — a response resolving
           under an older generation is stale (the view already moved
           to a newer context) and must not paint *)
  ; data_context_revision : int ref
  ; catalog_watch : resource_watch option ref
  ; resource_watch : resource_watch option ref
  ; watch_entities : (string, unit) Hashtbl.t
  ; gallery_display_request : Ui_effect.request
  ; gallery_asset_request : Ui_effect.request
  ; header_widths : (string, int) Hashtbl.t
  ; gallery_width : int Signal.state
  }

let empty_vstate () : vstate =
  { view_uuid = ""
  ; views = []
  ; view_ent = None
  ; sorting = []
  ; filters_or = false
  ; filters = []
  ; filters_open = None
  ; input = ""
  ; search_open = false
  ; new_row_title = None
  ; group_by = None
  ; group_sort_by = None
  ; group_desc = None
  ; display_type = "table"
  ; selected = Sset.empty
  ; table_select_all = false
  ; table_excluded = Sset.empty
  ; table_selection_epoch = 0
  ; table_action_pending = None
  ; table_anchor = None
  ; edited_row = None
  ; table_cell_focus = None
  ; table_resize = None
  ; table_flex_widths = Smap.empty
  ; hidden = Sset.empty
  ; hidden_explicit = false
  ; ordered = []
  ; pinned = Sset.empty
  ; sized = Smap.empty
  ; columns = []
  ; data = Views_wire.VEmpty
  ; table_offset = None
  ; view_error = None
  ; blocks = Hashtbl.create 64
  ; list_models = Hashtbl.create 16
  ; loading = true
  ; collapsed_groups = Sset.empty
  ; query_rows = []
  ; query_error = None
  ; query_idents = []
  ; is_advanced = false
  ; query_scalar_rows = []
  ; query_view = None
  ; qsrc = ""
  ; query_builder_revision = 0
  ; query_block_uuid = ""
  ; query_page_title = None
  ; query_has_settings = false
  ; query_editor_open = false
  ; props_loaded = false
  ; all_props = Hashtbl.create 17
  ; node_filter_labels = Hashtbl.create 0
  ; ref_titles = Hashtbl.create 8
  ; asset_class = false
  ; pdf_annotations = Smap.empty
  ; pdf_annotation_children = Smap.empty
  ; pdf_expanded = Sset.empty
  ; fetch_limit = 0
  ; items_count = 0
  ; ref_pages_count = []
  ; ref_includes = []
  ; ref_excludes = []
  ; refs_total = 0
  }

let next_id = ref 0
let next_collapse_scope_id = ref 0

let fresh_collapse_scope () =
  incr next_collapse_scope_id;
  "views-list-" ^ string_of_int !next_collapse_scope_id

let make_with_state ?staging_current ~sched ~kind ~feature ~owner state : inst =
  incr next_id;
  { id = !next_id
  ; collapse_scope = fresh_collapse_scope ()
  ; virtualize = true
  ; kind
  ; query_host_page_title = None
  ; feature
  ; owner
  ; st = Signal.state sched state
  ; staging_current
  ; data_gen = ref 0
  ; mounted_repo = Runtime.repo ()
  ; pending_data = ref None
  ; pending_selection = ref None
  ; pending_query_source = ref None
  ; query_functions =
      (match kind with
       | KQuery _ -> Some
           { expressions = Hashtbl.create 4
           ; results = Signal.state sched W.Nil
           ; refreshers = ref []
           ; refresh_pending = ref false
           }
       | _ -> None)
  ; reconfigure_request = Ui_effect.request ()
  ; data_context_revision = ref (Runtime.model ()).Model.context_revision
  ; catalog_watch = ref None
  ; resource_watch = ref None
  ; watch_entities = Hashtbl.create 64
  ; gallery_display_request = Ui_effect.request ()
  ; gallery_asset_request = Ui_effect.request ()
  ; header_widths = Hashtbl.create 8
  ; gallery_width = Signal.state sched 0
  }

let make ~sched ~kind ~feature ~owner =
  make_with_state ~sched ~kind ~feature ~owner (empty_vstate ())

(* issue a new fetch generation — responses resolving under an older
   one are dropped *)
let new_fetch inst : int =
  incr inst.data_gen;
  inst.data_context_revision := (Runtime.model ()).Model.context_revision;
  !(inst.data_gen)

let fetch_fresh inst gen =
  !(inst.data_gen) = gen
  && match inst.staging_current with
     | Some current -> current ()
     (* A pane keeps its views while another pane takes the route. Their
        explicit owner and mount generation remain valid in the same graph.
        Prepared route loads use [current] above. *)
     | None ->
         match inst.kind with
         | KTagPage _ | KPropertyPage _ | KLinkedRefs | KUnlinkedRefs ->
             Runtime.repo () = inst.mounted_repo
         | _ -> (Runtime.model ()).Model.context_revision = !(inst.data_context_revision)

let current_context () =
  let revision = (Runtime.model ()).Model.context_revision in
  let repo = Runtime.repo () and route = Runtime.route () in
  fun () ->
    (Runtime.model ()).Model.context_revision = revision
    && Runtime.repo () = repo && Runtime.route () = route

let make_watch keys all =
  (* Unknown or intentionally empty dependency sets keep the historical
     conservative refresh behavior. Empty can mean "not computable" for
     expensive whole-graph resources such as unlinked references. *)
  Some { rw_keys = keys; rw_all = all || keys = [] }

let watch_hit watch affected =
  watch.rw_all
  || List.exists (fun key -> List.mem key affected) watch.rw_keys

let clear_catalog_watch inst = inst.catalog_watch := None
let set_catalog_watch inst keys all = inst.catalog_watch := make_watch keys all
let clear_resource_watch inst =
  inst.resource_watch := None;
  Hashtbl.reset inst.watch_entities

let set_resource_watch inst keys all = inst.resource_watch := make_watch keys all
let watch_entity inst uuid = Hashtbl.replace inst.watch_entities uuid ()

let watch_entities_hit inst affected =
  List.exists
    (function
      | W.Array [ W.Keyword tag; W.Uuid uuid ]
        when tag = "entity" || tag = "children" ->
          Hashtbl.mem inst.watch_entities uuid
      | _ -> false)
    affected

let data_watch_hit inst affected =
  affected = []
  ||
  match !(inst.resource_watch) with
  | Some resource ->
      watch_hit resource affected || watch_entities_hit inst affected
  | None -> true

let resource_watch_hit inst affected =
  affected = []
  ||
  match (!(inst.catalog_watch), !(inst.resource_watch)) with
  | Some catalog, Some resource ->
      watch_hit catalog affected
      || watch_hit resource affected
      || watch_entities_hit inst affected
  | _ -> true

let get inst : vstate = Runtime.signal_get inst.st

let windowed_objects inst =
  inst.feature = "all-pages" || inst.feature = "class-objects"
  || inst.feature = "property-objects"

let more_object_rows inst = function
  | Views_wire.VFlat { rows; count; _ } when windowed_objects inst ->
      rows <> [] && List.length rows < count
  | _ -> false

let current_view inst =
  let current = current_context () in
  let uuid = (get inst).view_uuid in
  fun () -> current () && (get inst).view_uuid = uuid

(* publish a new vstate — the only way view state changes *)
let set inst (s : vstate) =
  match inst.staging_current with
  | Some _ -> Signal.set inst.st s
  | None -> Runtime.signal_set inst.st s

let update inst f = set inst (f (get inst))

let table_row_selected (s : vstate) uuid =
  if s.table_select_all then not (Sset.mem uuid s.table_excluded)
  else Sset.mem uuid s.selected

let table_selection_changed (s : vstate) =
  { s with table_selection_epoch = s.table_selection_epoch + 1
  ; table_action_pending = None; table_cell_focus = None }

let table_clear_selection (s : vstate) =
  table_selection_changed { s with selected = Sset.empty
  ; table_select_all = false; table_excluded = Sset.empty; table_anchor = None }

let table_select_all_rows (s : vstate) checked =
  { (table_clear_selection s) with table_select_all = checked }

let table_set_rows (s : vstate) ~rows ~checked =
  let change set add = List.fold_left (fun set uuid ->
    if add then Sset.add uuid set else Sset.remove uuid set) set rows in
  table_selection_changed
    (if s.table_select_all then
       { s with table_excluded = change s.table_excluded (not checked) }
     else { s with selected = change s.selected checked })

let table_select_row (s : vstate) ~rows ~uuid ~checked ~shift =
  if not (List.mem uuid rows) then s
  else
    let range =
      match shift, s.table_anchor with
      | true, Some anchor when table_row_selected s anchor ->
          (match List.find_index (( = ) anchor) rows,
                 List.find_index (( = ) uuid) rows with
           | Some first, Some last ->
               let _, range = List.fold_left
                   (fun (index, range) row ->
                     (index + 1,
                      if index >= min first last && index <= max first last
                      then row :: range else range))
                   (0, []) rows in
               range
           | _ -> [])
      | _ -> []
    in
    let s = table_set_rows s ~rows:range ~checked:true in
    { (table_set_rows s ~rows:[uuid] ~checked) with
      table_anchor =
        if checked then Some uuid
        else if s.table_anchor = Some uuid then None else s.table_anchor
    }

let start_table_resize (s : vstate) ~owner ~column ~x ~width ~prefix =
  if s.view_uuid = "" || not (Float.is_finite x) then s
  else
    { s with table_resize = Some
        { resize_owner = owner; resize_view = s.view_uuid; resize_column = column
        ; resize_x = x; resize_width = width; resize_prefix = prefix; resize_preview = width } }

let move_table_resize (s : vstate) ~owner ~x =
  match s.table_resize with
  | Some resize when resize.resize_owner = owner ->
      if resize.resize_view <> s.view_uuid then { s with table_resize = None }
      else if not (Float.is_finite x) then s
      else
        let width = float_of_int resize.resize_width +. x -. resize.resize_x in
        (* A flexible column can already be wider than the manual sizing limit. *)
        let upper = float_of_int (max 500 resize.resize_width) in
        let preview = int_of_float (Float.round (Float.max 40. (Float.min upper width))) in
        if preview = resize.resize_preview then s
        else { s with table_resize = Some { resize with resize_preview = preview } }
  | _ -> s

let finish_table_resize (s : vstate) ~owner ~commit =
  match s.table_resize with
  | Some resize when resize.resize_owner = owner ->
      if commit && resize.resize_view = s.view_uuid then
        { s with table_resize = None
        ; table_flex_widths = resize.resize_prefix
        ; sized = Smap.add resize.resize_column resize.resize_preview s.sized }
      else { s with table_resize = None }
  | _ -> s

(* -- wire encode/decode of persisted table state -- *)

let sorting_to_wire sorting =
  W.Array
    (List.map
       (fun s ->
         W.Map
           [ (W.kw "id", W.Keyword s.s_id); (W.kw "asc?", W.Bool s.s_asc) ])
       sorting)

let sorting_of_wire = function
  | W.Array xs | W.List xs ->
      List.filter_map
        (fun m ->
          match W.get m "id", W.get m "asc?" with
          | Some (W.Keyword id), Some (W.Bool b) ->
              Some { s_id = id; s_asc = b }
          | Some (W.Keyword id), None -> Some { s_id = id; s_asc = true }
          | _ -> None)
        xs
  | _ -> []

let filter_val v = match v with W.Nil -> None | v -> Some v

let filters_of_wire w : filter_clause list * bool =
  match w with
  | W.Map _ -> (
      let or_ =
        match W.get w "or?" with Some (W.Bool b) -> b | _ -> false
      in
      match W.get w "filters" with
      | Some fs ->
          ( List.filter_map
              (fun c ->
                match c with
                | W.Array (W.Keyword p :: W.Keyword o :: rest) ->
                    Some
                      { c_prop = p; c_op = o
                      ; c_val =
                          (match rest with
                           | v :: _ -> filter_val v
                           | [] -> None)
                      }
                | _ -> None)
              (W.elems fs)
          , or_ )
      | None -> ([], or_))
  | _ -> ([], false)

let filters_to_wire filters or_ =
  W.Map
    [ (W.kw "or?", W.Bool or_)
    ; ( W.kw "filters"
      , W.Array
          (List.map
             (fun c ->
               match c.c_val with
               | Some v ->
                   W.Array
                     [ W.Keyword c.c_prop; W.Keyword c.c_op; v ]
               | None -> W.Array [ W.Keyword c.c_prop; W.Keyword c.c_op ])
             filters) )
    ]

(* The list default is a query parameter, not a persisted grouping.
   Carrying it in the view state splits the next table into per-page tables. *)
let effective_group_by s =
  match s.group_by with
  | None when s.display_type = "list" -> Some "block/page"
  | group -> group

let explicitly_sorted s =
  match s.view_ent with
  | Some view -> (
      match view.Views_wire.vsorting with
      | Some wire -> sorting_of_wire wire <> []
      | None -> false)
  | None -> false

(* The reorder guard applies only to the implicit updated-at table sort.
   Explicit sorting or grouping must continue to move/regroup the row. *)
let cell_pin_eligible s =
  s.display_type = "table"
  && effective_group_by s = None
  && s.sorting = default_sorting
  && not (explicitly_sorted s)

let pin_edited_row s uuid =
  let edited_row = match s.data with
    | Views_wire.VFlat { rows; _ } when cell_pin_eligible s ->
        let offset = Option.value s.table_offset ~default:0 in
        Option.map (fun index -> uuid, offset + index) (List.find_index (( = ) uuid) rows)
    | _ -> None in
  { s with edited_row }

(* A server refresh may put the edited row first. Keep it under the pointer
   without retaining stale values or reintroducing rows removed by a filter. *)
let reconcile_table_order s ?(table_offset = s.table_offset) data =
  match s.edited_row, table_offset, data with
  | Some (uuid, index), Some offset, Views_wire.VFlat flat when cell_pin_eligible s ->
      (* The worker positions the page before slicing. A window that does
         not cover its position cannot tell us whether it still matches. *)
      let local = index - offset in
      let keep = index < flat.count &&
        (local < 0 || local >= List.length flat.rows || List.nth_opt flat.rows local = Some uuid) in
      data, (if keep then s.edited_row else None)
  | Some (uuid, index), None, Views_wire.VFlat flat
    when cell_pin_eligible s && List.mem uuid flat.rows ->
      let others = List.filter (( <> ) uuid) flat.rows in
      let rows = List.take index others @ (uuid :: List.drop index others) in
      Views_wire.VFlat { flat with rows }, s.edited_row
  | _ -> data, None

let query_row_options inst s =
  if inst.feature = "query-result" then
    [W.kw "query-row-uuids", W.Array (List.map (fun u -> W.Uuid u) s.query_rows)]
  else []

(* view-data context for the [:view-data uuid ctx] resource *)
let ctx_of ?state inst : W.t =
  let s = match state with Some state -> state | None -> get inst in
  let base =
    [ (W.kw "feature-type", W.Keyword inst.feature)
    ; (W.kw "sorting", sorting_to_wire s.sorting)
    ; (W.kw "input", W.String s.input)
    ]
  in
  let base =
    match s.filters with
    | [] -> base
    | fs -> base @ [ (W.kw "filters", filters_to_wire fs s.filters_or) ]
  in
  let group_by = effective_group_by s in
  let base =
    match group_by with
    | Some g -> base @ [ (W.kw "group-by-property-ident", W.Keyword g) ]
    | None -> base
  in
  let base =
    (* cljs loaded-view-resource-plan: un-grouped all-pages/class-objects
       are windowed — initial-row-count = min 1000 (ceil viewport/33).
       Linked references send a small prefix so the worker does not
       scan every referring block before the first rows paint.
       Unlinked has no server window. *)
    match inst.feature, group_by with
    | "all-pages", None
      when s.display_type = "table" && s.view_uuid <> ""
           && Virt_list.table_windows_supported () ->
        let n =
          Ui_services.dom_viewport_height () /. 33.
          |> max 0. |> ceil |> int_of_float
        in
        let base = match s.edited_row with
          | Some (uuid, index) when cell_pin_eligible s ->
              (W.kw "pinned-row", W.Array [W.Uuid uuid; W.Int index]) :: base
          | _ -> base in
        base @ [ W.kw "all-pages-table?", W.Bool true
               ; W.kw "initial-row-count", W.Int (min Views_wire.max_row_window (max 32 (n + 4))) ]
    | ("class-objects" | "property-objects"), None
      when s.display_type = "table" && Ui_services.env_paints_caret () ->
        let chrome_height = Outliner_projection.estimated_heading_height +. 66. in
        let n =
          (Ui_services.dom_viewport_height () -. chrome_height) /. 33.
          |> max 1. |> ceil |> int_of_float in
        (* Reserve enough initial rows to clear the host pagination overscan
           edge on first paint so opening a tag/property page does not
           immediately trigger a second view-data round trip. Only the
           visible prefix is hydrated before first paint. *)
        let initial = min Views_wire.max_row_window (n + 16) in
        base @ [ (W.kw "initial-row-count", W.Int (max initial s.fetch_limit)) ]
    | ("all-pages" | "class-objects" | "property-objects"), None ->
        let n =
          Ui_services.dom_viewport_height () /. 33.
          |> max 0. |> ceil |> int_of_float |> max 1 |> min 1000
        in
        base @ [ (W.kw "initial-row-count", W.Int (max n s.fetch_limit)) ]
    | "linked-references", _ ->
        let staged = max Views_wire.ref_window s.fetch_limit in
        base
        @ [ (W.kw "initial-row-count", W.Int (min 1000 (max 1 staged))) ]
    | _ -> base
  in
  W.Map (base @ query_row_options inst s)

(* apply persisted view-entity state — pure vstate -> vstate *)
let apply_view_entity s (v : Views_wire.view_ent) : vstate =
  let s = if s.view_uuid = v.vu then s else
    { (table_clear_selection s) with table_resize = None; table_flex_widths = Smap.empty;
        edited_row = None; new_row_title = None; filters_open = None } in
  let display_type =
    match v.vtype with
    | "logseq.property.view/type.list" -> "list"
    | "logseq.property.view/type.gallery" -> "gallery"
    | _ -> "table"
  in
  let fs, or_ =
    match v.vfilters with Some w -> filters_of_wire w | None -> ([], false)
  in
  { s with
    view_uuid = v.vu
  ; view_ent = Some v
  ; display_type
  ; group_by = v.vgroup_by
  ; sorting =
      (match v.vsorting with
       (* cljs effective-view-sorting: nil, empty or placeholder all fall
          back to updated-at desc *)
       | Some w -> (
           match sorting_of_wire w with
           | [] -> default_sorting
           | xs -> xs)
       | None -> default_sorting)
  ; filters = fs
  ; filters_or = or_
  ; hidden =
      List.fold_left (fun s x -> Sset.add x s) Sset.empty v.vhidden
  ; hidden_explicit = v.vhidden_explicit
  ; ordered = v.vordered
  ; sized =
      List.fold_left (fun sizes (id, width) -> Smap.add id width sizes)
        Smap.empty v.vsized
  ; pinned =
      List.fold_left (fun s x -> Sset.add x s) Sset.empty v.vpinned
  ; group_sort_by = v.vgroup_sort_by
  ; group_desc = v.vgroup_desc
  }

let default_view_title_key = function
  | "linked-references" -> Some "view/linked-references"
  | "unlinked-references" -> Some "view/unlinked-references"
  | "class-objects" | "property-objects" | "all-pages" -> Some "view/all"
  | _ -> None

(* cljs display-view-title: default titles are persisted in the creation
   locale. A title that still exactly matches one shipped translation of the
   default is system-generated display text, so render it in the active
   locale; any other title is user data and stays exactly as entered. *)
let display_title (v : Views_wire.view_ent) =
  if String.trim v.vtitle = "" then (I18n.t "view/new-view")
  else
    match default_view_title_key v.vfeature with
    | Some key when I18n.is_default_view_title_translation key v.vtitle ->
        I18n.t key
    | _ -> v.vtitle

(* Reference sections fade their toolbar, so nothing would point to a hidden
   filter row there. *)
let filters_collapsible inst =
  match inst.kind with
  | KAllPages | KTagPage _ | KPropertyPage _ | KQuery _ -> true
  | KLinkedRefs | KUnlinkedRefs -> false

(* Advanced query titles live in the query source EDN, while a query block
   converted from titled text can carry its title on the host block. *)
let query_source_titled source =
  let source = String.trim source in
  if source = "" || source.[0] <> '{' then false
  else
    try
      match Edn.parse source with
      | W.Map _ as query -> (
          match W.get query "title" with
          | Some (W.String title) -> String.trim title <> ""
          | Some (W.Array [] | W.List []) -> false
          | Some (W.Array _ | W.List _) -> true
          | _ -> false)
      | _ -> false
    with Edn.Parse_error _ -> false

(* A title the user chose already describes the view, so its filter row starts
   collapsed. An untitled or default view keeps its filters in sight. A query
   has no view tabs; its own block is the view and its user-visible title can
   come either from the host block or from the query source. *)
let filters_shown inst (s : vstate) =
  let titled (v : Views_wire.view_ent) =
    String.trim v.vtitle <> ""
    && not (Option.fold (default_view_title_key inst.feature) ~none:false
      ~some:(fun key -> I18n.is_default_view_title_translation key v.vtitle)) in
  s.filters <> []
  && (not (filters_collapsible inst)
      ||
      match s.filters_open with
      | Some shown -> shown
      | None ->
          let view = match inst.kind with
            | KQuery _ -> s.view_ent
            | _ -> List.find_opt (fun (v : Views_wire.view_ent) -> v.vu = s.view_uuid) s.views in
          let user_titled =
            Option.exists titled view
            || (match inst.kind with
                | KQuery _ -> query_source_titled s.qsrc
                | _ -> false)
          in
          not user_titled)

(* Imported query tables used ordered-columns for their selected result
   properties. Until a visibility toggle materializes hidden-columns,
   columns outside that ordered set are hidden, except the selection and
   timestamp columns. *)
let effective_hidden (s : vstate) =
  if s.hidden_explicit || s.ordered = [] then s.hidden
  else
    let ordered =
      List.fold_left (fun acc id -> Sset.add id acc) Sset.empty s.ordered
    in
    List.fold_left
      (fun hidden c ->
        if c.c_id <> "select"
           && c.c_id <> "block/created-at"
           && c.c_id <> "block/updated-at"
           && not (Sset.mem c.c_id ordered)
        then Sset.add c.c_id hidden
        else hidden)
      s.hidden s.columns

(* persisted write helpers *)
let write_sorting ?current s after =
  Views_db.set_view_property ?current s.view_uuid "logseq.property.table/sorting"
    (sorting_to_wire s.sorting) after

let persist_sorting inst =
  write_sorting (get inst) (fun () -> ())

let persist_filters inst =
  let s = get inst in
  Views_db.set_view_property s.view_uuid "logseq.property.table/filters"
    (filters_to_wire s.filters s.filters_or)
    (fun () -> ())

(* property ident -> :db/id via thread-api/pull [:db/id] ident *)
let resolve_property_id ident f =
  (let* w =
     Runtime.invoke3 "thread-api/pull" (W.String (Views_db.repo ()))
       (W.String "[:db/id]") (W.Keyword ident)
   in
   Outliner_ops.check_loader_result w;
   f (W.map_get_int w "db/id");
   Js.Promise.resolve ())
  |> Views_db.catch_quiet
  |> ignore

let owner_uuid (inst : inst) : string option =
  match inst.owner with W.Uuid u -> Some u | _ -> None

let persist_group_by ~current ~view_uuid group_by after =
  match group_by with
  | Some g ->
      resolve_property_id g (fun id ->
        if current () then
          match id with
          | Some id ->
              Views_db.set_view_property ~current view_uuid
                "logseq.property.view/group-by-property" (W.Int id)
                after
          | None -> ())
  | None ->
      Views_db.remove_view_property ~current view_uuid
        "logseq.property.view/group-by-property" after

let persist_hidden inst =
  let s = get inst in
  Views_db.set_view_property s.view_uuid
    "logseq.property.table/hidden-columns"
    (W.Array (List.map (fun k -> W.Keyword k) (Sset.elements s.hidden)))
    (fun () -> ())

let write_ordered ?current s after =
  Views_db.set_view_property ?current s.view_uuid
    "logseq.property.table/ordered-columns"
    (W.Array
       (List.map
          (fun column -> W.Keyword column)
          (List.filter (fun column -> column <> "select") s.ordered)))
    after

let persist_sized inst =
  let s = get inst in
  Views_db.set_view_property s.view_uuid
    "logseq.property.table/sized-columns"
    (W.Map (List.map (fun (column, width) -> W.Keyword column, W.Int width)
      (Smap.bindings s.sized)))
    (fun () -> ())

let configure_display_type inst display_type s =
  let group_query = (match inst.kind with KQuery _ -> true | _ -> false) && display_type = "list"
    && (match s.view_ent with Some view -> view.vgroup_by = None | None -> s.group_by = None) in
  { s with display_type; group_by = if group_query then Some "block/page" else s.group_by }

let persist_display_type ~current ~previous s after =
  let ops =
    [Outliner_ops.op "set-block-property"
      [W.Uuid s.view_uuid; W.Keyword "logseq.property.view/type";
       W.Keyword ("logseq.property.view/type." ^ s.display_type)]]
    @ if s.group_by = Some "block/page" && previous.group_by <> s.group_by then
      [Outliner_ops.op "set-block-property"
        [W.Uuid s.view_uuid; W.Keyword "logseq.property.view/group-by-property";
         W.Keyword "block/page"]]
    else []
  in
  Views_db.apply_ops ~current ops after

let persist_group_desc inst d =
  update inst (fun s -> { s with group_desc = Some d });
  Views_db.set_view_property (get inst).view_uuid
    "logseq.property.view/sort-groups-desc?" (W.Bool d) (fun () -> ())

let persist_group_sort_by_ident inst ident after =
  let view_current = current_view inst in
  let current () = view_current () && (get inst).group_sort_by = ident in
  update inst (fun s -> { s with group_sort_by = ident });
  let view = (get inst).view_uuid in
  let prop = "logseq.property.view/sort-groups-by-property" in
  match ident with
  | None -> Views_db.remove_view_property ~current view prop after
  | Some name ->
      resolve_property_id name (function
        | Some id when current () -> Views_db.set_view_property ~current view prop (W.Int id) after
        | _ -> ())

(* Several strips share one page. Anchor each move to a tab in the same strip. *)
type view_placement = Before of string | After of string

(* The strip order after moving the view to [to_index], and where its block
   goes. None when the view is gone or already there. *)
let move_view (views : Views_wire.view_ent list) ~uuid ~to_index =
  if to_index < 0 || to_index >= List.length views then
    invalid_arg "View move index out of range";
  match List.find_index (fun v -> v.Views_wire.vu = uuid) views with
  | Some from when from <> to_index ->
      let moved = List.nth views from in
      let others = List.filter (fun v -> v.Views_wire.vu <> uuid) views in
      let order = List.take to_index others @ (moved :: List.drop to_index others) in
      let placement =
        if to_index = 0 then Before (List.hd others).Views_wire.vu
        else After (List.nth others (to_index - 1)).Views_wire.vu in
      Some (order, placement)
  | _ -> None

(* operations implemented by views_view.ml, registered at install time to
   keep the module graph acyclic (head/table renderers call back through
   this record) *)
type ops =
  { o_refresh : inst -> unit
  ; o_select_view : inst -> Views_wire.view_ent -> unit
  ; o_reconfigure : inst -> (vstate -> vstate) ->
      (current:(unit -> bool) -> previous:vstate -> vstate -> (unit -> unit) -> unit) -> unit
  ; o_refresh_src : inst -> string -> unit
  ; o_create_view : inst -> on_created:(Views_wire.view_ent -> unit) -> unit
  ; o_move_view : inst -> string -> int -> unit
  ; o_rename_box : inst -> Views_wire.view_ent -> Lui_elements.t * (unit -> bool)
  ; o_export : inst -> unit
  ; o_add_object : ?title:string -> inst -> unit
  ; o_title_of_uuid : inst -> string -> string
  ; o_load_more : inst -> unit
  ; o_full_action_rows : inst -> ((Views_wire.view_data, string) result -> unit) -> unit
  }

let ops_ref : ops option ref = ref None

let ops () =
  match !ops_ref with
  | Some o -> o
  | None -> failwith "views: ops not installed"

let search_input_id inst = "vsearch-" ^ string_of_int inst.id

(* A changed result set invalidates both explicit selection and select-all.
   Keep the old rows visible, but do not allow actions until the response lands. *)
let change_result_scope inst s =
  if inst.kind = KAllPages then
    { (table_clear_selection s) with loading = true; table_offset = None; edited_row = None }
  else s

let clear_search inst ~close =
  let filtered = (get inst).input <> "" in
  update inst (fun s ->
    let s = if filtered then change_result_scope inst s else s in
    { s with input = ""; search_open = not close });
  if filtered then (ops ()).o_refresh inst

let set_filters inst filters filters_or =
  update inst (fun s -> { (change_result_scope inst s) with filters; filters_or });
  persist_filters inst;
  (ops ()).o_refresh inst

let install_ops o = ops_ref := Some o
