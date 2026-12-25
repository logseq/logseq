(* Pane content loading — resolves layout payloads to sidebar-style
   items through the loaders in Sidebar_state and caches them per pane.

   This module sits ABOVE both layout_state (pure tree owner) and
   sidebar_state (loaders); neither may depend back. Subscribes to the
   layout signal to load documents mounted in independent pane scopes,
   and bumps the generation signal when async loads land. *)

open Promise_ext
module L = Layout_model

type pane_cache_key = int (* leaf_id *)

let items : (pane_cache_key, Sidebar_state.item) Hashtbl.t = Hashtbl.create 8

let find_item leaf_id = Hashtbl.find_opt items leaf_id

let pane_scope = Layout_state.pane_scope

(* ---------- per-leaf reactive block sources ----------
   natively-mapped pane/strip items never enter the legacy sidebar items
   list, so the reactive blocks derivation that list provides cannot
   see them. Each leaf instead owns the same machinery sidebar_state
   gives legacy items: a registered outliner block source whose publish
   path writes back into a per-leaf signal the pane view reads. Without
   this the strip card renders its properties/linked references but an
   empty document tree, and edits neither write nor propagate. *)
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
           Sidebar_state.blocks = next
         ; page =
             Option.map
               (fun page -> { page with Model.page_blocks = next })
               it.Sidebar_state.page
         }
   | None -> ());
  Runtime.signal_set src.state next

