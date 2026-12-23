(* Pure-model tests for the workspace tiling layout: split-tree surgery,
   per-pane navigation history, column projection, strip membership,
   workspace switching, serialization roundtrip. *)

open Test_check
module L = Layout_model

let pg s = L.Page s

let focus_of st = (L.active st).L.focus

let single_leaf (w : L.workspace) =
  match w.L.root with
  | L.Leaf leaf -> leaf
  | L.Split _ -> invalid_arg "expected a single-leaf workspace"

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
  let base = L.of_page (pg "join-left") in
  let active_ws = base.L.active_ws in
  let left_id = focus_of base in
  let base = L.navigate base left_id (pg "join-left-current") in
  let base = L.set_scroll base left_id 18. in
  let opened = L.open_workspace base (pg "join-right") in
  let source_ws = opened.L.active_ws in
  let right_id = focus_of opened in
  let opened = L.navigate opened right_id (pg "join-right-current") in
  let opened = L.set_scroll opened right_id 42. in
  let with_child = L.open_workspace opened (pg "join-child") in
  let child_ws = with_child.L.active_ws in
  let st = L.switch_workspace with_child active_ws in
  let left = single_leaf (L.active base) and right = single_leaf (L.active opened) in
  let join source = L.join_workspace (L.switch_workspace source active_ws) source_ws in
  check "join requires a distinct existing single tab"
    (L.join_workspace st active_ws = st && L.join_workspace st 999999 = st);
  let floating = L.open_floating opened (pg "float") ~x:0. ~y:0. ~w:10. ~h:10. in
  check "joining cannot discard a floating pane"
    (join floating = L.switch_workspace floating active_ws);
  let split = L.split_leaf opened right_id L.H (pg "extra") in
  check "join rejects a split source"
    (join split = L.switch_workspace split active_ws);
  let triple = L.join_workspace split active_ws in
  check "join inserts an existing tab to the right of the focused pane"
    (L.all_leaves triple = L.all_leaves split @ [left] && focus_of triple = left_id);
  let four = L.split_leaf triple right_id L.H (pg "middle") in
  check "split inserts next to the chosen pane while keeping other histories"
    (match L.all_leaves four with
     | [a; b; c; d] -> a = right && b.payload = pg "middle" && focus_of four = b.leaf_id
                        && c.payload = pg "extra" && d = left
     | _ -> false);
  let closed = L.close_leaf_real four (focus_of four) in
  check "closing a middle pane focuses its right neighbor"
    (L.all_leaves closed = L.all_leaves triple && focus_of closed = focus_of split);
  check "closing the last pane focuses its left neighbor"
    (focus_of (L.close_leaf_real triple left_id) = focus_of split);
  check "a stale split target cannot steal focus"
    (L.split_leaf four 999999 L.H (pg "missing") = four);
  let joined = join st in
  let pair = L.active joined in
  check "joining moves the complete right leaf into an even horizontal split"
    (pair.ws_id = active_ws && pair.focus = right_id && L.leaves pair.root = [left; right]
     && match pair.root with Split {dir = H; ratio = 0.5; _} -> true | _ -> false);
  check "join removes only the source tab and clears its opener references"
    (match joined.workspaces with
     | [_; child] -> child.ws_id = child_ws && child.opener = None
     | _ -> false);
  let split_id = match pair.root with Split s -> s.split_id | _ -> assert false in
  let resized = L.set_ratio joined split_id 0.35 in
  let swapped = L.swap_panes resized in
  check "swap preserves the divider, focus and both pane histories"
    (focus_of swapped = right_id && L.all_leaves swapped = [right; left]
     && L.swap_panes swapped = resized);
  let minimized = L.minimize_leaf resized right_id in
  let maximized = L.active minimized in
  check "minimize switches focus and restore keeps the visible pane focused"
    (maximized.zoomed = left_id && maximized.focus = left_id
     && L.restore_split minimized = L.focus_leaf resized left_id
     && (L.active (L.minimize_leaf resized left_id)).zoomed = right_id);
  check "closing the hidden pane leaves an ordinary tab"
    ((L.active (L.close_leaf_real minimized right_id)).zoomed = 0);
  let nested = L.split_leaf resized right_id L.V (pg "nested") in
  check "two-pane controls ignore nested splits and stale leaves"
    (L.swap_panes nested = nested && L.minimize_leaf nested left_id = nested
     && L.minimize_leaf resized 999999 = resized);
  let separate layout = L.separate_workspace layout active_ws in
  let separated = separate resized in
  check "separate preserves both complete leaves in adjacent tabs and follows focus"
    (match separated.workspaces with
     | [a; b; c] ->
         a.ws_id = active_ws && b.ws_id = separated.active_ws && c.ws_id = child_ws
         && a.zoomed = 0 && b.zoomed = 0 && single_leaf a = left && single_leaf b = right
     | _ -> false);
  check "separating an inactive split keeps the active tab"
    ((separate (L.switch_workspace minimized child_ws)).active_ws = child_ws);
  check "separate ignores single tabs and stale workspace ids"
    (separate separated = separated && L.separate_workspace resized 999999 = resized);
  List.iter (fun layout ->
    check "split state survives reload" (L.deserialize (L.serialize layout) = Some layout))
    [joined; minimized; swapped; separated]

let force = ()
