open Plugin_api
(* Replies are untrusted. Never run graph macros, embeds or HTML. *)
open Lui_elements

type token
external lexer : string -> token array = "lexer" [@@mel.scope "marked"]
external kind : token -> string = "type" [@@mel.get]
external raw : token -> string = "raw" [@@mel.get]
external content : token -> string = "text" [@@mel.get]
external tokens : token -> token array = "tokens" [@@mel.get]

(* Use the page's Markdown lexer, but mount only text nodes. HTML, images
   and links stay literal and cannot initiate requests. *)
let literal value = text ~white_space:`pre_wrap ~value []
let rec inline t =
  match kind t with
  | "strong" -> text ~font_weight:650 (children t)
  | "em" -> text ~font_style:`italic (children t)
  | "codespan" -> text ~font_family:"monospace" ~background:Ui_navigation.field_background ~value:(content t) []
  | "br" -> literal "\n"
  | _ -> literal (raw t)
and children t = Array.to_list (tokens t) |> List.map inline

let block t =
  match kind t with
  | "space" -> None
  | "heading" -> Some (text ~font_weight:650 ~font_size:"1.0625rem" (children t))
  | "paragraph" -> Some (text ~white_space:`pre_wrap (children t))
  | "code" ->
      let code = content t in
      Some (column ~gap:4 ~padding:12 ~corner_radius:12 ~background:Ui_navigation.field_background
        [row ~main:`end_ [Ui_navigation.toolbar_button ~key:"copy-code" ~label:(I18n.t "chats/copy-code")
           ~accessibility_identifier:"chat-copy-code" ~icon:"copy" (fun () -> Ui_services.clipboard_copy code)];
         text ~font_family:"monospace" ~font_size:"0.875rem" ~white_space:`pre_wrap ~value:code []])
  | _ -> Some (literal (raw t))

let render markdown =
  try column ~gap:8 (Array.to_list (lexer markdown) |> List.filter_map block)
  with _ -> literal markdown
