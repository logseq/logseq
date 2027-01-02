(* Pane content loading — resolves layout payloads to documents and caches
   them per pane.

   This module sits ABOVE layout_state (pure tree owner). Subscribes to the
   layout signal to load documents mounted in independent pane scopes,
   and bumps the generation signal when async loads land. *)

open Promise_ext
module L = Layout_model

type pane_cache_key = int (* leaf_id *)

let items : (pane_cache_key, Pane_document.t) Hashtbl.t = Hashtbl.create 8

let find_item leaf_id = Hashtbl.find_opt items leaf_id

(* ---------- per-leaf reactive block sources ----------
   Each leaf owns a registered outliner block source whose publish path
   writes back into a per-leaf signal the pane view reads. *)
type leaf_source =
  { repo : string
  ; blocks : Model.block list ref
  ; state : Model.block list Signal.state
  ; unregister : unit -> unit
  }

let leaf_sources : (pane_cache_key, leaf_source) Hashtbl.t = Hashtbl.create 8
let scheduler_ref : Signal.scheduler option ref = ref None

let blocks_signal leaf_id =
  match Hashtbl.find_opt leaf_sources leaf_id with
  | Some src -> Some (Signal.value src.state)
  | None -> None

let publish_leaf_blocks leaf_id src next =
  src.blocks := next;
  (match Hashtbl.find_opt items leaf_id with
   | Some it ->
       Hashtbl.replace items leaf_id
         { it with
           Pane_document.blocks = next
         ; page = { it.page with Model.page_blocks = next }
         }
   | None -> ());
  Runtime.signal_set src.state next

let ensure_leaf_source leaf_id ~repo (it : Pane_document.t) =
  match Hashtbl.find_opt leaf_sources leaf_id with
  | Some src when src.repo = repo ->
      (* a refresh landed new blocks: keep optimistic local edits *)
      publish_leaf_blocks leaf_id src (Model.merge_blocks !(src.blocks) it.Pane_document.blocks)
  | _ ->
      (match Hashtbl.find_opt leaf_sources leaf_id with
       | Some old -> old.unregister ()
       | None -> ());
      match !scheduler_ref with
      | None -> ()
      | Some scheduler ->
          let blocks = ref it.Pane_document.blocks in
          let state = Signal.state scheduler it.Pane_document.blocks in
          let focused_root =
            match it.Pane_document.kind with
            | Block -> it.uuid
            | Page -> None
          in
          let scope = Layout_state.editing_scope leaf_id in
          let page_is_library =
            it.page.page_is_library in
          let unregister =
            Editor_state.register_block_source ~page_is_library ~scope ~kind:Editor_state.Outliner
              ?focused_root ~sync_committed_titles:true
              ~publish_blocks:(fun next ->
                match Hashtbl.find_opt leaf_sources leaf_id with
                | Some current -> publish_leaf_blocks leaf_id current
                    (if page_is_library then Decode.pages_only next else next)
                | None -> ())
              (fun () ->
                if Runtime.repo () = repo then !blocks else [])
          in
          let src = { repo; blocks; state; unregister } in
          Hashtbl.replace leaf_sources leaf_id src

let drop_leaf_source leaf_id =
  match Hashtbl.find_opt leaf_sources leaf_id with
  | Some src ->
      src.unregister ();
      Hashtbl.remove leaf_sources leaf_id
  | None -> ()

let item_of_payload repo payload : Pane_document.t option Js.Promise.t =
  match payload with
  | L.Page name | L.Anchored_page (name, _) -> Pane_document.load repo name
  | L.Block uuid -> Pane_document.load_block repo uuid
  | L.Home ->
      let* page = Runtime.invoke2 "thread-api/get-journal-page-by-day" (Wire.String repo)
          (Wire.Int (Dates.today_journal_day ())) in
      (match Wire.map_get_uuid page "block/uuid" with
       | Some uuid -> Pane_document.load_page repo uuid
       | None -> Js.Promise.resolve None)
  | L.Pdf _ | L.Screen _ | L.File _ | L.Plugin _ | L.Browser _ | L.Terminal _ ->
      Js.Promise.resolve None

(* Each mounted document owns its request. Removing the entry invalidates
   late results even if a graph reuses the same leaf id and payload. *)
type load_state = Idle | Loading_item | Refresh_pending
type document =
  { repo : string
  ; payload : L.payload
  ; mutable state : load_state
  ; mutable pending_rows : (Model.block list * Model.block list) option
  }

let documents : (L.id, document) Hashtbl.t = Hashtbl.create 8

let is_loading id =
  Option.exists (fun doc -> doc.state <> Idle) (Hashtbl.find_opt documents id)

