(* Native twin of virt/lazy_children.ml — emits the .block-children
   placeholder with a min-height; the host view's onAppear (inside the
   LazyVStack-windowed page) fires the "lazy-mount" dom-event which
   mounts the real children. The children spine still matches the web:
   mount order is per-block-children, same as the cljs IO gate. *)

open Lui_elements
module D = Logseq_el

(* Mounted is a lifecycle projection, not viewport geometry or document order.
   Readers borrow the source; row and reader scopes jointly own its lifetime. *)
module Mounted_uuids = Stdlib.Set.Make (String)

type mounted_projection =
  { scheduler : Signal.scheduler
  ; scope : string
  ; counts : (string, int) Hashtbl.t
  ; state : Mounted_uuids.t Signal.state
  ; mutable mounted : Mounted_uuids.t
  ; mutable users : int
  }

let mounted_projections : mounted_projection list ref = ref []

let all_mounted_uuids ctx =
  List.fold_left (fun uuids projection ->
      if projection.scheduler == ctx.Lui_ui.ui_scheduler then
        Mounted_uuids.union uuids projection.mounted else uuids)
    Mounted_uuids.empty !mounted_projections |> Mounted_uuids.elements

let retain_mounted ctx scope =
  let projection =
    match List.find_opt (fun p ->
        p.scheduler == ctx.Lui_ui.ui_scheduler && p.scope = scope)
        !mounted_projections with
    | Some p -> p
    | None ->
        let p =
          { scheduler = ctx.Lui_ui.ui_scheduler; scope
          ; counts = Hashtbl.create 16
          ; state = Signal.state ctx.Lui_ui.ui_scheduler Mounted_uuids.empty
          ; mounted = Mounted_uuids.empty; users = 0 }
        in
        mounted_projections := p :: !mounted_projections;
        p
  in
  projection.users <- projection.users + 1;
  projection

let release_mounted projection =
  projection.users <- projection.users - 1;
  if projection.users = 0 then begin
    mounted_projections :=
      List.filter (fun p -> p != projection) !mounted_projections;
    Signal.dispose_signal (Signal.value projection.state)
  end

let mounted_uuids ~scope ctx =
  let projection = retain_mounted ctx scope in
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> release_mounted projection);
  Signal.value projection.state

let track_mounted ~scope ~uuid child : t =
 Lui_elements.scoped (fun ctx ->
  let projection = retain_mounted ctx scope in
  let count = Option.value (Hashtbl.find_opt projection.counts uuid) ~default:0 in
  Hashtbl.replace projection.counts uuid (count + 1);
  if count = 0 then begin
    projection.mounted <- Mounted_uuids.add uuid projection.mounted;
    Signal.set projection.state projection.mounted
  end;
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    let count = Hashtbl.find projection.counts uuid in
    if count = 1 then begin
      Hashtbl.remove projection.counts uuid;
      projection.mounted <- Mounted_uuids.remove uuid projection.mounted;
      Signal.set projection.state projection.mounted
    end else Hashtbl.replace projection.counts uuid (count - 1);
    release_mounted projection);
  child)


(* TODO(component): the lazy-mount dom-event is a host-side contract
   (onAppear triggers the mount); the attr half could ride ~data_attrs
   but no component kind carries a custom event channel, so the
   placeholder stays a logseq-div until the spine gets a dedicated
   extension. *)
let lazy_children ~key ~uuid ~min_height ~render : t =
 Lui_elements.scoped (fun ctx ->
  let near =
    Signal.state ctx.Lui_ui.ui_scheduler (not (Virt_list.lazy_spine ctx))
  in
  let near_sig = (Signal.value (near)) in
  (Virt_list.lazy_row ~node_key:key ~style_class:"block-children" ~key:uuid
    ~estimate_size:(fun _ -> min_height) near near_sig render))

(* Parse the uuids array out of a batched lazy-mount payload. *)
let uuids_of_payload payload =
  match payload with
  | None -> []
  | Some raw -> (
      try
        match Js.Json.decodeObject (Js.Json.parseExn raw) with
        | Some obj -> (
            match Js.Dict.get obj "uuids" with
            | Some arr -> (
                match Js.Json.decodeArray arr with
                | Some items ->
                    Array.to_list items
                    |> List.filter_map Js.Json.decodeString
                | None -> [])
            | None -> [])
        | None -> []
      with _ -> [])

(* SDL keeps the row spacer and its measured extent when content leaves the
   viewport. Nearby rows can enter through a single batched mount event. *)
