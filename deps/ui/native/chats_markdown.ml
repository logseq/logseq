(* Treat streamed Markdown as inert content. In particular never mount
   Logseq macros, graph embeds, HTML or remote image loaders from a reply. *)
open Lui_elements
module I = Mldoc.Inline
module B = Mldoc.Type

let config =
  Mldoc.Conf.of_yojson (`Assoc ["format", `String "Markdown"; "keep_line_break", `Bool true;
      "inline_type_with_pos", `Bool true; "parse_marker", `Bool false;
      "parse_priority", `Bool false; "hiccup_in_block", `Bool false])
  |> Result.get_ok

let literal s = text ~white_space:`pre_wrap ~value:s []
let raw source (p : Mldoc.Pos.pos_meta) =
  String.sub source p.start_pos (p.end_pos - p.start_pos)

let rec trim_tail = function
  | (I.Break_Line, _) :: rest | (I.Hard_Break_Line, _) :: rest -> trim_tail rest
  | items -> items

let rec inline fallback = function
  | I.Plain s | Spaces s | Verbatim s -> literal s
  | Code s -> text ~font_family:"monospace" ~background:Ui_navigation.field_background ~value:s []
  | Break_Line | Hard_Break_Line -> literal "\n"
  | Emphasis (kind, [Plain s]) ->
      text ~font_weight:(if kind = `Bold then 650 else 400)
        ~font_style:(if kind = `Italic then `italic else `normal) ~value:s []
  | Emphasis (kind, children) ->
      text ~font_weight:(if kind = `Bold then 650 else 400)
        ~font_style:(if kind = `Italic then `italic else `normal)
        (List.map (inline None) children)
  | Link ({ url = Complex {protocol = ("https" | "http"); _}; _ } as link)
      when not (String.starts_with ~prefix:"!" link.full_text) ->
      let url = I.string_of_url link.url in
      text ~foreground:"var(--ls-link-text-color)" ~on_press:(fun () -> Ui_services.env_open_url url)
        ~value:(if link.label = [] then url else I.asciis link.label) []
  | Link l -> literal l.full_text
  | Tag xs -> literal ("#" ^ I.asciis xs)
  | other -> literal (match fallback with Some f -> f () | None -> I.ascii other)

let code_block language code =
  column ~gap:4 ~padding:12 ~corner_radius:12 ~background:Ui_navigation.field_background
    [row ~cross:`center
       [text ~grow:1. ~font_size:"0.75rem" ~foreground:(Ui_theme.gray_token 11)
          ~value:(Option.value ~default:"" language) [];
        Ui_navigation.toolbar_button ~key:"copy-code" ~label:(I18n.t "chats/copy-code")
          ~accessibility_identifier:"chat-copy-code" ~icon:"copy"
          (fun () -> Ui_services.clipboard_copy code)];
     text ~font_family:"monospace" ~font_size:"0.875rem" ~white_space:`pre_wrap ~value:code []]

(* Supply an ephemeral closing fence to the parser only, never to storage. *)
let close_fence source =
  let fence = ref None in
  String.split_on_char '\n' source |> List.iter (fun raw ->
    let line = String.trim raw in
    if String.length line >= 3 && (line.[0] = '`' || line.[0] = '~') then begin
      let n = ref 1 in
      while !n < String.length line && line.[!n] = line.[0] do incr n done;
      match !fence with
      | None when !n >= 3 -> fence := Some (String.sub line 0 !n)
      | Some mark when !n = String.length line && String.starts_with ~prefix:mark line -> fence := None
      | _ -> ()
    end);
  match !fence with None -> source | Some mark -> source ^ "\n" ^ mark

(* During streaming only the unfinished suffix needs another parse. Keep
   completed chunks at paragraph boundaries outside code fences. Completion
   renders the provider's exact answer as a single Markdown document. *)
module Stream = struct
  type t = { tail: Buffer.t; mutable chunks: string list; mutable published: int }

  let create () = {tail=Buffer.create 2048; chunks=[]; published=0}
  let reset t = Buffer.reset t.tail; t.chunks <- []; t.published <- 0

  let append t delta =
    Buffer.add_string t.tail delta;
    let size = Buffer.length t.tail in
    size <= 2048 || size - t.published >= max 256 (t.published / 8)

  let snapshot t =
    let tail = Buffer.contents t.tail in
    let size = String.length tail in
    let rec boundary i =
      if i < 2048 then None
      else if tail.[i] = '\n' && tail.[i-1] = '\n' then Some (i+1)
      else boundary (i-1) in
    (match boundary (size-1) with
     | Some pos ->
         let prefix = String.sub tail 0 pos in
         if close_fence prefix = prefix then begin
           t.chunks <- prefix :: t.chunks;
           Buffer.clear t.tail;
           Buffer.add_substring t.tail tail pos (size-pos)
         end
     | None -> ());
    t.published <- Buffer.length t.tail;
    let current = if t.published = size then tail else Buffer.contents t.tail in
    List.rev_append t.chunks (if current = "" then [] else [current])
end

let render markdown =
  let source = close_fence markdown in
  let spans xs = List.rev xs |> trim_tail |> List.rev |> List.map (fun (t, p) -> inline (Option.map (fun pos () -> raw source pos) p) t) in
  let rec block fallback = function
    | B.Paragraph xs -> text ~style_class:"chats-paragraph" ~white_space:`pre_wrap (spans xs)
    | Heading h ->
        if h.unordered && h.size = None then
          text ~style_class:"chats-paragraph" (literal "•   " :: spans h.title)
        else text ~style_class:"chats-paragraph" ~font_size:(if h.size = Some 1 then "1.25rem" else "1.0625rem")
            ~font_weight:650 (spans h.title)
    | Src code -> code_block code.language (String.concat "" code.lines)
    | Example lines -> code_block None (String.concat "" lines)
    | Quote xs -> column ~padding:10 ~gap:5 ~corner_radius:8
        ~background:Ui_navigation.field_background (List.map (block fallback) xs)
    | List items -> column ~gap:5 (List.mapi item items)
    | Horizontal_Rule -> box ~height:1 ~background:(Ui_theme.gray_token 6) []
    | Table table ->
        let cells header cols = row ~gap:8 ~padding:6
          ~background:(if header then Ui_navigation.field_background else "transparent")
          (List.map (fun xs -> text ~min_width:0 ~grow:1. ~font_weight:(if header then 600 else 400)
              (List.map (inline None) xs)) cols) in
        column (List.map (cells true) (Option.to_list table.header) @
          List.map (cells false) (List.concat table.groups))
    | _ -> literal (fallback ())
  and item index (i : B.list_item) =
    let marker = if i.ordered then string_of_int (Option.value ~default:(index+1) i.number) ^ "." else "•" in
    row ~gap:8 [literal marker; column ~grow:1. ~min_width:0 ~gap:4
      (List.map (block (fun () -> "")) i.content @ List.mapi item i.items)] in
  let parts = Mldoc.Parser.parse config source |> List.filter_map (function
    | B.Paragraph_Sep _, _ -> None
    | B.Paragraph xs, _ when trim_tail (List.rev xs) = [] -> None
    | b, pos -> Some (block (fun () -> raw source pos) b)) in
  column ~gap:9 ~min_width:0 (if parts = [] then [literal markdown] else parts)
