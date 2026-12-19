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
       (* new_workspace remaps every leaf id in the clone, so main_id
          lives only in the original workspace — switch back before the
          history lookup *)
       let st2 = L.switch_workspace st2 ws0 in
       check "roundtrip keeps nav history"
         (match L.find_leaf_in st2 main_id with
          | Some l -> l.L.back <> []
          | None -> false)
   | None -> check "roundtrip deserializes" false)

let force = ()
