(* Reactive layout state — the owner of the tiling tree.

   The pure model lives in Layout_model; this module applies mutations,
   loads pane content, and persists the layout document per graph in
   localStorage. Effects never live in the model.

   Pane content reuse: a tab payload resolves to a Sidebar_state.item
   through the same loaders the right sidebar uses, and editing scopes
   register per pane — every pane is independently editable through the
   existing block-source machinery. *)

module L = Layout_model

let storage_key repo = "ls-layout-state-v1-" ^ repo

type t = {
  layout : L.t Signal.state;
  (* zoomed pane: transient maximize of one leaf over the tiling area.
     View-state rather than model — zoom never persists and resets on
     graph switch; 0 means unzoomed *)
  zoomed : int Signal.state;
  (* content generation: bumped when async item loads land, so views
     re-render even though the tree itself did not change *)
  gen : int Signal.state;
  mutable repo : string option;
  mutable route_follow_once : bool;
  mutable last_main_leaf : int;
  mutable restore_pending : bool;
}

let st_ref : t option ref = ref None
let model_signal : Model.t Signal.signal option ref = ref None

(* ---------- persistence ---------- *)

let persist_now st =
  match st.repo with
  | Some repo when st.restore_pending = false ->
      Ui_services.storage_set (storage_key repo)
        (L.serialize (Runtime.signal_get st.layout))
  | _ -> ()

(* mutations can arrive per-pointer-move (live reorder, floating drags,
   divider resizes) — serializing the whole tree into localStorage on
   every one of them would dominate the gesture, so writes coalesce:
   the first mutation schedules the flush, later ones only dirty it *)
let persist_dirty = ref false
let persist_scheduled = ref false

let rec persist st =
  match st.repo with
  | Some _ when st.restore_pending = false ->
      persist_dirty := true;
      if not !persist_scheduled then begin
        persist_scheduled := true;
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               persist_scheduled := false;
               if !persist_dirty then begin
                 persist_dirty := false;
                 persist_now st
               end)
             250)
      end
  | _ -> persist_now st

(* read each live pane scroller's offset into the model, so tab switches,
   structural mutations and the persist that follows keep per-pane scroll *)
let capture_scrolls st =
  let layout = Runtime.signal_get st.layout in
  let read l leaf_id tab_id =
    match Ui_services.dom_by_id (Printf.sprintf "pscroll-%d-%d" leaf_id tab_id) with
    | Some el when el.Ui_services.connected () ->
        let px = el.Ui_services.scroll_top () in
        L.set_scroll l leaf_id tab_id px
    | _ -> l
  in
  let walk_leaf l (leaf : L.leaf) =
    List.fold_left (fun acc (t : L.tab) -> read acc leaf.leaf_id t.tab_id) l leaf.tabs
  in
  let l1 = List.fold_left walk_leaf layout (L.all_leaves layout) in
  let l2 = List.fold_left walk_leaf l1 layout.strip in
  let l3 = List.fold_left (fun acc (f : L.floating) -> walk_leaf acc f.flo_leaf) l2 layout.floating in
  if l3 != layout then Runtime.signal_set st.layout l3

let apply st (f : L.t -> L.t) =
  capture_scrolls st;
  let before = (Runtime.signal_get st.layout).L.focus in
  Runtime.signal_set st.layout (f (Runtime.signal_get st.layout));
  persist st;
  (* focus-follow: a newly focused strip card scrolls itself into view *)
  let layout = Runtime.signal_get st.layout in
  if layout.L.focus <> before then
    match List.find_opt (fun (l : L.leaf) -> l.leaf_id = layout.focus) layout.strip with
    | Some leaf ->
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               match Ui_services.dom_by_id (Printf.sprintf "strip-pane-%d-%d" leaf.leaf_id leaf.active) with
               | Some el when el.Ui_services.connected () -> el.Ui_services.scroll_into_view_nearest ()
               | _ -> ())
             80)
    | None -> ()

