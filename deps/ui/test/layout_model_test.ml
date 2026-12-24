(* Pure-model tests for the workspace tiling layout: split-tree surgery,
   per-pane navigation history, column projection, strip membership,
   workspace switching, serialization roundtrip. *)

open Test_check
module L = Layout_model

let pg s = L.Page s

let focus_of st = (L.active st).L.focus

let () =
  let st = L.of_page (pg "p1") in
  check "initial tree is a single leaf" (L.leaf_count st = 1);
  check "initial focus is the only leaf"
    (match L.all_leaves st with
     | [ l ] -> l.leaf_id = focus_of st
     | _ -> false);
  let main_id = focus_of st in

  (* navigation replaces the payload and pushes history *)
  let st = L.navigate st main_id (pg "p2") in
  check "navigate swaps the payload"
    (match L.find_leaf_in st main_id with
     | Some l -> l.L.payload = pg "p2"
     | None -> false);
  check "navigate pushes back history"
    (match L.find_leaf_in st main_id with
     | Some l -> (
         match l.L.back with
         | h :: _ -> h.L.h_payload = pg "p1"
         | [] -> false)
     | None -> false);

  (* back/forward walk the pane-local history *)
  let st = L.navigate st main_id (pg "p3") in
  let st = L.go_back st main_id in
  check "go_back restores the previous payload"
    (match L.find_leaf_in st main_id with
     | Some l -> l.L.payload = pg "p2"
     | None -> false);
  let st = L.go_back st main_id in
  check "go_back twice reaches the first page"
    (match L.find_leaf_in st main_id with
     | Some l -> l.L.payload = pg "p1"
     | None -> false);
  let st = L.go_fwd st main_id in
  check "go_fwd moves forward again"
    (match L.find_leaf_in st main_id with
     | Some l -> l.L.payload = pg "p2"
     | None -> false);
  check "can_back/can_fwd reflect the stacks"
    (L.can_back st main_id && L.can_fwd st main_id);

  (* a fresh navigate clears the forward stack *)
  let st = L.navigate st main_id (pg "p4") in
  check "navigate clears forward history"
    (match L.find_leaf_in st main_id with
     | Some l -> l.L.fwd = []
     | None -> false);

  (* shift-cmd-click: split right — H fork creates a second column *)
  let st = L.split_leaf st main_id L.H (pg "p5") in
  check "split_leaf grows the tree" (L.leaf_count st = 2);
  check "H split forks two columns" (List.length (L.columns st) = 2);
  let cols = L.columns st in
  let right_col = List.nth cols 1 in
  let right_id = (match right_col with l :: _ -> l.leaf_id | [] -> 0) in
  check "focus follows the split" (focus_of st = right_id);

  (* vertical split stacks within the same column *)
  let st = L.split_leaf st right_id L.V (pg "p6") in
  check "V split stays in one column"
    (List.length (L.columns st) = 2);
  check "V split stacks two rows in the column"
    (match List.nth (L.columns st) 1 with
     | [ _; _ ] -> true
     | _ -> false);

  (* strip panes live outside the split tree, newest first *)
  let st = L.open_in_strip st (pg "s1") in
  let st = L.open_in_strip st (pg "s2") in
  check "strip panes register newest first"
    (match st.L.strip with
     | [ a; b ] -> a.L.payload = pg "s2" && b.L.payload = pg "s1"
     | _ -> false);
  check "strip panes are not in the tree" (L.leaf_count st = 3);
  let strip_leaf_id = (match st.strip with x :: _ -> x.leaf_id | [] -> 0) in
  let st = L.close_strip_leaf st strip_leaf_id in
  check "closing a strip leaf removes it"
    (List.length st.L.strip = 1);

  (* leaf close collapses the split tree *)
  let before = L.leaf_count st in
  let st = L.close_leaf_real st right_id in
  check "closing a leaf shrinks the tree" (L.leaf_count st = before - 1);

  (* workspaces: clone, switch, close *)
  let ws0 = st.L.active_ws in
  let st = L.new_workspace st in
  check "new workspace becomes active" (st.L.active_ws <> ws0);
  check "new workspace clones the layout"
    (L.leaf_count st = L.leaf_count { st with active_ws = ws0 });
  check "cloned split panes have no inherited navigation"
    (List.for_all (fun (l : L.leaf) -> l.back = [] && l.fwd = []) (L.all_leaves st));
  let ws1 = st.L.active_ws in
  let st = L.switch_workspace st ws0 in
  check "switch_workspace returns" (st.L.active_ws = ws0);
  let st = L.close_workspace st ws1 in
  check "closing the inactive workspace removes it"
    (List.length st.L.workspaces = 1);
  let st = L.close_workspace st ws0 in
  check "the last workspace cannot close"
    (List.length st.L.workspaces = 1);

  (* floating layer is per-workspace *)
  let st = L.open_floating st (pg "f1") ~x:10. ~y:10. ~w:200. ~h:200. in
  check "floating panes register in the active workspace"
    (List.length (L.active st).L.floating = 1);
  let flo_id = (match (L.active st).floating with f :: _ -> f.flo_id | [] -> 0) in
  let float_leaf = (List.hd (L.active st).floating).flo_leaf.leaf_id in
  let visited = L.navigate st float_leaf (pg "f2") in
  let copied = L.new_workspace (L.go_back visited float_leaf) in
  let fresh = (List.hd (L.active copied).floating).flo_leaf in
  check "cloned floats keep their destination without Forward"
    (fresh.payload = pg "f1" && fresh.fwd = [] && fresh.leaf_id <> float_leaf);
  let st = L.close_floating st flo_id in
  check "closing a floating pane removes it"
    ((L.active st).L.floating = []);

  (* serialization roundtrip preserves tree, history and workspaces *)
  let st = L.navigate st main_id (pg "roundtrip") in
  let st = L.new_workspace st in
  let text = L.serialize st in
  (match L.deserialize text with
   | Some st2 ->
       check "roundtrip keeps the leaf count"
         (L.leaf_count st2 = L.leaf_count st);
       check "roundtrip keeps workspaces"
         (List.length st2.L.workspaces = List.length st.L.workspaces);
       check "roundtrip keeps nav history"
         (match L.find_leaf_in (L.switch_workspace st2 ws0) main_id with
          | Some l -> l.L.back <> []
          | None -> false)
   | None -> check "roundtrip deserializes" false)

