(* Pure tiling-layout model — no UI, no effects. Mirrors the mlrex
   split-tree semantics adapted to Logseq per
   docs/agent-guide/proposed/architecture/2026-12-05-tabs-tiling-window-layout.md,
   with the workspace redesign:

   - a binary split tree owns all geometry in the main content area
   - a leaf is a pane: exactly one document payload plus its own
     back/forward navigation history (Obsidian-aligned: plain clicks
     navigate inside the pane and push history)
   - vertical splits stack within a column; horizontal splits fork columns
   - each workspace owns a full layout (tree + floating layer); the
     header tabs switch workspaces
   - a floating layer sits orthogonal to the tree, per workspace

   All operations are total: they never raise, and return the input
   unchanged when the target is missing. *)

type id = int

type screen =
  | All_pages | All_graphs | Import | Settings | Plugins | Login
  | Bug_report | Bug_report_clipboard

type payload =
  | Page of string (* page uuid *)
  | Anchored_page of string * string
  | Block of string (* block uuid *)
  | Plugin of string * string option (* plugin id, opaque plugin state *)
  | Browser of string (* url — native desktop only *)
  | Terminal of string (* session id — native desktop only *)
  | Home
  | Screen of screen
  | Pdf of string
  | File of string

(* Tool panes render host-provided content and never become the application
   route themselves. They still live in the same tree, history and workspace
   model as document panes. *)
let is_tool_payload = function
  | Browser _ | Terminal _ -> true
  | _ -> false

(* one navigation-history entry: the payload plus the scroll offset the
   user had reached — going back restores both *)
type hist = {
  h_payload : payload;
  h_scroll : float;
}

type leaf = {
  leaf_id : id;
  payload : payload;
  scroll : float; (* content scroll offset in px *)
  back : hist list; (* most recent first *)
  fwd : hist list;
}

type scroll_update = {
  su_home : id;
  su_leaf : leaf;
  su_offset : float;
}

type direction = H | V

type node =
  | Leaf of leaf
  | Split of split

and split = {
  split_id : id;
  dir : direction;
  ratio : float; (* fraction of space given to [a]; 0 < ratio < 1 *)
  a : node;
  b : node;
}

type floating = {
  flo_id : id;
  flo_leaf : leaf;
  x : float;
  y : float;
  w : float;
  h : float;
  z : int;
}

(* A minimized pane, with the place and width to return to. *)
type minimized = { column : int; share : float; pane : leaf }

(* a workspace is one header tab: a full independent tiling layout *)
type workspace = {
  ws_id : id;
  opener : id option;
  root : node;
  route_owner : id option; (* document behind a focused tool *)
  focus : id; (* leaf_id of the focused leaf *)
  minimized : minimized list; (* oldest first *)
  floating : floating list;
  tiled : bool; (* a lone pane that was split before, see [tiled] *)
}

type t = {
  workspaces : workspace list; (* never empty — the last one cannot close *)
  active_ws : id;
  next_id : id;
  next_z : int;
}

(* ---------- constructors ---------- *)

let fresh st = (st.next_id, { st with next_id = st.next_id + 1 })

let mk_leaf leaf_id payload =
  { leaf_id; payload; scroll = 0.; back = []; fwd = [] }

let empty () =
  let ws =
    { ws_id = 1; opener = None; route_owner = None; root = Leaf (mk_leaf 2 Home); focus = 2; minimized = []; floating = []; tiled = false }
  in
  { workspaces = [ ws ]; active_ws = 1; next_id = 3; next_z = 1 }

let of_page payload =
  let ws =
    { ws_id = 1; opener = None; route_owner = None; root = Leaf (mk_leaf 2 payload); focus = 2; minimized = []; floating = []; tiled = false }
  in
  { workspaces = [ ws ]; active_ws = 1; next_id = 3; next_z = 1 }

(* ---------- workspace access ---------- *)

let active st =
  match List.find_opt (fun w -> w.ws_id = st.active_ws) st.workspaces with
  | Some w -> w
  | None -> (
      (* invariant noise — fall back to the first rather than dying *)
      match st.workspaces with
      | w :: _ -> w
      | [] -> (empty ()).workspaces |> List.hd)

let map_active st f =
  { st with
    workspaces =
      List.map (fun w -> if w.ws_id = (active st).ws_id then f w else w) st.workspaces }

(* ---------- queries ---------- *)

(* The panes of a tiled workspace stay mounted when only one is left. The
   last pane returns to the plain page view at its next navigation, when its
   content changes anyway. *)
let tiled w = w.tiled || w.minimized <> [] || (match w.root with Split _ -> true | Leaf _ -> false)

let visit st =
  map_active st (fun w -> match w.root, w.minimized with
    | Leaf _, [] -> { w with tiled = false }
    | _ -> w)

let rec find_leaf leaf_id node =
  match node with
  | Leaf l when l.leaf_id = leaf_id -> Some l
  | Leaf _ -> None
  | Split s -> (
      match find_leaf leaf_id s.a with
      | Some _ as r -> r
      | None -> find_leaf leaf_id s.b)

let find_leaf_in st leaf_id =
  let w = active st in
  match find_leaf leaf_id w.root with
  | Some _ as r -> r
  | None ->
  match List.find_opt (fun m -> m.pane.leaf_id = leaf_id) w.minimized with
  | Some m -> Some m.pane
  | None -> (
      match List.find_opt (fun f -> f.flo_leaf.leaf_id = leaf_id) w.floating with
      | Some f -> Some f.flo_leaf
      | None -> None)

let rec leaves node =
  match node with
  | Leaf l -> [ l ]
  | Split s -> leaves s.a @ leaves s.b

let all_leaves st = leaves (active st).root

(* Ids are creation-stable rather than position-stable. The canvas keys its
   mounted panes with this list so moving a pane never moves its mount. *)
let stable_pane_ids st =
  List.sort Int.compare (List.map (fun (leaf : leaf) -> leaf.leaf_id) (all_leaves st))

