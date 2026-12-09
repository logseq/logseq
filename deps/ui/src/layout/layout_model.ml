(* Pure tiling-layout model — no UI, no effects. Mirrors the mlrex
   split-tree/column-projection semantics adapted to Logseq per
   docs/agent-guide/proposed/architecture/2026-12-05-tabs-tiling-window-layout.md:

   - a binary split tree owns all geometry in the main content area
   - a leaf is a pane group: an ordered tab list plus one active tab
   - vertical splits stack within a column; horizontal splits fork columns
   - columns can be in Tile or Strip mode; Strip panes are content-sized
     (the view caps them at 80% of the viewport height)
   - a floating layer sits orthogonal to the tree

   All operations are total: they never raise, and return the input
   unchanged when the target is missing. *)

type id = int

type payload =
  | Page of string (* page uuid *)
  | Block of string (* block uuid *)
  | Plugin of string * string option (* plugin id, opaque plugin state *)
  | Browser of string (* url — native desktop only *)
  | Terminal of string (* session id — native desktop only *)
  | Contents
  | Help
  | Home
  | Search of string
  | Sidebar_item of string (* legacy item key — passthrough kinds like shortcut-settings *)

type tab = {
  tab_id : id;
  payload : payload;
  scroll : float; (* per-pane content scroll offset in px *)
}