let () =
  let first = L.of_page (pg "start") in
  let source = L.new_workspace first in
  let mid = focus_of source in
  let file = L.File {js|notes/中😀 100%.edn|js} in
  let between_visits payload =
    let st = L.navigate source mid payload in
    L.go_back (L.navigate st mid file) mid
  in
  let named = between_visits (pg "name") in
  let renamed = L.replace_payload named mid (pg "uuid") in
  check "replacing an address preserves both history stacks"
    (L.can_back renamed mid && L.can_fwd renamed mid
     && (List.hd (L.all_leaves renamed)).payload = pg "uuid");
  let removed = L.discard_current renamed mid in
  check "discarding a page keeps the next visit and skips the deleted page"
    ((List.hd (L.all_leaves removed)).payload = pg "start"
     && (List.hd (L.all_leaves (L.go_fwd removed mid))).payload = file);
  let source = between_visits (L.Screen All_pages) in
  let third = L.new_workspace source in
  let fourth = L.new_workspace third in
  let select_source st = L.switch_workspace st source.active_ws in
  let a = L.open_workspace (select_source fourth) (pg "a") in
  let b = L.open_workspace (select_source a) (pg "b") in
  let ids st = List.map (fun (w : L.workspace) -> w.ws_id) st.L.workspaces in
  check "references follow earlier siblings in the middle of the strip"
    (ids b = [first.active_ws; source.active_ws; a.active_ws; b.active_ws;
              third.active_ws; fourth.active_ws]);
  check "a reference is the first visit in its own pane"
    (match L.all_leaves b with
     | [{payload = Page "b"; back = []; fwd = []; _}] -> true
     | _ -> false);
  let nested = L.open_workspace (L.switch_workspace b a.active_ws) (pg "nested") in
  let last = L.open_workspace (select_source nested) (pg "last") in
  check "a nested reference does not separate later siblings from their opener"
    (ids last = [first.active_ws; source.active_ws; a.active_ws; nested.active_ws;
                 b.active_ws; last.active_ws; third.active_ws; fourth.active_ws]);
  let restored = Option.get (L.deserialize (L.serialize b)) in
  let closed = L.close_workspace restored b.active_ws in
  check "closing returns to the opener with both stacks intact"
    (L.active closed = L.active source);
  let orphan = L.close_workspace b source.active_ws in
  check "closing the opener releases its children"
    ((L.active orphan).opener = None
     && (L.close_workspace orphan b.active_ws).active_ws = third.active_ws);
  let moved = L.reorder_workspace b b.active_ws (-1) in
  check "dragging a tab preserves its opener"
    ((L.close_workspace moved b.active_ws).active_ws = source.active_ws)

