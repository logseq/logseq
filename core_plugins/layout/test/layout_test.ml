open Plugin_test
(* Pure-model tests for the workspace tiling layout: split-tree surgery,
   per-pane navigation history, column projection,
   workspace switching, serialization roundtrip. *)

open Test_check
module L = Layout_model

let page_suffixes = [""; Unicode_samples.plugin_mixed]

let page suffix name = L.Page (name ^ suffix)

let focus_of st = (L.active st).L.focus

let single_leaf (w : L.workspace) =
  match w.L.root with
  | L.Leaf leaf -> leaf
  | L.Split _ -> invalid_arg "expected a single-leaf workspace"

let test_navigation suffix =
  let pg = page suffix in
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

  (* leaf close collapses the split tree *)
  let before = L.leaf_count st in
  let st = L.close_leaf_real st right_id in
  check "closing a leaf shrinks the tree" (L.leaf_count st = before - 1);

  (* workspaces: clone, switch, close *)
  let ws0 = st.L.active_ws in
  let before_tab = st in
  let st = L.new_workspace st in
  check "new workspace becomes active" (st.L.active_ws <> ws0);
  check "a new tab opens the focused document alone, without its history"
    (match L.all_leaves st, L.find_leaf (L.active before_tab).focus (L.active before_tab).root with
     | [ l ], Some source -> l.payload = source.payload && l.back = [] && l.fwd = []
                             && l.leaf_id <> source.leaf_id
     | _ -> false);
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
  check "floating panes stay with their tab"
    ((L.active (L.new_workspace st)).floating = []);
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
          | Some l -> l.L.payload = pg "roundtrip" && l.L.back <> []
          | None -> false)
   | None -> check "roundtrip deserializes" false)

let test_workspace_history suffix =
  let pg = page suffix in
  let first = L.of_page (pg "start") in
  let source = L.new_workspace first in
  let mid = focus_of source in
  let file = L.File ("notes/" ^ suffix ^ Unicode_samples.han_grin ^ " 100%.edn") in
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
     | [{payload = payload_b; back = []; fwd = []; _}] -> payload_b = pg "b"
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

