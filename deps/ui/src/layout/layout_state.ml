(* Reactive layout state — the owner of the workspace tree.

   The pure model lives in Layout_model; this module applies mutations,
   loads pane content, and persists the layout document per graph in
   localStorage. Effects never live in the model.

   Pane content reuse: a leaf payload resolves to a Sidebar_state.item
   through the same loaders the right sidebar uses, and editing scopes
   register per pane — every pane is independently editable through the
   existing block-source machinery. *)

module L = Layout_model

let storage_key repo = "ls-layout-state-v2-" ^ repo

type t = {
  layout : L.t Signal.state;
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

(* mutations can arrive per-pointer-move (floating drags, divider
   resizes) — serializing the whole tree into localStorage on every one
   of them would dominate the gesture, so writes coalesce: the first
   mutation schedules the flush, later ones only dirty it *)
let persist_dirty = ref false
let persist_scheduled = ref false

let persist st =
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

(* synchronous flush for callers that must know the layout hit storage
   before they mutate other keys — the debounced path would otherwise
   leave a window where neither side is durable *)
let flush_persist st =
  persist_dirty := false;
  persist_now st

(* read each live pane scroller's offset into the model, so structural
   mutations and the persist that follows keep per-pane scroll *)
(* the main leaf is the first leaf of column 0 — its content is the
   route-driven view, and its payload mirrors navigation *)
let main_leaf_id layout =
  match L.columns layout with
  | (l :: _) :: _ -> l.L.leaf_id
  | _ -> -1

(* the main leaf embeds the legacy route view, which brings its own
   main-content-container scroller — no pscroll element exists for it.
   every other pane scrolls in the pscroll-<id> element from pane_body *)
let scroller_dom_id layout leaf_id =
  if leaf_id = main_leaf_id layout then "main-content-container"
  else Printf.sprintf "pscroll-%d" leaf_id

let capture_scrolls st =
  let layout = Runtime.signal_get st.layout in
  let read l leaf_id =
    match Ui_services.dom_by_id (scroller_dom_id l leaf_id) with
    | Some el when el.Ui_services.connected () ->
        let px = el.Ui_services.scroll_top () in
        L.set_scroll l leaf_id px
    | _ -> l
  in
  let w = L.active layout in
  let l1 = List.fold_left read layout (List.map (fun (lf : L.leaf) -> lf.L.leaf_id) (L.all_leaves layout)) in
  let l2 = List.fold_left read l1 (List.map (fun (lf : L.leaf) -> lf.L.leaf_id) layout.strip) in
  let l3 = List.fold_left read l2 (List.map (fun (f : L.floating) -> f.flo_leaf.L.leaf_id) w.L.floating) in
  if l3 != layout then Runtime.signal_set st.layout l3

let apply st (f : L.t -> L.t) =
  capture_scrolls st;
  let before = (L.active (Runtime.signal_get st.layout)).L.focus in
  Runtime.signal_set st.layout (f (Runtime.signal_get st.layout));
  persist st;
  (* focus-follow: a newly focused strip card scrolls itself into view *)
  let layout = Runtime.signal_get st.layout in
  let now = (L.active layout).L.focus in
  if now <> before then
    match List.find_opt (fun (l : L.leaf) -> l.leaf_id = now) layout.strip with
    | Some leaf ->
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               match Ui_services.dom_by_id (Printf.sprintf "strip-pane-%d" leaf.leaf_id) with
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
  (* the restored active pane wins over the boot route: navigate the
     route to it once instead of letting the route sync overwrite it *)
  st.route_follow_once <- true;
  persist st


(* the focused leaf when it lives in the main tiling tree; strip cards
   own their leaf records too, so focus pointing at one falls back to
   the main leaf *)
let target_leaf_id layout =
  let w = L.active layout in
  let in_main =
    let rec walk node =
      match node with
      | L.Leaf lf -> lf.L.leaf_id = w.L.focus
      | L.Split sp -> walk sp.L.a || walk sp.L.b
    in
    walk w.L.root
  in
  if in_main then w.L.focus else main_leaf_id layout

let payload_of_route (r : Model.route) =
  match r with
  (* route page names are already decoded by Router.parse_path —
     decoding again breaks literal percent signs in page names *)
  | Model.Page name -> Some (L.Page name)
  | Model.Home | Model.Journals -> Some L.Home
  | Model.Plugin_page id -> Some (L.Plugin (id, None))
  | _ -> None

(* ping-pong guard: route->pane sync and pane->route navigation must not
   re-trigger each other *)
let navigating = ref false

let last_synced_route : Model.route option ref = ref None

let sync_pane_from_route st (r : Model.route) =
  if !navigating then begin
    navigating := false;
    last_synced_route := Some r
  end
  else if !last_synced_route = Some r then ()
  else begin
    last_synced_route := Some r;
    match payload_of_route r with
    | Some payload ->
        let layout = Runtime.signal_get st.layout in
        let mid = main_leaf_id layout in
        (match L.find_leaf_in layout mid with
         | Some leaf when leaf.L.payload <> payload ->
             (* route-driven navigation pushes history — the main pane
                is where most reference clicking happens *)
             apply st (fun l -> L.navigate l mid payload)
         | _ -> ())
    | None -> ()
  end

let nav_hash_of_payload payload =
  match payload with
  | L.Page name -> Some ("#/page/" ^ Ui_services.uri_encode_component name)
  | L.Home -> Some "#/journals"
  | L.Plugin (id, _) -> Some ("#/plugin/" ^ id)
  | _ -> None

(* after a user-driven operation on the main leaf, navigate the route so
   the embedded route-driven content follows *)
let follow_main_leaf st =
  let layout = Runtime.signal_get st.layout in
  let mid = main_leaf_id layout in
  match L.find_leaf_in layout mid with
  | Some leaf -> (
      match nav_hash_of_payload leaf.L.payload with
      | Some hash ->
          let current = Runtime.route () in
          let same =
            match current, leaf.L.payload with
            | Model.Page n, L.Page p -> n = p
            | (Model.Home | Model.Journals), L.Home -> true
            | _ -> false
          in
          if not same then begin
            navigating := true;
            Ui_services.nav_set_hash (Runtime.nav_hash hash)
          end
      | None -> ())
  | None -> ()

(* ---------- public mutations ---------- *)

let leaf_of_focus st = (L.active (Runtime.signal_get st.layout)).L.focus

(* write the leaf's model scroll offset into its live scroller once the
   content has had a chance to render — at navigate time the scroller is
   still empty, so retry on deferred beats until the offset sticks *)
let anchor_scroll st leaf_id px =
  if px > 0.5 then
    let rec attempt n =
      if n > 0 then
        ignore
          (Ui_services.timers_timeout
             (fun () ->
               let layout = Runtime.signal_get st.layout in
               match Ui_services.dom_by_id (scroller_dom_id layout leaf_id) with
               | Some el when el.Ui_services.connected () ->
                   el.Ui_services.set_scroll_top px;
                   if Float.abs (el.Ui_services.scroll_top () -. px) > 4. then attempt (n - 1)
               | _ -> attempt (n - 1))
             60)
    in
    attempt 12

let anchor_leaf st leaf_id =
  match L.find_leaf_in (Runtime.signal_get st.layout) leaf_id with
  | Some leaf -> anchor_scroll st leaf_id leaf.L.scroll
  | None -> ()

let navigate st leaf_id payload =
  apply st (fun l -> L.navigate l leaf_id payload);
  anchor_leaf st leaf_id

let go_back st leaf_id =
  apply st (fun l -> L.go_back l leaf_id);
  anchor_leaf st leaf_id;
  let layout = Runtime.signal_get st.layout in
  if leaf_id = main_leaf_id layout then follow_main_leaf st

let go_fwd st leaf_id =
  apply st (fun l -> L.go_fwd l leaf_id);
  anchor_leaf st leaf_id;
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
       commit as the split itself — a single static write per split *)
    let layout = Runtime.signal_get st.layout in
    let w = L.active layout in
    List.iter
      (fun (split_id, target) ->
        apply st (fun l -> L.set_ratio_anim l split_id target))
      (L.h_path_targets w.L.focus w.L.root)
  end