let () =
  let base = L.of_page (pg "p1") in
  let leaf_id = focus_of base in
  let newer = L.open_workspace base (pg "new-tab") in
  let update =
    { L.su_home = Some base.active_ws
    ; su_leaf = Option.get (L.find_leaf_in base leaf_id)
    ; su_offset = 400.
    }
  in
  let merged = L.merge_scroll_values ~previous:base [ update ] newer in
  check "unload scroll merge preserves newer workspace structure"
    (L.serialize (L.without_scrolls merged) = L.serialize (L.without_scrolls newer));
  check "unload scroll merge reaches a matching inactive-workspace leaf"
    (match L.find_leaf_in (L.switch_workspace merged base.active_ws) leaf_id with
     | Some leaf -> leaf.scroll = 400.
     | None -> false);
  let wrong_workspace = L.merge_scroll_values ~previous:base [ { update with L.su_home = Some 999 } ] newer in
  check "unload scroll merge requires the workspace to match"
    (match L.find_leaf_in (L.switch_workspace wrong_workspace base.active_ws) leaf_id with
     | Some leaf -> leaf.scroll = 0.
     | None -> false);
  let navigated = L.open_workspace (L.navigate base leaf_id (pg "other-page")) (pg "new-tab") in
  let rejected = L.merge_scroll_values ~previous:base [ update ] navigated in
  check "unload scroll merge does not cross a changed payload"
    (match L.find_leaf_in (L.switch_workspace rejected base.active_ws) leaf_id with
     | Some leaf -> leaf.scroll = 0.
     | None -> false);
  let revisited =
    L.open_workspace
      (L.navigate (L.navigate base leaf_id (pg "other-page")) leaf_id (pg "p1"))
      (pg "new-tab")
  in
  let rejected_revisit = L.merge_scroll_values ~previous:base [ update ] revisited in
  check "unload scroll merge does not cross a revisited payload"
    (match L.find_leaf_in (L.switch_workspace rejected_revisit base.active_ws) leaf_id with
     | Some leaf -> leaf.scroll = 0.
     | None -> false);
  let latest_scroll = L.set_scroll base leaf_id 95. in
  let captured =
    { update with L.su_leaf = Option.get (L.find_leaf_in latest_scroll leaf_id)
                ; su_offset = 95. }
  in
  let pending = L.merge_scroll_values ~previous:base [ captured ] base in
  check "unload keeps a scroll captured before the scheduled save"
    (match L.find_leaf_in pending leaf_id with
     | Some leaf -> leaf.scroll = 95.
     | None -> false);
  let untouched = { update with L.su_offset = 0. } in
  let untouched_merge = L.merge_scroll_values ~previous:base [ untouched ] latest_scroll in
  check "untouched unload scroll does not overwrite a newer saved position"
    (match L.find_leaf_in untouched_merge leaf_id with
     | Some leaf -> leaf.scroll = 95.
     | None -> false);
  let explicit_top = { untouched with L.su_leaf = Option.get (L.find_leaf_in latest_scroll leaf_id) } in
  let explicit_top_merge = L.merge_scroll_values ~previous:latest_scroll [ explicit_top ] latest_scroll in
  check "an explicit unload top scroll still writes zero"
    (match L.find_leaf_in explicit_top_merge leaf_id with
     | Some leaf -> leaf.scroll = 0.
     | None -> false);
  check "a new anchored visit lets block reveal own scrolling"
    (not
       (Layout_state.restores_scroll Layout_state.Fresh_route_commit
          (L.Anchored_page ("p1", "ls-block-b")) 0.));
  check "a nonzero anchored visit keeps its saved scroll"
    (Layout_state.restores_scroll Layout_state.Fresh_route_commit
       (L.Anchored_page ("p1", "ls-block-b")) 320.);
  check "a stored anchored visit restores its zero scroll"
    (Layout_state.restores_scroll Layout_state.Stored_position
       (L.Anchored_page ("p1", "ls-block-b")) 0.);
  check "an unanchored zero visit still resets the shared scroller"
    (Layout_state.restores_scroll Layout_state.Fresh_route_commit (pg "p1") 0.)