let leaf_count st = List.length (all_leaves st)

(* Every document a header tab stands for, visible panes first. *)
let workspace_leaves w = leaves w.root @ List.map (fun m -> m.pane) w.minimized

(* Column projection: the leftmost leaf chain walks [a] of H splits and
   both sides of V splits. A column is identified by the leaf_id of its
   first (topmost) leaf. Columns are ordered left to right. *)
let columns_of root =
  let rec cols node =
    match node with
    | Leaf l -> [ [ l ] ]
    | Split s -> (
        match s.dir with
        | V ->
            let ca = cols s.a and cb = cols s.b in
            ( match (ca, cb) with
            | [ col_a ], [ col_b ] -> [ col_a @ col_b ]
            | _ -> ca @ cb )
        | H -> cols s.a @ cols s.b)
  in
  cols root

let columns st = columns_of (active st).root

let column_id col = match col with [] -> 0 | l :: _ -> l.leaf_id

let column_of_leaf st leaf_id =
  List.find_opt
    (fun col -> List.exists (fun l -> l.leaf_id = leaf_id) col)
    (columns st)

(* ---------- tree surgery ---------- *)

let rec map_leaf leaf_id f node =
  match node with
  | Leaf l when l.leaf_id = leaf_id -> Leaf (f l)
  | Leaf _ as n -> n
  | Split s -> Split { s with a = map_leaf leaf_id f s.a; b = map_leaf leaf_id f s.b }

let update_leaf st leaf_id f =
  map_active st (fun w ->
      (* leaves can live in the tree, minimized or in the floating layer *)
      let root = map_leaf leaf_id f w.root in
      let floating =
        List.map
          (fun flo ->
            if flo.flo_leaf.leaf_id = leaf_id then { flo with flo_leaf = f flo.flo_leaf }
            else flo)
          w.floating
      in
      let minimized = List.map (fun m ->
        if m.pane.leaf_id = leaf_id then { m with pane = f m.pane } else m) w.minimized in
      { w with root; floating; minimized })

let set_scroll st leaf_id px =
  update_leaf st leaf_id (fun l -> { l with scroll = px })

let map_leaf_locations f st =
  let rec map_node home = function
    | Leaf l -> Leaf (f home l)
    | Split s -> Split { s with a = map_node home s.a; b = map_node home s.b }
  in
  { st with
    workspaces =
      List.map
        (fun w ->
          let home = w.ws_id in
          { w with
            root = map_node home w.root
          ; floating =
              List.map (fun flo -> { flo with flo_leaf = f home flo.flo_leaf }) w.floating
          })
        st.workspaces
  }

let map_every_leaf f st = map_leaf_locations (fun _ leaf -> f leaf) st

(* Scroll offsets are per-viewport state layered over the structural
   document. Normalizing them lets the persistence layer distinguish a
   structural edit from a scroll-only write. *)
let without_scrolls st =
  let clear_hist h = { h with h_scroll = 0. } in
  map_every_leaf
    (fun l ->
      { l with
        scroll = 0.
      ; back = List.map clear_hist l.back
      ; fwd = List.map clear_hist l.fwd
      })
    st

(* Copy only the live scroll offsets owned by one browser tab into the
   newest persisted structural document. The workspace, leaf id and complete
   visit identity (payload plus the payload shapes of both navigation stacks)
   must all match. An untouched tab must not overwrite another tab's
   newer offset on unload. *)
let merge_scroll_values ~previous updates st =
  let payloads hists = List.map (fun h -> h.h_payload) hists in
  let same_visit a b =
    a.leaf_id = b.leaf_id && a.payload = b.payload
    && payloads a.back = payloads b.back && payloads a.fwd = payloads b.fwd
  in
  let changed u =
    match find_leaf_in previous u.su_leaf.leaf_id with
    | Some saved when same_visit saved u.su_leaf -> saved.scroll <> u.su_offset
    | _ -> true
  in
  let updates = List.filter changed updates in
  map_leaf_locations
    (fun home l ->
      match
        List.find_opt
          (fun u -> u.su_home = home && same_visit u.su_leaf l)
          updates
      with
      | Some u -> { l with scroll = u.su_offset }
      | None -> l)
    st

(* ---------- navigation (Obsidian-aligned) ---------- *)

(* plain-click navigation: replace the leaf's payload, pushing the
   current position onto the back stack and clearing forward *)
let navigate st leaf_id payload =
  update_leaf (visit st) leaf_id (fun l ->
      if l.payload = payload then l
      else
        { l with
          back = { h_payload = l.payload; h_scroll = l.scroll } :: l.back
        ; fwd = []
        ; payload
        ; scroll = 0. })

let replace_payload st leaf_id payload =
  update_leaf st leaf_id (fun l -> { l with payload })

(* Deleting a page removes the visit itself. It must not become a
   Forward destination or create a new navigation undo step. *)
let discard_current st leaf_id =
  update_leaf (visit st) leaf_id (fun l ->
    match l.back with
    | [] -> { l with payload = Home; scroll = 0. }
    | h :: back -> { l with payload = h.h_payload; scroll = h.h_scroll; back })

let go_back st leaf_id =
  update_leaf (visit st) leaf_id (fun l ->
      match l.back with
      | [] -> l
      | h :: rest ->
          { l with
            back = rest
          ; fwd = { h_payload = l.payload; h_scroll = l.scroll } :: l.fwd
          ; payload = h.h_payload
          ; scroll = h.h_scroll })

let go_fwd st leaf_id =
  update_leaf (visit st) leaf_id (fun l ->
      match l.fwd with
      | [] -> l
      | h :: rest ->
          { l with
            fwd = rest
          ; back = { h_payload = l.payload; h_scroll = l.scroll } :: l.back
          ; payload = h.h_payload
          ; scroll = h.h_scroll })

let can_back st leaf_id =
  match find_leaf_in st leaf_id with
  | Some l -> l.back <> []
  | None -> false

