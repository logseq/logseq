open Outline
open Lui_elements

let hints m =
  match m.error, m.mode with
  | Some message, _ -> message
  | _, Browse when m.cols < 60 -> "BROWSE  Enter edit  ? help  q quit"
  | _, Browse -> "BROWSE  ↑↓ move  ←→ fold  Enter edit  o add  / find  ? help  q quit"
  | _, Edit (Child _, _) -> "CHILD  Esc save  Shift-Tab sibling  Ctrl-G discard"
  | _, Edit (After _, _) -> "NEW  Esc save  Tab child  Ctrl-G discard"
  | _, Edit _ -> "EDIT  Esc save  Enter save + new  Ctrl-G discard"
  | _, Find _ -> "FIND  ↑↓ match  Enter jump  Esc back"
  | _, Help -> "HELP  Press any key to return"

let help = [
  "↑ ↓         Previous / next block";
  "← →         Collapse / parent, expand / child";
  "Home End    First / last block";
  "Enter       Edit, then save and add a sibling";
  "o / Tab     New sibling / child";
  "Esc         Save edit, cancel search";
  "Ctrl-G      Discard draft";
  "/           Find in visible blocks";
  "r           Refresh page";
  "q           Quit"
]

let line m i =
  let b = m.visible.(i) in
  let marker = if Ids.mem b.id m.folded then "▸ "
    else if has_child m i then "▾ " else "• " in
  let title = if b.linked then "[linked block]" else b.title in
  let prefix = if i = m.cursor then "> " else "  " in
  Lui_tui.clip ~cols:m.cols
    (prefix ^ String.make (min (max 0 (m.cols-6)) (2*b.depth)) ' ' ^ marker ^ title)

let window m =
  let n = Array.length m.visible in
  let extra = match m.mode with Browse | Help -> 0 | Edit _ | Find _ -> 1 in
  let height = max 1 (m.rows - 2 - extra) in
  let first = max 0 (min (n-height) (m.cursor-height/2)) in
  let row j =
    if j+first < n then line m (j+first)
    else if j = 0 && m.mode = Browse then
      Lui_tui.clip ~cols:m.cols "No blocks yet. Enter to create one."
    else " "
  in
  String.concat "\n" (List.init height row)

let view _ source send =
  let field () =
    textarea ~text:(reactive draft source)
      ~on_input:(on_input send (fun text -> Input text)) []
  in
  let status () =
    text ~value:(reactive (fun m -> Lui_tui.clip ~cols:m.cols (hints m)) source) []
  in
  let body m =
    let rows () = text ~value:(reactive window source) [] in
    match m.mode with
    | Help -> column (status () :: List.map (fun s -> text ~value:s []) help)
    | Browse -> column [rows (); status ()]
    | Edit _ | Find _ -> column [status (); field (); rows ()]
  in
  let equal a b = match a.mode, b.mode with
    | Browse, Browse | Edit _, Edit _ | Find _, Find _ -> true
    | _ -> false in
  column [
    heading ~level:`h1 ~value:(reactive (fun m ->
      Lui_tui.clip ~cols:m.cols ("Logseq  /  " ^ m.page)) source) [];
    reactive ~equal body source
  ]
