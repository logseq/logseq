type t = nativeint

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

external create_native : int -> int -> nativeint = "logseq_ghostty_create"
external close : t -> unit = "logseq_ghostty_close"
external write : t -> bytes -> int -> int -> unit = "logseq_ghostty_write"
external resize_native : t -> int -> int -> int -> int -> unit = "logseq_ghostty_resize"
external scroll_delta : t -> int -> unit = "logseq_ghostty_scroll_delta"
external scroll_bottom : t -> unit = "logseq_ghostty_scroll_bottom"
external mode : t -> int -> bool = "logseq_ghostty_mode"
external set_theme : t -> dark:bool -> fg:rgb -> bg:rgb -> ansi:rgb array -> unit
  = "logseq_ghostty_theme"
external frame_bytes : t -> string = "logseq_ghostty_frame"
external take_replies : t -> string = "logseq_ghostty_take_replies"

let flag_bold = 1 lsl 0
let flag_italic = 1 lsl 1
let flag_faint = 1 lsl 2
let flag_blink = 1 lsl 3
let flag_inverse = 1 lsl 4
let flag_invisible = 1 lsl 5
let flag_strikethrough = 1 lsl 6
let flag_overline = 1 lsl 7

let create ~cols ~rows =
  let handle = create_native cols rows in
  if handle = 0n then None else Some handle

let resize t ~cols ~rows ~cell_width ~cell_height =
  resize_native t cols rows cell_width cell_height

let byte data pos = Char.code data.[pos]
let u16 data pos = (byte data pos lsl 8) lor byte data (pos + 1)

let u32 data pos =
  (byte data pos lsl 24) lor (byte data (pos + 1) lsl 16)
  lor (byte data (pos + 2) lsl 8) lor byte data (pos + 3)

let i32 data pos =
  let unsigned = Int64.of_int (u32 data pos) in
  let signed =
    if Int64.compare unsigned 0x80000000L < 0 then unsigned
    else Int64.sub unsigned 0x100000000L
  in
  Int64.to_int signed

let u64 data pos =
  let rec loop index acc =
    if index = 8 then acc
    else loop (index + 1)
      (Int64.logor (Int64.shift_left acc 8) (Int64.of_int (byte data (pos + index))))
  in
  Int64.to_int (loop 0 0L)

let rgb data pos =
  (byte data pos lsl 16) lor (byte data (pos + 1) lsl 8) lor byte data (pos + 2)

let cursor_style_of_int = function
  | 0 -> Bar
  | 1 -> Block
  | 2 -> Underline
  | _ -> Block_hollow

let parse_frame data =
  let length = String.length data in
  if length = 0 then None
  else begin
    if length < 54 || u32 data 0 <> 0x47545231 then invalid_arg "invalid ghostty frame";
    let pos = ref 4 in
    let take_u8 () = let value = byte data !pos in incr pos; value in
    let take_u16 () = let value = u16 data !pos in pos := !pos + 2; value in
    let take_u32 () = let value = u32 data !pos in pos := !pos + 4; value in
    let take_i32 () = let value = i32 data !pos in pos := !pos + 4; value in
    let take_u64 () = let value = u64 data !pos in pos := !pos + 8; value in
    let take_rgb () = let value = rgb data !pos in pos := !pos + 3; value in
    let cols = take_u16 () in
    let rows = take_u16 () in
    let cursor_visible = take_u8 () <> 0 in
    let cursor_style = cursor_style_of_int (take_u8 ()) in
    let cursor_blinking = take_u8 () <> 0 in
    let cursor_wide_tail = take_u8 () <> 0 in
    let cursor_x = take_u16 () in
    let cursor_y = take_u16 () in
    let cursor_has = take_u8 () <> 0 in
    let default_background = take_rgb () in
    let default_foreground = take_rgb () in
    let cursor_rgb = take_rgb () in
    let scroll_total = take_u64 () in
    let scroll_offset = take_u64 () in
    let scroll_len = take_u64 () in
    let row_count = take_u32 () in
    let viewport_rows = Array.make row_count { y = 0; cells = [||] } in
    for row_index = 0 to row_count - 1 do
      let y = take_i32 () in
      let cell_count = take_u16 () in
      let cells = Array.make cell_count
        { x = 0; wide = false; text = ""; flags = 0; foreground = None; background = None;
          underline = None; selected = false }
      in
      for cell_index = 0 to cell_count - 1 do
        let x = take_u16 () in
        let flags = take_u16 () in
        let selected = take_u8 () <> 0 in
        let mask = take_u8 () in
        let foreground_rgb = take_rgb () in
        let background_rgb = take_rgb () in
        let underline_rgb = take_rgb () in
        let text_length = take_u32 () in
        if !pos + text_length > length then invalid_arg "truncated ghostty frame";
        let text = String.sub data !pos text_length in
        pos := !pos + text_length;
        cells.(cell_index) <-
          { x; text; flags; wide = mask land 8 <> 0;
            foreground = if mask land 1 <> 0 then Some foreground_rgb else None;
            background = if mask land 2 <> 0 then Some background_rgb else None;
            underline = if mask land 4 <> 0 then Some underline_rgb else None;
            selected }
      done;
      viewport_rows.(row_index) <- { y; cells }
    done;
    Some {
      cols;
      rows;
      cursor = {
        visible = cursor_visible;
        x = cursor_x;
        y = cursor_y;
        style = cursor_style;
        blinking = cursor_blinking;
        wide_tail = cursor_wide_tail;
      };
      default_background;
      default_foreground;
      cursor_color = if cursor_has then Some cursor_rgb else None;
      scroll_total;
      scroll_offset;
      scroll_len;
      viewport_rows;
    }
  end

let frame t = parse_frame (frame_bytes t)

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
