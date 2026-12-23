(* Pure tiling-layout model — no UI, no effects. Mirrors the mlrex
   split-tree semantics adapted to Logseq per
   docs/agent-guide/proposed/architecture/2026-12-05-tabs-tiling-window-layout.md,
   with the workspace redesign:

   - a binary split tree owns all geometry in the main content area
   - a leaf is a pane: exactly one document payload plus its own
     back/forward navigation history (Obsidian-aligned: plain clicks
     navigate inside the pane and push history)
   - vertical splits stack within a column; horizontal splits fork columns
   - the right strip is a dock-owned vertical scroll of content-sized
     cards, outside the split tree and shared across workspaces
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
  | Contents
  | Help
  | Home
  | Screen of screen
  | File of string
  | Search of string
  | Sidebar_item of string (* legacy item key — passthrough kinds like shortcut-settings *)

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

(* a workspace is one header tab: a full independent tiling layout *)
type workspace = {
  ws_id : id;
  opener : id option;
  root : node;
  focus : id; (* leaf_id of the focused leaf *)
  zoomed : id; (* leaf_id of the zoomed leaf; 0 = unzoomed *)
  floating : floating list;
}

type t = {
  workspaces : workspace list; (* never empty — the last one cannot close *)
  active_ws : id;
  strip : leaf list; (* the right strip column — global, shared across
                         workspaces: it is the right-sidebar content and
                         users expect it stable when switching tabs *)
  next_id : id;
  next_z : int;
}

(* ---------- constructors ---------- *)

let fresh st = (st.next_id, { st with next_id = st.next_id + 1 })

let mk_leaf leaf_id payload =
  { leaf_id; payload; scroll = 0.; back = []; fwd = [] }

let empty () =
  let ws =
    { ws_id = 1; opener = None; root = Leaf (mk_leaf 2 Home); focus = 2; zoomed = 0; floating = [] }
  in
  { workspaces = [ ws ]; active_ws = 1; strip = []; next_id = 3; next_z = 1 }

let of_page payload =
  let ws =
    { ws_id = 1; opener = None; root = Leaf (mk_leaf 2 payload); focus = 2; zoomed = 0; floating = [] }
  in
  { workspaces = [ ws ]; active_ws = 1; strip = []; next_id = 3; next_z = 1 }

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
  | None -> (
      match List.find_opt (fun f -> f.flo_leaf.leaf_id = leaf_id) w.floating with
      | Some f -> Some f.flo_leaf
      | None -> (
          match List.find_opt (fun l -> l.leaf_id = leaf_id) st.strip with
          | Some _ as r -> r
          | None -> None))

let rec leaves node =
  match node with
  | Leaf l -> [ l ]
  | Split s -> leaves s.a @ leaves s.b

let all_leaves st = leaves (active st).root

let leaf_count st = List.length (all_leaves st)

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
      (* leaves can live in the tree, in the floating layer or in the
         strip — hit all three homes *)
      let root = map_leaf leaf_id f w.root in
      let floating =
        List.map
          (fun flo ->
            if flo.flo_leaf.leaf_id = leaf_id then { flo with flo_leaf = f flo.flo_leaf }
            else flo)
          w.floating
      in
      let w = { w with root; floating } in
      w)
  |> fun st ->
  { st with
    strip = List.map (fun l -> if l.leaf_id = leaf_id then f l else l) st.strip }

let set_scroll st leaf_id px =
  update_leaf st leaf_id (fun l -> { l with scroll = px })

(* ---------- navigation (Obsidian-aligned) ---------- *)

(* plain-click navigation: replace the leaf's payload, pushing the
   current position onto the back stack and clearing forward *)