let test_joins suffix =
  let pg = page suffix in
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
  let ids st = List.map (fun (l : L.leaf) -> l.leaf_id) (L.all_leaves st) in
  let shares st = List.map snd (L.fractions (L.active st).root) in
  let near a b = List.for_all2 (fun a b -> Float.abs (a -. b) < 0.001) a b in
  let extra = focus_of split in
  let triple = L.join_workspace split active_ws in
  check "join inserts an existing tab to the right of the focused pane"
    (L.all_leaves triple = L.all_leaves split @ [left] && focus_of triple = left_id);
  check "join moves every pane of a split tab"
    (let st = join split in ids st = [left_id; right_id; extra] && focus_of st = extra);
  check "a tab dropped on a slot opens in that slot"
    (ids (L.join_workspace ~index:0 split active_ws) = [left_id; right_id; extra]);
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
     && near (shares joined) [0.5; 0.5]);
  check "join removes only the source tab and clears its opener references"
    (match joined.workspaces with
     | [_; child] -> child.ws_id = child_ws && child.opener = None
     | _ -> false);
  let resize shares st = L.with_columns st
      (List.map2 (fun l share -> L.Leaf l, share) (L.all_leaves st) shares) in
  let resized = resize [0.35; 0.65] joined in
  let moved = L.move_leaf resized right_id 0 in
  check "moving a pane carries its width, history and focus"
    (L.all_leaves moved = [right; left] && near (shares moved) [0.65; 0.35]
     && focus_of moved = right_id);
  check "moving a pane to its own place or a stale pane changes nothing"
    (L.move_leaf resized right_id 1 = resized && L.move_leaf resized 999999 0 = resized);
  let last = L.move_leaf four right_id 3 in
  check "a pane moves across several columns" (ids last = List.tl (ids four) @ [right_id]);
  check "balancing gives every column the same width"
    (near (shares (L.equalize (resize [0.1; 0.2; 0.3; 0.4] four))) [0.25; 0.25; 0.25; 0.25]);
  let minimized = L.minimize_leaf resized right_id in
  check "minimizing leaves its neighbor focused and remembers the pane"
    (ids minimized = [left_id] && focus_of minimized = left_id
     && L.workspace_leaves (L.active minimized) = [left; right]);
  check "the last visible pane cannot be minimized"
    (L.minimize_leaf minimized left_id = minimized);
  check "the last pane stays mounted until it shows another page"
    (let alone = L.close_leaf_real resized right_id in
     L.tiled (L.active minimized) && L.tiled (L.active alone)
     && not (L.tiled (L.active (L.navigate alone left_id (pg "elsewhere"))))
     && L.tiled (L.active (L.navigate minimized left_id (pg "elsewhere"))));
  let restored = L.restore_leaf minimized right_id in
  check "a restored pane returns to its place with focus"
    (L.all_leaves restored = [left; right] && focus_of restored = right_id
     && near (shares restored) [0.35; 0.65]
     && (L.active restored).minimized = []);
  let two_down = L.minimize_leaf (L.minimize_leaf four (List.nth (ids four) 1)) right_id in
  check "minimizing adjacent columns leaves the far column unchanged"
    (L.leaf_count two_down = 2 && List.length (L.active two_down).minimized = 2
     && near (shares two_down) [0.75; 0.25]);
  check "minimizing the last column focuses the one beside it"
    (focus_of (L.minimize_leaf (L.focus_leaf triple left_id) left_id) = extra);
  let uneven = resize [0.2; 0.3; 0.5] triple in
  let middle = L.minimize_leaf uneven extra in
  check "uneven columns pass the width to the next one" (near (shares middle) [0.2; 0.8]);
  List.iter (fun original ->
    let main = List.hd (shares original) in
    let check_widths st =
      check "the main column keeps its width" (near (shares st) [main; 1. -. main]) in
    List.iter (fun (first, second) ->
      let down = L.minimize_leaf original first in
      check_widths down;
      let both = L.minimize_leaf down second in
      let saved = Option.get (L.deserialize (L.serialize both)) in
      List.iter (fun (a, b) ->
        let one = L.restore_leaf saved a in
        check_widths one;
        let all = L.restore_leaf one b in
        check "restoring in either order keeps the original columns, widths and focus"
          (ids all = ids original && near (shares all) (shares original) && focus_of all = b))
        [first, second; second, first])
      [extra, left_id; left_id, extra])
    [triple; uneven];
  check "a minimized pane can be closed without a visible change"
    (let st = L.close_leaf_real minimized right_id in
     (L.active st).minimized = [] && L.all_leaves st = L.all_leaves minimized);
  check "closing the last visible pane brings back a minimized one"
    (let st = L.close_leaf_real minimized left_id in
     L.all_leaves st = [right] && focus_of st = right_id && (L.active st).minimized = []);
  check "navigation reaches a minimized pane"
    ((Option.get (L.find_leaf_in (L.navigate minimized right_id (pg "later")) right_id)).payload
     = pg "later");
  let pulled = L.extract_leaf joined right_id in
  check "a pane becomes the tab after its workspace"
    (List.map (fun (w : L.workspace) -> w.focus) pulled.workspaces
       = [left_id; right_id; (List.nth pulled.workspaces 2).focus]
     && single_leaf (L.active pulled) = right);
  check "a pane becomes a tab where it is dropped"
    ((List.hd (L.extract_leaf ~before:active_ws joined right_id).workspaces).focus = right_id);
  check "a lone pane is already a tab" (L.extract_leaf base left_id = base);
  check "pane focus wraps around"
    (focus_of (L.focus_offset triple 1) = right_id && focus_of (L.focus_offset triple (-1)) = extra);
  let separate layout = L.separate_workspace layout active_ws in
  let separated = separate resized in
  check "separate preserves both complete leaves in adjacent tabs and follows focus"
    (match separated.workspaces with
     | [a; b; c] ->
         a.ws_id = active_ws && b.ws_id = separated.active_ws && c.ws_id = child_ws
         && single_leaf a = left && single_leaf b = right
     | _ -> false);
  check "separate includes minimized panes"
    (List.length (separate minimized).workspaces = List.length separated.workspaces);
  check "separating an inactive split keeps the active tab"
    ((separate (L.switch_workspace minimized child_ws)).active_ws = child_ws);
  check "separate ignores single tabs and stale workspace ids"
    (separate separated = separated && L.separate_workspace resized 999999 = resized);
  let same a b = L.all_leaves a = L.all_leaves b && near (shares a) (shares b)
    && focus_of a = focus_of b
    && List.for_all2 (fun (a : L.minimized) (b : L.minimized) ->
      a.column = b.column && a.pane = b.pane && near [a.share] [b.share])
      (L.active a).minimized (L.active b).minimized in
  List.iter (fun layout ->
    check "split state survives reload"
      (same (Option.get (L.deserialize (L.serialize layout))) layout))
    [joined; minimized; two_down; moved; separated]