let ensure_leaf_source leaf_id ~repo (it : Sidebar_state.item) =
  match Hashtbl.find_opt leaf_sources leaf_id with
  | Some src when src.repo = repo ->
      (* a refresh landed new blocks: keep optimistic local edits the
         same way sidebar_state's refresh merge does *)
      publish_leaf_blocks leaf_id src (Model.merge_blocks !(src.blocks) it.Sidebar_state.blocks)
  | _ ->
      (match Hashtbl.find_opt leaf_sources leaf_id with
       | Some old -> old.unregister ()
       | None -> ());
      match !scheduler_ref with
      | None -> ()
      | Some scheduler ->
          let blocks = ref it.Sidebar_state.blocks in
          let state = Signal.state scheduler it.Sidebar_state.blocks in
          let focused_root =
            match it.Sidebar_state.kind with
            | "block" | "block-ref" -> it.Sidebar_state.uuid
            | _ -> None
          in
          (* the view derives its editing scope from the rekeyed item
             through Sidebar_state.item_scope ("sidebar-pane-N") — the
             source must register under the same scope or edits, collapse
             keys and selection lookup in the pane find nothing *)
          let scope = Sidebar_state.item_scope it in
          let unregister =
            Editor_state.register_block_source ~scope ~kind:Editor_state.Outliner
              ?focused_root ~sync_committed_titles:true
              ~publish_blocks:(fun next ->
                match Hashtbl.find_opt leaf_sources leaf_id with
                | Some current -> publish_leaf_blocks leaf_id current next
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

let rekey_item leaf_id (it : Sidebar_state.item) =
  { it with Sidebar_state.key = pane_scope leaf_id }

let item_of_payload repo payload : Sidebar_state.item option Js.Promise.t =
  match payload with
  | L.Page name | L.Anchored_page (name, _) ->
      if not (Wire.is_canonical_uuid_string name) then Sidebar_state.page_item_of_ref repo name
      else
        let* ent = Sidebar_state.pull_entity repo name in
        (match ent with
         | Wire.Map _ when not (Sidebar_state.is_page_entity ent) ->
             Sidebar_state.block_item_of_uuid repo name
         | _ -> Sidebar_state.page_item_of_ref repo name)
  | L.Block uuid -> Sidebar_state.block_item_of_uuid repo uuid
  | L.Contents -> Sidebar_state.contents_item repo
  | L.Help -> (
      match Sidebar_state.static_item "help" "help" (I18n.t "nav/help") with
      | Some it -> Js.Promise.resolve (Some it)
      | None -> Js.Promise.resolve None)
  | L.Search q ->
      Js.Promise.resolve
        (Some
           {
             Sidebar_state.key = "search-" ^ q;
             kind = "search";
             uuid = None;
             title = q;
             icon = Some (Node_icon.tabler ~color:"gray" "search");
             breadcrumb = []; breadcrumb_watch = ([], false);
             blocks = [];
             linked_refs = [];
             page = None;
             props_collapsed = true;
             collapsed = false;
             page_ref = None;
           })
  | L.Sidebar_item key ->
      (* passthrough kinds keep their content in the legacy item list —
         the strip pane is a view onto that entry *)
      Js.Promise.resolve
        (match !Sidebar_state.st_ref with
         | Some sst ->
             List.find_opt
               (fun (it : Sidebar_state.item) -> it.Sidebar_state.key = key)
               (Runtime.signal_get sst.Sidebar_state.items)
         | None -> None)
  | L.Home ->
      let* page = Runtime.invoke2 "thread-api/get-journal-page-by-day" (Wire.String repo)
          (Wire.Int (Dates.today_journal_day ())) in
      (match Wire.map_get_uuid page "block/uuid" with
       | Some uuid -> Sidebar_state.page_item_of_ref repo uuid
       | None -> Js.Promise.resolve None)
  | L.Pdf _ | L.Screen _ | L.File _ | L.Plugin _ | L.Browser _ | L.Terminal _ ->
      Js.Promise.resolve None

(* Each mounted document owns its request. Removing the entry invalidates
   late results even if a graph reuses the same leaf id and payload. *)
type load_state = Idle | Loading_item | Refresh_pending
type document = { repo : string; payload : L.payload; mutable state : load_state }

let documents : (L.id, document) Hashtbl.t = Hashtbl.create 8

let is_loading id =
  Option.exists (fun doc -> doc.state <> Idle) (Hashtbl.find_opt documents id)

let remove id =
  drop_leaf_source id;
  Hashtbl.remove documents id;
  Hashtbl.remove items id

(* Documents resolved ahead of the layout change that shows them. *)
let prepared : (string * L.payload, Sidebar_state.item) Hashtbl.t = Hashtbl.create 2

let install id doc it =
  let item = rekey_item id it in
  Hashtbl.replace items id item;
  match doc.payload with
  | L.Sidebar_item _ -> ()
  | _ -> ensure_leaf_source id ~repo:doc.repo item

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
            let* fresh = Sidebar_state.refresh_item doc.repo it in
            Js.Promise.resolve (Some fresh)
      in
      if current () then begin
        Option.iter (install id doc) result;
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

let independent = function
  | L.Page "Recycle" | L.Page "Library" -> false
  | L.Page _ | L.Anchored_page _ | L.Block _ | L.Screen All_pages -> true
  | _ -> false

let ensure_loads st layout =
  let workspace = L.active layout in
  let main = Layout_state.main_leaf_id layout in
  let visible =
    if not (L.tiled workspace) then []
    else List.filter (fun (leaf : L.leaf) ->
      leaf.payload <> L.Screen All_pages && leaf.payload <> L.Home &&
      (leaf.leaf_id <> main || independent leaf.payload)) (L.workspace_leaves workspace) in
  let leaves = visible @ layout.strip @ List.map (fun (f : L.floating) -> f.flo_leaf) workspace.floating in
  Hashtbl.iter (fun id doc ->
    if st.Layout_state.repo <> Some doc.repo ||
       not (List.exists (fun (leaf : L.leaf) ->
         leaf.leaf_id = id && leaf.payload = doc.payload) leaves)
    then remove id) (Hashtbl.copy documents);
  Option.iter (fun repo ->
    List.iter (fun (leaf : L.leaf) ->
      let id = leaf.leaf_id in
      if not (Hashtbl.mem documents id) then begin
        let doc = { repo; payload = leaf.payload; state = Idle } in
        Hashtbl.add documents id doc;
        match Hashtbl.find_opt prepared (repo, leaf.payload) with
        | Some it -> install id doc it
        | None -> load st id doc
      end) leaves) st.repo

(* Resolve the pages a split is about to show. A slow one falls back to
   the ordinary loading state so the command never feels stuck. *)
let prepare st layout ready =
  match st.Layout_state.repo with
  | Some repo when L.tiled (L.active layout) ->
      let missing = List.filter (fun (leaf : L.leaf) ->
        independent leaf.payload && leaf.payload <> L.Screen All_pages
        && not (Hashtbl.mem documents leaf.leaf_id)) (L.all_leaves layout) in
      if missing = [] then ready ()
      else begin
        let pending = ref true in
        let go () = if !pending then begin
          pending := false;
          ready ();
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

let subscription = ref None

let init st =
  match !subscription with
  | Some (owner, _) when owner == st -> ()
  | previous ->
      Option.iter (fun (_, dispose) -> dispose ()) previous;
      Layout_state.prepare := prepare st;
      let layout = Signal.value st.Layout_state.layout in
      scheduler_ref := Some (Signal.signal_owner layout);
      let changes = Signal.subscribe ~emit_initial:true layout (ensure_loads st) in
      let sync = Runtime.on_sync (fun affected ->
        if Hashtbl.length documents > 0 then
        let hits = Sidebar_state.item_hits affected in
        Hashtbl.iter (fun id doc ->
          (* Before the first response we do not know the watched subtree.
             Coalesce broadcasts during a request into one subsequent read. *)
          if Option.fold ~none:(doc.state <> Idle) ~some:hits (find_item id) then
            match doc.state with
            | Idle -> load st id doc
            | Loading_item | Refresh_pending -> doc.state <- Refresh_pending)
          documents) in
      subscription := Some (st, fun () ->
        Signal.dispose_subscription changes;
        Runtime.off_sync sync;
        Hashtbl.iter (fun id _ -> remove id) (Hashtbl.copy documents))

type mounted = Route | Loading | Pane of L.leaf * Sidebar_state.item option

let document ctx st id =
  Signal.own_signal ctx.Lui_ui.ui_scope
    (Signal.map2 (fun layout _gen ->
      Option.map (fun (leaf : L.leaf) ->
        if leaf.payload = L.Home then Pane (leaf, None)
        else if Layout_state.main_leaf_id layout = id && not (independent leaf.payload) then Route
        else match find_item id with
          | None when is_loading id -> Loading
          | item -> Pane (leaf, item)) (L.find_leaf_in layout id))
      (Signal.value st.Layout_state.layout) (Signal.value st.gen))

let same_document =
  Option.equal (fun a b -> match a, b with
    | Route, Route | Loading, Loading -> true
    | Pane (a, item), Pane (b, item') -> a.payload = b.payload && Option.equal Sidebar_state.same_panel_content item item'
    | _ -> false)