let navigate st leaf_id payload =
  update_leaf st leaf_id (fun l ->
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
  update_leaf st leaf_id (fun l ->
    match l.back with
    | [] -> { l with payload = Home; scroll = 0. }
    | h :: back -> { l with payload = h.h_payload; scroll = h.h_scroll; back })

let go_back st leaf_id =
  update_leaf st leaf_id (fun l ->
      match l.back with
      | [] -> l
      | h :: rest ->
          { l with
            back = rest
          ; fwd = { h_payload = l.payload; h_scroll = l.scroll } :: l.fwd
          ; payload = h.h_payload
          ; scroll = h.h_scroll })

let go_fwd st leaf_id =
  update_leaf st leaf_id (fun l ->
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

let insert_leaf st leaf_id dir ratio right =
  let split_id, st = fresh st in
  let rec insert = function
    | Leaf l as a when l.leaf_id = leaf_id ->
        Split { split_id; dir; ratio; a; b = Leaf right }
    | Leaf _ as node -> node
    | Split s as node ->
        let a = insert s.a and b = insert s.b in
        if a == s.a && b == s.b then node
        else if s.dir = H && dir = H then balanced_split s a b
        else Split { s with a; b }
  in
  map_active st (fun w -> { w with root = insert w.root; focus = right.leaf_id; zoomed = 0 })

let split_leaf ?(initial_ratio = 0.5) st leaf_id dir payload =
  match find_leaf leaf_id (active st).root with
  | None -> st
  | Some _ ->
      let id, st = fresh st in
      insert_leaf st leaf_id dir initial_ratio (mk_leaf id payload)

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
          (* last pane closed: keep an empty-search leaf rather than
             destroying the tree — closing everything is a valid state *)
          let leaf = mk_leaf 0 (Search "") in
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
          let zoomed =
            match root with
            | Leaf _ -> 0
            | Split _ -> if w.zoomed = leaf_id then 0 else w.zoomed
          in
          { w with root; focus; zoomed })

(* special leaf id 0 is reserved for the ephemeral empty state — it is
   never serialized because the tree is always restored as a whole *)
let close_leaf_real st leaf_id =
  (* same as close_leaf but allocates a real id for the replacement
     leaf so keys stay unique *)
  let w = active st in
  match remove_leaf leaf_id w.root with
  | `dead -> (
      let leaf = mk_leaf st.next_id (Search "") in
      let st = { st with next_id = st.next_id + 1 } in
      map_active st (fun w -> { w with root = Leaf leaf; focus = leaf.leaf_id; zoomed = 0 }))
  | `node _ -> close_leaf st leaf_id

let focus_leaf st leaf_id =
  map_active st (fun w ->
      match find_leaf leaf_id w.root with
      | Some _ -> { w with focus = leaf_id }
      | None -> w)

let toggle_zoom st leaf_id =
  map_active st (fun w ->
      { w with zoomed = (if w.zoomed = leaf_id then 0 else leaf_id) })

let minimize_leaf st leaf_id =
  map_active st (fun w ->
      match w.root with
      | Leaf _ -> w
      | Split s -> (
          match (s.a, s.b) with
          | Leaf a, Leaf b when a.leaf_id = leaf_id ->
              { w with zoomed = b.leaf_id; focus = b.leaf_id }
          | Leaf a, Leaf b when b.leaf_id = leaf_id ->
              { w with zoomed = a.leaf_id; focus = a.leaf_id }
          | _ -> w))

let restore_split st = map_active st (fun w -> { w with zoomed = 0 })

let swap_panes st =
  map_active st (fun w ->
      match w.root with
      | Leaf _ -> w
      | Split s -> (
          match (s.a, s.b) with
          | Leaf _, Leaf _ ->
              { w with root = Split { s with a = s.b; b = s.a } }
          | _ -> w))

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

(* ---------- strip (global) ---------- *)

let open_in_strip st payload =
  (* opening an already-open payload promotes its card to the front
     instead of duplicating it — the legacy sidebar's re-pin semantics *)
  match List.find_opt (fun (l : leaf) -> l.payload = payload) st.strip with
  | Some existing ->
      { st with
        strip = existing :: List.filter (fun l -> l.leaf_id <> existing.leaf_id) st.strip
      }
  | None ->
      let leaf = mk_leaf st.next_id payload in
      { st with strip = leaf :: st.strip; next_id = st.next_id + 1 }

let close_strip_leaf st leaf_id =
  { st with strip = List.filter (fun l -> l.leaf_id <> leaf_id) st.strip }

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
  let ws = { ws_id; opener; root = Leaf (mk_leaf leaf_id payload);
             focus = leaf_id; zoomed = 0; floating = [] } in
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

(* The new-tab command keeps the visible layout. Give each pane a
   distinct identity and start its history at the current destination. *)
let new_workspace st =
  let ws_id = st.next_id in
  let next_id = ref (st.next_id + 1) in
  let cur = active st in
  let focus_map = ref [] in
  let rec collect = function
    | Leaf leaf -> collect_leaf leaf
    | Split sp -> collect sp.a; collect sp.b
  and collect_leaf leaf =
    let leaf_id = !next_id in
    next_id := leaf_id + 1;
    focus_map := (leaf.leaf_id, leaf_id) :: !focus_map
  in
  let rec remap = function
    | Leaf leaf ->
        let leaf_id = List.assoc leaf.leaf_id !focus_map in
        Leaf { leaf with leaf_id; back = []; fwd = [] }
    | Split sp -> Split { sp with a = remap sp.a; b = remap sp.b }
  in
  collect cur.root;
  let root = remap cur.root in
  let remap_id id = match List.assoc_opt id !focus_map with
    | Some n -> n | None -> id in
  let floating =
    List.map (fun f ->
      let leaf_id = !next_id in
      next_id := leaf_id + 1;
      { f with flo_leaf = { f.flo_leaf with leaf_id; back = []; fwd = [] } }) cur.floating
  in
  let ws =
    { ws_id; opener = None; root; floating;
      focus = remap_id cur.focus; zoomed = remap_id cur.zoomed }
  in
  let st = { st with next_id = !next_id } in
  { st with workspaces = st.workspaces @ [ ws ]; active_ws = ws_id }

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

let join_workspace st ws_id =
  if ws_id = st.active_ws then st
  else
    match List.find_opt (fun w -> w.ws_id = ws_id) st.workspaces with
    | None -> st
    | Some source -> (
        let target = active st in
        match source.root, find_leaf target.focus target.root with
        | Leaf right, Some _ when source.floating = [] ->
            let joined = insert_leaf st target.focus H 0.5 right in
            close_workspace joined ws_id
        | _ -> st)

let separate_workspace st ws_id =
  match List.find_opt (fun w -> w.ws_id = ws_id) st.workspaces with
  | None -> st
  | Some source -> (
      match source.root with
      | Leaf _ -> st
      | Split _ ->
          let split_leaves = leaves source.root in
          let parts =
            List.mapi
              (fun i leaf ->
                { ws_id = (if i = 0 then source.ws_id else st.next_id + i - 1)
                ; opener = (if i = 0 then source.opener else None)
                ; root = Leaf leaf
                ; focus = leaf.leaf_id
                ; zoomed = 0
                ; floating = (if i = 0 then source.floating else [])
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
  | Contents -> {|["contents"]|}
  | Help -> {|["help"]|}
  | Home -> {|["home"]|}
  | File path -> Printf.sprintf {|["file",%s]|} (js_str path)
  | Screen screen -> Printf.sprintf {|["screen",%s]|} (js_str (screen_path screen))
  | Search q -> Printf.sprintf {|["search",%s]|} (js_str q)
  | Sidebar_item k -> Printf.sprintf {|["sidebar-item",%s]|} (js_str k)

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
  | [ "contents" ] -> Some Contents
  | [ "help" ] -> Some Help
  | [ "home" ] -> Some Home
  | [ "file"; path ] -> Some (File path)
  | [ "screen"; path ] ->
      List.find_map (fun (screen, p) -> if p = path then Some (Screen screen) else None)
        screen_paths
  | [ "search"; q ] -> Some (Search q)
  | [ "sidebar-item"; k ] -> Some (Sidebar_item k)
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
      add (Printf.sprintf {|{"ws_id":%d,"focus":%d,"zoomed":%d,"root":|}
        w.ws_id w.focus w.zoomed);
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
      Option.iter (fun id -> add (Printf.sprintf {|,"opener":%d|} id)) w.opener;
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
  add {|],"strip":[|};
  List.iteri
    (fun i (l : leaf) ->
      if i > 0 then add ",";
      leaf_to_json add l)
    st.strip;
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
                      ; root
                      ; focus =
                          Option.value
                            (as_int (Option.value (get "focus" j) ~default:`Null))
                            ~default:0
                      ; zoomed =
                          Option.value
                            (as_int (Option.value (get "zoomed" j) ~default:`Null))
                            ~default:0
                      ; floating
                      })
            | _ -> None
          in
          match as_list (Option.value (get "workspaces" v) ~default:`Null) with
          | Some wsjs -> (
              let workspaces = List.filter_map read_ws wsjs in
              match workspaces with
              | [] -> None
              | _ ->
                  let strip =
                    match as_list (Option.value (get "strip" v) ~default:`Null) with
                    | Some ljs -> List.filter_map read_leaf ljs
                    | None -> []
                  in
                  let active_ws =
                    Option.value
                      (as_int (Option.value (get "active_ws" v) ~default:`Null))
                      ~default:(match workspaces with w :: _ -> w.ws_id | [] -> 0)
                  in
                  let active_ws =
                    if List.exists (fun w -> w.ws_id = active_ws) workspaces then active_ws
                    else match workspaces with w :: _ -> w.ws_id | [] -> 0
                  in
                  (* sanitize per-workspace focus/zoomed against the tree *)
                  let workspaces =
                    List.map
                      (fun w ->
                        let ids = List.map (fun l -> l.leaf_id) (leaves w.root) in
                        let focus =
                          if List.mem w.focus ids then w.focus
                          else match ids with x :: _ -> x | [] -> 0
                        in
                        let zoomed = if List.mem w.zoomed ids then w.zoomed else 0 in
                        { w with focus; zoomed })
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
                  Some { workspaces; active_ws; strip; next_id; next_z })
          | None -> None))