(* settle delay for split-close spring — matches the response-0.28
   damping-0.8 spring's effective squash time; the collapse hand-off
   happens just before the spring fully settles *)
let close_anim_ms = 300

let close_leaf st leaf_id =
  let pre = Runtime.signal_get st.layout in
  let collapse_target =
    match L.parent_split_of_leaf pre leaf_id with
    | Some (s, side) when s.L.dir = L.H -> Some (s.L.split_id, side)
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
              apply st (fun l -> L.close_leaf_real l leaf_id);
              let layout = Runtime.signal_get st.layout in
              if leaf_id = main_leaf_id layout then follow_main_leaf st;
              (* survivors spring back to equal column widths *)
              let layout = Runtime.signal_get st.layout in
              let w = L.active layout in
              List.iter
                (fun (split_id, target) ->
                  apply st (fun l -> L.set_ratio_anim l split_id target))
                (L.h_path_targets w.L.focus w.L.root))
            close_anim_ms)
   | None ->
       apply st (fun l -> L.close_leaf_real l leaf_id);
       let layout = Runtime.signal_get st.layout in
       if leaf_id = main_leaf_id layout then follow_main_leaf st)

(* ⇧click target: the right strip — a dock-owned column of content-sized
   panes outside the split tree *)
let open_in_strip st payload =
  apply st (fun l -> L.open_in_strip l payload)

