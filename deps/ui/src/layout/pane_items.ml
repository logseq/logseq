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

let rekey_item leaf_id (it : Sidebar_state.item) =
  { it with Sidebar_state.key = pane_scope leaf_id }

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
             breadcrumb = [];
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
  | L.Plugin _ | L.Browser _ | L.Terminal _ ->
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
       Hashtbl.remove loading key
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
                Hashtbl.replace items key (rekey_item leaf_id it);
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
    Hashtbl.reset loading
  end;
  let layout = Runtime.signal_get st.Layout_state.layout in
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
                     Hashtbl.replace items key
                       (rekey_item key fresh);
                     Runtime.signal_set st.Layout_state.gen
                       (Runtime.signal_get st.Layout_state.gen + 1));
                   Js.Promise.resolve ()))
        )
        keys

let hook_installed = ref false

(* follow graph switches: pane content is per-repo *)
let init st =
  ignore
    (Signal.subscribe ~emit_initial:true (Signal.value st.Layout_state.layout)
       (fun _ -> ensure_loads st));
  if not !hook_installed then (
    hook_installed := true;
    ignore (Runtime.on_sync (fun _affected -> refresh_all st)));
  ensure_loads st
