(* Reactive layout state — the owner of the tiling tree.

   The pure model lives in Layout_model; this module applies mutations,
   loads pane content, and persists the layout document per graph in
   localStorage. Effects never live in the model.

   Pane content reuse: a tab payload resolves to a Sidebar_state.item
   through the same loaders the right sidebar uses, and editing scopes
   register per pane — every pane is independently editable through the
   existing block-source machinery. *)

open Promise_ext
module L = Layout_model

let storage_key repo = "ls-layout-state-v1-" ^ repo

type pane_cache_key = int * int (* leaf_id, tab_id *)

type t = {
  layout : L.t Signal.state;
  (* content generation: bumped when async item loads land, so views
     re-render even though the tree itself did not change *)
  gen : int Signal.state;
  mutable items : (pane_cache_key, Sidebar_state.item) Hashtbl.t;
  mutable loading : (pane_cache_key, unit) Hashtbl.t;
  mutable repo : string option;
  mutable restore_pending : bool;
}

let st_ref : t option ref = ref None
let model_signal : Model.t Signal.signal option ref = ref None

let item_of_payload repo payload : Sidebar_state.item option Js.Promise.t =
  match payload with
  | L.Page uuid -> (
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
      match
        Sidebar_state.static_item "help" "help" (I18n.t "nav/help")
      with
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
             breadcrumb = [];
             blocks = [];
             linked_refs = [];
             page = None;
             props_collapsed = true;
             collapsed = false;
             page_ref = None;
           })
  | L.Home | L.Plugin _ | L.Browser _ | L.Terminal _ ->
      (* plugin/browser/terminal panes render their own surface — no
         block-source content *)
      Js.Promise.resolve None

let pane_scope leaf_id tab_id = Printf.sprintf "pane-%d-%d" leaf_id tab_id

