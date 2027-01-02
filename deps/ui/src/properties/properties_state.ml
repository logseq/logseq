(* Property UI state that lives outside Model: the overlay stack
   (popups/dialogs under .cp__overlays), the registry of mounted
   property areas (for refresh-on-tx), and the show-hidden-properties
   toggle. *)

open Promise_ext
module D = Properties_data
module W = Wire

(* ---------- tracked popup surfaces ---------- *)

(* Popup surfaces that live outside the view-overlay stack — foreign
   pickers and portals the owner mounted itself and wants tracked for
   outside-press dismissal, Escape popping and inside-hit-testing.
   [el] is a service handle to the owner's mounted root (els arrive
   via queries/events, so a tracked node is always already mounted);
   [on_escape] is the owner's teardown hook — there is no node-removal
   op in the services layer, so every dismissal path (outside-press
   drop, Escape pop, programmatic close) runs it and the owner
   unmounts its own node. *)
type overlay =
  { el : Ui_services.el
  ; on_escape : unit -> unit
  }

let overlays : overlay list ref = ref []
let overlay_generation = ref 0

(* the services layer offers no element-identity op: two els bound to
   the same host element contain each other, and nothing else does *)
let same_el (a : Ui_services.el) (b : Ui_services.el) =
  a.Ui_services.contains b && b.Ui_services.contains a

(* cljs shui popups dismiss on window mousedown outside their root: a
   click drops every overlay stacked above the innermost overlay that
   contains the click target (all when outside any). *)
let install_outside_close =
  let installed = ref false in
  fun () ->
    if not !installed then (
      installed := true;
      Ui_services.dom_on_document_event ~capture:true "mousedown"
        (fun ev ->
          match ev.Ui_services.target with
          | None -> ()
          | Some target -> (
              match !overlays with
              | [] -> ()
              | os -> (
                  incr overlay_generation;
                  match
                    List.find_index
                      (fun o -> o.el.Ui_services.contains target)
                      os
                  with
                  | Some i ->
                      List.iteri
                        (fun n o -> if n < i then o.on_escape ())
                        os;
                      overlays := List.filteri (fun n _ -> n >= i) os
                  | None ->
                      List.iter (fun o -> o.on_escape ()) os;
                      overlays := []))))



(* hit-test against registered overlay roots — registered state, no
   selector list *)
let overlay_contains (el : Ui_services.el) =
  List.exists (fun o -> o.el.Ui_services.contains el) !overlays

(* ---------- toasts (through the existing toasts view) ---------- *)

let toast_error msg =
  Runtime.send
    (Action.Toast_push
       { Model.toast_id = 0
       ; toast_text = msg
       ; toast_kind = "error"
       ; toast_key = None
       ; toast_duration = None
       ; toast_code = None
       });
  Runtime.flush ()

(* ---------- declarative overlay views ---------- *)

(* Overlays rendered inside .cp__overlays as retained LUI nodes (the
   property dialog, alert dialogs). Each entry mounts a [Lui_elements.t]
   so every platform presents it natively; the imperative el stack above
   still serves popup surfaces that anchor to real elements. *)
type view_overlay =
  { vo_key : string
  ; vo_view : Lui_elements.t
  ; vo_on_escape : unit -> unit
  ; vo_transient : bool
  }

(* signal state is created lazily with the mounting context's scheduler —
   the same entries are shared across page/sidebar areas in one app *)
let view_overlays_state : view_overlay list Signal.state option ref =
  ref None

let view_overlays_state_of (context : Lui_ui.ui_context) =
  match !view_overlays_state with
  | Some s -> s
  | None ->
      let s = Signal.state context.Lui_ui.ui_scheduler [] in
      view_overlays_state := Some s;
      s

let view_overlays (context : Lui_ui.ui_context) =
  (Signal.value (view_overlays_state_of context))
let push_view_overlay ?(transient = false) context ~key ~view ~on_escape =
  incr overlay_generation;
  let s = view_overlays_state_of context in
  let cur = Runtime.signal_get s in
  let cur = List.filter (fun o -> o.vo_key <> key) cur in
  Signal.set s (cur @ [ { vo_key = key; vo_view = view; vo_on_escape = on_escape; vo_transient = transient } ])



(* context-free variant for openers that run before/without a mount
   (the property dialog clears all view overlays on open) *)
let close_all_view_overlays () =
  incr overlay_generation;
  match !view_overlays_state with
  | Some s -> Runtime.signal_set s []
  | None -> ()