type leaf = {
  leaf_id : id;
  tabs : tab list;
  active : id; (* tab_id of the active tab; always a member of tabs *)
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

type column_mode = Tile | Strip

type t = {
  root : node;
  focus : id; (* leaf_id of the focused leaf *)
  strip : leaf list; (* the right strip column's panes — outside the split
                        tree: the strip is a dock-owned vertical scroll of
                        content-sized cards, not a tiling participant *)
  floating : floating list;
  next_id : id;
  next_z : int;
}

(* ---------- constructors ---------- *)

let fresh st = (st.next_id, { st with next_id = st.next_id + 1 })

let mk_tab ~next_id payload =
  ({ tab_id = next_id; payload; scroll = 0. }, next_id + 1)

let mk_leaf ~next_id payload =
  let tab, next_id = mk_tab ~next_id payload in
  ({ leaf_id = next_id; tabs = [ tab ]; active = tab.tab_id }, next_id + 1)

let empty () =
  let leaf, next_id = mk_leaf ~next_id:1 (Search "") in
  {
    root = Leaf leaf;
    focus = leaf.leaf_id;
    strip = [];
    floating = [];
    next_id;
    next_z = 1;
  }

let of_page payload =
  let leaf, next_id = mk_leaf ~next_id:1 payload in
  {
    root = Leaf leaf;
    focus = leaf.leaf_id;
    strip = [];
    floating = [];
    next_id;
    next_z = 1;
  }

(* ---------- queries ---------- *)

let rec find_leaf leaf_id node =
  match node with
  | Leaf l when l.leaf_id = leaf_id -> Some l
  | Leaf _ -> None
  | Split s -> (
      match find_leaf leaf_id s.a with
      | Some _ as r -> r
      | None -> find_leaf leaf_id s.b)

let find_leaf_in st leaf_id = find_leaf leaf_id st.root

let active_tab (l : leaf) =
  match List.filter (fun t -> t.tab_id = l.active) l.tabs with
  | [ t ] -> Some t
  | _ -> ( match l.tabs with t :: _ -> Some t | [] -> None)

let rec leaves node =
  match node with
  | Leaf l -> [ l ]
  | Split s -> leaves s.a @ leaves s.b

let all_leaves st = leaves st.root

let leaf_count st = List.length (all_leaves st)

(* Column projection: the leftmost leaf chain walks [a] of H splits and
   both sides of V splits. A column is identified by the leaf_id of its
   first (topmost) leaf. Columns are ordered left to right. *)
let columns st =
  let rec cols node =
    match node with
    | Leaf l -> [ [ l ] ]
    | Split s -> (
        match s.dir with
        | V ->
            (* vertical: both children stack in the same column — merge
               the column lists positionally; since each side is itself a
               subtree, concatenate the rows of the first column *)
            let ca = cols s.a and cb = cols s.b in
            ( match (ca, cb) with
            | [ col_a ], [ col_b ] -> [ col_a @ col_b ]
            | _ ->
                (* a or b contain horizontal forks: the subtree owns
                   multiple columns; vertical stacking only merges the
                   first column of each — the rest stay their own columns.
                   This case is geometrically ambiguous in the mlrex model
                   too (a V split whose child is an H split is a nested
                   column set); treat each child column list as sequential
                   columns. *)
                ca @ cb )
        | H -> cols s.a @ cols s.b)
  in
  cols st.root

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
  { st with root = map_leaf leaf_id f st.root }

let update_tab st leaf_id tab_id f =
  update_leaf st leaf_id (fun l ->
      { l with tabs = List.map (fun t -> if t.tab_id = tab_id then f t else t) l.tabs })

(* Replace the active tab's payload — the plain-click navigation. *)
let replace_active st leaf_id payload =
  update_leaf st leaf_id (fun l ->
      {
        l with
        tabs =
          List.map
            (fun t -> if t.tab_id = l.active then { t with payload; scroll = 0. } else t)
            l.tabs;
      })

let activate_tab st leaf_id tab_id =
  update_leaf st leaf_id (fun l ->
      if List.exists (fun t -> t.tab_id = tab_id) l.tabs then { l with active = tab_id }
      else l)
  |> fun st -> { st with focus = leaf_id }

(* Append a fresh tab and activate it. A payload already open in the
   target leaf activates its existing tab instead of duplicating — the
   same page never needs two tabs in one pane *)
let open_tab st leaf_id payload =
  match find_leaf_in st leaf_id with
  | Some l when List.exists (fun t -> t.payload = payload) l.tabs -> (
      match List.find_opt (fun t -> t.payload = payload) l.tabs with
      | Some existing -> activate_tab st leaf_id existing.tab_id
      | None -> st)
  | _ ->
      let tab, next_id = mk_tab ~next_id:st.next_id payload in
      let st = { st with next_id } in
      update_leaf st leaf_id (fun l -> { l with tabs = l.tabs @ [ tab ]; active = tab.tab_id })
      |> fun st -> { st with focus = leaf_id }

(* Split a leaf: the existing leaf keeps position [a]-or-parent, the new
   leaf carries [payload] in a fresh tab. [dir] decides column forking
   (H = new column, V = stacked). *)
let split_leaf ?initial_ratio st leaf_id dir payload =
  let leaf2, next_id = mk_leaf ~next_id:st.next_id payload in
  let split_id = next_id in
  let st = { st with next_id = next_id + 1 } in
  let ratio = match initial_ratio with Some r -> r | None -> 0.5 in
  let rec go node =
    match node with
    | Leaf l when l.leaf_id = leaf_id ->
        Split { split_id; dir; ratio; a = Leaf l; b = Leaf leaf2 }
    | Leaf _ as n -> n
    | Split s -> Split { s with a = go s.a; b = go s.b }
  in
  { st with root = go st.root; focus = leaf2.leaf_id }

(* column count of a subtree inside a horizontal split chain *)
let rec h_cols node =
  match node with
  | Split s when s.dir = H -> h_cols s.a + h_cols s.b
  | _ -> 1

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

(* Remove a tab. When the leaf empties, the leaf collapses and its parent
   split is replaced by the sibling subtree. Returns [None] when the
   whole tree died (caller decides what empty state means). *)
let rec remove_leaf leaf_id node =
  match node with
  | Leaf l when l.leaf_id = leaf_id -> `dead
  | Leaf _ as n -> `node n
  | Split s -> (
      match (remove_leaf leaf_id s.a, remove_leaf leaf_id s.b) with
      | `dead, `dead -> `dead
      | `dead, `node nb -> `node nb
      | `node na, `dead -> `node na
      | `node na, `node nb -> `node (Split { s with a = na; b = nb }))

let close_tab st leaf_id tab_id =
  match find_leaf_in st leaf_id with
  | None -> st
  | Some l ->
      let tabs = List.filter (fun t -> t.tab_id <> tab_id) l.tabs in
      if tabs <> [] then
        let active =
          if l.active = tab_id then
            (* activate the neighbor to the left, else the first *)
            let rec left_of acc ts =
              match ts with
              | [] -> ( match tabs with t :: _ -> t.tab_id | [] -> 0)
              | t :: rest ->
                  if t.tab_id = tab_id then
                    (match List.rev acc with p :: _ -> p.tab_id | [] -> ( match tabs with x :: _ -> x.tab_id | [] -> 0))
                  else left_of (t :: acc) rest
            in
            left_of [] l.tabs
          else l.active
        in
        update_leaf st leaf_id (fun l -> { l with tabs; active })
      else (
        match remove_leaf leaf_id st.root with
        | `dead ->
            (* last pane closed: keep an empty-search leaf rather than
               destroying the tree — closing everything is a valid state *)
            let leaf, next_id = mk_leaf ~next_id:st.next_id (Search "") in
            { st with root = Leaf leaf; focus = leaf.leaf_id; next_id; strip = [] }
        | `node root ->
            let focus =
              if st.focus = leaf_id then
                match leaves root with l :: _ -> l.leaf_id | [] -> st.focus
              else st.focus
            in
            { st with root; focus })

(* Move a tab from one leaf to another (append at the target, activate).
   No-op when source and target coincide. *)
let move_tab st ~from ~to_ tab_id =
  if from = to_ then st
  else
    match find_leaf_in st from with
    | None -> st
    | Some src -> (
        match List.find_opt (fun t -> t.tab_id = tab_id) src.tabs with
        | None -> st
        | Some tab ->
            let st = close_tab st from tab_id in
            (match find_leaf_in st to_ with
             | None -> st
             | Some _ ->
                 update_leaf st to_ (fun l ->
                     { l with tabs = l.tabs @ [ tab ]; active = tab.tab_id })
                 |> fun st -> { st with focus = to_ }))

let reorder_tab st leaf_id tab_id before_tab_id =
  update_leaf st leaf_id (fun l ->
      match List.find_opt (fun t -> t.tab_id = tab_id) l.tabs with
      | None -> l
      | Some tab ->
          let rest = List.filter (fun t -> t.tab_id <> tab_id) l.tabs in
          let rec insert acc ts =
            match ts with
            | [] -> List.rev acc @ [ tab ]
            | t :: _ when t.tab_id = before_tab_id -> List.rev acc @ (tab :: ts)
            | t :: rest -> insert (t :: acc) rest
          in
          { l with tabs = insert [] rest })

let set_ratio st split_id ratio =
  let ratio = Float.max 0.1 (Float.min 0.9 ratio) in
  let rec go node =
    match node with
    | Leaf _ as n -> n
    | Split s when s.split_id = split_id -> Split { s with ratio }
    | Split s -> Split { s with a = go s.a; b = go s.b }
  in
  { st with root = go st.root }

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
  { st with root = go st.root }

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
  go st.root

let focus_leaf st leaf_id =
  match find_leaf_in st leaf_id with
  | Some _ -> { st with focus = leaf_id }
  | None -> st

(* strip pane operations: the strip is a list of leaves, each carrying
   its own tab list *)
let open_in_strip st payload =
  (* opening an already-open payload promotes its card to the front
     instead of duplicating it — the legacy sidebar's re-pin semantics *)
  match
    List.find_opt
      (fun (l : leaf) ->
        match l.tabs with
        | t :: _ -> t.payload = payload
        | [] -> false)
      st.strip
  with
  | Some existing ->
      { st with
        strip = existing :: List.filter (fun l -> l.leaf_id <> existing.leaf_id) st.strip
      }
  | None ->
      let leaf, next_id = mk_leaf ~next_id:st.next_id payload in
      { st with strip = leaf :: st.strip; next_id }

let strip_add_tab st leaf_id payload =
  let tab, next_id = mk_tab ~next_id:st.next_id payload in
  { st with
    strip =
      List.map
        (fun l ->
          if l.leaf_id = leaf_id then { l with tabs = l.tabs @ [ tab ]; active = tab.tab_id }
          else l)
        st.strip;
    next_id;
  }

let close_strip_tab st leaf_id tab_id =
  let strip =
    List.filter_map
      (fun l ->
        if l.leaf_id <> leaf_id then Some l
        else
          let tabs = List.filter (fun t -> t.tab_id <> tab_id) l.tabs in
          if tabs = [] then None
          else
            let active =
              if l.active = tab_id then (match tabs with x :: _ -> x.tab_id | [] -> 0)
              else l.active
            in
            Some { l with tabs; active })
      st.strip
  in
  { st with strip }

let activate_strip_tab st leaf_id tab_id =
  { st with
    strip =
      List.map
        (fun l -> if l.leaf_id = leaf_id && List.exists (fun t -> t.tab_id = tab_id) l.tabs then { l with active = tab_id } else l)
        st.strip;
  }

let set_scroll st leaf_id tab_id px = update_tab st leaf_id tab_id (fun t -> { t with scroll = px })

(* ---------- floating layer ---------- *)

let open_floating st payload ~x ~y ~w ~h =
  let leaf, next_id = mk_leaf ~next_id:st.next_id payload in
  let flo_id = next_id in
  {
    st with
    floating =
      { flo_id; flo_leaf = leaf; x; y; w; h; z = st.next_z } :: st.floating;
    next_id = next_id + 1;
    next_z = st.next_z + 1;
  }

let close_floating st flo_id =
  { st with floating = List.filter (fun f -> f.flo_id <> flo_id) st.floating }

let raise_floating st flo_id =
  {
    st with
    floating =
      List.map
        (fun f -> if f.flo_id = flo_id then { f with z = st.next_z } else f)
        st.floating;
    next_z = st.next_z + 1;
  }

let move_floating st flo_id ~x ~y =
  {
    st with
    floating =
      List.map (fun f -> if f.flo_id = flo_id then { f with x; y } else f) st.floating;
  }

let resize_floating st flo_id ~w ~h =
  {
    st with
    floating =
      List.map (fun f -> if f.flo_id = flo_id then { f with w; h } else f) st.floating;
  }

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

let payload_to_json p =
  match p with
  | Page u -> Printf.sprintf {|["page",%s]|} (js_str u)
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
  | Search q -> Printf.sprintf {|["search",%s]|} (js_str q)
  | Sidebar_item k -> Printf.sprintf {|["sidebar-item",%s]|} (js_str k)

let payload_of_json arr =
  let strs =
    List.filter_map (fun v -> match v with `String x -> Some x | _ -> None) arr
  in
  match strs with
  | [ "page"; u ] -> Some (Page u)
  | [ "block"; u ] -> Some (Block u)
  | [ "plugin"; id ] -> Some (Plugin (id, None))
  | [ "plugin"; id; st ] -> Some (Plugin (id, Some st))
  | [ "browser"; u ] -> Some (Browser u)
  | [ "terminal"; s ] -> Some (Terminal s)
  | [ "contents" ] -> Some Contents
  | [ "help" ] -> Some Help
  | [ "home" ] -> Some Home
  | [ "search"; q ] -> Some (Search q)
  | [ "sidebar-item"; k ] -> Some (Sidebar_item k)
  | _ -> None

let version = 1

let serialize st =
  let buf = Buffer.create 4096 in
  let add = Buffer.add_string buf in
  add (Printf.sprintf {|{"version":%d,"focus":%d,"next_id":%d,"next_z":%d,"root":|}
    version st.focus st.next_id st.next_z);
  let rec ser_node node =
    match node with
    | Leaf l ->
        add (Printf.sprintf {|{"leaf":{"id":%d,"active":%d,"tabs":[|} l.leaf_id l.active);
        List.iteri
          (fun i (t : tab) ->
            if i > 0 then add ",";
            add
              (Printf.sprintf {|{"id":%d,"payload":%s,"scroll":%g}|} t.tab_id
                 (payload_to_json t.payload) t.scroll))
          l.tabs;
        add "]}}"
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
  ser_node st.root;
  add {|,"strip":[|};
  List.iteri
    (fun i (l : leaf) ->
      if i > 0 then add ",";
      add (Printf.sprintf {|{"id":%d,"active":%d,"tabs":[|} l.leaf_id l.active);
      List.iteri
        (fun j (t : tab) ->
          if j > 0 then add ",";
          add
            (Printf.sprintf {|{"id":%d,"payload":%s,"scroll":%g}|} t.tab_id
               (payload_to_json t.payload) t.scroll))
        l.tabs;
      add "]}")
    st.strip;
  add {|],"floating":[|};
  List.iteri
    (fun i (f : floating) ->
      if i > 0 then add ",";
      add
        (Printf.sprintf
           {|{"id":%d,"x":%g,"y":%g,"w":%g,"h":%g,"z":%d,"leaf":{"id":%d,"active":%d,"tabs":[|}
           f.flo_id f.x f.y f.w f.h f.z f.flo_leaf.leaf_id f.flo_leaf.active);
      List.iteri
        (fun j (t : tab) ->
          if j > 0 then add ",";
          add
            (Printf.sprintf {|{"id":%d,"payload":%s,"scroll":%g}|} t.tab_id
               (payload_to_json t.payload) t.scroll))
        f.flo_leaf.tabs;
      add "]}}")
    st.floating;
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
      | Some ver when ver > version -> None (* future format — refuse rather than corrupt *)
      | Some _ -> (
          let max_id = ref 0 in
          let note i = if i > !max_id then max_id := i in
          let read_tab j =
            match (get "id" j, get "payload" j) with
            | Some idj, Some pj -> (
                match (as_int idj, as_list pj) with
                | Some tid, Some arr -> (
                    match payload_of_json arr with
                    | Some payload ->
                        note tid;
                        Some
                          {
                            tab_id = tid;
                            payload;
                            scroll =
                              Option.value
                                (as_float (Option.value (get "scroll" j) ~default:`Null))
                                ~default:0.;
                          }
                    | None -> None)
                | _ -> None)
            | _ -> None
          in
          let read_leaf j =
            match (as_int (Option.value (get "id" j) ~default:`Null), get "tabs" j) with
            | Some lid, Some tabsj -> (
                match as_list tabsj with
                | Some tjs ->
                    let tabs = List.filter_map read_tab tjs in
                    if tabs = [] then None
                    else (
                      note lid;
                      let active =
                        Option.value
                          (as_int (Option.value (get "active" j) ~default:`Null))
                          ~default:(match tabs with t :: _ -> t.tab_id | [] -> 0)
                      in
                      Some { leaf_id = lid; tabs; active })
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
          match get "root" v with
          | None -> None
          | Some rootj -> (
              match read_node rootj with
              | None -> None
              | Some root ->
                  let floating =
                    match as_list (Option.value (get "floating" v) ~default:`Null) with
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
                  let strip =
                    match as_list (Option.value (get "strip" v) ~default:`Null) with
                    | Some ljs -> List.filter_map read_leaf ljs
                    | None -> []
                  in
                  let focus =
                    Option.value (as_int (Option.value (get "focus" v) ~default:`Null)) ~default:0
                  in
                  let leaf_ids = List.map (fun l -> l.leaf_id) (leaves root) in
                  let focus = if List.mem focus leaf_ids then focus else (match leaf_ids with x :: _ -> x | [] -> 0) in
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
                  Some { root; focus; strip; floating; next_id; next_z })))