(* Expected positions of the motion curves,
   in points against seconds. *)
let test_motion () =
  let module M = Pane_motion in
  (* A pane covers 7 points in a millisecond. Allow for the capture clock. *)
  let trace label ?(tolerance = 12.) curve ~x ~target ~start samples =
    List.iter (fun (at, seen) ->
      let v, _ = M.follow curve ~x ~v:0. ~target (at -. start) in
      check (Printf.sprintf "%s at %.0f ms" label ((at -. start) *. 1000.))
        (Float.abs (v -. seen) < tolerance)) samples in
  trace "a neighbor fills a minimized pane" M.arrange ~x:1050. ~target:1915. ~start:1.279
    [1.2867, 1066.; 1.325, 1339.; 1.365, 1607.; 1.405, 1766.; 1.445, 1849.; 1.485, 1886.; 1.525, 1903.];
  trace "a dropped pane flies home" M.carry ~x:1595. ~target:1343. ~start:2.291
    [2.31, 1581.; 2.36, 1496.; 2.41, 1425.; 2.46, 1383.; 2.51, 1362.; 2.56, 1351.];
  trace "panes make room for a tab" M.make_room ~x:1055. ~target:190. ~start:1.7317
    [1.7717, 785.; 1.8117, 560.; 1.8517, 372.; 1.8917, 244.; 1.9317, 190.];
  let r x y w h : M.rect = { x; y; w; h } in
  let pane = r 1055. 40. 860. 961. and thumb = r 1762. 12. 62. 28. in
  List.iter (fun (at, v, left) ->
    let _, x, _ = M.genie ~pane ~thumb (M.genie_progress at) v in
    check (Printf.sprintf "genie outline at %.0f ms, row %.2f" (at *. 1000.) v)
      (Float.abs (x -. left) < 28.))
    [0.046, 0.25, 1390.; 0.046, 0.5, 1296.; 0.046, 0.75, 1236.;
     0.099, 0.25, 1718.; 0.099, 0.5, 1622.; 0.099, 0.75, 1538.;
     0.129, 0.5, 1712.; 0.129, 0.75, 1644.; 0.169, 0.5, 1756.; 0.169, 0.75, 1726.];
  check "a thumbnail appears once"
    (let steps = List.init 60 (fun i -> M.genie_progress (float i /. 120.)) in
     List.for_all2 (fun a b -> a <= b) steps (List.tl steps @ [1.]));
  check "text starts where it was and ends where it is laid out"
    (let final = r 0. 0. 1440. 800. in
     let at (frame : M.rect) = M.content_x ~column:M.reading_column ~frame ~final in
     at (r 6. 0. 700. 800.) = 6. -. (1440. -. 48. -. 960.) /. 2. && at final = 0.
     && M.content_x ~column:infinity ~frame:(r 6. 0. 700. 800.) ~final = 6.);
  check "the page ends inside its thumbnail"
    (let y, left, right = M.genie ~pane ~thumb 1. 0.5 in y = 26. && left = 1762. && right = 1824.);
  let fold = r 1762. 956. 130. 31. in
  check "the lower edge leads when folding to the bottom right"
    (let top, x, _ = M.genie ~pane ~thumb:fold 0.5 0. in
     let bottom, x', _ = M.genie ~pane ~thumb:fold 0.5 1. in
     x < x' && top < bottom && M.genie ~pane ~thumb:fold 1. 0.5 = (971.5, 1762., 1892.));
  let track = M.track ~now:0. M.arrange (r 0. 0. 100. 10.) (r 200. 0. 100. 10.) in
  M.advance ~now:0.06 track;
  let mid = M.rect_of track in
  M.retarget ~now:0.06 track M.arrange (r 0. 0. 100. 10.);
  M.advance ~now:0.06 track;
  check "an interrupted motion turns around without a jump" (M.rect_of track = mid);
  M.advance ~now:0.07 track;
  check "an interrupted motion keeps its momentum" ((M.rect_of track).x > mid.x);
  M.advance ~now:1. track;
  check "an interrupted motion settles" (M.settled track);
  let tilt = M.tilt 0. in
  for i = 1 to 12 do M.swing tilt ~dt:(1. /. 60.) (float i *. 30.) done;
  check "a card leans while it moves" (tilt.angle > 1. && tilt.angle < 7.);
  for _ = 1 to 120 do M.swing tilt ~dt:(1. /. 60.) 360. done;
  check "a card hangs still when the pointer stops" (M.at_rest tilt);
  let sum = List.fold_left ( +. ) 0. in
  let sizes = M.widths ~width:1210. [0.5; 0.25; 0.25] in
  check "narrow columns keep a usable width"
    (List.for_all (fun w -> w >= M.min_pane -. 0.01) sizes && Float.abs (sum sizes -. 1200.) < 0.01);
  check "a narrow window scrolls instead of squeezing panes"
    (M.widths ~width:500. [0.5; 0.5] = [M.min_pane; M.min_pane]);
  check "a divider moves only its neighbors"
    (M.resize [400.; 400.; 400.] 0 50. = M.Sizes [450.; 350.; 400.]);
  check "a divider stops at the minimum, then puts the pane away"
    (M.resize [400.; 400.] 0 (-200.) = M.Sizes [M.min_pane; 800. -. M.min_pane]
     && M.resize [400.; 400.] 0 (-300.) = M.Collapse 0 && M.resize [400.; 400.] 0 300. = M.Collapse 1);
  check "a drop goes to the slot under the pointer"
    (List.map (M.slot ~width:900. ~count:3) [-5.; 10.; 450.; 899.; 1200.] = [0; 0; 1; 2; 2])

let test_route_history suffix =
  let pg = page suffix in
  let base = L.of_page (pg "p1") in
  let leaf_id = focus_of base in
  let newer = L.open_workspace base (pg "new-tab") in
  let update =
    { L.su_home = base.active_ws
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
  let wrong_workspace = L.merge_scroll_values ~previous:base [ { update with L.su_home = 999 } ] newer in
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
          (L.Anchored_page ("p1" ^ suffix, "ls-block-b")) 0.));
  check "a nonzero anchored visit keeps its saved scroll"
    (Layout_state.restores_scroll Layout_state.Fresh_route_commit
       (L.Anchored_page ("p1" ^ suffix, "ls-block-b")) 320.);
  check "a stored anchored visit restores its zero scroll"
    (Layout_state.restores_scroll Layout_state.Stored_position
       (L.Anchored_page ("p1" ^ suffix, "ls-block-b")) 0.);
  check "an unanchored zero visit still resets the shared scroller"
    (Layout_state.restores_scroll Layout_state.Fresh_route_commit (pg "p1") 0.)

