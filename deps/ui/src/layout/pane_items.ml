(* Pane content loading — resolves layout payloads to sidebar-style
   items through the loaders in Sidebar_state and caches them per pane.

   This module sits ABOVE both layout_state (pure tree owner) and
   sidebar_state (loaders); neither may depend back. Subscribes to the
   layout signal so every active tab's content stays loading or loaded,
   and bumps the generation signal when async loads land. *)

open Promise_ext
module L = Layout_model

type pane_cache_key = int (* leaf_id *)

let items : (pane_cache_key, Sidebar_state.item) Hashtbl.t = Hashtbl.create 8
let loading : (pane_cache_key, unit) Hashtbl.t = Hashtbl.create 8

let find_item leaf_id = Hashtbl.find_opt items leaf_id

let pane_scope leaf_id = Printf.sprintf "pane-%d" leaf_id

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
      let merged = Model.merge_blocks !(src.blocks) it.Sidebar_state.blocks in
      src.blocks := merged;
      (match Hashtbl.find_opt items leaf_id with
       | Some cur ->
           Hashtbl.replace items leaf_id
             { cur with
               Sidebar_state.blocks = merged
             ; page =
                 Option.map
                   (fun page -> { page with Model.page_blocks = merged })
                   cur.Sidebar_state.page
             }
       | None -> ());
      Runtime.signal_set src.state merged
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
      Hashtbl.remove leaf_sources leaf_id;
      (* closing the pane retires its ownership: an edit or selection
         anchored in the dead scope must not survive invisible — the
         legacy sidebar's remove_item path did the same through
         retire_missing_sources *)
      let scope = "sidebar-" ^ pane_scope leaf_id in
      if Editor_state.ready () then begin
        (match Editor_state.editing () with
         | Some editing when editing.Editor_state.scope = scope ->
             Editor_actions.exit_edit ~select:false
         | _ -> ());
        if Editor_state.selection_scope () = scope then
          Editor_actions.clear_selection
            ~scope:(match Runtime.route () with
              | Model.Block_zoom uuid -> "zoom-" ^ uuid
              | _ -> "main")
            ()
      end
  | None -> ()

let rekey_item leaf_id (it : Sidebar_state.item) =
  { it with Sidebar_state.key = pane_scope leaf_id }

(* push_item already resolved the item (blocks included) before the strip
   leaf exists — seeding it synchronously mirrors the legacy sidebar, where
   the pushed item carries its blocks into the source registration at push
   time. Without it an immediate enter_edit finds no block in the pane
   scope and is silently dropped before the async refresh resolves. *)
let seed_leaf leaf_id ~repo (it : Sidebar_state.item) =
  let rekeyed = rekey_item leaf_id it in
  Hashtbl.replace items leaf_id rekeyed;
  ensure_leaf_source leaf_id ~repo rekeyed

let item_of_payload repo payload : Sidebar_state.item option Js.Promise.t =
  match payload with
  | L.Page uuid | L.Anchored_page (uuid, _) -> (
      let* ent = Sidebar_state.pull_entity repo uuid in
      match ent with
      | Wire.Map _ ->
          if Sidebar_state.is_page_entity ent then
            Sidebar_state.page_item_of_ref repo uuid
          else Sidebar_state.block_item_of_uuid repo uuid
      | _ -> Sidebar_state.page_item_of_ref repo uuid)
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
  | L.Home -> (
      let* ent = Sidebar_state.pull_entity repo (Dates.today ()) in
      match ent with
      | Wire.Map _ ->
          if Sidebar_state.is_page_entity ent then
            Sidebar_state.page_item_of_ref repo (Dates.today ())
          else Sidebar_state.block_item_of_uuid repo (Dates.today ())
      | _ -> Sidebar_state.page_item_of_ref repo (Dates.today ()))
  | L.Screen _ | L.File _ | L.Plugin _ | L.Browser _ | L.Terminal _ ->
      Js.Promise.resolve None

let payloads : (pane_cache_key, L.payload) Hashtbl.t = Hashtbl.create 8

(* per-leaf load generation: two navigations in quick succession overlap
   their async loads, and without ordering the stale promise can land
   last — the pane then shows the previous payload under the new title *)
let load_gen : (pane_cache_key, int) Hashtbl.t = Hashtbl.create 8

