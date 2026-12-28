type id = int
type screen =
  | All_pages | All_graphs | Import | Settings | Plugins | Login
  | Bug_report | Bug_report_clipboard

type payload =
    Page of string
  | Anchored_page of string * string
  | Block of string
  | Plugin of string * string option
  | Browser of string
  | Terminal of string
  | Home
  | Screen of screen
  | Pdf of string
  | File of string
type hist = { h_payload : payload; h_scroll : float; }
type leaf = {
  leaf_id : id;
  payload : payload;
  scroll : float;
  back : hist list;
  fwd : hist list;
}
type scroll_update = {
  su_home : id;
  su_leaf : leaf;
  su_offset : float;
}
type direction = H | V
type node = Leaf of leaf | Split of split
and split = {
  split_id : id;
  dir : direction;
  ratio : float;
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
type minimized = { column : int; share : float; pane : leaf; }
type workspace = {
  ws_id : id;
  opener : id option;
  root : node;
  route_owner : id option; (* document behind a focused tool *)
  focus : id;
  minimized : minimized list;
  floating : floating list;
  tiled : bool;
}
type t = {
  workspaces : workspace list;
  active_ws : id;
  next_id : id;
  next_z : int;
}
val fresh : t -> id * t
val empty : unit -> t
val of_page : payload -> t
val active : t -> workspace
val set_route_owner : t -> id option -> t
val find_leaf : id -> node -> leaf option
val find_leaf_in : t -> id -> leaf option
val leaves : node -> leaf list
val all_leaves : t -> leaf list
val stable_pane_ids : t -> id list
val leaf_count : t -> int
val is_tool_payload : payload -> bool
val tiled : workspace -> bool
val workspace_leaves : workspace -> leaf list
val columns : t -> leaf list list
val column_id : leaf list -> id
val column_of_leaf : t -> id -> leaf list option
val set_scroll : t -> id -> float -> t
val without_scrolls : t -> t
val merge_scroll_values : previous:t -> scroll_update list -> t -> t
val navigate : t -> id -> payload -> t
val replace_payload : t -> id -> payload -> t
val discard_current : t -> id -> t
val go_back : t -> id -> t
val go_fwd : t -> id -> t
val can_back : t -> id -> bool
val can_fwd : t -> id -> bool
val accept_split : t -> id -> payload -> t
val dismiss_previews : (leaf -> bool) -> workspace -> workspace
val split_leaf : ?initial_ratio:float -> ?balance:bool -> t -> id -> direction -> payload -> t
val h_path_targets : id -> node -> (int * float) list
val close_leaf_real : t -> id -> t
val focus_leaf : t -> id -> t
val fractions : node -> (node * float) list
val rows : node -> (leaf * float) list
val with_columns : t -> (node * float) list -> t
val column_index : t -> id -> int option
val column_count : t -> int
val is_stacked : t -> id -> bool
val row_split : t -> id -> (split * float) option
val move_leaf : t -> id -> int -> t
val equalize : t -> t
val minimize_leaf : t -> id -> t
val restore_leaf : t -> id -> t
val focus_offset : t -> int -> t
val set_ratio : t -> id -> Float.t -> t
val set_ratio_anim : t -> id -> Float.t -> t
val parent_split_of_leaf : t -> id -> (split * [> `A | `B ]) option
val open_floating :
  t -> payload -> x:float -> y:float -> w:float -> h:float -> t
val close_floating : t -> id -> t
val raise_floating : t -> id -> t
val move_floating : t -> id -> x:float -> y:float -> t
val resize_floating : t -> id -> w:float -> h:float -> t
val screen_path : screen -> string
val open_workspace : t -> payload -> t
val new_workspace : t -> t
val switch_workspace : t -> id -> t
val reorder_workspace : t -> id -> id -> t
val close_workspace : t -> id -> t
val join_workspace : ?index:int -> t -> id -> t
val extract_leaf : ?before:id -> t -> id -> t
val separate_workspace : t -> id -> t
val serialize : t -> string
val deserialize : string -> t option