let restore st repo =
  st.repo <- Some repo;
  st.restore_pending <- true;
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
  (* the restored active tab wins over the boot route: navigate the route
     to it once instead of letting the route sync overwrite the tab *)
  st.route_follow_once <- true;
  persist st

(* the main leaf is the first leaf of column 0 — its content is the
   route-driven view, and its active tab mirrors navigation *)
let main_leaf_id layout =
  match L.columns layout with
  | (l :: _) :: _ -> l.L.leaf_id
  | _ -> -1

(* the focused leaf when it lives in the main tiling tree; strip cards
   own their leaf records too, so focus pointing at one falls back to
   the main leaf *)
let target_leaf_id layout =
  let in_main =
    let rec walk node =
      match node with
      | L.Leaf lf -> lf.L.leaf_id = layout.L.focus
      | L.Split sp -> walk sp.L.a || walk sp.L.b
    in
    walk layout.L.root
  in
  if in_main then layout.L.focus else main_leaf_id layout

let payload_of_route (r : Model.route) =
  match r with
  | Model.Page name -> Some (L.Page name)
  | Model.Home | Model.Journals -> Some L.Home
  | Model.Plugin_page id -> Some (L.Plugin (id, None))
  | _ -> None

(* ping-pong guard: route->tab sync and tab->route navigation must not
   re-trigger each other *)
let navigating = ref false

let sync_tab_from_route st (r : Model.route) =
  if !navigating then navigating := false
  else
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
  | L.Plugin (id, _) -> Some ("#/plugin/" ^ id)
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
              if not same then begin
                navigating := true;
                Ui_services.nav_set_hash (Runtime.nav_hash hash)
              end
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

(* split-open spring: insert an H split at the near-full ratio so the
   new leaf mounts at ~zero width, then settle to a half share in a
   separate batch — the native host interpolates the ratio change with
   spring physics. V splits render as plain flex columns and snap. *)
let open_split st leaf_id dir payload =
  apply st (fun l -> L.split_leaf l leaf_id dir payload);
  if dir = L.H then begin
    (* write every horizontal ancestor's balanced ratio in the same
       commit as the split itself — a single static write per split.
       (the previous two-phase 0.98-then-retarget sequence froze the
       host spring mid-flight; open-grow motion returns once the
       retarget path is fixed in the host) *)
    let layout = Runtime.signal_get st.layout in
    List.iter
      (fun (split_id, target) ->
        apply st (fun l -> L.set_ratio_anim l split_id target))
      (L.h_path_targets layout.L.focus layout.L.root)
  end

(* settle delay for split-close spring — matches the response-0.28
   damping-0.8 spring's effective squash time; the collapse hand-off
   happens just before the spring fully settles *)
let close_anim_ms = 300

let close_tab st leaf_id tab_id =
  let pre = Runtime.signal_get st.layout in
  let collapse_target =
    match L.find_leaf_in pre leaf_id with
    | Some leaf when List.length leaf.L.tabs = 1
                     && (match leaf.L.tabs with t :: _ -> t.L.tab_id = tab_id | [] -> false) -> (
        match L.parent_split_of_leaf pre leaf_id with
        | Some (s, side) when s.L.dir = L.H -> Some (s.L.split_id, side)
        | _ -> None)
    | _ -> None
  in
  (match collapse_target with
   | Some (split_id, side) ->
       (* two-phase close: squash the dying leaf toward its edge with
          the spring, then collapse the tree once the motion lands *)
       let target = match side with `A -> 0.02 | `B -> 0.98 in
       apply st (fun l -> L.set_ratio_anim l split_id target);
       ignore
         (Ui_services.timers_timeout
            (fun () ->
              apply st (fun l -> L.close_tab l leaf_id tab_id);
              let layout = Runtime.signal_get st.layout in
              if leaf_id = main_leaf_id layout then follow_main_leaf st;
              (* survivors spring back to equal column widths *)
              let layout = Runtime.signal_get st.layout in
              List.iter
                (fun (split_id, target) ->
                  apply st (fun l -> L.set_ratio_anim l split_id target))
                (L.h_path_targets layout.L.focus layout.L.root))
            close_anim_ms)
   | None ->
       apply st (fun l -> L.close_tab l leaf_id tab_id);
       let layout = Runtime.signal_get st.layout in
       if leaf_id = main_leaf_id layout then follow_main_leaf st)