let can_fwd st leaf_id =
  match find_leaf_in st leaf_id with
  | Some l -> l.fwd <> []
  | None -> false

(* ---------- pane structure ---------- *)

(* Split a leaf: the existing leaf keeps position, the new leaf carries
   [payload]. [dir] decides column forking (H = new column, V = stacked). *)
(* column count of a subtree inside a horizontal split chain *)
let rec h_cols node =
  match node with
  | Split s when s.dir = H -> h_cols s.a + h_cols s.b
  | _ -> 1

let balanced_split s a b =
  let ca = h_cols a and cb = h_cols b in
  Split { s with a; b; ratio = float ca /. float (ca + cb) }

let is_stack = function Split { dir = V; _ } -> true | _ -> false
let holds id node = Option.is_some (find_leaf id node)

(* Whether the pane shares its column with others. *)
let rec stacked id = function
  | Leaf _ -> false
  | Split s as node -> if is_stack node then holds id node else stacked id s.a || stacked id s.b

(* [columns] edits the whole column of the leaf, a stack included. *)
let rec edit_split ?(columns = false) ~balance id edit = function
  | Leaf l as node when l.leaf_id = id -> edit node
  | Leaf _ as node -> node
  | Split _ as node when columns && is_stack node ->
      if holds id node then edit node else node
  | Split s as node ->
      let visit = edit_split ~columns ~balance id edit in
      let a = visit s.a and b = visit s.b in
      if a == s.a && b == s.b then node
      else if balance && s.dir = H then balanced_split s a b
      else Split { s with a; b }

let insert_leaf ~balance st leaf_id dir ratio right =
  let split_id, st = fresh st in
  let insert node = Split { split_id; dir; ratio; a = node; b = Leaf right } in
  map_active st (fun w ->
    { w with root = edit_split ~columns:(dir = H) ~balance:(balance && dir = H) leaf_id insert w.root;
             focus = right.leaf_id })

let split_leaf ?(initial_ratio = 0.5) ?(balance = true) st leaf_id dir payload =
  match find_leaf leaf_id (active st).root with
  | None -> st
  | Some _ ->
      let id, st = fresh st in
      insert_leaf ~balance st leaf_id dir initial_ratio (mk_leaf id payload)

(* A preview only divides its source leaf. On acceptance rebalance the
   same ancestors as a direct split, preserving leaf IDs and visits. A
   preview inside a stack added no column, so the widths stay. *)
let accept_split st id payload =
  map_active st (fun w ->
    let balance = not (stacked id w.root) in
    let root = edit_split ~balance id (function
      | Leaf l -> Leaf { l with payload } | Split _ as node -> node) w.root in
    if root == w.root then w else { w with root; focus = id })

(* Keep the current siblings, including edits or scrolls made while the
   picker was visible. A normal close would redistribute all their shares. *)
let dismiss_previews matches w =
  let rec strip = function
    | Leaf l when matches l -> None
    | Leaf _ as n -> Some n
    | Split s as n ->
        match strip s.a, strip s.b with
        | None, x | x, None -> x
        | Some a, Some b ->
            Some (if a == s.a && b == s.b then n else Split { s with a; b })
  in
  let minimized = List.filter (fun m -> not (matches m.pane)) w.minimized in
  let w = if List.length minimized = List.length w.minimized then w else { w with minimized } in
  let result = match strip w.root with
  | None ->
      let leaf, minimized = match w.minimized with
        | m :: rest -> m.pane, rest
        | [] -> mk_leaf w.focus Home, [] in
      { w with root = Leaf leaf; focus = leaf.leaf_id; minimized; route_owner = None }
  | Some root when root == w.root -> w
  | Some root ->
      let rec previous last = function
        | [] -> w.focus
        | l :: _ when l.leaf_id = w.focus ->
            if matches l then last else w.focus
        | l :: rest -> previous (if matches l then last else l.leaf_id) rest
      in
      let focus = previous (List.hd (leaves root)).leaf_id (leaves w.root) in
      { w with root; focus } in
  match result.route_owner with
  | Some id when not (List.exists (fun leaf -> leaf.leaf_id = id) (workspace_leaves result)) ->
      { result with route_owner = None }
  | _ -> result

(* Balanced ratio targets for every horizontal split on the path from
   the root to [leaf_id], outermost first: each split's ratio becomes
   the column-count share of its first child so every column in the
   chain ends up the same width — the auto-layout behavior for
   horizontally opened panes. *)
let h_path_targets leaf_id node : (int * float) list =
  let rec go node acc =
    match node with
    | Leaf l -> if l.leaf_id = leaf_id then Some (List.rev acc) else None
    | Split s ->
        let acc' =
          if s.dir = H then
            let ca = h_cols s.a and cb = h_cols s.b in
            (s.split_id, float ca /. float (ca + cb)) :: acc
          else acc
        in
        (match go s.a acc' with Some _ as r -> r | None -> go s.b acc')
  in
  match go node [] with Some r -> r | None -> []