(* workspace tab rename tracking: the strip recomputes titles only when a
   broadcast touches an entity a leaf points at, so the key matching must
   cover every leaf and ignore unrelated entities *)
let test_entity_keys suffix =
  let pg = page "" in
  let uuid_a = "11111111-1111-4111-8111-111111111111" in
  let uuid_b = "22222222-2222-4222-8222-222222222222" in
  let uuid_c = "33333333-3333-4333-8333-333333333333" in
  check "payload_uuid accepts canonical uuid page payloads"
    (Layout_state.payload_uuid (pg uuid_a) = Some uuid_a);
  check "payload_uuid rejects plain-name payloads"
    (Layout_state.payload_uuid (pg ("some-page" ^ suffix)) = None);
  check "payload_uuid accepts anchored and block payloads"
    (Layout_state.payload_uuid (L.Anchored_page (uuid_a, "h")) = Some uuid_a
     && Layout_state.payload_uuid (L.Block uuid_b) = Some uuid_b);
  check "payload_uuid ignores fixed payloads"
    (Layout_state.payload_uuid L.Home = None);
  let st = L.of_page (pg uuid_a) in
  let leaf_id = (L.active st).focus in
  let st = L.split_leaf st leaf_id L.H (pg uuid_b) in
  let st = L.navigate st leaf_id (pg uuid_a) in
  let uuids = Layout_state.layout_uuids st in
  check "layout_uuids covers every pane"
    (List.mem uuid_a uuids && List.mem uuid_b uuids);
  check "layout_uuids skips non-uuid payloads"
    (not (List.mem ("some-page" ^ suffix) uuids));
  let hit key = Layout_state.entity_key_hit uuids key in
  check "entity key for a leaf uuid hits"
    (hit (Wire.Array [ Wire.Keyword "entity"; Wire.Uuid uuid_a ]));
  check "entity key for the other pane hits"
    (hit (Wire.Array [ Wire.Keyword "entity"; Wire.Uuid uuid_b ]));
  check "entity key for an unrelated uuid misses"
    (not (hit (Wire.Array [ Wire.Keyword "entity"; Wire.Uuid uuid_c ])));
  check "non-entity keys miss"
    (not (hit (Wire.Array [ Wire.Keyword "route-page"; Wire.Uuid uuid_a ]))
     && not (hit (Wire.Array [ Wire.Keyword "entity" ]))
     && not (hit (Wire.Keyword "entity")))

