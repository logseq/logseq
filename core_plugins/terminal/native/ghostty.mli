(* Thin OCaml interface to libghostty-vt.  The native handle is managed
   explicitly because sessions are owned by Terminal_pane, not by the GC. *)

type t

type rgb = int

type cursor_style =
  | Bar
  | Block
  | Underline
  | Block_hollow

type cursor = {
  visible : bool;
  x : int;
  y : int;
  style : cursor_style;
  blinking : bool;
  wide_tail : bool;
}

type cell = {
  x : int;
  wide : bool;
  text : string;
  flags : int;
  foreground : rgb option;
  background : rgb option;
  underline : rgb option;
  selected : bool;
}

type row = {
  y : int;
  cells : cell array;
}

type frame = {
  cols : int;
  rows : int;
  cursor : cursor;
  default_background : rgb;
  default_foreground : rgb;
  cursor_color : rgb option;
  scroll_total : int;
  scroll_offset : int;
  scroll_len : int;
  viewport_rows : row array;
}

val create : cols:int -> rows:int -> t option
val close : t -> unit
val write : t -> bytes -> int -> int -> unit
val resize : t -> cols:int -> rows:int -> cell_width:int -> cell_height:int -> unit
val scroll_delta : t -> int -> unit
val scroll_bottom : t -> unit
val mode : t -> int -> bool
val set_theme : t -> dark:bool -> fg:rgb -> bg:rgb -> ansi:rgb array -> unit
val frame : t -> frame option
val take_replies : t -> string

val flag_bold : int
val flag_italic : int
val flag_faint : int
val flag_blink : int
val flag_inverse : int
val flag_invisible : int
val flag_strikethrough : int
val flag_overline : int

type mouse_action = Press | Release | Motion
type mouse_button = Left | Middle | Right | Wheel_up | Wheel_down

external mouse_tracking : t -> shift:bool -> bool = "logseq_ghostty_mouse_tracking"
external mouse : t -> mouse_action -> mouse_button -> Lui_window.Input.mods -> int * int -> string
  = "logseq_ghostty_mouse"

type point = int * int
type selection = Clear | All | Word of point | Line of point | Range of point * point

external select : t -> selection -> unit = "logseq_ghostty_select"
external selected : t -> point -> bool = "logseq_ghostty_selected"
external selection_text : t -> string option = "logseq_ghostty_selection_text"