let load_pane st leaf_id payload =
  let key = leaf_id in
  (match Hashtbl.find_opt payloads key with
   | Some p when p <> payload ->
       Hashtbl.remove items key;
       Hashtbl.remove loading key;
       (* a navigation reuses the leaf for a different document — merging
          the previous payload's blocks into the new item would corrupt
          both, so the block source starts over *)
       drop_leaf_source key
   | _ -> ());
  Hashtbl.replace payloads key payload;
  if (not (Hashtbl.mem items key)) && not (Hashtbl.mem loading key) then
    match st.Layout_state.repo with
    | None -> ()
    | Some repo ->
        Hashtbl.replace loading key ();
        let gen = (match Hashtbl.find_opt load_gen key with Some g -> g | None -> 0) + 1 in
        Hashtbl.replace load_gen key gen;
        ignore
          (let* item = item_of_payload repo payload in
           if (match Hashtbl.find_opt load_gen key with Some g -> g | None -> 0) <> gen then
             Js.Promise.resolve ()
           else begin
           Hashtbl.remove loading key;
           (match item with
            | Some it when st.Layout_state.repo = Some repo ->
                let rekeyed = rekey_item leaf_id it in
                Hashtbl.replace items key rekeyed;
                (match payload with
                 | L.Sidebar_item _ ->
                     (* passthrough kinds read their blocks live from the
                        legacy items list, which sidebar_state already gives
                        reactive sources — a second source here would
                        double-publish edits *)
                     ()
                 | _ -> ensure_leaf_source leaf_id ~repo rekeyed);
                Runtime.signal_set st.Layout_state.gen
                  (Runtime.signal_get st.Layout_state.gen + 1);
                (* re-anchor the pane's scroll position once content is
                   in — at mount time the scroller is still empty *)
                let layout = Runtime.signal_get st.Layout_state.layout in
                let px =
                  (match L.find_leaf_in layout leaf_id with
                   | Some leaf -> Some leaf.L.scroll
                   | None -> (
                       match List.find_opt (fun (l : L.leaf) -> l.leaf_id = leaf_id) layout.strip with
                       | Some leaf -> Some leaf.L.scroll
                       | None ->
                           let w = L.active layout in
                           (match List.find_opt (fun (f : L.floating) -> f.flo_leaf.leaf_id = leaf_id) w.L.floating with
                            | Some f -> Some f.flo_leaf.L.scroll
                            | None -> None)))
                in
                (match px with
                 | Some px when px > 0.5 ->
                     (* the scroller repaints after the gen bump, so re-anchor
                        on a few deferred beats until the offset sticks *)
                     let rec attempt n =
                       if n > 0 then
                         ignore
                           (Ui_services.timers_timeout
                              (fun () ->
                                match Ui_services.dom_by_id (Layout_state.scroller_dom_id layout leaf_id) with
                                | Some el when el.Ui_services.connected () ->
                                    el.Ui_services.set_scroll_top px;
                                    if Float.abs (el.Ui_services.scroll_top () -. px) > 4. then attempt (n - 1)
                                | _ -> attempt (n - 1))
                              60)
                     in
                     attempt 12
                 | _ -> ())
            | _ -> ());
           Js.Promise.resolve ()
           end)

let seen_repo = ref None

let ensure_loads st =
  (* pane content is per-repo: a graph switch invalidates every cached
     item, or panes would keep showing the previous graph's blocks *)
  if st.Layout_state.repo <> !seen_repo then begin
    seen_repo := st.Layout_state.repo;
    Hashtbl.reset items;
    Hashtbl.reset loading;
    Hashtbl.iter (fun _ src -> src.unregister ()) leaf_sources;
    Hashtbl.reset leaf_sources
  end;
  (* drop sources of closed leaves so their edits stop writing and the
     registrations do not accumulate *)
  let layout = Runtime.signal_get st.Layout_state.layout in
  let live = Hashtbl.create 8 in
  let mark (leaf : L.leaf) = Hashtbl.replace live leaf.leaf_id () in
  List.iter mark (L.all_leaves layout);
  List.iter mark layout.strip;
  List.iter (fun (f : L.floating) -> mark f.flo_leaf) (L.active layout).L.floating;
  Hashtbl.iter
    (fun leaf_id _ -> if not (Hashtbl.mem live leaf_id) then drop_leaf_source leaf_id)
    (Hashtbl.copy leaf_sources);
  let walk (leaf : L.leaf) = load_pane st leaf.leaf_id leaf.L.payload in
  List.iter walk (L.all_leaves layout);
  List.iter walk layout.strip;
  let w = L.active layout in
  List.iter (fun (f : L.floating) -> walk f.flo_leaf) w.L.floating

let refresh_all st =
  match st.Layout_state.repo with
  | None -> ()
  | Some repo ->
      let keys = Hashtbl.fold (fun k _ acc -> k :: acc) items [] in
      List.iter
        (fun key ->
          match Hashtbl.find_opt items key with
          | None -> ()
          | Some it ->
              if not (Hashtbl.mem loading key) then (
                Hashtbl.replace loading key ();
                ignore
                  (let* fresh = Sidebar_state.refresh_item repo it in
                   Hashtbl.remove loading key;
                   if st.Layout_state.repo = Some repo then (
                     let rekeyed = rekey_item key fresh in
                     Hashtbl.replace items key rekeyed;
                     (match Hashtbl.find_opt payloads key with
                      | Some (L.Sidebar_item _) -> ()
                      | _ -> ensure_leaf_source key ~repo rekeyed);
                     Runtime.signal_set st.Layout_state.gen
                       (Runtime.signal_get st.Layout_state.gen + 1));
                   Js.Promise.resolve ()))
        )
        keys

let hook_installed = ref false

(* follow graph switches: pane content is per-repo *)
let install_seeder () =
  Sidebar_state.strip_pane_seeder :=
    (fun leaf_id ~repo it -> seed_leaf leaf_id ~repo it)

let init st =
  install_seeder ();
  scheduler_ref := Some (Signal.signal_owner (Signal.value st.Layout_state.layout));
  ignore
    (Signal.subscribe ~emit_initial:true (Signal.value st.Layout_state.layout)
       (fun _ -> ensure_loads st));
  if not !hook_installed then (
    hook_installed := true;
    ignore (Runtime.on_sync (fun _affected -> refresh_all st)));
  ensure_loads st