(* Tool payloads stay ordinary serializable leaves, but route ownership skips
   them. The focused terminal can therefore remain mounted while its sibling
   document continues to own the application route. *)
let test_route_owner suffix =
  let pg = page suffix in
  let base = L.of_page (pg "route-owner") in
  let page_id = focus_of base in
  let split = L.split_leaf base page_id L.H (L.Terminal ("session-1" ^ suffix)) in
  let terminal_id = focus_of split in
  check "opening a terminal beside a page focuses the terminal"
    (terminal_id <> page_id);
  check "a focused terminal does not become the route owner"
    (Layout_state.route_target split = Some page_id);
  check "focusing the page returns route ownership to it"
    (Layout_state.route_target (L.focus_leaf split page_id) = Some page_id);
  let tool_only = L.navigate base page_id (L.Terminal ("session-1" ^ suffix)) in
  check "a standalone tool has no route owner"
    (Layout_state.route_target tool_only = None);
  let url = if suffix = "" then "https://example.com" else "https://example.com/" ^ suffix in
  let browser = L.replace_payload base page_id (L.Browser url) in
  check "browser and terminal panes are splittable"
    (Layout_state.can_split (L.active browser)
     && Layout_state.can_split (L.active tool_only));
  let roundtrip layout = Option.get (L.deserialize (L.serialize layout)) in
  check "browser and terminal payloads survive layout serialization"
    ((Option.get (L.find_leaf_in (roundtrip split) terminal_id)).payload = L.Terminal ("session-1" ^ suffix)
     && (Option.get (L.find_leaf_in (roundtrip browser) page_id)).payload = L.Browser url)