let lazy_rows ?on_end ?(on_scroll_target = fun _ _ _ -> ()) ?(initial_rows = 0)
    ?editor_key ~active_key ~key ~cmp ~mount ~estimate_height source : t =
 Lui_elements.custom (fun ctx parent ->
  if Lui_ui.host ctx <> Lui_protocol.GenericHost then
    Lui_elements.mount ctx ?parent (Lui_elements.keyed ~source ~key ~cmp ~mount)
  else begin
    let sched = ctx.Lui_ui.ui_scheduler in
    let warmup = ref (Virt_list.clamp_initial_rows ctx initial_rows) in
    (* Latches belong to this mounted list. A global table would keep
       every disposed list's signals and scheduler reachable. *)
    let near_states : (string,bool Signal.state) Hashtbl.t = Hashtbl.create 16 in
    Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> Hashtbl.clear near_states);
    let mount_key key =
      Option.iter (fun near -> Signal.set near true) (Hashtbl.find_opt near_states key) in
    Option.iter (fun source ->
      ignore (Signal.own ctx.Lui_ui.ui_scope
        (Signal.subscribe ~emit_initial:false source (Option.iter mount_key)))) active_key;
    let pinned key = match active_key with
      | Some source -> Signal.get source = Some key
      | None -> false in
    (* The host detects pagination from the marker and the measured extent.
       Rewriting the marker on row edits invalidates the whole subtree's paint. *)
    let events, attrs = match on_end with
      | Some _ -> "lazy-mount virt-end", ["data-virt-count", ""]
      | None -> "lazy-mount", [] in
    Lui_elements.mount ctx ?parent (Logseq_el.el ~events ~attrs
       ~on_dom_event:(fun name payload ->
         if name = "virt-end" then Option.iter (fun load -> load ()) on_end
         else if name = "lazy-mount" then
           List.iter mount_key (uuids_of_payload payload))
       [ (Lui_elements.custom (fun list_ctx list_parent ->
           let list_node = Option.get list_parent in
           (* Each spacer has exactly one root. The single-node keyed
              reconciler checkpoints removed rows, so a splice preserves
              the rest of the list without snapshotting its subtrees. *)
           ignore (Lui_dynamic.keyed list_ctx list_node source key cmp
             (fun row_ctx bs ->
             let b = Signal.get bs in
             let uuid = key b in
             let editor = match editor_key with Some identify -> identify b | None -> uuid in
             let eager = !warmup > 0 in
             if eager then decr warmup;
             (* An editor can become active before its new row is registered. *)
             let near = Signal.state sched (eager || pinned editor) in
             if editor <> uuid then
               Option.iter (fun active ->
                 ignore (Signal.own row_ctx.ui_scope
                   (Signal.subscribe ~emit_initial:false active (fun target ->
                     if target = Some editor then Signal.set near true)))) active_key;
             Hashtbl.replace near_states uuid near;
             Signal.on_dispose row_ctx.Lui_ui.ui_scope (fun () ->
               match Hashtbl.find_opt near_states uuid with
               | Some current when current == near -> Hashtbl.remove near_states uuid
               | _ -> ());
             let near_sig = Logseq_el.own row_ctx (Signal.value near) in
             let node = Lui_elements.mount row_ctx (Virt_list.lazy_row ~node_key:uuid ~key:uuid ~estimate_size:(fun _ -> estimate_height b)
               ~pinned:(fun () -> pinned editor)
               near near_sig (fun () -> mount bs)) in
             on_scroll_target row_ctx uuid (fun () ->
               let node = Lui_runtime.canonical_node row_ctx.Lui_ui.ui_application node in
               Dom_ext.el_scroll_into_view
                 (Js.Json.JObject ["node-id", Js.Json.JNumber (float node)]));
             node));
           list_node)) ])
  end)

type 'a window_entry =
  | Window_row of 'a
  | Window_preview of 'a * float
  | Window_gap of int * float

open Outline_motion

type window_bounds =
  { start : float
  ; stop : float
  ; visible_start : float
  ; visible_stop : float
  ; motion : motion
  ; revision : int
  ; pinned : string list }

type window_view =
  { mounted_target : scope:string -> string -> int option
  ; root : unit -> int
  ; uncovered : top:float -> height:float -> y:float -> bool
  ; promote : (int -> bool) -> bool
  ; update : rect_of:(int -> (float * float * float) option)
      -> height:float -> top:float -> pinned:(int -> bool) -> reveal:(int * [ `Start | `End ] option -> unit)
      -> anchor:([ `Row of int | `End of int ] -> unit) -> at_end:bool -> fast:bool -> bool
  ; export_begin : unit -> unit
  ; export_end : unit -> unit }

let windows : window_view list ref = ref []
let windowed_rows_enabled = ref false

let enable_windowed_rows ~before_move =
  windowed_rows_enabled := true;
  Editor_state.before_row_move := (fun ~scope uuid ->
    before_move (List.find_map (fun view -> view.mounted_target ~scope uuid) !windows))

let promote_preview ~hit = List.exists (fun view -> view.promote hit) !windows

let update_windows ?(at_end = false) ?(fast = false) ?(in_scroll = fun _ -> true)
    ?(top = 0.) ?(anchor = ignore) ~rect_of ~height ~pinned ~reveal () =
  let changed = List.fold_left (fun changed view ->
    let fast = fast && in_scroll (view.root ()) in
    view.update ~at_end ~fast ~rect_of ~height ~top ~pinned ~reveal ~anchor || changed) false !windows in
  if changed then Runtime.flush ()

(* A splice can keep the chunk ID while changing its rows. Cache by
   physical identity and let obsolete chunks go with their projection. *)
module Chunk_heights = Ephemeron.K1.Make (struct
  type t = Outliner_projection.body_chunk
  let equal a b = a == b
  let hash (chunk:t) = chunk.id
end)

type window_offsets = { mutable offset : float; mutable gap : float }
type mounted_row =
  { node : int
  ; entry : Outliner_projection.row window_entry Signal.signal
  ; pending_body : bool
  ; mutable laid_out : bool }

(* An unloaded journal uses the footer slot to request and stand in for
   the whole body. Its geometry never belongs to the eventual footer. *)
let pending_body = function
  | Outliner_projection.Footer section -> section.page.page_outline_pending
  | _ -> false

let code_row = function
  | Outliner_projection.Block {block={block_display_type=Some "code"; _}; _} -> true
  | _ -> false

let initial_extra_height row =
  let module P = Properties_state in
  let from_cache key height =
    match P.primed_area key with Some data -> float (height data) | None -> 0. in
  match row with
  | Outliner_projection.Header {page; _} ->
      let panel =
        match page.page_uuid with
        | Some uuid when not (page.page_is_tag || page.page_is_property
            || Editor_state.String_set.mem uuid (Editor_state.read ()).collapsed) ->
            from_cache (P.page_area_key uuid) (P.panel_height ~margin:P.page_panel_margin)
        | _ -> 0. in
      40. +. panel
  | Block {block; scope; _} ->
      let title = block.block_title in
      let single_line = not (String.contains title '\n') in
      let heading =
        match Model.heading_level block with
        | Some 1 -> 44.
        | Some 2 -> 36.
        | Some 3 -> 24.
        | _ -> 0. in
      let wrap =
        let len = String.length title in
        if single_line && len > 80 then 24. *. float ((len - 1) / 80) else 0. in
      let panel =
        if P.block_needs_area block then
          match block.block_uuid with
          | Some uuid when not (Editor_state.effective_collapsed ~scope block) ->
              from_cache ("block:" ^ uuid) P.block_properties_height
          | _ -> 0.
        else 0. in
      (if single_line then 4. else 0.) +. heading +. wrap +. panel
  | Footer _ -> 0.

(* The full source stays available to editor operations. Only nearby rows
   and pinned controls have a native subtree. A gap preserves the measured
   height of each contiguous run of unmounted rows. *)
let window_rows ?can_preview_page ?can_preview_journal ?can_preview_measured ~preview_row ~mount ~estimate_height ~estimate_block_height ~active_key ~on_window_target ~on_end source : t =
 Lui_elements.custom (fun ctx parent ->
  let journals = Option.is_some can_preview_journal in
  let page_previews = Option.is_some can_preview_page in
  let key = Outliner_projection.key in
  let canonical = Lui_runtime.canonical_node ctx.Lui_ui.ui_application in
  let prepared_stop = ref 0. in
  let mounted = Hashtbl.create 32 in
  let previews = Hashtbl.create 32 in
  let measured = Hashtbl.create 64 in
  (* Only the current projection owns these totals. Rebuild on a splice
     or resize; scrolling only pays for rows whose measurements change. *)
  let corrections = Hashtbl.create 4 in
  let measured_projection = ref None in
  let measurements_current projection = Option.exists ((==) projection) !measured_projection in
  let add_correction chunk delta =
    let total = Option.value (Hashtbl.find_opt corrections chunk) ~default:0. in
    Hashtbl.replace corrections chunk (total +. delta) in
  (* Teleport republishes (fast scroll reversal, large jumps) would mount
     every row of the new band in a single flush — hundreds of block
     subtrees in one frame froze the main thread for seconds while the
     viewport painted white. Cap fresh row mounts per layout pass; the
     remainder stays a gap and each following pass mounts the next batch,
     so content fills in progressively instead of freezing. *)
  let mount_budget = ref 0 in
  let mount_debt = ref false in
  (* Crossing an unloaded day boundary must renew the window even for a
     small reverse wheel delta that stays inside the preload margin. *)
  let pending_above = ref None and pending_end = ref None in
  let chunk_estimates = Chunk_heights.create 64 in
  let estimated_revision = ref !Properties_state.primed_height_revision in
  let previous_row_count = ref 0 in
  let last_page_request = ref None in
  let requested = Signal.state ctx.ui_scheduler None in
  let initial_stop = Outliner_projection.initial_viewport_stop (Ui_services.dom_viewport_height ()) in
  let bounds = Signal.state ctx.ui_scheduler
    {start=0.; stop=initial_stop; visible_start=0.; visible_stop=initial_stop; motion=Steady; revision=0; pinned=[]} in
  (* Export is a deliberate whole-document materialization, not viewport
     scrolling. The normal path caps fresh mounts per frame so fast scrolls
     stay responsive; export must not inherit that cap or rows beyond the
     preload band remain permanent gaps in the retained store. *)
  let exporting = ref false in
  let saved_bounds = ref None in
  let own signal = Signal.own_signal ctx.ui_scope signal in
  let layout ((projection : Outliner_projection.t), bounds) (active, target) =
    mount_budget :=
      (if !exporting then max_int
       else if page_previews && bounds.motion = Settling then 6
       else mount_limit bounds.motion);
    mount_debt := false;
    (* A deletion can pull a fresh block into the trailing preload band.
       Let the next viewport update fill that gap. Keep one estimated row
       beyond the visible edge to absorb height corrections in this frame. *)
    let defer_preload =
      (not !exporting) && active <> None && projection.row_count < !previous_row_count
    in
    previous_row_count := projection.row_count;
    let required_stop = bounds.visible_stop +. estimate_block_height in
    (* Chunk totals and corrections must share the same row estimates. *)
    if !estimated_revision <> !Properties_state.primed_height_revision then begin
      estimated_revision := !Properties_state.primed_height_revision;
      Chunk_heights.reset chunk_estimates;
      measured_projection := None
    end;
    if not (measurements_current projection) then begin
      measured_projection := Some projection;
      Hashtbl.clear corrections;
      Hashtbl.filter_map_inplace (fun id height ->
        match Outliner_projection.indexed_row projection id with
        | Some {row; _} when pending_body row -> None
        | Some {chunk=Some chunk; row} ->
            add_correction chunk (height -. estimate_height row);
            Some height
        | Some _ -> Some height
        | None -> None) measured
    end;
    let required_chunks = Hashtbl.create 4 in
    let needed = List.filter (fun id ->
      match Outliner_projection.indexed_row projection id with
      | Some {chunk=Some chunk; _} -> Hashtbl.replace required_chunks chunk (); true
      | Some _ -> true
      | None -> false)
      (Option.to_list active @ Option.to_list target @ bounds.pinned) in
    let reversed = ref [] and index = ref 0 in
    let offsets = {offset=0.; gap=0.} in
    (* Keep already-mounted rows close to the viewport during a reversal,
       without loading any more rows or expanding the preview window. *)
    let keep_margin = match bounds.motion with
      | _ when page_previews -> 0.
      | Steady -> 0.
      | Fling | Settling ->
          Float.min 240. ((bounds.visible_stop -. bounds.visible_start) *. 0.5) in
    let keep_start = bounds.start -. keep_margin and keep_stop = bounds.stop +. keep_margin in
    (* Wrapping makes the size of the next screen unpredictable. Once the
       visible rows have been measured, prepare at most another screen and
       a half of lightweight rows. Fixed-height lists need no extra work. *)
    let prepare = page_previews && bounds.motion = Steady && bounds.revision > 0
      && needed = [] && not !exporting in
    let limit = ref keep_stop and available = ref 6 in
    prepared_stop := bounds.stop;
    let today = Dates.today_journal_day () in
    let flush_gap () =
      if offsets.gap > 0. then begin
        reversed := Window_gap (!index, offsets.gap) :: !reversed;
        incr index
      end in
    let append entry =
      flush_gap ();
      reversed := entry :: !reversed;
      offsets.gap <- 0. in
    pending_above := None;
    pending_end := None;
    (* Primed panels occupy space before the first measurement. Use their
       height only to choose the first batch, leaving gaps and chunk totals
       in the same coordinate system as the measurement corrections. *)
    let object_page =
      match projection.sections with
      | [section] ->
          let page = section.section.page in
          page.page_is_tag || page.page_is_property
      | _ -> false in
    let initial = bounds.revision = 0 && not !exporting && needed = []
      && match projection.sections with
         | [section] -> not section.section.page.page_outline_pending
         | _ -> false in
    let initial_large_page = initial && page_previews && projection.row_count > 128 in
    if initial_large_page then mount_budget := 8;
    let mount_stop = ref (if initial && object_page then 0. else bounds.stop) in
    let visit id row height =
      let first = offsets.offset in
      let last = first +. height in
      offsets.offset <- last;
      let pinned = List.mem id needed in
      let nearby = first < !mount_stop && last > bounds.start in
      if initial && first < bounds.stop then begin
        if not nearby then
          mount_debt := true
        else if not (Hashtbl.mem measured id) then
          mount_stop := !mount_stop -. initial_extra_height row
      end;
      (* Today's queries load asynchronously. Remounting that one footer
         briefly removes the results and moves every subsequent date. *)
      let keep = match row with
        | Outliner_projection.Footer section when not section.page.page_outline_pending
            && section.page.page_journal_day = Some today -> true
        | _ -> first < keep_stop && last > keep_start in
      let current = Hashtbl.find_opt mounted id in
      let retained = keep && match current with
        | Some row_state -> row_state.pending_body = pending_body row
        | None -> false in
      let in_window = retained || (nearby && Option.is_none !pending_end) in
      (* Publish new days in reading order. A pending body can grow by
         several screens, so the following date has no position yet.
         Scrolling past it, explicit reveals and export never wait. *)
      let pending = in_window && not !exporting && pending_body row in
      if pending && bounds.motion <> Fling && last > bounds.visible_start && Option.is_none !pending_end
      then pending_end := Some last;
      let defer =
        defer_preload && in_window && not pinned && first >= required_stop
        && match row with
           | Outliner_projection.Block _ -> not retained
           | _ -> false in
      let fresh = in_window && not defer && not pinned && not retained in
      (* A jump can leave no mounted row to anchor the landing. Keep the
         estimated space of cold rows above it until they enter the viewport. *)
      let previous_preview = if page_previews then Hashtbl.find_opt previews id else None in
      let previewable = fresh && (pending || match can_preview_page with
        | Some eligible ->
            (* A changed row must return to its live renderer, even when
               its key survived the edit. *)
            (match previous_preview with
             | Some (Window_preview (item, _), _) -> item == row
             | Some _ -> assert false
             | None -> (not initial_large_page && bounds.motion = Steady) || eligible row)
        | None -> match can_preview_journal, row with
        | Some eligible, _ ->
            eligible row
            || (Hashtbl.mem measured id
                && Option.exists (fun f -> f row) can_preview_measured)
        | None, Outliner_projection.Block {block; _} when Hashtbl.mem measured id ->
            not (Option.exists Asset_dom.is_image block.block_asset_type)
        | None, _ -> true) in
      let leading = fresh && last <= bounds.visible_start
        && (pending || (journals && not !exporting && not (Hashtbl.mem measured id))) in
      let above = leading && (pending || not previewable) in
      if above then pending_above := Some last;
      (* Earlier cold rows may push a code editor out of the preload band.
         Measure them before constructing an offscreen editor and its tail. *)
      if fresh && bounds.motion = Steady && first >= required_stop
         && !mount_budget < mount_limit Steady && code_row row
         && not (Hashtbl.mem measured id) then mount_budget := 0;
      (* A clipped preview cannot represent a property tree or a references
         footer. Measure those rows on entry, including during a reversal. *)
      let preview = not above && (leading || defer_row bounds.motion mount_budget ~fresh:previewable) in
      if preview && not leading && bounds.motion <> Fling then mount_debt := true;
      (* Keep visible previews painted until their interactive rows take
         over, even on the first visit before we have a measurement. *)
      let show = initial_large_page || leading || not preview || bounds.motion = Fling
          || (bounds.motion = Settling &&
              (Hashtbl.mem measured id || (first < bounds.visible_stop && last > bounds.visible_start))) in
      if pinned || (in_window && not defer && not above && show) then begin
        (* Keep real rows alive while they remain visible. Newly crossed
           rows need no subscriptions, editors or media during a fling. *)
        let entry =
          if preview then
            (match previous_preview with
             | Some (entry, _) -> entry
             | None -> Window_preview (row, height))
          else match current with
            | None -> Window_row row
            | Some mounted ->
                (* Keyed reconciliation compares the wrapper by identity.
                   Preserve it only while the projection row is unchanged. *)
                match Signal.get mounted.entry with
                | Window_row previous as entry when previous == row -> entry
                | _ -> Window_row row in
        append entry
      end else offsets.gap <- offsets.gap +. height in
    let visit_boundary row id =
      let height = match Hashtbl.find_opt measured id with
        | Some height -> height
        | None -> estimate_height row in
      let first = offsets.offset in
      if prepare && first >= bounds.stop && first < !limit then begin
        (* Never claim coverage beyond a gap or an interactive row. A changed
           item with the same key must be remounted before it can be reused. *)
        let entry =
          if !mount_debt || Option.is_some !pending_end then None
          else match Hashtbl.find_opt previews id with
            | Some ((Window_preview (item, _) as entry), _) when item == row -> Some entry
            | Some _ -> None
            | None when Option.exists (fun eligible -> eligible row) can_preview_page ->
                if !available = 0 then (mount_debt := true; None)
                else (decr available; Some (Window_preview (row, height)))
            | None -> None in
        offsets.offset <- first +. height;
        match entry with
        | Some entry -> append entry; prepared_stop := offsets.offset
        | None -> limit := first; offsets.gap <- offsets.gap +. height
      end else begin
        if prepare && first < bounds.visible_stop && first +. height > bounds.visible_start
           && height > estimate_block_height && Hashtbl.mem measured id then
          (match row with
           | Outliner_projection.Block _ ->
               limit := bounds.stop +. 1.5 *. (bounds.visible_stop -. bounds.visible_start)
           | _ -> ());
        visit id row height
      end in
    let visit_chunk (chunk : Outliner_projection.body_chunk) =
      let correction = Option.value (Hashtbl.find_opt corrections chunk.id) ~default:0. in
      let estimated =
        match Chunk_heights.find_opt chunk_estimates chunk with
        | Some sum -> sum
        | None ->
            let sum = Array.fold_left (fun acc row -> acc +. estimate_height row) 0. chunk.entries in
            Chunk_heights.add chunk_estimates chunk sum;
            sum
      in
      let height = estimated +. correction in
      let first = offsets.offset in
      let last = first +. height in
      if (first >= !limit || last <= keep_start)
         && not (Hashtbl.mem required_chunks chunk.id) then begin
        offsets.offset <- last;
        offsets.gap <- offsets.gap +. height
      end else
        Array.iter (fun row -> visit_boundary row (key row)) chunk.entries in
    List.iter (fun (section : Outliner_projection.projected_section) ->
      visit_boundary section.heading section.heading_key;
      List.iter visit_chunk section.body;
      visit_boundary section.footer section.footer_key) projection.sections;
    flush_gap ();
    List.rev !reversed in
  let rows = own (Signal.map2 (fun rows bounds -> rows, bounds) source (Signal.value bounds)) in
  let pins = own (Signal.map2 (fun active target -> active, target)
    active_key (Signal.value requested)) in
  let same_entry a b = match a,b with
    | Window_row a, Window_row b -> a == b
    | Window_preview (a,x), Window_preview (b,y) -> a == b && x=y
    | Window_gap (a,x), Window_gap (b,y) -> a=b && x=y
    | _ -> false in
  let entries = own (Signal.cutoff (List.equal same_entry) (own (Signal.map2 layout rows pins))) in
  let node = Lui_elements.mount ctx ?parent (column
    [ (Lui_elements.custom (fun ctx parent ->
        let node = Option.get parent in
        let entry_key = function
          | Window_row item -> `Row (key item, pending_body item)
          | Window_preview (item, _) when page_previews -> `Page_preview (key item)
          | Window_preview (item, height) -> `Preview (key item, height)
          | Window_gap (index,_) -> `Gap index in
        ignore (Lui_dynamic.keyed ctx node entries entry_key compare
          (fun row_ctx entry -> match Signal.get entry with
           | Window_gap (index, _) ->
               let height = Signal.map (function
                 | Window_gap (_, size) -> Lui_protocol.StringValue (string_of_float size)
                 | Window_row _ | Window_preview _ -> invalid_arg "Outline gap changed kind") entry in
               Lui_elements.mount row_ctx (Logseq_el.el ~key:("outline-gap-" ^ string_of_int index)
                 ~ext_prop_signals:["height", height] [])
           | Window_preview (item, height) ->
               let root = Lui_elements.mount row_ctx (preview_row item height) in
               if page_previews then begin
                 let id = key item in
                 Hashtbl.replace previews id (Signal.get entry, root);
                 Signal.on_dispose row_ctx.ui_scope (fun () -> Hashtbl.remove previews id)
               end;
               root
           | Window_row first ->
               let id = key first in
               let content = Signal.own_signal row_ctx.Lui_ui.ui_scope
                 (Signal.map (function Window_row item -> item
                   | Window_gap _ | Window_preview _ -> invalid_arg "Outline row changed kind") entry) in
               let root = Lui_elements.mount row_ctx
                   (mount ~measured:(Hashtbl.find_opt measured id) content) in
               let row = { node = root; entry; pending_body = pending_body first; laid_out = false } in
               Hashtbl.replace mounted id row;
               Signal.on_dispose row_ctx.ui_scope (fun () ->
                 match Hashtbl.find_opt mounted id with
                 | Some current when current == row -> Hashtbl.remove mounted id
                 | _ -> ());
               root));
        node)) ]) in
  let contains id = Outliner_projection.contains (Signal.get source) id in
  let measured_width = ref 0. in
  let previous_viewport_start = ref 0. in
  (* The pane owns its outline independently of the active route. Use
     projected rows, since the next sibling may still be a virtual gap. *)
  let page_body () =
    match (Signal.get source).sections with
    | [section] when not journals -> section.body
    | _ -> [] in
  let outline_edge id =
    match page_body () with
    | first :: rest ->
        if key first.entries.(0) = id then Some `Start
        else
          let tail = (List.fold_left (fun _ chunk -> chunk) first rest).entries in
          if key tail.(Array.length tail - 1) = id then Some `End else None
    | _ -> None in
  (* Selection and pre-focus navigation follow the first line. Revealing the entire row would
     scroll past an already visible bullet on tall blocks and queries. *)
  let reveal_node id row =
    let node = canonical row.node in
    match Outliner_projection.row_for_key (Signal.get source) id with
    | Some (Block {block = {block_uuid = Some uuid; _}; _}) when Editor_state.is_selected uuid || page_body () <> [] ->
        let root = Js.Json.JObject ["node-id", Js.Json.JNumber (float node)] in
        Option.bind (Dom_ext.query_selector root ".block-control-wrap") Dom_ext.node_id_of
        |> Option.value ~default:node
    | _ -> node in
  on_window_target ctx (fun id ->
    match Hashtbl.find_opt mounted id with
    | Some row when row.laid_out ->
        if Signal.get_state requested <> None then Signal.set requested None;
        let node = reveal_node id row in
        Dom_ext.el_scroll_into_view ?edge:(outline_edge id)
          (Js.Json.JObject ["node-id", Js.Json.JNumber (float node)]);
        true
    | _ when contains id ->
        Signal.set requested (Some id);
        Runtime.flush ();
        true
    | _ -> false);
  (* Layout passes between wheel events are not scroll stops. Avoid
     remounting editors between consecutive events in the same burst. *)
  let settle_timer = ref None in
  let cancel_settle () =
    Option.iter Ui_services.timers_clear_timeout !settle_timer;
    settle_timer := None in
  Signal.on_dispose ctx.ui_scope cancel_settle;
  let settle () =
    settle_timer := None;
    let previous = Signal.get_state bounds in
    if previous.motion = Fling && not !exporting then
      Signal.set bounds {previous with motion = Settling;
                                      revision = previous.revision + 1} in
  let update ~rect_of ~height ~top ~pinned ~reveal ~anchor ~at_end ~fast =
    (* A scroll request can arrive while its row exists only as a gap.
       Finish the reveal after the pinned row has a real layout box. *)
    let request = Signal.get_state requested in
    let request_finished = match request with
      | None -> false
      | Some id ->
          (match Hashtbl.find_opt mounted id with
           | Some row ->
               let node = canonical row.node in
               (match rect_of node with
                | Some (_,w,h) when w>0. && h>0. -> reveal (reveal_node id row, outline_edge id); true
                | _ -> false)
           | None -> not (contains id)) in
    if request_finished then Signal.set requested None;
    let bounds_changed = match rect_of (canonical node) with
      | None -> false
      | Some (y,width,list_height) when width > 0. ->
          let previous = Signal.get_state bounds in
          let previous_width = !measured_width in
          let width_changed = width <> previous_width in
          let invalidate_width = width_changed && previous_width <> 0. in
          if width_changed then measured_width := width;
          if invalidate_width then begin
            Hashtbl.clear measured;
            measured_projection := None
          end;
          let changed = ref invalidate_width and pinned_keys = ref [] in
          let first_visible = ref None in
          let measure id node row =
            match rect_of node with
            | Some (row_y,w,h) when w>0. && Float.is_finite h && h>=0. ->
                Option.iter (fun r -> r.laid_out <- h > 0.) row;
                if h>0. && row_y +. h > top && row_y < height
                   && Option.for_all (fun (y, _) -> row_y < y) !first_visible then
                  first_visible := Some (row_y, node);
                (* A resize first drops every offscreen measurement. Rows
                   still mounted have just been laid out at the current width,
                   so their fresh heights may be kept in the same pass. *)
                (match Hashtbl.find_opt measured id with
                 | Some previous_height when previous_height = h -> ()
                 | previous_value ->
                     Hashtbl.replace measured id h;
                     let projection = Signal.get source in
                     (match Outliner_projection.indexed_row projection id with
                      | None -> ()
                      | Some {row; chunk} ->
                          let before = match previous_value with
                            | Some h -> h
                            | None -> estimate_height row in
                          if h <> before then begin
                            changed := true;
                            if measurements_current projection then
                              Option.iter (fun key -> add_correction key (h -. before)) chunk
                          end))
            | _ -> Option.iter (fun r -> r.laid_out <- false) row in
          Hashtbl.iter (fun id row ->
            let node = canonical row.node in
            if pinned node then pinned_keys := id :: !pinned_keys;
            if not row.pending_body then measure id node (Some row)) mounted;
          (* Flowing page previews wrap at the real column width. Feed their
             heights into the same chunk corrections as interactive rows. *)
          Hashtbl.iter (fun id (_, node) -> measure id (canonical node) None) previews;
          (* Keep a preload band on both sides. Scroll translation is
             applied at paint time, so rows already inside the window
             stay correctly positioned as the viewport moves — the
             window only needs republishing when the viewport has
             consumed half of either band. Republishing on every few
             pixels of scroll (the old 4px shift check) re-laid out and
             re-emitted the window every frame: the store journal churn
             invalidated the retained fragments around the list and
             scene rebuild saturated the main thread — fast scrolling
             painted white. The frame reports logical coordinates. *)
          let margin = Float.max 160. (height *. 0.4) in
          let viewport_visible_start = max 0. (top -. y) in
          let movement = viewport_visible_start -. !previous_viewport_start in
          (* A fling can cross an entire viewport between frames. Keep
             just over the renewal threshold on either side for these
             jumps, so the next layout can settle without remounting. *)
          let half = margin *. 0.5 in
          (* Small steps on uniform pages can keep their rows interactive.
             Once a fling starts, let the host end the burst on its idle timer. *)
          let fast = fast && (not page_previews || previous.motion = Fling
            || !prepared_stop > previous.stop
            || fast_step ~distance:(Float.abs movement) ~height ~clipped:at_end ~previous:false) in
          let preload =
            if fast && page_previews then
              (* Small steps can amortize a window update over half a band.
                 Larger steps renew every frame. Bound work after a jump. *)
              if Float.abs movement < half then margin
              else Float.min margin (Float.max (margin *. 0.75) (Float.abs movement))
            else if page_previews && movement <> 0. && previous.motion = Steady then
              Float.min margin (half +. estimate_block_height *. 3.)
            else if Float.abs movement >= height *. 0.5 then margin *. 0.625
            else margin in
          let ahead =
            if fast && not page_previews then
              Float.max (-1.5 *. height) (Float.min (1.5 *. height) (movement *. 1.5))
            else 0. in
          let trail = if fast && not page_previews then half else preload in
          let start = max 0. (-. y -. (if movement > 0. then trail else preload) +. Float.min 0. ahead)
          and stop = max 0. (height -. y +. (if movement < 0. then trail else preload) +. Float.max 0. ahead) in
          let visible_stop = max 0. (height -. y) in
          let pinned = List.sort String.compare !pinned_keys in
          let band_consumed =
            Option.exists (fun edge -> viewport_visible_start < edge) !pending_above
            || Option.exists (fun edge -> viewport_visible_start >= edge) !pending_end
            || (previous.start > 0. && (viewport_visible_start -. previous.start) < half)
            || (previous.stop > 0. && (previous.stop -. visible_stop) < half)
            || (stop > 0. && previous.stop = 0.)
            || viewport_visible_start < previous.start
            || visible_stop > previous.stop
            || (stop = 0. && previous.stop > 0.) in
          if journals && fast && movement <> 0. then begin
            cancel_settle ();
            settle_timer := Some (Ui_services.timers_timeout settle 120)
          end;
          let fast = fast || Option.is_some !settle_timer in
          let motion =
            advance previous.motion ~fast ~pending:(!mount_debt || Option.is_some !pending_end) in
          let measurement_changed =
            invalidate_width || (!changed && motion <> Fling) in
          let needs_mount_debt = !mount_debt && motion <> Fling in
          (* Retire trailing rows in half-screen batches while crossing the
             prepared area, before the next batch of new rows is needed. *)
          let use_prepared = page_previews && motion = Fling && movement > 0.
            && not invalidate_width && !prepared_stop > stop in
          let bounds_changed =
            (page_previews && previous.revision = 0)
            || motion <> previous.motion || measurement_changed || pinned <> previous.pinned
            || band_consumed || needs_mount_debt
            || (use_prepared && movement > half && start -. previous.start > height *. 0.5) in
          (* The first jump into a trailing gap may leave no row on screen.
             Anchor the list itself for that measurement and compute preload
             from the whole jump once the final height is known. *)
          let can_anchor = y < top && not invalidate_width && request = None && not !exporting in
          if at_end && can_anchor && bounds_changed
             && List.fold_left (fun _ -> function Window_gap _ -> true | _ -> false)
                  false (Signal.get entries)
          then anchor (`End (canonical node))
          else begin
            previous_viewport_start := viewport_visible_start;
            if can_anchor then Option.iter (fun (_, row) -> anchor (`Row row)) !first_visible
          end;
          if Sys.getenv_opt "LOGSEQ_DEBUG_WINDOW" <> None then
            Printf.eprintf "[wev] t=%.2f y=%.0f consumed=%b changed=%b rev=%d\n%!"
              (Unix.gettimeofday ()) y band_consumed !changed previous.revision;
          if bounds_changed then begin
            let start, stop =
              (* Fill the viewport before the leading preload band. Its first
                 real row then anchors later measurements above the viewport. *)
              if use_prepared then start, !prepared_stop
              else if motion = Settling && not journals then viewport_visible_start, stop
              else if band_consumed || previous.motion <> motion then start, stop
              else previous.start, previous.stop in
            Signal.set bounds {start; stop; visible_start=viewport_visible_start; visible_stop;
                               motion; pinned; revision=previous.revision + 1};
            if Sys.getenv_opt "LOGSEQ_DEBUG_WINDOW" <> None then
              Printf.eprintf "[win] t=%.2f rev=%d start=%.0f stop=%.0f vstart=%.0f vstop=%.0f y=%.0f h=%.0f mounted=%d\n%!"
                (Unix.gettimeofday ()) (previous.revision + 1) start stop viewport_visible_start visible_stop y list_height (Hashtbl.length mounted)
          end;
          let bottom = y +. list_height in
          let new_end = match !last_page_request with
            | None -> true
            | Some (previous_height, previous_bottom) ->
                list_height <> previous_height || bottom > previous_bottom in
          (* A fast wheel burst can cross the next couple of screens while
             the next journals are loading. Request them before the scroller
             reaches the temporary end of the current batch. *)
          if bottom < height +. Float.max 768. (height *. 2.) && new_end then begin
            last_page_request := Some (list_height, bottom);
            on_end ()
          end;
          bounds_changed
      | Some _ -> false in
    request_finished || bounds_changed in
  let export_begin () =
    if not !exporting then begin
      exporting := true;
      saved_bounds := Some (Signal.get_state bounds);
      let previous = Signal.get_state bounds in
      Signal.set bounds
        { previous with motion = Steady; start = 0.; stop = 1e12; visible_stop = 1e12
        ; revision = previous.revision + 1 }
    end
  in
  let export_end () =
    if !exporting then begin
      exporting := false;
      match !saved_bounds with
      | Some previous ->
          saved_bounds := None;
          Signal.set bounds { previous with revision = previous.revision + 1 }
      | None -> ()
    end
  in
  let mounted_target ~scope uuid =
    Option.bind (Outliner_projection.key_for_uuid (Signal.get source) ~scope ~uuid)
      (fun id -> Option.map (reveal_node id) (Hashtbl.find_opt mounted id)) in
  let promote hit =
    match Hashtbl.fold (fun id (_, root) found ->
      if found = None && hit (canonical root) then Some id else found) previews None with
    | None -> false
    | Some id ->
        let previous = Signal.get_state bounds in
        Signal.set bounds {previous with pinned=id :: previous.pinned};
        true in
  let uncovered ~top ~height ~y =
    page_previews && not !exporting &&
    let window = Signal.get_state bounds in
    ((top -. y < window.start && window.start > 0.) || height -. y > !prepared_stop) in
  let view = {mounted_target; uncovered; root=(fun () -> canonical node); promote; update; export_begin; export_end} in
  windows := view :: !windows;
  Signal.on_dispose ctx.ui_scope (fun () ->
    windows := List.filter (fun registered -> registered != view) !windows);
  node)

let export_windows_begin () =
  Virt_list.set_exporting true;
  List.iter (fun view -> view.export_begin ()) !windows

let export_windows_end () =
  Virt_list.set_exporting false;
  List.iter (fun view -> view.export_end ()) !windows

let main_rows ?can_preview_page ?can_preview_journal ?can_preview_measured ~preview:preview_row ~mount ~estimate_height ~estimate_block_height ~active_key ~on_scroll_target
    ~on_window_target ~on_end source : t =
 Lui_elements.custom (fun ctx parent ->
  if !windowed_rows_enabled then
    Lui_elements.mount ctx ?parent (window_rows ?can_preview_page ?can_preview_journal ?can_preview_measured ~preview_row ~mount ~estimate_height ~estimate_block_height
      ~active_key ~on_window_target ~on_end source)
  else
    let rows = D.own ctx (Signal.map Outliner_projection.rows source) in
    Lui_elements.mount ctx ?parent (lazy_rows ~key:Outliner_projection.key ~cmp:String.compare ~mount:(mount ~measured:None) ~initial_rows:16 ~active_key:(Some active_key)
      ~estimate_height ~on_scroll_target ~on_end rows))