let force = ()

(* workspace tab rename tracking: the strip recomputes titles only when a
   broadcast touches an entity a leaf points at, so the key matching must
   cover tree, floating and strip leaves and ignore unrelated entities *)
let () =
  let uuid_a = "11111111-1111-4111-8111-111111111111" in
  let uuid_b = "22222222-2222-4222-8222-222222222222" in
  let uuid_c = "33333333-3333-4333-8333-333333333333" in
  check "payload_uuid accepts canonical uuid page payloads"
    (Layout_state.payload_uuid (pg uuid_a) = Some uuid_a);
  check "payload_uuid rejects plain-name payloads"
    (Layout_state.payload_uuid (pg "some-page") = None);
  check "payload_uuid accepts anchored and block payloads"
    (Layout_state.payload_uuid (L.Anchored_page (uuid_a, "h")) = Some uuid_a
     && Layout_state.payload_uuid (L.Block uuid_b) = Some uuid_b);
  check "payload_uuid ignores fixed payloads"
    (Layout_state.payload_uuid L.Contents = None
     && Layout_state.payload_uuid L.Home = None);
  let st = L.of_page (pg uuid_a) in
  let leaf_id = (L.active st).focus in
  let st = L.open_in_strip st (pg uuid_b) in
  let st = L.navigate st leaf_id (pg uuid_a) in
  let uuids = Layout_state.layout_uuids st in
  check "layout_uuids covers tree and strip leaves"
    (List.mem uuid_a uuids && List.mem uuid_b uuids);
  check "layout_uuids skips non-uuid payloads"
    (not (List.mem "some-page" uuids));
  let hit key = Layout_state.entity_key_hit uuids key in
  check "entity key for a leaf uuid hits"
    (hit (Wire.Array [ Wire.Keyword "entity"; Wire.Uuid uuid_a ]));
  check "entity key for a strip uuid hits"
    (hit (Wire.Array [ Wire.Keyword "entity"; Wire.Uuid uuid_b ]));
  check "entity key for an unrelated uuid misses"
    (not (hit (Wire.Array [ Wire.Keyword "entity"; Wire.Uuid uuid_c ])));
  check "non-entity keys miss"
    (not (hit (Wire.Array [ Wire.Keyword "route-page"; Wire.Uuid uuid_a ]))
     && not (hit (Wire.Array [ Wire.Keyword "entity" ]))
     && not (hit (Wire.Keyword "entity")))