let close_strip_leaf st leaf_id =
  apply st (fun l -> L.close_strip_leaf l leaf_id);
  (* cljs rule: the right dock closes itself once its last item goes away —
     the strip is the dock's content model in the tiling layout *)
  let layout = Runtime.signal_get st.layout in
  if layout.L.strip = [] && (Runtime.model ()).Model.right_sidebar_open then
    Runtime.send Action.Toggle_right_sidebar

let strip_has_panes st =
  let layout = Runtime.signal_get st.layout in
  layout.L.strip <> []

let focus st leaf_id = apply st (fun l -> L.focus_leaf l leaf_id)

let set_ratio st split_id ratio = apply st (fun l -> L.set_ratio l split_id ratio)

let set_scroll st leaf_id px =
  (* scroll position writes must not re-render: mutate the signal value
     in place through the normal setter but skip the generation bump —
     persistence happens on the next mutation *)
  Runtime.signal_set st.layout
    (L.set_scroll (Runtime.signal_get st.layout) leaf_id px)

let open_floating st payload ~x ~y ~w ~h =
  apply st (fun l -> L.open_floating l payload ~x ~y ~w ~h)

let close_floating st flo_id = apply st (fun l -> L.close_floating l flo_id)

let raise_floating st flo_id = apply st (fun l -> L.raise_floating l flo_id)

let toggle_zoom st leaf_id = apply st (fun l -> L.toggle_zoom l leaf_id)

(* unified back/forward entry: the focused pane's own history when it
   has entries, otherwise the browser-style route history (settings
   pages and other non-pane navigation still live there). The keymap
   (cmd+[ / cmd+]), the header buttons and the mouse X1/X2 platform
   events all funnel here *)
let nav_back st =
  let layout = Runtime.signal_get st.layout in
  let focus = (L.active layout).L.focus in
  if L.can_back layout focus then go_back st focus
  else Ui_services.nav_back ()

let nav_fwd st =
  let layout = Runtime.signal_get st.layout in
  let focus = (L.active layout).L.focus in
  if L.can_fwd layout focus then go_fwd st focus
  else Ui_services.nav_forward ()

(* ---------- workspaces ---------- *)

(* open a payload in a fresh header-tab workspace, then navigate its
   main pane to the payload — the click-modifier "new tab" target *)
let open_in_new_workspace st payload =
  apply st L.new_workspace;
  let layout = Runtime.signal_get st.layout in
  let mid = main_leaf_id layout in
  if mid >= 0 then apply st (fun l -> L.navigate l mid payload);
  (* the main leaf embeds the route-driven view: opening in a new tab
     re-points the route at the new workspace's document *)
  follow_main_leaf st

let new_workspace st = apply st L.new_workspace

let switch_workspace st ws_id =
  apply st (fun l -> L.switch_workspace l ws_id);
  (* capture_scrolls ran on the outgoing workspace inside apply; the
     incoming one's saved offsets restore now that its panes remount *)
  let layout = Runtime.signal_get st.layout in
  let w = L.active layout in
  List.iter
    (fun (leaf : L.leaf) -> if leaf.L.scroll > 0.5 then anchor_leaf st leaf.L.leaf_id)
    (L.leaves w.L.root);
  (* the main leaf embeds the route-driven view: switching tabs re-points
     the route at the incoming workspace's document *)
  follow_main_leaf st

let close_workspace st ws_id =
  apply st (fun l -> L.close_workspace l ws_id);
  (* closing the active tab activates a sibling workspace whose main leaf
     carries its own document — the route must follow *)
  follow_main_leaf st
let reorder_workspace st ws_id before_id = apply st (fun l -> L.reorder_workspace l ws_id before_id)

let cycle_workspace st dir =
  let layout = Runtime.signal_get st.layout in
  let ids = List.map (fun (w : L.workspace) -> w.L.ws_id) layout.L.workspaces in
  if List.length ids > 1 then begin
    let rec find_idx i = function
      | x :: _ when x = layout.L.active_ws -> i
      | _ :: rest -> find_idx (i + 1) rest
      | [] -> 0
    in
    let n = List.length ids in
    let next = (((find_idx 0 ids + dir) mod n) + n) mod n in
    switch_workspace st (List.nth ids next)
  end

(* browser/Obsidian vocabulary: mod+1..8 selects the nth tab, mod+9 the
   last one regardless of count *)
let select_workspace_index st i =
  let layout = Runtime.signal_get st.layout in
  let ids = List.map (fun (w : L.workspace) -> w.L.ws_id) layout.L.workspaces in
  let pick =
    if i = 8 then List.nth_opt ids (List.length ids - 1)
    else List.nth_opt ids i
  in
  match pick with
  | Some id -> switch_workspace st id
  | None -> ()

let close_active_workspace st =
  let layout = Runtime.signal_get st.layout in
  close_workspace st layout.L.active_ws

(* ---------- init ---------- *)

let init (ms : Model.t Signal.signal) : t =
  match !st_ref with
  (* the state is a process-wide singleton in production, but its signals
     belong to the mounting app's scheduler — a second app in the same
     process (test harnesses boot many) must re-create it or the reactive
     combinators mixing both schedulers throw *)
  | Some st when (match !model_signal with Some prev -> prev == ms | None -> false) -> st
  | _ ->
      let owner = Signal.signal_owner ms in
      let st =
        {
          layout = Signal.state owner (L.empty ());
          gen = Signal.state owner 0;
          repo = None;
          route_follow_once = false;
          last_main_leaf = -1;
          restore_pending = false;
        }
      in
      st_ref := Some st;
      model_signal := Some ms;
      Cmdk_state.nav_back_hook := (fun () -> nav_back st);
      Cmdk_state.nav_fwd_hook := (fun () -> nav_fwd st);
      Cmdk_state.workspace_new_hook := (fun () -> new_workspace st);
      Cmdk_state.workspace_close_hook := (fun () -> close_active_workspace st);
      Cmdk_state.workspace_cycle_hook := (fun dir -> cycle_workspace st dir);
      Cmdk_state.workspace_index_hook := (fun i -> select_workspace_index st i);
      Cmdk_state.page_nav_hook :=
        (fun uuid ->
          let layout = Runtime.signal_get st.layout in
          let mid = main_leaf_id layout in
          let target = target_leaf_id layout in
          if target <> mid && target >= 0 then begin
            (* the focused tiling pane owns navigation; the route-driven
               main leaf keeps the route in sync instead *)
            navigate st target (L.Page uuid);
            true
          end
          else false);
      (* follow graph switches: restore the per-graph layout document *)
      ignore
        (Signal.subscribe ~emit_initial:true ms (fun (m : Model.t) ->
             (match m.Model.repo with
              | Some repo when st.repo <> Some repo -> restore st repo
              | _ -> ());
             if st.repo <> None then begin
               let layout = Runtime.signal_get st.layout in
               let mid = main_leaf_id layout in
               (* the follow paths exist to re-point the route after
                  layout-driven changes — they are only legitimate while
                  nothing else has navigated. once an external navigation
                  lands (a hash the layout system never produced, e.g.
                  #/graphs or an in-app reference click), ownership of the
                  route belongs to that navigation and the follow must
                  yield, or it would rewrite the hash back to the main
                  leaf's document *)
               let external_navigation =
                 match !last_synced_route with
                 | None -> false
                 | Some lr -> lr <> m.Model.route
               in
               if (not external_navigation)
                  && (st.route_follow_once || (mid <> st.last_main_leaf && st.last_main_leaf <> -1)) then begin
                 (* boot restore OR the main leaf changed identity
                    structurally (split collapse): the route must follow
                    the new main pane — overwriting it would clobber the
                    page the user is looking at. non-document routes
                    (#/graphs, settings, …) are intentional user
                    navigation — a re-boot while standing on one must not
                    hijack it back to the main leaf *)
                 st.route_follow_once <- false;
                 (match payload_of_route m.Model.route with
                  | Some _ -> follow_main_leaf st
                  | None -> ());
                 (* the follow path owns this route now even when it
                    no-ops; without the stamp the external-navigation
                    guard above would never engage *)
                 last_synced_route := Some m.Model.route
               end
               else sync_pane_from_route st m.Model.route;
               st.last_main_leaf <- mid
             end));
      st

let ensure ms = init ms

let get () =
  match !st_ref with
  | Some st -> st
  | None -> failwith "layout_state used before init"