let close_transient_view_overlays () =
  (* Dismiss anchored pickers and invalidate any pending anchor measurements. *)
  incr overlay_generation;
  Option.iter (fun state ->
    let overlays = Runtime.signal_get state in
    let retained = List.filter (fun overlay -> not overlay.vo_transient) overlays in
    if List.length retained <> List.length overlays then Signal.set state retained)
    !view_overlays_state

let view_overlay_open_key key =
  Option.fold ~none:false ~some:(fun overlays ->
    List.exists (fun overlay -> overlay.vo_key = key) (Runtime.signal_get overlays))
    !view_overlays_state

let view_overlay_open () =
  match !view_overlays_state with
  | Some s -> Runtime.signal_get s <> []
  | None -> false

(* context-free push/remove for imperative openers (click handlers have
   no ui_context): the state exists once the .cp__overlays chrome has
   mounted, which always precedes the first user interaction *)
let push_view_overlay_ctxfree ~transient ~key ~view ~on_escape =
  incr overlay_generation;
  match !view_overlays_state with
  | Some s ->
      let cur = Runtime.signal_get s in
      let cur = List.filter (fun o -> o.vo_key <> key) cur in
      Runtime.signal_set s
        (cur @ [ { vo_key = key; vo_view = view; vo_on_escape = on_escape; vo_transient = transient } ]);
      true
  | None -> false

let remove_view_overlay key =
  incr overlay_generation;
  match !view_overlays_state with
  | Some s ->
      Runtime.signal_set s
        (List.filter (fun o -> o.vo_key <> key) (Runtime.signal_get s))
  | None -> ()

(* ---------- pop/close across both stacks ---------- *)

(* "close the top popup" for imperative callers: popovers live on the
   view-overlay stack, tracked surfaces on the overlay stack — the
   view stack holds the most recently opened surface in practice *)

let close_overlays () =
  List.iter (fun o -> o.on_escape ()) !overlays;
  overlays := [];
  close_all_view_overlays ()

let overlay_open () = !overlays <> [] || view_overlay_open ()

(* ---------- hidden-property visibility ---------- *)

module String_set = Stdlib.Set.Make (String)

type show_empty_mode =
  | Show_empty_global
  | Show_empty_blocks

type show_empty_state =
  { se_mode : show_empty_mode
  ; se_ids : String_set.t
  ; se_show : bool
  }

let empty_show_empty =
  { se_mode = Show_empty_global; se_ids = String_set.empty; se_show = false }

(* `p a` is master's show-empty-and-hidden-properties command. Without
   editing or selected blocks it is global; otherwise it captures that
   block set and applies only to those blocks. The panel chevron remains
   a separate per-block disclosure state. *)
let show_empty = ref empty_show_empty

let show_empty_enabled uuid =
  let s = !show_empty in
  s.se_show
  && (s.se_mode = Show_empty_global || String_set.mem uuid s.se_ids)

let toggle_hidden ?(selected = []) ?editing () =
  let ids = List.fold_right String_set.add selected String_set.empty in
  let ids =
    match editing with
    | Some uuid when uuid <> "" -> String_set.add uuid ids
    | _ -> ids
  in
  let cur = !show_empty in
  if not (String_set.is_empty ids) then
    let show =
      match cur.se_mode with
      | Show_empty_global -> true
      | Show_empty_blocks when not (String_set.equal cur.se_ids ids) -> true
      | Show_empty_blocks -> not cur.se_show
    in
    show_empty := { se_mode = Show_empty_blocks; se_ids = ids; se_show = show }
  else
    let show =
      match cur.se_mode with
      | Show_empty_blocks -> true
      | Show_empty_global -> not cur.se_show
    in
    show_empty :=
      { se_mode = Show_empty_global; se_ids = String_set.empty; se_show = show }

