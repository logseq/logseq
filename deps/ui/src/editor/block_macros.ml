open Block_commands

type template = Cloze | Function | Video | Tweet | Query | Html | Underline
type insertion = { text : string; back : int }

let empty name = { text = Macro_syntax.macro name ""; back = 2 }
let template = function
  | Html -> { text = "@@html: @@"; back = 2 }
  | Underline -> { text = "<ins></ins>"; back = 6 }
  | Cloze -> empty "cloze"
  | Function -> empty "function"
  | Video -> empty "video"
  | Tweet -> empty "tweet"
  | Query -> empty "query"

let timestamp seconds = Macro_syntax.macro "youtube-timestamp" (string_of_int seconds)

(* extensions/video.cljs's host set — the regexes also pin the path
   shape, but for macro-wrapping a url the host check is what matters *)
let is_video_url url =
  let s = String.lowercase_ascii (String.trim url) in
  let host =
    let s =
      if Str_util.starts_with s "http://" then String.sub s 7 (String.length s - 7)
      else if Str_util.starts_with s "https://" then
        String.sub s 8 (String.length s - 8)
      else s
    in
    match String.index_opt s '/' with
    | Some i -> String.sub s 0 i
    | None -> s
  in
  let host =
    List.fold_left
      (fun h p -> if Str_util.starts_with h p then String.sub h (String.length p) (String.length h - String.length p) else h)
      host [ "www."; "m."; "player." ]
  in
  List.mem host
    [ "youtube.com"; "youtu.be"; "y2u.be"; "youtube-nocookie.com"
    ; "bilibili.com"; "vimeo.com" ]

let wrap_macro_url url =
  if is_video_url url then Some (Macro_syntax.macro "video" url)
  else if Str_util.starts_with url "https://twitter.com" || Str_util.starts_with url "https://x.com"
  then Some (Macro_syntax.macro "twitter" url)
  else None

type rules =
  { template : template -> insertion
  ; timestamp : int -> string
  ; from_url : string -> string option }

let rules : (rules, rules option) Cm.Facet.t = provider ()
let defaults = { template; timestamp; from_url = wrap_macro_url }
let extension = Cm.Facet.of_ rules defaults
let get state = State.facet state rules