let remove id =
  drop_leaf_source id;
  Hashtbl.remove documents id;
  Hashtbl.remove items id

(* Documents resolved ahead of the layout change that shows them. *)
let prepared : (string * L.payload, Pane_document.t) Hashtbl.t = Hashtbl.create 2

let edit_new_row st id uuid =
  Layout_state.edit_when_shown := None;
  ignore (Ui_services.timers_timeout (fun () ->
    if Hashtbl.mem documents id
       && Layout_state.main_leaf_id (Runtime.signal_get st.Layout_state.layout) = id then
      Editor_actions.enter_edit ~scope:(Layout_state.editing_scope id) uuid 0) 0)

let install st id (doc : document) (it : Pane_document.t) =
  (* The pane ID survives navigation. Expand only this occurrence so
     unregistering its block source restores the containing page's fold. *)
  (match it.kind, it.uuid with
   | Block, Some uuid when not (Hashtbl.mem items id) ->
       let expand = Editor_state.expand_occurrence_transform ~scope:(Layout_state.editing_scope id) uuid in
       if Editor_state.ready () then Editor_state.set expand else Editor_state.defer_init expand
   | _ -> ());
  Hashtbl.replace items id it;
  ensure_leaf_source id ~repo:doc.repo it;
  match doc.payload, !Layout_state.edit_when_shown with
  | L.Page uuid, Some target when uuid = target -> edit_new_row st id uuid
  | _ -> ()

let rec load st id doc =
  let current () =
    st.Layout_state.repo = Some doc.repo &&
    Option.exists ((==) doc) (Hashtbl.find_opt documents id) in
  let finish () =
    let pending = doc.state = Refresh_pending in
    doc.state <- Idle;
    Runtime.signal_set st.Layout_state.gen (Runtime.signal_get st.gen + 1);
    if pending && current () then load st id doc in
  doc.state <- Loading_item;
  let previous = find_item id in
  ignore
    ((let* result =
        match previous with
        | None -> item_of_payload doc.repo doc.payload
        | Some it ->
            let* fresh = Pane_document.refresh doc.repo it in
            Js.Promise.resolve (Some fresh)
      in
      if current () then begin
        (* A local edit can replace this snapshot while the read is in
           flight. Let the pending read reconcile it without rewinding. *)
        if doc.state <> Refresh_pending || Option.equal (==) previous (find_item id) then
          Option.iter (install st id doc) result;
        finish ();
        if previous = None then Layout_state.pane_loaded st id
      end;
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
       if current () then begin
         Ui_services.log_error ("Split pane load failed", error);
         finish ()
       end;
       Js.Promise.resolve ()))

let refresh st id doc =
  match doc.state with
  | Idle -> load st id doc
  | Loading_item | Refresh_pending -> doc.state <- Refresh_pending

(* Deltas can omit the page lookup and reaction load flag on either
   side. Compare all known values, reaction data and child order. *)
let rec same_outline_row (base : Model.block) (pane : Model.block) =
  let compatible a b = a = None || b = None || a = b in
  base == pane ||
  (compatible base.block_page_name pane.block_page_name &&
   compatible base.block_page_uuid pane.block_page_uuid &&
   { base with
     block_page_name = pane.block_page_name
   ; block_page_uuid = pane.block_page_uuid
   ; block_reactions_loaded = pane.block_reactions_loaded
   ; block_children = pane.block_children
   } = pane && List.equal same_outline_row base.block_children pane.block_children)

let publish_rows id doc src blocks =
  if doc.state <> Idle then doc.state <- Refresh_pending;
  publish_leaf_blocks id src (Model.merge_blocks !(src.blocks) blocks)

(* A full read may have already delivered the edit, or a newer remote
   change. Only reuse rows when the previous outline still matches. *)
let update_rows st id doc src ~base blocks =
  if List.equal same_outline_row base !(src.blocks) then
    publish_rows id doc src blocks
  else if List.equal same_outline_row blocks !(src.blocks) then begin
    (* A title save can update the pane before its delta arrives. Protect
       that snapshot from an older read even though it already matches. *)
    if doc.state <> Idle then publish_rows id doc src !(src.blocks)
  end else refresh st id doc

(* Keep one pending update per mounted document. Removing the document
   drops the work, even if the same pane ID is reused before paint. *)
let publish_pane_blocks st =
  let scheduled = ref false in
  let flush () =
    scheduled := false;
    Runtime.publish_together (fun () ->
      Hashtbl.iter (fun id doc ->
        match doc.pending_rows, Hashtbl.find_opt leaf_sources id with
        | Some (base, blocks), Some src when src.repo = Runtime.repo () ->
            doc.pending_rows <- None;
            update_rows st id doc src ~base blocks
        | _ -> ()) documents) in
  fun ~base:(page_before : Model.page) (page : Model.page) ->
    let focused = (L.active (Runtime.signal_get st.Layout_state.layout)).focus in
    let base = page_before.page_blocks and blocks = page.page_blocks in
    Hashtbl.iter (fun id doc ->
      match page.page_uuid, find_item id, Hashtbl.find_opt leaf_sources id with
      | Some uuid, Some it, Some src when it.uuid = Some uuid && src.repo = Runtime.repo () ->
          if id = focused then begin
            doc.pending_rows <- None;
            update_rows st id doc src ~base blocks
          end else begin
            let start = match doc.pending_rows with
              | Some (start, previous) when previous == base -> start
              | _ -> base in
            doc.pending_rows <- Some (start, blocks);
            if not !scheduled then begin
              scheduled := true;
              Ui_services.after_paint flush
            end
          end
      | _ -> ()) documents

let independent = function
  | L.Plugin _ | L.Browser _ | L.Terminal _ -> true
  | L.Page "Recycle" | L.Page "Library" -> false
  | L.Page _ | L.Anchored_page _ | L.Block _ | L.Screen All_pages -> true
  | _ -> false

let ensure_loads st layout =
  let workspace = L.active layout in
  let main = Layout_state.main_leaf_id layout in
  let visible =
    if not (L.tiled workspace) then []
    else List.filter (fun (leaf : L.leaf) ->
      not (Core_plugins.owns_pane leaf.payload) &&
      leaf.payload <> L.Screen All_pages && leaf.payload <> L.Home &&
      (leaf.leaf_id <> main || independent leaf.payload)) (L.workspace_leaves workspace) in
  let leaves = visible @ List.map (fun (f : L.floating) -> f.flo_leaf) workspace.floating in
  Hashtbl.iter (fun id doc ->
    if st.Layout_state.repo <> Some doc.repo ||
       not (List.exists (fun (leaf : L.leaf) ->
         leaf.leaf_id = id && leaf.payload = doc.payload) leaves)
    then remove id) (Hashtbl.copy documents);
  Option.iter (fun repo ->
    List.iter (fun (leaf : L.leaf) ->
      let id = leaf.leaf_id in
      if not (Hashtbl.mem documents id) then begin
        let doc = { repo; payload = leaf.payload; state = Idle; pending_rows = None } in
        Hashtbl.add documents id doc;
        match Hashtbl.find_opt prepared (repo, leaf.payload) with
        | Some it -> install st id doc it
        | None -> load st id doc
      end) leaves) st.repo

(* Resolve the pages a split is about to show. A slow one falls back to
   the ordinary loading state so the command never feels stuck. *)
let prepare st layout ready =
  match st.Layout_state.repo with
  | Some repo when L.tiled (L.active layout) ->
      let missing = List.filter (fun (leaf : L.leaf) ->
        independent leaf.payload && not (Core_plugins.owns_pane leaf.payload)
        && leaf.payload <> L.Screen All_pages
        && not (Hashtbl.mem documents leaf.leaf_id)) (L.all_leaves layout) in
      if missing = [] then ready ()
      else begin
        let pending = ref true in
        let go () = if !pending then begin
          pending := false;
          Runtime.publish_together ready;
          Hashtbl.reset prepared
        end in
        ignore (Ui_services.timers_timeout go 200);
        let resolve (leaf : L.leaf) =
          item_of_payload repo leaf.payload
          |> Js.Promise.then_ (fun item ->
            if !pending then Option.iter (Hashtbl.replace prepared (repo, leaf.payload)) item;
            Js.Promise.resolve ())
          |> Js.Promise.catch (fun error ->
            Ui_services.log_error ("Split pane load failed", error);
            Js.Promise.resolve ()) in
        ignore (Js.Promise.all (Array.of_list (List.map resolve missing))
          |> Js.Promise.then_ (fun _ -> go (); Js.Promise.resolve ()))
      end
  | _ -> ready ()

(* A keyboard pane switch suspends the caret, not the editable buffer.
   Reopen against the current block so edits from other panes are visible. *)
let keyboard_focus st positions offset =
  let leaving_displayed = Layout_state.shows st (Runtime.route ()) in
  let switch ~source ~target ~navigating =
    let layout = Runtime.signal_get st.Layout_state.layout in
    let document id =
      Layout_state.workspace_token (), Option.map (fun (leaf : L.leaf) -> leaf.payload)
        (L.find_leaf_in layout id) in
    (match Editor_state.editing () with
     | Some e when Editor_state.selection_owner_scope e.scope = Layout_state.editing_scope source
                   && not (Editor_state.is_draft e) ->
         let caret = Editor_actions.committed_caret e in
         Hashtbl.replace positions source (document source, e.scope, e.uuid, caret);
         Editor_actions.flush_edit ()
     (* A second shortcut can cancel a navigation before its editor opens. *)
     | None when not leaving_displayed -> ()
     | _ -> Hashtbl.remove positions source);
    match Hashtbl.find_opt positions target with
    | Some (owner, scope, uuid, caret) when owner = document target ->
        Editor_actions.edit_after_navigation ~scope ~caret uuid;
        (* Identical URLs produce no hash event. Use the same save barrier
           and authoritative document load as a normal pane change. *)
        if not navigating then Router.resolve ~record_history:false ();
        true
    | _ -> false in
  Layout_state.focus_pane_offset st offset ~switch

let subscription = ref None

let init st =
  match !subscription with
  | Some (owner, _) when owner == st -> ()
  | previous ->
      Option.iter (fun (_, dispose) -> dispose ()) previous;
      Layout_state.prepare := prepare st;
      let positions = Hashtbl.create 4 in
      Cmdk_state.pane_focus_hook := keyboard_focus st positions;
      Outliner_ops.publish_pane_blocks_hook := publish_pane_blocks st;
      let layout = Signal.value st.Layout_state.layout in
      scheduler_ref := Some (Signal.signal_owner layout);
      let sync_panes () =
        let panes = lazy (
          let model = Signal.get layout in
          let collect visible (l : L.leaf) = match l.payload with
            | L.Plugin ("logseq.sdk-pane", Some key) -> Some (key, l.leaf_id, visible)
            | _ -> None in
          List.concat_map (fun (w : L.workspace) ->
            let active = w.ws_id = model.active_ws in
            List.filter_map (collect active) (L.leaves w.root) @
            List.filter_map (fun m -> collect false m.L.pane) w.minimized @
            List.filter_map (fun f -> collect active f.L.flo_leaf) w.floating) model.workspaces) in
        Plugin_host.sync_panes ~repo:st.repo panes in
      let changes = Signal.subscribe ~emit_initial:true layout (fun model ->
        if Hashtbl.length positions > 0 then
          Hashtbl.filter_map_inplace (fun id position ->
            if Option.is_some (L.find_leaf_in model id) then Some position else None) positions;
        ensure_loads st model;
        Plugin_host.workspace_changed ();
        sync_panes ()) in
      let titles = Signal.subscribe (Signal.value st.gen) (fun _ -> Plugin_host.workspace_changed ()) in
      let plugins = Signal.subscribe (Plugin_host.dirty_value (Signal.signal_owner layout))
        (fun _ -> sync_panes ()) in
      let sync = Runtime.on_sync (fun affected ->
        if Hashtbl.length documents > 0 then
        let hits = Pane_document.affected_by affected in
        Hashtbl.iter (fun id doc ->
          (* Before the first response we do not know the watched subtree.
             Coalesce broadcasts during a request into one subsequent read. *)
          if Option.fold ~none:(doc.state <> Idle) ~some:hits (find_item id) then
            refresh st id doc)
          documents) in
      subscription := Some (st, fun () ->
        Signal.dispose_subscription plugins;
        Signal.dispose_subscription titles;
        Signal.dispose_subscription changes;
        Runtime.off_sync sync;
        Hashtbl.iter (fun id _ -> remove id) (Hashtbl.copy documents))

type mounted = Route | Loading | Pane of L.leaf * Pane_document.t option

let document ctx st id =
  Signal.own_signal ctx.Lui_ui.ui_scope
    (Signal.map2 (fun layout _gen ->
      Option.map (fun (leaf : L.leaf) ->
        (* A provider can frame a single page. Untiled documents still
           belong to the route and have no independent pane subscription. *)
        if not (L.tiled (L.active layout)) && not (Core_plugins.owns_pane leaf.payload) then Route
        else if (match leaf.payload with L.Home | L.Plugin _ -> true | p -> Core_plugins.owns_pane p) then Pane (leaf, None)
        else if Layout_state.route_target layout = Some id && not (independent leaf.payload) then Route
        else match find_item id with
          | None when is_loading id -> Loading
          | item -> Pane (leaf, item)) (L.find_leaf_in layout id))
      (Signal.value st.Layout_state.layout) (Signal.value st.gen))

let same_document =
  Option.equal (fun a b -> match a, b with
    | Route, Route | Loading, Loading -> true
    | Pane ({ payload = L.Browser _; _ }, _), Pane ({ payload = L.Browser _; _ }, _) -> true
    | Pane (a, item), Pane (b, item') -> a.payload = b.payload && Option.equal Pane_document.same_frame item item'
    | _ -> false)
