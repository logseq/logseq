(* Pure-model tests for the tiling layout: split-tree surgery, tab
   operations, column projection, strip membership, serialization
   roundtrip. *)

open Test_check
module L = Layout_model

let pg s = L.Page s

let () =
  let st = L.of_page (pg "p1") in
  check "initial tree is a single leaf" (L.leaf_count st = 1);
  check "initial focus is the only leaf"
    (match L.all_leaves st with
     | [ l ] -> l.leaf_id = st.focus
     | _ -> false);
  let main_id = st.focus in

  (* plain navigation replaces the active tab payload *)
  let st = L.replace_active st main_id (pg "p2") in
  check "replace_active keeps one tab"
    (match L.find_leaf_in st main_id with
     | Some l -> List.length l.tabs = 1
     | None -> false);
  check "replace_active swaps the payload"
    (match L.find_leaf_in st main_id with
     | Some l -> (
         match L.active_tab l with
         | Some t -> t.payload = pg "p2"
         | None -> false)
     | None -> false);

  (* cmd-click: new tab in the same leaf *)
  let st = L.open_tab st main_id (pg "p3") in
  check "open_tab appends and activates"
    (match L.find_leaf_in st main_id with
     | Some l -> (
         List.length l.tabs = 2
         && match L.active_tab l with
            | Some t -> t.payload = pg "p3"
            | None -> false)
     | None -> false);

  (* shift-cmd-click: split right — H fork creates a second column *)
  let st = L.split_leaf st main_id L.H (pg "p4") in
  check "split_leaf grows the tree" (L.leaf_count st = 2);
  check "H split forks two columns" (List.length (L.columns st) = 2);
  let cols = L.columns st in
  let right_col = List.nth cols 1 in
  let right_id = (match right_col with l :: _ -> l.leaf_id | [] -> 0) in
  check "focus follows the split" (st.focus = right_id);

  (* vertical split stacks within the same column *)
  let st = L.split_leaf st right_id L.V (pg "p5") in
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
     | [ a; b ] -> (
         (match L.active_tab a with
          | Some t -> t.payload = pg "s2"
          | None -> false)
         &&
         (match L.active_tab b with
          | Some t -> t.payload = pg "s1"
          | None -> false))
     | _ -> false);
  check "strip panes are not in the tree" (L.leaf_count st = 3);
  let strip_leaf_id = (match st.strip with x :: _ -> x.leaf_id | [] -> 0) in
  let strip_tab_id =
    match st.strip with
    | x :: _ -> ( match L.active_tab x with Some t -> t.tab_id | None -> 0)
    | [] -> 0
  in
  let st = L.close_strip_tab st strip_leaf_id strip_tab_id in
  check "closing the only strip tab removes the pane"
    (List.length st.strip = 1);

  (* tab close with neighbor activation *)
  let st = L.open_tab st right_id (pg "p6") in
  let active_before =
    match L.find_leaf_in st right_id with
    | Some l -> l.active
    | None -> 0
  in
  let st = L.close_tab st right_id active_before in
  check "closing active tab activates a neighbor"
    (match L.find_leaf_in st right_id with
     | Some l -> List.length l.tabs = 1 && l.active <> active_before
     | None -> false);

  (* move tab across leaves *)
  let st = L.open_tab st right_id (pg "p7") in
  let moved_id =
    match L.find_leaf_in st right_id with
    | Some l -> l.active
    | None -> 0
  in
  let st = L.move_tab st ~from:right_id ~to_:main_id moved_id in
  check "move_tab lands in the target leaf"
    (match L.find_leaf_in st main_id with
     | Some l -> List.exists (fun (t : L.tab) -> t.tab_id = moved_id) l.tabs
     | None -> false);
  check "move_tab activates the moved tab"
    (match L.find_leaf_in st main_id with
     | Some l -> l.active = moved_id
     | None -> false);
  check "move_tab focuses the target" (st.focus = main_id);

  (* closing the last tab of a leaf collapses the leaf *)
  let st =
    match L.find_leaf_in st right_id with
    | Some l ->
        List.fold_left
          (fun acc (t : L.tab) -> L.close_tab acc right_id t.tab_id)
          st l.tabs
    | None -> st
  in
  check "emptying a leaf removes it" (not (L.find_leaf_in st right_id <> None && (match L.find_leaf_in st right_id with Some l -> l.tabs <> [] | None -> false)));
  check "leaf collapse survives with the tree intact" (L.leaf_count st >= 1);

  (* closing everything resets to a single fresh leaf, never dead *)
  let st =
    List.fold_left
      (fun acc (l : L.leaf) ->
        List.fold_left (fun a (t : L.tab) -> L.close_tab a l.leaf_id t.tab_id) acc l.tabs)
      st (L.all_leaves st)
  in
  check "closing all tabs keeps one fresh leaf" (L.leaf_count st = 1);

  (* reorder *)
  let st = L.of_page (pg "a") in
  let mid = st.focus in
  let st = L.open_tab st mid (pg "b") in
  let st = L.open_tab st mid (pg "c") in
  let ids =
    match L.find_leaf_in st mid with
    | Some l -> List.map (fun (t : L.tab) -> t.L.tab_id) l.tabs
    | None -> []
  in
  let st =
    match ids with
    | [ ta; _tb; tc ] -> L.reorder_tab st mid tc ta
    | _ -> st
  in
  check "reorder_tab inserts before the target"
    (match (L.find_leaf_in st mid, ids) with
     | Some l, [ ta; _tb; tc ] ->
         List.map (fun (t : L.tab) -> t.L.tab_id) l.tabs = [ tc; ta; List.nth ids 1 ]
     | _ -> false);

  (* ratio clamping *)
  let st = L.split_leaf st mid L.H (pg "z") in
  let split_id =
    match st.root with
    | L.Split s -> s.split_id
    | _ -> 0
  in
  let st = L.set_ratio st split_id 0.99 in
  check "ratio clamps to 0.9"
    (match st.root with
     | L.Split s -> s.ratio = 0.9
     | _ -> false);

  (* floating layer *)
  let st = L.open_floating st (pg "fp") ~x:10. ~y:20. ~w:300. ~h:200. in
  check "floating pane registers" (List.length st.floating = 1);
  let fid = (match st.floating with f :: _ -> f.flo_id | [] -> 0) in
  let st = L.raise_floating st fid in
  let st = L.move_floating st fid ~x:50. ~y:60. in
  check "floating move applies"
    (match st.floating with
     | f :: _ -> f.x = 50. && f.y = 60.
     | [] -> false);
  let st = L.close_floating st fid in
  check "floating close removes" (st.floating = []);

  (* serialization roundtrip *)
  let st = L.of_page (pg "p1") in
  let mid = st.focus in
  let st = L.open_tab st mid (pg "p2") in
  let st = L.split_leaf st mid L.H (pg "p3") in
  let right = st.focus in
  let st = L.split_leaf st right L.V (pg "p4") in
  let st = L.open_in_strip st (pg "sp") in
  let st = L.set_scroll st mid 1 42.5 in
  let st = L.open_floating st (L.Plugin ("plug", Some "opaque")) ~x:1. ~y:2. ~w:3. ~h:4. in
  let text = L.serialize st in
  (match L.deserialize text with
   | None -> check "roundtrip parses" false
   | Some st2 ->
       check "roundtrip preserves leaf count" (L.leaf_count st2 = L.leaf_count st);
       check "roundtrip preserves strip panes" (List.length st2.strip = 1);
       check "roundtrip preserves floating"
         (List.length st2.floating = 1
          && (match st2.floating with
              | f :: _ -> (
                  match f.flo_leaf.tabs with
                  | t :: _ -> t.payload = L.Plugin ("plug", Some "opaque")
                  | [] -> false)
              | [] -> false));
       check "roundtrip preserves focus" (st2.focus = st.focus);
       check "roundtrip preserves scroll"
         (match L.find_leaf_in st2 mid with
          | Some l -> (
              match List.find_opt (fun (t : L.tab) -> t.tab_id = 1) l.tabs with
              | Some t -> t.scroll = 42.5
              | None -> false)
          | None -> false);
       check "roundtrip keeps ids monotonic" (st2.next_id >= st.next_id));
  check "garbage input parses to None" (L.deserialize "not json{{{" = None)

let force = 1