(* Remove a leaf. Its parent split is replaced by the sibling subtree.
   Returns [`dead] when the whole tree died. *)
let rec remove_leaf leaf_id node =
  match node with
  | Leaf l when l.leaf_id = leaf_id -> `dead
  | Leaf _ as n -> `node n
  | Split s -> (
      match (remove_leaf leaf_id s.a, remove_leaf leaf_id s.b) with
      | `dead, `dead -> `dead
      | `dead, `node nb -> `node nb
      | `node na, `dead -> `node na
      | `node a, `node b ->
          if a == s.a && b == s.b then `node node
          else if s.dir = H && h_cols a + h_cols b <> h_cols node then
            `node (balanced_split s a b)
          else `node (Split { s with a; b }))

let close_leaf st leaf_id =
  map_active st (fun w ->
      match remove_leaf leaf_id w.root with
      | `dead ->
          (* last pane closed: keep a journal rather than
             destroying the tree — closing everything is a valid state *)
          let leaf = mk_leaf 0 Home in
          { w with root = Leaf leaf; focus = 0 }
      | `node root ->
          let focus =
            if w.focus = leaf_id then
              let rec neighbor previous = function
                | [] -> w.focus
                | l :: rest when l.leaf_id = leaf_id ->
                    (match rest with next :: _ -> next.leaf_id | [] -> previous)
                | l :: rest -> neighbor l.leaf_id rest in
              neighbor w.focus (leaves w.root)
            else w.focus
          in
          { w with root; focus; tiled = true })

(* special leaf id 0 is reserved for the ephemeral empty state — it is
   never serialized because the tree is always restored as a whole *)
let close_leaf_real st leaf_id =
  (* same as close_leaf but allocates a real id for the replacement
     leaf so keys stay unique *)
  let w = active st in
  if List.exists (fun m -> m.pane.leaf_id = leaf_id) w.minimized then
    map_active st (fun w -> { w with tiled = true; minimized =
      List.filter (fun m -> m.pane.leaf_id <> leaf_id) w.minimized })
  else
  match remove_leaf leaf_id w.root, w.minimized with
  | `dead, { pane = leaf; _ } :: minimized ->
      map_active st (fun w ->
        { w with root = Leaf leaf; focus = leaf.leaf_id; minimized; tiled = true })
  | `dead, [] -> (
      let leaf = mk_leaf st.next_id Home in
      let st = { st with next_id = st.next_id + 1 } in
      map_active st (fun w -> { w with root = Leaf leaf; focus = leaf.leaf_id }))
  | `node _, _ -> close_leaf st leaf_id

let set_route_owner st route_owner =
  if (active st).route_owner = route_owner then st
  else map_active st (fun w -> { w with route_owner })

let focus_leaf st leaf_id =
  map_active st (fun w ->
      match find_leaf leaf_id w.root with
      | Some _ -> { w with focus = leaf_id }
      | None -> w)

(* ---------- columns ----------

   The workspace shows one row of columns. A column is a pane or a stack of
   panes. Widths and heights come from the tree's ratios. *)

let shares_along dir node =
  let rec go share = function
    | Split s when s.dir = dir -> go (share *. s.ratio) s.a @ go (share *. (1. -. s.ratio)) s.b
    | node -> [ node, share ] in
  go 1. node

let fractions = shares_along H

(* The panes of a column from top to bottom, with their share of its height. *)
let rows column =
  List.concat_map (fun (node, share) ->
    let panes = leaves node in
    List.map (fun l -> l, share /. float (List.length panes)) panes) (shares_along V column)

let with_columns st columns =
  let total = List.fold_left (fun sum (_, f) -> sum +. f) 0. in
  let rec build st = function
    | [] -> invalid_arg "A workspace needs a pane"
    | [ column, _ ] -> st, column
    | ((column, share) :: rest) as all ->
        let split_id, st = fresh st in
        let st, b = build st rest in
        st, Split { split_id; dir = H; ratio = share /. total all; a = column; b }
  in
  let st, root = build st columns in
  map_active st (fun w ->
    let focus = if Option.is_some (find_leaf w.focus root) then w.focus
      else (List.hd (leaves root)).leaf_id in
    { w with root; focus; tiled = tiled w || List.length columns > 1 })

let insert_nth index item list =
  let index = max 0 (min index (List.length list)) in
  List.take index list @ (item :: List.drop index list)

(* A new column takes an even share. The others keep their proportions. *)
let insert_columns st index inserted =
  let current = fractions (active st).root in
  let share = 1. /. float (List.length current + List.length inserted) in
  let rest = 1. -. share *. float (List.length inserted) in
  let current = List.map (fun (column, f) -> column, f *. rest) current in
  let index = max 0 (min index (List.length current)) in
  with_columns st (List.take index current
    @ List.map (fun column -> column, share) inserted @ List.drop index current)

let column_index st leaf_id =
  List.find_index (fun (column, _) -> holds leaf_id column) (fractions (active st).root)

let column_count st = List.length (fractions (active st).root)
let is_stacked st leaf_id = stacked leaf_id (active st).root

(* A pane leaves its stack without changing any width. *)
let unstack st leaf_id =
  let w = active st in
  match List.find_opt (fun (column, _) -> is_stack column && holds leaf_id column)
          (fractions w.root) with
  | None -> None
  | Some (column, _) ->
      let leaf = Option.get (find_leaf leaf_id column) in
      let focus =
        if w.focus <> leaf_id then w.focus
        else (List.find (fun l -> l.leaf_id <> leaf_id) (leaves column)).leaf_id in
      match remove_leaf leaf_id w.root with
      | `node root -> Some (leaf, map_active st (fun w -> { w with root; focus; tiled = true }))
      | _ -> assert false

let move_leaf st leaf_id index =
  match unstack st leaf_id with
  | Some (leaf, rest) ->
      let moved = insert_columns rest index [ Leaf leaf ] in
      if (active st).focus = leaf_id then focus_leaf moved leaf_id else moved
  | None ->
  let columns = fractions (active st).root in
  match List.partition (fun (column, _) -> holds leaf_id column) columns with
  | [ item ], (_ :: _ as others) when column_index st leaf_id <> Some index ->
      with_columns st (insert_nth index item others)
  | _ -> st

let equalize st =
  match (active st).root with
  | Leaf _ -> st
  | Split _ as root -> with_columns st (List.map (fun (column, _) -> column, 1.) (fractions root))

let even columns =
  let share = 1. /. float (List.length columns) in
  List.for_all (fun (_, f) -> Float.abs (f -. share) < 0.01) columns

(* Only detaching a pane rebalances even columns. Minimizing lends its
   width to one neighbor so restoring can undo the transfer. *)
let take_column ~detach st leaf_id =
  let columns = fractions (active st).root in
  match List.find_index (function Leaf l, _ -> l.leaf_id = leaf_id | _ -> false) columns,
        find_leaf leaf_id (active st).root with
  | Some index, Some leaf when List.length columns > 1 ->
      let share = snd (List.nth columns index) in
      let rest = List.filteri (fun i _ -> i <> index) columns in
      let heir = min index (List.length rest - 1) in
      let balance = detach && even columns in
      let focused = (active st).focus = leaf_id in
      let st = with_columns st (List.mapi (fun i (l, f) ->
        l, if balance then 1. else if i = heir then f +. share else f) rest) in
      let st = if not focused then st else
        focus_leaf st (List.hd (leaves (fst (List.nth rest heir)))).leaf_id in
      Some ({ column = index; share; pane = leaf }, st)
  | _ -> None

let minimize_leaf st leaf_id =
  match take_column ~detach:false st leaf_id with
  | None -> st
  | Some (item, st) ->
      map_active st (fun w -> { w with minimized = w.minimized @ [ item ] })

let restore_column item columns =
  let neighbor = min item.column (List.length columns - 1) in
  let room = snd (List.nth columns neighbor) in
  (* A resize or close while minimized may have spent the saved space. *)
  let share = if item.share < room then item.share else room /. 2. in
  List.mapi (fun i (leaf, width) ->
    leaf, if i = neighbor then width -. share else width) columns
  |> insert_nth item.column (Leaf item.pane, share)

let restore_leaf st leaf_id =
  let w = active st in
  match List.find_index (fun m -> m.pane.leaf_id = leaf_id) w.minimized with
  | None -> st
  | Some index ->
      (* Each slot is relative to the panes visible at minimize time.
         Unwind later folds, then put them back around the restored pane. *)
      let earlier, restore = List.take index w.minimized, List.drop index w.minimized in
      let columns = List.fold_right restore_column restore (fractions w.root) in
      let st = map_active (with_columns st columns) (fun w -> { w with minimized = earlier }) in
      let st = List.fold_left (fun st m -> minimize_leaf st m.pane.leaf_id) st (List.tl restore) in
      focus_leaf st leaf_id

let focus_offset st offset =
  let panes = all_leaves st in
  match List.find_index (fun l -> l.leaf_id = (active st).focus) panes with
  | None -> st
  | Some index ->
      let n = List.length panes in
      focus_leaf st (List.nth panes ((index + offset + n) mod n)).leaf_id

(* The split whose upper part ends with this pane, and its share of the
   column. Its ratio places the divider under the pane. *)
let row_split st leaf_id =
  let rec last = function Leaf l -> l.leaf_id | Split s -> last s.b in
  let rec go share = function
    | Split ({ dir = V; _ } as s) when last s.a = leaf_id -> Some (s, share)
    | Split ({ dir = V; _ } as s) ->
        if holds leaf_id s.a then go (share *. s.ratio) s.a
        else go (share *. (1. -. s.ratio)) s.b
    | Split _ | Leaf _ -> None in
  Option.bind (List.find_opt (fun (column, _) -> holds leaf_id column) (fractions (active st).root))
    (fun (column, _) -> go 1. column)

let set_ratio st split_id ratio =
  let ratio = Float.max 0.1 (Float.min 0.9 ratio) in
  let rec go node =
    match node with
    | Leaf _ as n -> n
    | Split s when s.split_id = split_id -> Split { s with ratio }
    | Split s -> Split { s with a = go s.a; b = go s.b }
  in
  map_active st (fun w -> { w with root = go w.root })

(* structural open/close animation targets the near-extremes so the
   collapse hand-off reads as one continuous motion — the interactive
   clamp lives in [set_ratio] *)
let set_ratio_anim st split_id ratio =
  let ratio = Float.max 0.02 (Float.min 0.98 ratio) in
  let rec go node =
    match node with
    | Leaf _ as n -> n
    | Split s when s.split_id = split_id -> Split { s with ratio }
    | Split s -> Split { s with a = go s.a; b = go s.b }
  in
  map_active st (fun w -> { w with root = go w.root })

(* the split whose direct child [side] is leaf [leaf_id] — close/open
   animations target this split only for direct children; deeper
   nesting snaps *)
let parent_split_of_leaf st leaf_id =
  let rec go node =
    match node with
    | Leaf _ -> None
    | Split s -> (
        match s.a, s.b with
        | Leaf la, _ when la.leaf_id = leaf_id -> Some (s, `A)
        | _, Leaf lb when lb.leaf_id = leaf_id -> Some (s, `B)
        | _ -> (
            match go s.a with
            | Some _ as r -> r
            | None -> go s.b))
  in
  go (active st).root

(* ---------- floating layer (per workspace) ---------- *)

let open_floating st payload ~x ~y ~w ~h =
  let leaf = mk_leaf st.next_id payload in
  let flo_id = st.next_id + 1 in
  let st = { st with next_id = st.next_id + 2; next_z = st.next_z + 1 } in
  map_active st (fun ws ->
      { ws with
        floating = { flo_id; flo_leaf = leaf; x; y; w; h; z = st.next_z - 1 } :: ws.floating })

let close_floating st flo_id =
  map_active st (fun w ->
      { w with floating = List.filter (fun f -> f.flo_id <> flo_id) w.floating })

let raise_floating st flo_id =
  let z = st.next_z in
  map_active { st with next_z = st.next_z + 1 } (fun w ->
      { w with
        floating =
          List.map (fun f -> if f.flo_id = flo_id then { f with z } else f) w.floating })

let move_floating st flo_id ~x ~y =
  map_active st (fun w ->
      { w with
        floating =
          List.map (fun f -> if f.flo_id = flo_id then { f with x; y } else f) w.floating })

let resize_floating st flo_id ~w ~h =
  map_active st (fun ws ->
      { ws with
        floating =
          List.map (fun f -> if f.flo_id = flo_id then { f with w; h } else f) ws.floating })

(* ---------- workspaces ---------- *)

(* Reference tabs start at their destination. Keep successive openings
   in reading order next to their source. *)
let open_workspace st payload =
  let ws_id = st.next_id and leaf_id = st.next_id + 1 in
  let opener = Some st.active_ws in
  let ws = { ws_id; opener; route_owner = None; root = Leaf (mk_leaf leaf_id payload);
             focus = leaf_id; minimized = []; floating = []; tiled = false } in
  (* A child can itself open a tab between two earlier siblings. *)
  let after = List.fold_left (fun last w ->
    if w.ws_id = st.active_ws || w.opener = opener then w.ws_id else last)
    st.active_ws st.workspaces in
  let rec insert = function
    | w :: rest when w.ws_id = after -> w :: ws :: rest
    | w :: rest -> w :: insert rest
    | [] -> invalid_arg "Missing active workspace"
  in
  { st with workspaces = insert st.workspaces; active_ws = ws_id; next_id = leaf_id + 1 }

(* The new-tab command starts from the focused document. The other panes
   stay with the tab they were arranged in. *)
let new_workspace st =
  let cur = active st in
  let source = Option.value (find_leaf cur.focus cur.root) ~default:(List.hd (leaves cur.root)) in
  let ws_id = st.next_id and leaf_id = st.next_id + 1 in
  let ws = { ws_id; opener = None; route_owner = None; focus = leaf_id; minimized = []; floating = []; tiled = false;
             root = Leaf { source with leaf_id; back = []; fwd = [] } } in
  { st with workspaces = st.workspaces @ [ ws ]; active_ws = ws_id; next_id = leaf_id + 1 }

let switch_workspace st ws_id =
  if List.exists (fun w -> w.ws_id = ws_id) st.workspaces then { st with active_ws = ws_id }
  else st

(* positional reorder for drag interaction: insert the workspace before
   [before_id] in the strip order; -1 appends past the end *)
let reorder_workspace st ws_id before_id =
  match List.find_opt (fun w -> w.ws_id = ws_id) st.workspaces with
  | None -> st
  | Some ws ->
      let others = List.filter (fun w -> w.ws_id <> ws_id) st.workspaces in
      let rec insert acc = function
        | (w :: rest) when w.ws_id = before_id -> List.rev_append acc (ws :: w :: rest)
        | w :: rest -> insert (w :: acc) rest
        | [] -> List.rev (ws :: acc)
      in
      if before_id = -1 then { st with workspaces = others @ [ ws ] }
      else if List.exists (fun w -> w.ws_id = before_id) others then
        { st with workspaces = insert [] others }
      else st

let close_workspace st ws_id =
  match st.workspaces with
  | [ _ ] -> st (* the last workspace cannot close *)
  | _ ->
      let workspaces = List.filter_map (fun w ->
        if w.ws_id = ws_id then None
        else if w.opener = Some ws_id then Some { w with opener = None }
        else Some w) st.workspaces in
      let active_ws =
        if st.active_ws = ws_id then begin
          (* browser convention: the right neighbor takes over, falling
             back to the left neighbor at the end of the strip *)
          let rec pick prev = function
            | [] -> st.active_ws
            | x :: rest when x.ws_id = ws_id ->
              (match rest with
               | r :: _ -> r.ws_id
               | [] -> (match prev with Some p -> p | None -> x.ws_id))
            | x :: rest -> pick (Some x.ws_id) rest
          in
          match (active st).opener with
          | Some id when List.exists (fun w -> w.ws_id = id) workspaces -> id
          | _ -> pick None st.workspaces
        end
        else st.active_ws
      in
      { st with workspaces; active_ws }

(* Move every pane of another tab into the active one. *)
let join_workspace ?index st ws_id =
  if ws_id = st.active_ws then st
  else
    match List.find_opt (fun w -> w.ws_id = ws_id) st.workspaces with
    | Some source when source.floating = [] ->
        let index = match index with
          | Some index -> index
          | None -> Option.fold ~none:0 ~some:succ (column_index st (active st).focus) in
        let joined = insert_columns st index (List.map fst (fractions source.root)) in
        let joined = map_active joined (fun w ->
          { w with focus = source.focus; minimized = w.minimized @ source.minimized }) in
        close_workspace joined ws_id
    | _ -> st

(* Give one pane its own tab before [before] in the strip; -1 appends. *)
let extract_leaf ?before st leaf_id =
  let source = active st in
  let leaf, rest = match List.partition (fun m -> m.pane.leaf_id = leaf_id) source.minimized with
    | [ m ], minimized -> Some m.pane, map_active st (fun w -> { w with minimized; tiled = true })
    | _ -> match unstack st leaf_id with
      | Some (leaf, st) -> Some leaf, st
      | None -> match take_column ~detach:true st leaf_id with
        | Some (item, st) -> Some item.pane, st
        | None -> None, st in
  match leaf with
  | None -> st
  | Some leaf ->
      let ws_id, rest = fresh rest in
      let ws = { ws_id; opener = None; route_owner = None; root = Leaf leaf; focus = leaf_id;
                 minimized = []; floating = []; tiled = true } in
      let after_source = List.concat_map (fun w ->
        if w.ws_id = source.ws_id then [ w; ws ] else [ w ]) rest.workspaces in
      let rest = { rest with workspaces = after_source; active_ws = ws_id } in
      Option.fold ~none:rest ~some:(reorder_workspace rest ws_id) before

let separate_workspace st ws_id =
  match List.find_opt (fun w -> w.ws_id = ws_id) st.workspaces with
  | None -> st
  | Some source -> (
      match workspace_leaves source with
      | [] | [ _ ] -> st
      | split_leaves ->
          let parts =
            List.mapi
              (fun i leaf ->
                { ws_id = (if i = 0 then source.ws_id else st.next_id + i - 1)
                ; route_owner = None
                ; opener = (if i = 0 then source.opener else None)
                ; root = Leaf leaf
                ; focus = leaf.leaf_id
                ; minimized = []
                ; floating = (if i = 0 then source.floating else [])
                ; tiled = true
                })
              split_leaves
          in
          let workspaces =
            List.concat_map
              (fun w -> if w.ws_id = ws_id then parts else [ w ])
              st.workspaces
          in
          let active_ws =
            if st.active_ws <> ws_id then st.active_ws
            else
              match List.find_opt (fun w -> w.focus = source.focus) parts with
              | Some w -> w.ws_id
              | None -> source.ws_id
          in
          { st with
            workspaces
          ; active_ws
          ; next_id = st.next_id + List.length split_leaves - 1
          })

(* ---------- serialization (versioned JSON, hand-rolled) ---------- *)

(* OCaml's %S escaping is NOT json string escaping — use a minimal
   correct json string writer instead. *)
let js_str s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c when Char.code c < 0x20 ->
          Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let screen_paths =
  [ All_pages, "all-pages"; All_graphs, "graphs"; Import, "import";
    Settings, "settings"; Plugins, "plugins"; Login, "login";
    Bug_report, "bug-report"; Bug_report_clipboard, "bug-report-tool/clipboard-data-inspector" ]

let screen_path screen = List.assoc screen screen_paths

let payload_to_json p =
  match p with
  | Page u -> Printf.sprintf {|["page",%s]|} (js_str u)
  | Anchored_page (page, anchor) ->
      Printf.sprintf {|["page",%s,%s]|} (js_str page) (js_str anchor)
  | Block u -> Printf.sprintf {|["block",%s]|} (js_str u)
  | Plugin (id, st) -> (
      match st with
      | Some s -> Printf.sprintf {|["plugin",%s,%s]|} (js_str id) (js_str s)
      | None -> Printf.sprintf {|["plugin",%s]|} (js_str id))
  | Browser u -> Printf.sprintf {|["browser",%s]|} (js_str u)
  | Terminal s -> Printf.sprintf {|["terminal",%s]|} (js_str s)
  | Home -> {|["home"]|}
  | Pdf uuid -> Printf.sprintf {|["pdf",%s]|} (js_str uuid)
  | File path -> Printf.sprintf {|["file",%s]|} (js_str path)
  | Screen screen -> Printf.sprintf {|["screen",%s]|} (js_str (screen_path screen))

let payload_of_json arr =
  let strs =
    List.filter_map (fun v -> match v with `String x -> Some x | _ -> None) arr
  in
  match strs with
  | [ "page"; u ] -> Some (Page u)
  | [ "page"; page; anchor ] -> Some (Anchored_page (page, anchor))
  | [ "block"; u ] -> Some (Block u)
  | [ "plugin"; id ] -> Some (Plugin (id, None))
  | [ "plugin"; id; st ] -> Some (Plugin (id, Some st))
  | [ "browser"; u ] -> Some (Browser u)
  | [ "terminal"; s ] -> Some (Terminal s)
  | [ "home" ] -> Some Home
  | [ "pdf"; uuid ] when Wire.is_canonical_uuid_string uuid -> Some (Pdf uuid)
  | [ "file"; path ] -> Some (File path)
  | [ "screen"; path ] ->
      List.find_map (fun (screen, p) -> if p = path then Some (Screen screen) else None)
        screen_paths
  | _ -> None

let version = 2

let hist_to_json (h : hist) =
  Printf.sprintf {|{"payload":%s,"scroll":%g}|} (payload_to_json h.h_payload) h.h_scroll

let leaf_to_json add (l : leaf) =
  add (Printf.sprintf {|{"id":%d,"payload":%s,"scroll":%g,"back":[|}
    l.leaf_id (payload_to_json l.payload) l.scroll);
  List.iteri (fun i h -> if i > 0 then add ","; add (hist_to_json h)) l.back;
  add {|],"fwd":[|};
  List.iteri (fun i h -> if i > 0 then add ","; add (hist_to_json h)) l.fwd;
  add "]}"

let serialize st =
  let buf = Buffer.create 4096 in
  let add = Buffer.add_string buf in
  add (Printf.sprintf {|{"version":%d,"active_ws":%d,"next_id":%d,"next_z":%d,"workspaces":[|}
    version st.active_ws st.next_id st.next_z);
  List.iteri
    (fun i (w : workspace) ->
      if i > 0 then add ",";
      add (Printf.sprintf {|{"ws_id":%d,"focus":%d,"root":|}
        w.ws_id w.focus);
      let rec ser_node node =
        match node with
        | Leaf l ->
            add {|{"leaf":|};
            leaf_to_json add l;
            add "}"
        | Split s ->
            add
              (Printf.sprintf {|{"split":{"id":%d,"dir":%s,"ratio":%g,"a":|} s.split_id
                 (js_str (match s.dir with H -> "h" | V -> "v"))
                 s.ratio);
            ser_node s.a;
            add {|,"b":|};
            ser_node s.b;
            add "}}"
      in
      ser_node w.root;
      Option.iter (fun id -> add (Printf.sprintf {|,"routeOwner":%d|} id)) w.route_owner;
      Option.iter (fun id -> add (Printf.sprintf {|,"opener":%d|} id)) w.opener;
      if w.minimized <> [] then begin
        add {|,"minimized":[|};
        List.iteri (fun i m ->
          if i > 0 then add ",";
          add (Printf.sprintf {|{"column":%d,"share":%g,"leaf":|} m.column m.share);
          leaf_to_json add m.pane;
          add "}") w.minimized;
        add "]"
      end;
      add {|,"floating":[|};
      List.iteri
        (fun j (f : floating) ->
          if j > 0 then add ",";
          add
            (Printf.sprintf {|{"id":%d,"x":%g,"y":%g,"w":%g,"h":%g,"z":%d,"leaf":|}
               f.flo_id f.x f.y f.w f.h f.z);
          leaf_to_json add f.flo_leaf;
          add "}")
        w.floating;
      add "]}")
    st.workspaces;
  add "]}";
  Buffer.contents buf

(* Best-effort restore: unknown/malformed pieces are dropped gracefully —
   a pane whose page was deleted is filtered by the caller before it ever
   reaches here, but structural damage must never kill the rest of the
   layout. *)
let deserialize text =
  let open Layout_json in
  match parse text with
  | None -> None
  | Some v -> (
      match as_int (Option.value (get "version" v) ~default:`Null) with
      | None -> None
      | Some ver when ver <> version -> None (* other formats — refuse rather than corrupt *)
      | Some _ -> (
          let max_id = ref 0 in
          let note i = if i > !max_id then max_id := i in
          let read_hist j =
            match (get "payload" j) with
            | Some pj -> (
                match as_list pj with
                | Some arr -> (
                    match payload_of_json arr with
                    | Some h_payload ->
                        Some
                          { h_payload
                          ; h_scroll =
                              Option.value
                                (as_float (Option.value (get "scroll" j) ~default:`Null))
                                ~default:0.
                          }
                    | None -> None)
                | None -> None)
            | None -> None
          in
          let read_leaf j =
            match (as_int (Option.value (get "id" j) ~default:`Null), get "payload" j) with
            | Some lid, Some pj -> (
                match as_list pj with
                | Some arr -> (
                    match payload_of_json arr with
                    | Some payload ->
                        note lid;
                        let read_hists key =
                          match as_list (Option.value (get key j) ~default:`Null) with
                          | Some js -> List.filter_map read_hist js
                          | None -> []
                        in
                        Some
                          { leaf_id = lid
                          ; payload
                          ; scroll =
                              Option.value
                                (as_float (Option.value (get "scroll" j) ~default:`Null))
                                ~default:0.
                          ; back = read_hists "back"
                          ; fwd = read_hists "fwd"
                          }
                    | None -> None)
                | None -> None)
            | _ -> None
          in
          let rec read_node j =
            match get "leaf" j with
            | Some lj -> ( match read_leaf lj with Some l -> Some (Leaf l) | None -> None)
            | None -> (
                match get "split" j with
                | Some sj -> (
                    match
                      ( as_int (Option.value (get "id" sj) ~default:`Null)
                      , as_str (Option.value (get "dir" sj) ~default:`Null)
                      , as_float (Option.value (get "ratio" sj) ~default:`Null)
                      , get "a" sj
                      , get "b" sj )
                    with
                    | Some sid, Some dir, Some ratio, Some aj, Some bj -> (
                        match (read_node aj, read_node bj) with
                        | Some a, Some b ->
                            note sid;
                            Some
                              (Split
                                 {
                                   split_id = sid;
                                   dir = (if dir = "v" then V else H);
                                   ratio;
                                   a;
                                   b;
                                 })
                        | _ -> None)
                    | _ -> None)
                | None -> None)
          in
          let read_ws j =
            match
              ( as_int (Option.value (get "ws_id" j) ~default:`Null)
              , get "root" j )
            with
            | Some ws_id, Some rootj -> (
                match read_node rootj with
                | None -> None
                | Some root ->
                    note ws_id;
                    let floating =
                      match as_list (Option.value (get "floating" j) ~default:`Null) with
                      | Some fjs ->
                          List.filter_map
                            (fun fj ->
                              match
                                ( as_int (Option.value (get "id" fj) ~default:`Null)
                                , get "leaf" fj )
                              with
                              | Some fid, Some lj -> (
                                  match read_leaf lj with
                                  | Some flo_leaf ->
                                      note fid;
                                      let num k =
                                        Option.value
                                          (as_float (Option.value (get k fj) ~default:`Null))
                                          ~default:0.
                                      in
                                      Some
                                        {
                                          flo_id = fid;
                                          flo_leaf;
                                          x = num "x";
                                          y = num "y";
                                          w = num "w";
                                          h = num "h";
                                          z =
                                            Option.value
                                              (as_int (Option.value (get "z" fj) ~default:`Null))
                                              ~default:0;
                                        }
                                  | None -> None)
                              | _ -> None)
                            fjs
                      | None -> []
                    in
                    Some
                      { ws_id
                      ; opener = Option.bind (get "opener" j) as_int
                      ; route_owner = Option.bind (get "routeOwner" j) as_int
                      ; root
                      ; focus =
                          Option.value
                            (as_int (Option.value (get "focus" j) ~default:`Null))
                            ~default:0
                      ; minimized =
                          Option.bind (get "minimized" j) as_list
                          |> Option.value ~default:[]
                          |> List.filter_map (fun m ->
                              match Option.bind (get "column" m) as_int,
                                    Option.bind (get "share" m) as_float,
                                    Option.bind (get "leaf" m) read_leaf with
                              | Some column, Some share, Some pane when share > 0. && share < 1. ->
                                  Some { column; share; pane }
                              | _ -> None)
                      ; floating
                      ; tiled = false
                      })
            | _ -> None
          in
          match as_list (Option.value (get "workspaces" v) ~default:`Null) with
          | Some wsjs -> (
              let workspaces = List.filter_map read_ws wsjs in
              match workspaces with
              | [] -> None
              | _ ->
                  let active_ws =
                    Option.value
                      (as_int (Option.value (get "active_ws" v) ~default:`Null))
                      ~default:(match workspaces with w :: _ -> w.ws_id | [] -> 0)
                  in
                  let active_ws =
                    if List.exists (fun w -> w.ws_id = active_ws) workspaces then active_ws
                    else match workspaces with w :: _ -> w.ws_id | [] -> 0
                  in
                  (* sanitize per-workspace focus against the tree *)
                  let workspaces =
                    List.map
                      (fun w ->
                        let ids = List.map (fun l -> l.leaf_id) (leaves w.root) in
                        let focus =
                          if List.mem w.focus ids then w.focus
                          else match ids with x :: _ -> x | [] -> 0
                        in
                        { w with focus })
                      workspaces
                  in
                  let next_id =
                    max
                      (Option.value (as_int (Option.value (get "next_id" v) ~default:`Null)) ~default:0)
                      (!max_id + 1)
                  in
                  let next_z =
                    max
                      (Option.value (as_int (Option.value (get "next_z" v) ~default:`Null)) ~default:1)
                      1
                  in
                  Some { workspaces; active_ws; next_id; next_z })
          | None -> None))
