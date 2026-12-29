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