(* ⇧click target: the right strip — a dock-owned column of content-sized
   panes outside the split tree *)
let open_in_strip st payload =
  apply st (fun l -> L.open_in_strip l payload)

let close_strip_tab st leaf_id tab_id =
  apply st (fun l -> L.close_strip_tab l leaf_id tab_id);
  (* cljs rule: the right dock closes itself once its last item goes away —
     the strip is the dock's content model in the tiling layout *)
  let layout = Runtime.signal_get st.layout in
  if layout.L.strip = [] && (Runtime.model ()).Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar

let activate_strip_tab st leaf_id tab_id =
  apply st (fun l -> L.activate_strip_tab l leaf_id tab_id)

let strip_has_panes st =
  let layout = Runtime.signal_get st.layout in
  layout.L.strip <> []

let activate st leaf_id tab_id =
  apply st (fun l -> L.activate_tab l leaf_id tab_id);
  let layout = Runtime.signal_get st.layout in
  if leaf_id = main_leaf_id layout then follow_main_leaf st

let focus st leaf_id = apply st (fun l -> L.focus_leaf l leaf_id)

let move_tab st ~from ~to_ tab_id = apply st (fun l -> L.move_tab l ~from ~to_ tab_id)

(* drag-to-split: split [target_leaf] with a fresh tab carrying [payload],
   then close the dragged tab in its source leaf. When source and target
   are the same leaf this is "tear the tab out into a split". *)
let split_with_payload st ~target_leaf dir payload ~close_from =
  apply st (fun l ->
      let l1 = L.split_leaf l target_leaf dir payload in
      match close_from with
      | Some (src_leaf, tab_id) -> L.close_tab l1 src_leaf tab_id
      | None -> l1)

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

let toggle_zoom st leaf_id =
  let z = Runtime.signal_get st.zoomed in
  Runtime.signal_set st.zoomed (if z = leaf_id then 0 else leaf_id)

(* close every tab of the leaf — the last close collapses the leaf itself *)
let close_leaf st leaf_id =
  let rec loop () =
    let l = Runtime.signal_get st.layout in
    match L.find_leaf_in l leaf_id with
    | None -> ()
    | Some leaf -> (
        match leaf.L.tabs with
        | [] -> ()
        | t :: _ ->
            apply st (fun m -> L.close_tab m leaf_id t.L.tab_id);
            loop ())
  in
  loop ();
  if Runtime.signal_get st.zoomed = leaf_id then Runtime.signal_set st.zoomed 0

(* ---------- init ---------- *)

let init (ms : Model.t Signal.signal) : t =
  match !st_ref with
  | Some st -> st
  | None ->
      let owner = Signal.signal_owner ms in
      let st =
        {
          layout = Signal.state owner (L.empty ());
          zoomed = Signal.state owner 0;
          gen = Signal.state owner 0;
          repo = None;
          route_follow_once = false;
          last_main_leaf = -1;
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
             if st.repo <> None then begin
               let layout = Runtime.signal_get st.layout in
               let mid = main_leaf_id layout in
               if st.route_follow_once || (mid <> st.last_main_leaf && st.last_main_leaf <> -1) then begin
                 (* boot restore OR the main leaf changed identity
                    structurally (split collapse, tab move-out): the route
                    must follow the new main tab — overwriting it would
                    clobber the page the user is looking at *)
                 st.route_follow_once <- false;
                 follow_main_leaf st
               end
               else sync_tab_from_route st m.Model.route;
               st.last_main_leaf <- mid
             end));
      st

let ensure ms = init ms

let get () =
  match !st_ref with
  | Some st -> st
  | None -> failwith "layout_state used before init"

