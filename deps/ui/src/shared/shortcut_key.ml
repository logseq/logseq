(* cljs shortcut tables key on the unshifted key plus modifier flags; DOM
   `key` already applies Shift ("Z", ">"), so letter/symbol shortcuts must
   be normalized back before matching *)
let normalize key =
  match String.lowercase_ascii key with
  | ">" -> "."
  | "<" -> ","
  | "?" -> "/"
  | ":" -> ";"
  | "\"" -> "'"
  | "~" -> "`"
  | "{" -> "["
  | "}" -> "]"
  | "|" -> "\\"
  | "_" -> "-"
  | "+" -> "="
  | "!" -> "1"
  | "@" -> "2"
  | "#" -> "3"
  | "$" -> "4"
  | "%" -> "5"
  | "^" -> "6"
  | "&" -> "7"
  | "*" -> "8"
  | "(" -> "9"
  | ")" -> "0"
  | k -> k

let of_event ev = normalize (Option.value ~default:"" ev.Ui_services.key)

let context_menu ~key ~alt ~shift ~meta ~ctrl =
  not (meta || ctrl)
  && (match key with
      | "Enter" -> alt && not shift
      | "F10" -> shift && not alt
      | "ContextMenu" -> not (alt || shift)
      | _ -> false)

(* Command on macOS and Control elsewhere are the platform shortcut modifier. *)
let canonical_stroke ms key =
  let primary = if Ui_services.env_is_mac () then "meta" else "ctrl" in
  let ms = List.map (fun m -> if m = primary then "mod" else m) ms in
  String.concat "+" (List.sort_uniq compare ms @ [key])

(* Shift alone still produces text. Named keyboard keys use ASCII names,
   while a text key can be a multi-byte character or a grapheme. *)
let is_text ~key ~meta ~ctrl ~alt =
  not (meta || ctrl || alt)
  && (String.length key = 1 || (key <> "" && Char.code key.[0] >= 128)
      || key = "Dead" || key = "Process" || key = "Unidentified")

let text_event (ev : Ui_services.ev) =
  is_text ~key:(Option.value ev.key ~default:"") ~meta:ev.meta ~ctrl:ev.ctrl ~alt:ev.alt

(* Match the shared shortcut labels in logseq.shui.shortcut. *)
let display_label ~mac key =
  let key =
    if key = {js|⌘|js} then "cmd"
    else if key = {js|⌃|js} then "ctrl"
    else if key = {js|⌥|js} then "alt"
    else key in
  match String.lowercase_ascii key with
  | "cmd" | "command" | "mod" -> if mac then {js|⌘|js} else "Ctrl"
  | "meta" -> if mac then {js|⌘|js} else {js|⊞|js}
  | "ctrl" | "control" -> "Ctrl"
  | "alt" | "option" | "opt" -> if mac then {js|⌥|js} else "Alt"
  | "shift" -> {js|⇧|js}
  | "enter" | "return" -> {js|⏎|js}
  | "space" | " " -> "Space"
  | "backspace" -> {js|⌫|js}
  | "delete" -> "Delete"
  | "esc" | "escape" -> "Esc"
  | "caps-lock" | "capslock" -> {js|⇪|js}
  | "up" -> {js|↑|js}
  | "down" -> {js|↓|js}
  | "left" -> {js|←|js}
  | "right" -> {js|→|js}
  | "open-square-bracket" -> "["
  | "close-square-bracket" -> "]"
  | "dash" -> "-"
  | "semicolon" -> ";"
  | "equals" -> "="
  | "single-quote" -> "'"
  | "backslash" -> "\\"
  | "comma" | "," -> ","
  | "period" -> "."
  | "slash" -> "/"
  | "grave-accent" -> "`"
  | "page-up" | "pageup" -> "PgUp"
  | "page-down" | "pagedown" -> "PgDn"
  | label -> String.capitalize_ascii label

(* the native host folds a held shift into the key name for platform
   shortcuts —
   cmd+shift+p arrives as {key="P", shift=false} and cmd+shift+/ as
   {key="?", shift=false}. With a modifier held, a shifted glyph
   (uppercase letter or shifted symbol) means the flag was folded away;
   reconstruct it so mod+p and mod+shift+p stay distinct *)
let shift_held ev =
  if ev.Ui_services.shift then true
  else if not (ev.Ui_services.meta || ev.Ui_services.ctrl) then false
  else
    match Option.value ~default:"" ev.Ui_services.key with
    | k when String.length k = 1 ->
        k <> String.lowercase_ascii k || normalize k <> k
    | _ -> false