(* The canvas uses creation-stable ids as keys, independently of column order. *)
let test_keys suffix =
  let pg = page suffix in
  let base = L.of_page (pg "keys-a") in
  let a = focus_of base in
  let split = L.split_leaf base a L.H (pg "keys-b") in
  let b = focus_of split in
  let split = L.split_leaf split b L.H (pg "keys-c") in
  let keys = L.stable_pane_ids split in
  check "pane mount keys stay stable while panes move"
    (L.stable_pane_ids (L.move_leaf split b 0) = keys);
  let minimized = L.minimize_leaf split b in
  check "a minimized pane keeps its key"
    (List.mem b keys && not (List.mem b (L.stable_pane_ids minimized)));
  check "restoring a pane restores the same key sequence"
    (L.stable_pane_ids (L.restore_leaf minimized b) = keys)

let test_previews suffix =
  let pg = page suffix in
  let base = L.of_page (pg "document") in
  let doc = focus_of base in
  let picker = Core_plugins.picker in
  let split = L.split_leaf base doc L.H picker in
  let strip = L.dismiss_previews (fun leaf -> leaf.payload = picker) in
  let saved layout =
    let w = strip (L.active layout) in
    L.active (Option.get (L.deserialize (L.serialize { layout with workspaces = [w] }))) in
  let orphan = L.set_route_owner (L.close_leaf_real split doc) (Some doc) in
  let w = saved orphan in
  check "a picker alone becomes Home with a valid focus and no dangling owner"
    ((single_leaf w).payload = L.Home && (single_leaf w).leaf_id = w.focus && w.route_owner = None);
  let restored = saved (L.minimize_leaf split doc) in
  check "a minimized document replaces the last preview"
    ((single_leaf restored).leaf_id = doc && restored.minimized = []);
  let hidden = saved (L.minimize_leaf split (focus_of split)) in
  check "minimized previews never enter the persisted workspace"
    (hidden.minimized = [] && (single_leaf hidden).leaf_id = doc)