(* re-key a loaded item so the sidebar machinery (scope, key) is
   pane-local and never collides with the right sidebar's own keys *)
let rekey_item leaf_id tab_id (it : Sidebar_state.item) =
  { it with Sidebar_state.key = pane_scope leaf_id tab_id }

let load_pane st leaf_id tab_id payload =
  let key = (leaf_id, tab_id) in
  if (not (Hashtbl.mem st.items key)) && not (Hashtbl.mem st.loading key) then (
    Hashtbl.replace st.loading key ();
    match st.repo with
    | None -> ()
    | Some repo ->
        ignore
          (let* item = item_of_payload repo payload in
           Hashtbl.remove st.loading key;
           (match item with
            | Some it when st.repo = Some repo ->
                Hashtbl.replace st.items key (rekey_item leaf_id tab_id it);
                Runtime.signal_set st.gen (Runtime.signal_get st.gen + 1)
            | _ -> ());
           Js.Promise.resolve ()))

(* walk the tree and make sure every active tab has its content
   loading or loaded *)
let ensure_loads st =
  let layout = Runtime.signal_get st.layout in
  List.iter
    (fun (leaf : L.leaf) ->
      List.iter
        (fun (tab : L.tab) ->
          if tab.tab_id = leaf.active then load_pane st leaf.leaf_id tab.tab_id tab.payload)
        leaf.tabs)
    (L.all_leaves layout);
  List.iter
    (fun (leaf : L.leaf) ->
      List.iter
        (fun (tab : L.tab) ->
          if tab.tab_id = leaf.active then load_pane st leaf.leaf_id tab.tab_id tab.payload)
        leaf.tabs)
    layout.strip;
  List.iter
    (fun (f : L.floating) ->
      List.iter
        (fun (tab : L.tab) ->
          if tab.tab_id = f.flo_leaf.active then
            load_pane st f.flo_leaf.leaf_id tab.tab_id tab.payload)
        f.flo_leaf.tabs)
    layout.floating

(* ---------- persistence ---------- *)

let persist st =
  match st.repo with
  | Some repo when st.restore_pending = false ->
      Ui_services.storage_set (storage_key repo)
        (L.serialize (Runtime.signal_get st.layout))
  | _ -> ()

let apply st (f : L.t -> L.t) =
  Runtime.signal_set st.layout (f (Runtime.signal_get st.layout));
  ensure_loads st;
  persist st

let restore st repo =
  st.repo <- Some repo;
  st.restore_pending <- true;
  Hashtbl.reset st.items;
  Hashtbl.reset st.loading;
  let layout =
    match Ui_services.storage_get (storage_key repo) with
    | Some text -> (
        match L.deserialize text with
        | Some l -> l
        | None -> L.empty ())
    | None -> L.empty ()
  in
  Runtime.signal_set st.layout layout;
  st.restore_pending <- false;
  ensure_loads st;
  persist st

(* the main leaf is the first leaf of column 0 — its content is the
   route-driven view, and its active tab mirrors navigation *)
let main_leaf_id layout =
  match L.columns layout with
  | (l :: _) :: _ -> l.L.leaf_id
  | _ -> -1

let payload_of_route (r : Model.route) =
  match r with
  | Model.Page name -> Some (L.Page name)
  | Model.Home | Model.Journals -> Some L.Home
  | _ -> None

(* ping-pong guard: route->tab sync and tab->route navigation must not
   re-trigger each other *)
let navigating = ref false

let sync_tab_from_route st (r : Model.route) =
  if not !navigating then
    match payload_of_route r with
    | Some payload ->
        let layout = Runtime.signal_get st.layout in
        let mid = main_leaf_id layout in
        (match L.find_leaf_in layout mid with
         | Some leaf -> (
             match L.active_tab leaf with
             | Some tab when tab.L.payload <> payload ->
                 (* replace in place WITHOUT touching scroll/nav state;
                    skip persist loops by going through apply normally *)
                 apply st (fun l -> L.replace_active l mid payload)
             | _ -> ())
         | None -> ())
    | None -> ()

let nav_hash_of_payload payload =
  match payload with
  | L.Page name -> Some ("#/page/" ^ name)
  | L.Home -> Some "#/journals"
  | _ -> None

(* after a user-driven tab operation on the main leaf, navigate the
   route so the embedded route-driven content follows *)
let follow_main_leaf st =
  let layout = Runtime.signal_get st.layout in
  let mid = main_leaf_id layout in
  match L.find_leaf_in layout mid with
  | Some leaf -> (
      match L.active_tab leaf with
      | Some tab -> (
          match nav_hash_of_payload tab.L.payload with
          | Some hash ->
              let current = Runtime.route () in
              let same =
                match current, tab.L.payload with
                | Model.Page n, L.Page p -> n = p
                | (Model.Home | Model.Journals), L.Home -> true
                | _ -> false
              in
              if not same then (
                navigating := true;
                Ui_services.nav_set_hash hash;
                navigating := false)
          | None -> ())
      | None -> ())
  | None -> ()

(* ---------- public mutations ---------- *)

let leaf_of_focus st = (Runtime.signal_get st.layout).L.focus

let navigate st leaf_id payload = apply st (fun l -> L.replace_active l leaf_id payload)

let open_tab st leaf_id payload =
  apply st (fun l -> L.open_tab l leaf_id payload);
  let layout = Runtime.signal_get st.layout in
  if leaf_id = main_leaf_id layout then follow_main_leaf st

let open_split st leaf_id dir payload =
  apply st (fun l -> L.split_leaf l leaf_id dir payload)

(* ⇧click target: the right strip — a dock-owned column of content-sized
   panes outside the split tree *)
let open_in_strip st payload =
  apply st (fun l -> L.open_in_strip l payload)

let close_strip_tab st leaf_id tab_id =
  apply st (fun l -> L.close_strip_tab l leaf_id tab_id)

let activate_strip_tab st leaf_id tab_id =
  apply st (fun l -> L.activate_strip_tab l leaf_id tab_id)

let strip_has_panes st =
  let layout = Runtime.signal_get st.layout in
  layout.L.strip <> []

let activate st leaf_id tab_id =
  apply st (fun l -> L.activate_tab l leaf_id tab_id);
  let layout = Runtime.signal_get st.layout in
  if leaf_id = main_leaf_id layout then follow_main_leaf st

let close_tab st leaf_id tab_id =
  apply st (fun l -> L.close_tab l leaf_id tab_id);
  let layout = Runtime.signal_get st.layout in
  if leaf_id = main_leaf_id layout then follow_main_leaf st

let focus st leaf_id = apply st (fun l -> L.focus_leaf l leaf_id)

let move_tab st ~from ~to_ tab_id = apply st (fun l -> L.move_tab l ~from ~to_ tab_id)

let reorder st leaf_id tab_id before_id =
  apply st (fun l -> L.reorder_tab l leaf_id tab_id before_id)

let set_ratio st split_id ratio = apply st (fun l -> L.set_ratio l split_id ratio)

let set_scroll st leaf_id tab_id px =
  (* scroll position writes must not re-render: mutate the signal value
     in place through the normal setter but skip the generation bump —
     persistence happens on the next mutation. For v1, persist lazily:
     scroll restore is best-effort. *)
  Runtime.signal_set st.layout
    (L.set_scroll (Runtime.signal_get st.layout) leaf_id tab_id px)

let open_floating st payload ~x ~y ~w ~h =
  apply st (fun l -> L.open_floating l payload ~x ~y ~w ~h)

let close_floating st flo_id = apply st (fun l -> L.close_floating l flo_id)

(* ---------- init ---------- *)

let init (ms : Model.t Signal.signal) : t =
  match !st_ref with
  | Some st -> st
  | None ->
      let owner = Signal.signal_owner ms in
      let st =
        {
          layout = Signal.state owner (L.empty ());
          gen = Signal.state owner 0;
          items = Hashtbl.create 8;
          loading = Hashtbl.create 8;
          repo = None;
          restore_pending = false;
        }
      in
      st_ref := Some st;
      model_signal := Some ms;
      (* follow graph switches: restore the per-graph layout document *)
      ignore
        (Signal.subscribe ~emit_initial:true ms (fun (m : Model.t) ->
             (match m.Model.repo with
              | Some repo when st.repo <> Some repo -> restore st repo
              | _ -> ());
             if st.repo <> None then sync_tab_from_route st m.Model.route));
      st

let ensure ms = init ms

let get () =
  match !st_ref with
  | Some st -> st
  | None -> failwith "layout_state used before init"

let find_item st leaf_id tab_id = Hashtbl.find_opt st.items (leaf_id, tab_id)