(* Changing the owner's display preference leaves the property row itself equal. *)
let choice_display_versions = Hashtbl.create 4

let choice_display_version (context : Lui_ui.ui_context) property_id =
  let state, users = match Hashtbl.find_opt choice_display_versions property_id with
    | Some entry -> entry
    | None ->
        let entry = Signal.state context.ui_scheduler 0, ref 0 in
        Hashtbl.add choice_display_versions property_id entry;
        entry in
  incr users;
  Signal.on_dispose context.ui_scope (fun () ->
    decr users;
    if !users = 0 then Hashtbl.remove choice_display_versions property_id);
  Signal.value state

let refresh_choice_display property_id =
  Option.iter (fun (state, _) -> Signal.update state succ)
    (Hashtbl.find_opt choice_display_versions property_id)

let hidden_rows_visible : (string, bool) Hashtbl.t = Hashtbl.create 16
let hidden_rows_version_state : int Signal.state option ref = ref None

let hidden_rows_signal (context : Lui_ui.ui_context) =
  match !hidden_rows_version_state with
  | Some s -> Signal.value s
  | None ->
      let s = Signal.state context.Lui_ui.ui_scheduler 0 in
      hidden_rows_version_state := Some s;
      Signal.value s

let hidden_row_visible key =
  Option.value ~default:false (Hashtbl.find_opt hidden_rows_visible key)

let toggle_hidden_row key =
  if key <> "" then begin
    let next = not (hidden_row_visible key) in
    if next then Hashtbl.replace hidden_rows_visible key true
    else Hashtbl.remove hidden_rows_visible key;
    match !hidden_rows_version_state with
    | Some s -> Signal.update s succ
    | None -> ()
  end

(* ---------- mounted area registry (declarative) ---------- *)

type status_change =
  { id : int; title : string; created_at : float; choice : W.t option }

(* Decoded row set for one mounted property surface. left/below are the
   positioned rows (block-left chips, block-below pills); rows/hidden
   the panel rows; class_rows a tag page's class schema; bidi the
   bidirectional groups {title, entities}. *)
type area_data =
  { left : W.t list
  ; task_time : (int * status_change list) option
  ; right : W.t list
  ; below : W.t list
  ; rows : W.t list
  ; hidden : W.t list
  ; class_rows : W.t list
  ; bidi : W.t list
  ; owner_bg_color : string option
  ; owner_heading : [ `Auto | `Level of int ] option
  }

let panel_row_height = 28
let page_panel_margin = 16
let block_panel_margin = 2
let collapsed_pills_height = 32
let visible_pill row = D.row_ident row <> Some "logseq.property/icon"

let panel_height ~margin (data : area_data) =
  match data.rows with
  | [] -> 0
  | rows -> margin + List.length rows * panel_row_height

let block_properties_height data =
  panel_height ~margin:block_panel_margin data
  + if List.exists visible_pill data.below then collapsed_pills_height else 0

let empty_area_data =
  { left = []; right = []; below = []; rows = []; hidden = []
  ; class_rows = []; bidi = []; task_time = None
  ; owner_bg_color = None; owner_heading = None }

(* One entry per surface key. Its signal and fetch are shared until the
   last consuming view scope is disposed. *)
type area =
  { mutable a_consumers : int
  ; a_state : area_data Signal.state
  ; a_fetch : unit -> unit Js.Promise.t
  ; a_scheduler : Signal.scheduler
  ; a_initial_load : unit Js.Promise.t option
  }

let areas : (string, area) Hashtbl.t = Hashtbl.create 16

(* one area's worker call failing must not starve the rest *)
let guarded (refresh : unit -> unit Js.Promise.t) =
  Js.Promise.catch
    (fun e ->
      Ui_services.log_error ("property area refresh failed", e);
      Js.Promise.resolve ())
    (refresh ())

(* Keep the fetched snapshot independent of the mounted row. Virtualized
   rows can leave the viewport and remount without losing their properties. *)
type snapshot =
  { hidden : bool; task_history : bool; data : area_data; mutable last_used : int
  ; mutable stale : bool (* paints until its replacement arrives *) }
let primed : (string, snapshot) Hashtbl.t = Hashtbl.create 16
let access = ref 0
let touch () = incr access; !access
let primed_context = ref (None, false)

let property_context (m : Model.t) = m.repo, D.hide_empty_properties m

let ensure_primed_repo () =
  let context = property_context (Runtime.model ()) in
  if !primed_context <> context then begin
    Hashtbl.clear primed;
    primed_context := context
  end

(* Counts invalidations so a background batch cannot store older values. *)
let primed_revision = ref 0

(* Counts cache changes that alter how much room an unmounted row needs. *)
let primed_height_revision = ref 0

let retain_primed keep =
  Hashtbl.filter_map_inplace (fun key snapshot ->
      if keep key snapshot then Some snapshot
      else begin
        if block_properties_height snapshot.data > 0 then incr primed_height_revision;
        None
      end)
    primed

let primed_key_uuid key =
  match String.rindex_opt key ':' with
  | Some i -> String.sub key (i + 1) (String.length key - i - 1)
  | None -> key

let primed_area key =
  ensure_primed_repo ();
  match Hashtbl.find_opt primed key with
  | Some snapshot
    when snapshot.hidden = show_empty_enabled (primed_key_uuid key)
      && (not (D.show_task_history ()) || snapshot.task_history) ->
      snapshot.last_used <- touch ();
      Some snapshot.data
  | _ -> None

let area_fresh key =
  Option.is_some (primed_area key) && not (Hashtbl.find primed key).stale

let prime_area ?(task_history = D.show_task_history ()) key data =
  ensure_primed_repo ();
  (* Rows need their values when they mount, including after a scroll
     reversal. Drop the least recently used half instead of flushing. *)
  let capacity = match (Runtime.model ()).Model.route with
    | Model.Home | Model.Journals -> 1024
    | _ -> 8192 in
  if Hashtbl.length primed >= capacity && not (Hashtbl.mem primed key) then begin
    let uses = Array.of_seq
      (Seq.map (fun snapshot -> snapshot.last_used) (Hashtbl.to_seq_values primed)) in
    Array.sort Int.compare uses;
    let cutoff = uses.(Array.length uses / 2) in
    retain_primed (fun _ snapshot -> snapshot.last_used > cutoff)
  end;
  let hidden = show_empty_enabled (primed_key_uuid key) in
  let height = function
    | Some snapshot -> block_properties_height snapshot.data
    | None -> 0 in
  if height (Hashtbl.find_opt primed key) <> block_properties_height data then
    incr primed_height_revision;
  Hashtbl.replace primed key { hidden; task_history; data; last_used = touch (); stale = false }

(* cljs properties' drops icon/query/class-properties from the visible
   panel rows *)
let non_panel_idents =
  [ "logseq.property/icon"; "logseq.property/query"
  ; "logseq.property.class/properties" ]

let is_panel_row r =
  not
    (List.mem (Option.value ~default:"" (D.row_ident r)) non_panel_idents)

let page_area_key uuid = "page:" ^ uuid

let class_schema_row prop =
  match D.getk (D.untag prop) "db/ident" with
  | Some ident ->
      Some
        (W.Map
           [ (W.Keyword "property-id", W.Keyword ident)
           ; (W.Keyword "property", prop)
           ; (W.Keyword "schema?", W.Bool true)
           ; (W.Keyword "value", W.Nil) ])
  | None -> None

let rec owner_color_of_wire = function
  | W.String s | W.Keyword s -> Some s
  | W.Tagged (_, inner) -> owner_color_of_wire inner
  | W.Map _ as m -> (
      match D.entity_title_of m with
      | Some _ as title -> title
      | None -> D.gets m "block/name")
  | _ -> None

let rec owner_heading_of_wire = function
  | W.Bool true -> Some `Auto
  | W.Int n when n >= 1 && n <= 6 -> Some (`Level n)
  | W.Int64 n when n >= 1L && n <= 6L -> Some (`Level (Int64.to_int n))
  | W.Tagged (_, inner) -> owner_heading_of_wire inner
  | W.Map _ as m -> (
      match W.get m "logseq.property/value" with
      | Some value -> owner_heading_of_wire value
      | None -> None)
  | _ -> None

let fetch_page_area ~uuid ~is_tag ~db_id =
  let owner = D.uuid_ref uuid in
  let display =
    D.display_props ~page_title:true ~tag_dialog:false
      ~show_hidden:(show_empty_enabled uuid) owner
  in
  let class_properties =
    if is_tag then D.class_properties owner else Js.Promise.resolve W.Nil
  in
  let bidirectional =
    match db_id with
    | Some id -> D.bidirectional id
    | None -> Js.Promise.resolve W.Nil
  in
  let* wire = display in
  let* class_properties = class_properties in
  let* bidirectional = bidirectional in
  let rows, hidden = D.split_display wire in
  let state_properties =
    match W.get wire "entity-state-properties" with
    | Some properties -> properties
    | None -> W.Nil
  in
  Js.Promise.resolve
    { empty_area_data with
      rows = List.filter is_panel_row rows
    ; hidden
    ; class_rows = List.filter_map class_schema_row (W.elems class_properties)
    ; bidi = W.elems bidirectional
    ; owner_bg_color =
        (match W.get state_properties "logseq.property/background-color" with
         | Some value -> owner_color_of_wire value
         | None -> None)
    ; owner_heading =
        (match W.get state_properties "logseq.property/heading" with
         | Some value -> owner_heading_of_wire value
         | None -> None) }

let prepare_page_area (page : Model.page) =
  match page.page_uuid with
  | Some uuid when not page.page_recycled ->
      let key = page_area_key uuid in
      if area_fresh key then Js.Promise.resolve (fun () -> ())
      else
        let context = property_context (Runtime.model ()) in
        let* data = fetch_page_area ~uuid ~is_tag:page.page_is_tag ~db_id:page.page_db_id in
        Js.Promise.resolve (fun () ->
          if context = property_context (Runtime.model ()) then prime_area key data)
  | _ -> Js.Promise.resolve (fun () -> ())

let area_data_of_block_wire block_w : area_data =
  match block_w with
  | W.Map _ ->
      let left = D.positioned_rows block_w "block-left" in
      let right = D.positioned_rows block_w "block-right" in
      let below = D.positioned_rows block_w "block-below" in
      let display =
        Option.value ~default:W.Nil
          (W.get block_w "block.temp/display-properties")
      in
      let rows, hidden = D.split_display display in
      let rows = List.filter is_panel_row rows in
      let hidden = List.filter is_panel_row hidden in
      (* The compact batch includes the date owner flag once per block.
         Keep it on the row so a refresh also updates the mounted date. *)
      let dates = match W.get block_w "block.temp/owner-repeated?" with
        | Some (W.Bool _ as repeated) ->
            List.map (fun row -> match row, D.row_type row with
              | W.Map fields, ("date" | "datetime") ->
                  W.Map ((W.Keyword "block.temp/owner-repeated?", repeated) :: fields)
              | _ -> row)
        | _ -> Fun.id in
      let task_time = match W.get block_w "block.temp/task-spent-time" with
        | Some (W.Array [W.Array history; W.Int seconds]) ->
            let choices = List.find_map (fun r ->
              if D.row_ident r = Some "logseq.property/status" then Some (D.row_closed_values r)
              else None) (left @ right @ below @ rows @ hidden)
              |> Option.value ~default:[] in
            let change item =
              match D.geti item "db/id", D.gets item "logseq.property.history/ref-value-title",
                    Option.bind (W.get item "block/created-at") Views_wire.as_float with
              | Some id, Some title, Some created_at ->
                  let uuid = W.map_get_uuid item "logseq.property.history/ref-value-uuid" in
                  let choice = List.find_opt (fun value -> D.entity_uuid_of value = uuid) choices in
                  Some { id; title; created_at; choice }
              | _ -> None in
            Some (seconds, List.filter_map change history)
        | None -> None
        | _ -> invalid_arg "Invalid task time" in
      { empty_area_data with task_time; left = dates left; right = dates right; below = dates below;
                             rows = dates rows; hidden = dates hidden }
  | _ -> empty_area_data

let prime_empty_block_areas uuids =
  List.iter (fun uuid -> prime_area ~task_history:true ("block:" ^ uuid) empty_area_data) uuids

let block_needs_area (block : Model.block) =
  block.block_db_collapsable || block.block_tag_ids <> [] || block.block_has_reactions

let block_area_primed uuid = Option.is_some (primed_area ("block:" ^ uuid))
let block_area_fresh uuid = area_fresh ("block:" ^ uuid)

(* pre-mount priming for the load pipeline: one batched property area
   request for every block about to render, decoded into the
   primed cache so first-frame chips carry their data. *)
let prime_block_areas ~current uuids : unit Js.Promise.t =
  let key uuid = "block:" ^ uuid in
  let missing =
    List.filter (fun uuid -> not (area_fresh (key uuid))) uuids
  in
  match missing with
  | [] -> Js.Promise.resolve ()
  | _ ->
      let context = property_context (Runtime.model ()) in
      let task_history = D.show_task_history () in
      let* pairs =
        D.render_data_batch ~show_hidden_for:show_empty_enabled missing
      in
      if current () && context = property_context (Runtime.model ()) then List.iter
        (fun (uuid, block_w) ->
          match block_w with
          | W.Map _ ->
              prime_area ~task_history (key uuid) (area_data_of_block_wire block_w)
          | _ -> ())
        pairs;
      Js.Promise.resolve ()

let prime_block_tree_areas ~current blocks =
  let rec collect (plain, rich) (block : Model.block) =
    let plain, rich = match block.block_uuid with
      | Some uuid when block_needs_area block -> plain, uuid :: rich
      | Some uuid -> uuid :: plain, rich
      | None -> plain, rich in
    if block.block_default_collapsed then plain, rich
    else List.fold_left collect (plain, rich) block.block_children in
  let plain, rich = List.fold_left collect ([], []) blocks in
  if current () then begin
    List.iter (fun uuid ->
      if not (block_area_fresh uuid) then prime_area ~task_history:true ("block:" ^ uuid) empty_area_data) plain;
    prime_block_areas ~current rich
  end else Js.Promise.resolve ()

(* Rows below the first viewport need their values before they mount.
   Plain rows have none, so they stay out of the bounded cache. *)
let prime_tree_areas ~current:active blocks =
  let repo = Runtime.repo () in
  let rec collect rich (block : Model.block) =
    let rich = match block.block_uuid with
      | Some uuid when block_needs_area block -> uuid :: rich
      | _ -> rich in
    if block.block_default_collapsed then rich
    else List.fold_left collect rich (Editor_state.children_of block) in
  let uuids = List.fold_left collect [] blocks in
  let rec load () =
    let revision = !primed_revision in
    let current () = active () && Runtime.repo () = repo && !primed_revision = revision in
    let* () = prime_block_areas ~current uuids in
    if active () && Runtime.repo () = repo && !primed_revision <> revision then load ()
    else Js.Promise.resolve () in
  guarded load

let prime_tree_in_background ?(current = fun () -> true) blocks =
  let repo = Runtime.repo () in
  let rec collect rich (block : Model.block) =
    let rich = match block.block_uuid with
      | Some uuid when block_needs_area block && not (block_area_fresh uuid) -> uuid :: rich
      | _ -> rich in
    if block.block_default_collapsed then rich
    else List.fold_left collect rich (Editor_state.children_of block) in
  let uuids = List.rev (List.fold_left collect [] blocks) in
  if uuids <> [] then
    let rec step remaining =
      (* Each request reads the latest values. Only a change during the
         request can make its result stale. *)
      let revision = !primed_revision in
      let active () =
        current () && Runtime.repo () = repo && !primed_revision = revision
      in
      if active () then
        match remaining with
        | [] -> ()
        | _ ->
            let batch = List.take 48 remaining in
            let rest = List.drop 48 remaining in
            ignore (guarded (fun () ->
              let* () = prime_block_areas ~current:active batch in
              if rest <> [] && active () then
                ignore (Ui_services.timers_timeout (fun () -> step rest) 16);
              Js.Promise.resolve ()))
    in
    ignore (Ui_services.timers_timeout (fun () -> step uuids) 80)

let area_settings (m : Model.t) =
  property_context m, W.get m.Model.graph_config "ui/show-task-history?" = Some (W.Bool true)

let area_settings_watch : (Model.t Signal.signal * Signal.subscription) option ref = ref None

let refresh_property_areas () =
  incr primed_revision;
  ensure_primed_repo ();
  retain_primed (fun _ snapshot -> snapshot.task_history);
  let targets = Hashtbl.fold (fun _ a acc -> a :: acc) areas [] in
  if targets <> [] then
    ignore
      (let* _ =
         List.map (fun a -> guarded a.a_fetch) targets
         |> Array.of_list
         |> Js.Promise.all
       in
       Runtime.flush_now ();
       Js.Promise.resolve ())

let ensure_area_settings_watch () =
  match !Runtime.model_source with
  | None -> ()
  | Some source -> (
      match !area_settings_watch with
      | Some (current, _) when current == source -> ()
      | previous ->
          Option.iter (fun (_, sub) -> Signal.dispose_subscription sub) previous;
          let state = ref (area_settings (Signal.get source)) in
          let sub =
            Signal.subscribe ~emit_initial:false source (fun m ->
              let (prev_repo, prev_hide), prev_on = !state in
              let ((next_repo, next_hide), next_on) as settings = area_settings m in
              state := settings;
              if Option.is_some next_repo && prev_repo = next_repo
                 && (prev_hide <> next_hide || (not prev_on && next_on)) then
                ignore (Ui_task.bind (Ui_task.resolve ()) (fun () ->
                  refresh_property_areas ();
                  Ui_task.resolve ())))
          in
          area_settings_watch := Some (source, sub))

(* shared per-key data state — created with the mounting context's
   scheduler on first use; the fetch fires once and every refresh()
   republishes into the same signal *)
let area (context : Lui_ui.ui_context) ~key
    ~(fetch : (area_data -> unit) -> unit Js.Promise.t) :
    area =
  ensure_area_settings_watch ();
  (* entries are keyed by block/page but the signal belongs to the
     mounting scheduler — multi-boot harnesses (and any future
     multi-scheduler host) must never combine a stale entry's state
     into the new scheduler's reactive graph *)
  let create () =
    let initial, freshly_primed =
      match primed_area key with
      | Some data -> data, area_fresh key
      | None -> empty_area_data, false
    in
    let st = Signal.state context.Lui_ui.ui_scheduler initial in
    let fetch_generation = ref 0 in
    let refresh () =
      incr fetch_generation;
      let generation = !fetch_generation in
      let show_hidden = show_empty_enabled (primed_key_uuid key) in
      let context = property_context (Runtime.model ()) in
      let task_history = D.show_task_history () in
      fetch (fun d ->
        if generation = !fetch_generation && property_context (Runtime.model ()) = context
           && show_empty_enabled (primed_key_uuid key) = show_hidden
           && D.show_task_history () = task_history then begin
          prime_area ~task_history key d;
          if Runtime.signal_get st <> d then Runtime.signal_set st d
        end)
    in
    { a_consumers = 0
    ; a_state = st
    ; a_fetch = refresh
    ; a_scheduler = context.Lui_ui.ui_scheduler
    ; a_initial_load = if freshly_primed then None else Some (guarded refresh)
    }
  in
  let a =
    match Hashtbl.find_opt areas key with
    | Some a when a.a_scheduler == context.Lui_ui.ui_scheduler -> a
    | Some stale ->
        let a = create () in
        a.a_consumers <- stale.a_consumers;
        Hashtbl.replace areas key a;
        a
    | None ->
        let a = create () in
        Hashtbl.replace areas key a;
        a
  in
  a.a_consumers <- a.a_consumers + 1;
  (* Reconciliation can replace or reuse a node ID across views. The
     signal consumer follows its view scope even when it renders no rows. *)
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
      a.a_consumers <- a.a_consumers - 1;
      if a.a_consumers = 0 then
        match Hashtbl.find_opt areas key with
        | Some current when current == a -> Hashtbl.remove areas key
        | _ -> ());
  a

let area_state context ~key ~fetch =
  (area context ~key ~fetch).a_state

let block_key uuid = "block:" ^ uuid

(* The property area supplies positioned values and display rows.
   Drop icon/query/class-properties from the panel — master shows the
   icon as the block bullet only, never as an Icon property row. *)
let block_fetch uuid (publish : area_data -> unit) : unit Js.Promise.t =
  let* block_w = D.block_render_data ~show_hidden:(show_empty_enabled uuid) uuid in
  publish (area_data_of_block_wire block_w);
  Js.Promise.resolve ()

let block_data context uuid =
  area context ~key:(block_key uuid) ~fetch:(block_fetch uuid)

let refresh_key key =
  incr primed_revision;
  retain_primed (fun primed_key _ -> primed_key <> key);
  match Hashtbl.find_opt areas key with
  | Some a -> ignore (guarded a.a_fetch)
  | None -> ()

let live_areas () =
  Hashtbl.fold (fun _ a acc -> a :: acc) areas []

(* drop one titled row out of an area's data — reordered/opaque wire is
   untouched; the rows lists are the decoded ones *)
let drop_title_of (d : area_data) title =
  let drop rs =
    List.filter (fun r -> D.row_title r <> title) rs
  in
  { d with left = drop d.left; below = drop d.below; rows = drop d.rows
         ; hidden = drop d.hidden; class_rows = drop d.class_rows }

(* optimistic row removal for sdk callers asserting right after a
   remove-block-property op resolves — matching areas drop the titled
   row immediately; the debounced refresh re-renders the same state *)
let drop_row ~owner_uuid ~title =
  let suffix = ":" ^ owner_uuid in
  let owned key = String.ends_with ~suffix key in
  Hashtbl.filter_map_inplace
    (fun key snapshot ->
      Some (if owned key then {snapshot with data=drop_title_of snapshot.data title} else snapshot))
    primed;
  Hashtbl.iter
    (fun key a ->
      if owned key then
        Runtime.signal_set a.a_state
          (drop_title_of (Runtime.signal_get a.a_state) title))
    areas

let area_owner = primed_key_uuid

let area_displays_value data values =
  let touched = Option.exists (fun u -> String_set.mem u values) in
  let rec references = function
    | W.Array values | W.List values | W.Set values ->
        List.exists references values
    | value -> touched (D.ref_uuid value)
        || Option.exists references (D.getf (D.untag value) "block/children")
  in
  let row_hit row = references (D.row_effective_value row) in
  List.exists (List.exists row_hit)
    [ data.left; data.right; data.below; data.rows; data.hidden ]
  || List.exists (fun row ->
       touched (D.entity_uuid_of (D.row_prop row))
       || references (D.row_description row)) data.class_rows

(* Classify the batch once. An edit to a backing value can affect several
   owners, while a change to an owner's display settings only affects it. *)
type area_changes =
  | All_areas
  | Changed of { owners : String_set.t; values : String_set.t }

let area_changes affected =
  let rec collect owners values = function
    | [] -> Changed { owners; values }
    | k :: rest ->
        match W.elems k with
        | W.Keyword "children" :: W.Uuid u :: _ ->
            collect owners (String_set.add u values) rest
        | W.Keyword ("page-lookup" | "entity") :: W.Uuid u :: _ ->
            collect (String_set.add u owners) (String_set.add u values) rest
        | W.Keyword ("display-properties" | "bidirectional") :: W.Uuid u :: _ ->
            collect (String_set.add u owners) values rest
        | W.Keyword ("property-config" | "class-tree" | "page-lookup") :: _ -> All_areas
        | _ -> collect owners values rest
  in
  if affected = [] then All_areas else collect String_set.empty String_set.empty affected

let area_hit changes key data =
  match changes with
  | All_areas -> true
  | Changed { owners; values } ->
      String_set.mem (area_owner key) owners
      || (not (String_set.is_empty values) && area_displays_value data values)

(* Local editor commands need their own chips immediately. Keep unrelated
   property panels on the coalesced broadcast refresh. *)
let refresh_entity uuid =
  incr primed_revision;
  retain_primed (fun key _ -> area_owner key <> uuid);
  Hashtbl.iter
    (fun key a -> if area_owner key = uuid then ignore (guarded a.a_fetch))
    areas

(* Debounce transaction bursts without dropping later affected keys.
   An empty key list requests a refresh of every mounted area. *)
let pending_affected = ref None

let refresh_affected affected =
  match area_changes affected with
  | Changed { owners; values } when String_set.is_empty owners && String_set.is_empty values -> ()
  | changes ->
      incr primed_revision;
      ensure_primed_repo ();
      Hashtbl.iter (fun key snapshot ->
          if area_hit changes key snapshot.data then snapshot.stale <- true)
        primed;
      match !pending_affected with
      | Some pending ->
          pending_affected := Some (match pending, changes with
            | All_areas, _ | _, All_areas -> All_areas
            | Changed a, Changed b ->
                Changed { owners = String_set.union a.owners b.owners;
                          values = String_set.union a.values b.values })
      | None ->
          pending_affected := Some changes;
          ignore (Ui_services.timers_timeout (fun () ->
            let changed = Option.get !pending_affected in
            pending_affected := None;
            Hashtbl.iter (fun key a ->
                if area_hit changed key (Runtime.signal_get a.a_state) then
                  ignore (guarded a.a_fetch)) areas) 150)

let refresh_all () = refresh_affected []

(* immediate rebuild for commit paths (sdk writes) — skips the 150ms
   debounce so callers observe applied property changes *)
let refresh_all_now () =
  incr primed_revision;
  retain_primed (fun _ _ -> false);
  let* _ =
    List.map (fun a -> guarded a.a_fetch) (live_areas ())
    |> Array.of_list
    |> Js.Promise.all
  in
  (* Mounted property editors expose their block sources during render. *)
  Runtime.flush_now ();
  Js.Promise.resolve ()

(* immediate targeted rebuild for commit paths. Empty affected keys mean
   the transaction did not describe its impact, so keep the full refresh. *)
let refresh_affected_now affected =
  if affected = [] then refresh_all_now ()
  else begin
    incr primed_revision;
    ensure_primed_repo ();
    let changes = area_changes affected in
    retain_primed (fun key snapshot -> not (area_hit changes key snapshot.data));
    let targets =
      Hashtbl.fold (fun key a acc ->
          if area_hit changes key (Runtime.signal_get a.a_state) then a :: acc
          else acc)
        areas []
    in
    let* _ =
      List.map (fun a -> guarded a.a_fetch) targets
      |> Array.of_list
      |> Js.Promise.all
    in
    Runtime.flush_now ();
    Js.Promise.resolve ()
  end

(* sdk apply_ops awaits this before resolving — avoids a
   properties->sdk dependency cycle *)
let () =
  Runtime.hooks.refresh_property_areas <-
    (fun () -> Subs_state.task_of_promise (refresh_all_now ()));
  Runtime.hooks.refresh_property_areas_affected <-
    (fun affected -> Subs_state.task_of_promise (refresh_affected_now affected))

(* Immediate refresh for flows that must render before the next user
   action (e.g. a pending inline editor must mount before the user can
   click elsewhere — a late mount would open into a moved focus). *)

(* ---------- sync-db-changes hook ---------- *)

(* Property areas hold worker data outside the model, so they refresh on
   every "sync-db-changes" broadcast via the shared subscription list. *)
let chained = ref false

let chain_worker () =
  if not !chained then begin
    chained := true;
    ignore (Runtime.on_sync refresh_affected)
  end