(* A column can hold a stack of panes. *)
let test_stacks suffix =
  let pg = page suffix in
  let ids st = List.map (fun (l : L.leaf) -> l.leaf_id) (L.all_leaves st) in
  let near a b = List.length a = List.length b
    && List.for_all2 (fun a b -> Float.abs (a -. b) < 0.001) a b in
  let widths st = List.map snd (L.fractions (L.active st).root) in
  let shape st = List.map (fun (column, _) ->
    List.map (fun ((l : L.leaf), _) -> l.leaf_id) (L.rows column)) (L.fractions (L.active st).root) in
  let base = L.of_page (pg "a") in
  let a = focus_of base in
  let two = L.split_leaf base a L.V (pg "c") in
  let extracted = L.extract_leaf two (focus_of two) in
  let source = L.switch_workspace extracted (L.active base).ws_id in
  check "extracting a stacked pane retains the remaining pane's fold scope"
    (L.tiled (L.active source) && focus_of source = a);
  let pair = L.split_leaf ~initial_ratio:0.7 ~balance:false base a L.H (pg "b") in
  let b = focus_of pair in
  let st = L.split_leaf pair a L.V (pg "c") in
  let c = focus_of st in
  check "splitting down stacks the new pane under its source" (shape st = [[a; c]; [b]]);
  check "splitting down keeps every column width" (near (widths st) [0.7; 0.3]);
  check "accepting a stacked preview keeps every column width"
    (near (widths (L.accept_split st c (pg "d"))) [0.7; 0.3]);
  check "a stacked layout survives a save"
    (match L.deserialize (L.serialize st) with
     | Some saved -> shape saved = shape st && (L.active saved).root = (L.active st).root
     | None -> false);
  let beside = L.split_leaf st c L.H (pg "e") in
  check "splitting right from a stack opens a column beside the whole stack"
    (shape beside = [[a; c]; [focus_of beside]; [b]]);
  check "resizing columns keeps a stack"
    (let resized = L.with_columns st (List.map2 (fun (column, _) share -> column, share)
       (L.fractions (L.active st).root) [0.4; 0.6]) in
     shape resized = shape st && near (widths resized) [0.4; 0.6]);
  check "equal widths keep a stack"
    (shape (L.equalize st) = shape st && near (widths (L.equalize st)) [0.5; 0.5]);
  check "the row divider moves only the heights of its stack"
    (match L.row_split st a, L.row_split st c, L.row_split st b with
     | Some (s, share), None, None ->
         let moved = L.set_ratio st s.split_id 0.25 in
         share = 1. && near (widths moved) (widths st)
         && near (List.map snd (L.rows (fst (List.hd (L.fractions (L.active moved).root))))) [0.25; 0.75]
     | _ -> false);
  let three = L.split_leaf st c L.V (pg "f") in
  check "each divider in a deep stack finds its own split"
    (match L.row_split three a, L.row_split three c with
     | Some (outer, whole), Some (inner, part) ->
         outer.split_id <> inner.split_id && whole = 1. && near [part] [0.5]
     | _ -> false);
  check "outer divider preserves the shortest row of an uneven stack"
    (match L.row_split three c with
     | None -> false
     | Some (inner, _) ->
         let uneven = L.set_ratio three inner.split_id 0.25 in
         let outer, _ = Option.get (L.row_split uneven a) in
         let ratio = Pane_motion.row_ratio ~room:900. ~above:(L.rows outer.a) ~below:(L.rows outer.b) 1. in
         let shares = [ratio; (1. -. ratio) *. 0.25; (1. -. ratio) *. 0.75] in
         near (Pane_motion.heights ~height:(900. -. Pane_motion.gap) shares) [235.; 160.; 490.]);
  check "closing a stacked pane gives its height to the stack"
    (let closed = L.close_leaf_real st c in
     shape closed = [[a]; [b]] && near (widths closed) [0.7; 0.3]);
  check "focus walks down a stack before the next column"
    (focus_of (L.focus_offset (L.focus_leaf st a) 1) = c
     && focus_of (L.focus_offset (L.focus_leaf st c) 1) = b);
  let out = L.move_leaf st c 0 in
  check "a pane dragged out of a stack becomes a column and keeps focus"
    (shape out = [[c]; [a]; [b]] && focus_of out = c);
  check "a column moves with its stack untouched" (shape (L.move_leaf st b 0) = [[b]; [a; c]]);
  let tab = L.extract_leaf st c in
  check "a stacked pane can move to its own tab"
    (ids tab = [c] && shape (L.switch_workspace tab (L.active st).ws_id) = [[a]; [b]]);
  check "joining tabs keeps a stack"
    (let other = L.open_workspace st (pg "g") in
     let joined = L.join_workspace other (L.active st).ws_id in
     List.mem [a; c] (shape joined));
  check "a stacked pane stays in place when asked to minimize" (L.minimize_leaf st c = st);
  check "minimizing a column beside a stack restores both"
    (let back = L.restore_leaf (L.minimize_leaf st b) b in
     shape back = shape st && near (widths back) (widths st))

let test_layout_scroll_restore_retry suffix =
  let short = "short" ^ suffix and long = "long" ^ suffix in
  let module L = Layout_model in
  let initial = L.of_page (L.Page short) in
  let layout = L.set_scroll initial (L.active initial).focus 720. in
  let scheduler = Signal.scheduler () in
  let st = Layout_fixture.create scheduler layout in
  let scroller = Stub_dom.make_element "div" in
  let scroll = ref 0. and scroll_max = ref 0. in
  let descriptor = Js.Json.object_ (Js.Dict.empty ()) in
  Stub_dom.set_field descriptor "configurable" true;
  Stub_dom.set_field descriptor "get" (fun () -> !scroll);
  Stub_dom.set_field descriptor "set"
    (fun v -> scroll := Float.max 0. (Float.min v !scroll_max));
  Stub_dom.define_prop scroller "scrollTop" descriptor;
  Stub_dom.set_field scroller "clientHeight" 200.;
  Stub_dom.set_field scroller "scrollHeight" 500.;
  scroll_max := 300.;
  let document = Stub_dom.document () and window = Stub_dom.window () in
  let previous_by_id : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
  let previous_timeout : (unit -> unit) -> int -> int = Stub_dom.get_field window "setTimeout" in
  let pending = Queue.create () and delay = ref None in
  Stub_dom.set_field document "getElementById"
    (fun id -> if id = "main-content-container" then scroller else previous_by_id id);
  Stub_dom.set_field window "setTimeout"
    (fun f ms ->
      delay := Some ms;
      Queue.add f pending;
      Queue.length pending);
  let previous_hash = Ui_services.nav_hash () in
  let restore () =
    Ui_services.nav_replace_hash previous_hash;
    Stub_dom.set_field document "getElementById" previous_by_id;
    Stub_dom.set_field window "setTimeout" previous_timeout
  in
  let run_timer () = (Queue.take pending) () in
  Fun.protect
    ~finally:restore
    (fun () ->
      Ui_services.nav_replace_hash ("#/page/" ^ short);
      Layout_state.pane_loaded st (L.active layout).focus;
      check "loading the main pane cache does not compete with route restoration"
        (Queue.is_empty pending);
      Layout_state.route_committed st (Model.Page short);
      check "the committed route restores on the next turn" (!delay = Some 0);
      run_timer ();
      check "a short page backs off between retries" (!delay = Some 60);
      check "the growing page never jumps to a partial bottom"
        ((Stub_dom.get_field scroller "scrollTop" : float) = 0.);
      scroll_max := 1000.;
      Stub_dom.set_field scroller "scrollHeight" 1200.;
      run_timer ();
      check "a ready page lands on the saved offset" (!scroll = 720.);
      scroll := 0.;
      Stub_dom.set_field scroller "scrollHeight" 500.;
      Layout_state.route_committed st (Model.Page short);
      run_timer ();
      Stub_dom.set_field scroller "scrollHeight" 1200.;
      Ui_services.nav_replace_hash ("#/page/" ^ long ^ "?anchor=ls-block-b");
      Layout_state.sync_pane_from_route st (Model.Page long);
      run_timer ();
      check "a stale scroll retry cannot cross into another visit"
        ((Stub_dom.get_field scroller "scrollTop" : float) = 0.);
      scroll := 120.;
      Layout_state.route_committed st (Model.Page long);
      check "a fresh deep link leaves the anchor reveal in control" (Queue.is_empty pending);
      Layout_state.route_committed ~context:Layout_state.Stored_position st (Model.Page long);
      run_timer ();
      check "returning to a stored anchor restores an intentional zero" (!scroll = 0.))

let () = Plugin_test.run (fun ~finish ->
  test_motion ();
  List.iter (fun suffix ->
    test_navigation suffix;
    test_workspace_history suffix;
    test_joins suffix;
    test_route_history suffix;
    test_entity_keys suffix;
    test_route_owner suffix;
    test_keys suffix;
    test_previews suffix;
    test_stacks suffix;
    test_layout_scroll_restore_retry suffix) page_suffixes;
  finish ())
