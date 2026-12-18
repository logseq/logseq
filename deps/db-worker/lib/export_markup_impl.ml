(* Structured OPML/HTML export renderers.
   Port of cljs handler/export/{opml,html}.cljs. Unlike the former UI-side
   exporter, these renderers consume the mldoc block AST instead of a
   line-oriented reverse parser that approximates markdown structure. *)

open Datascript
open Export_common_impl

module CV = Clj_value

let value_string = scalar_string

let value_int (v : value) : int option =
  match v with
  | Int64 n -> Datascript.Util.int64_to_int n
  | Float f -> Some (int_of_float f)
  | _ -> None

let coll = CV.coll_items

(* ---------- shared export pipeline ---------- *)

let normalize_continuation_headings (ast : block_ast list) : block_ast list =
  (* Generated export markdown encodes outliner structure in bullet lines.
     mldoc also recognizes indented Markdown headings inside one exported
     block as structural headings; those have unordered=false, unlike real
     exported child bullets. Keep them inside the current logical block. *)
  let rec merge acc = function
    | [] -> List.rev acc
    | block :: rest ->
        let t, c = pair_of block in
        if t = "Heading" && mget c "unordered" = Bool false then
          let title = mcoll c "title" in
          let inline = title @ [ Vector [ String "Break_Line" ] ] in
          let inline, rest =
            match rest with
            | next :: rest' when fst (pair_of next) = "Paragraph" ->
                ( inline @ coll (ast_content next.node)
                , rest' )
            | _ -> (inline, rest)
          in
          merge
            ({ node = Vector [ String "Paragraph"; Vector inline ]
             ; meta = block.meta }
             :: acc)
            rest
        else merge (block :: acc) rest
  in
  merge [] ast

let shift_heading_level (offset : int) (ast : block_ast) : block_ast =
  let t, c = pair_of ast in
  if t <> "Heading" then ast
  else
    let level = Option.value ~default:1 (mint c "level") + offset in
    { ast with
      node = mk_node "Heading" (assoc_v c "level" (Int64 (Int64.of_int level))) }

let prepare_ast_core ~(single_block_content : bool) ~(level_offset : int)
    ~(resolvers : resolvers)
    ~(content : string) ~(format : string) ~(options : value) : block_ast list =
  let remove_options =
    List.filter_map
      (function Keyword k -> Some k | String k -> Some k | _ -> None)
      (mcoll options "remove-options")
  in
  let other_options = mget options "other-options" in
  let export_options =
    { indent_style = indent_style_of_string
        (Option.value ~default:"dashes" (mstr options "indent-style"))
    ; remove_emphasis = List.mem "emphasis" remove_options
    ; remove_page_ref_brackets = List.mem "page-ref" remove_options
    ; remove_tags = List.mem "tag" remove_options
    ; remove_properties = List.mem "property" remove_options
    ; keep_only_level_n = mint other_options "keep-only-level<=N"
    ; newline_after_block = CV.truthy (mget other_options "newline-after-block") }
  in
  let st = default_state ~export_options in
  (* Direct structured export parses one block at a time. Seed the embed
     machinery with that block's real outline level; whole-markdown export
     keeps the historical initial level of 1. *)
  st.rre_current_level <- level_offset + 1;
  let ast =
    if Unicode.trim content = "" then []
    else
      Gp_mldoc.to_db_edn ~content ~format
      |> CV.coll_items
      |> List.map (normalize_property_drawer ~content)
      |> List.filter (fun a -> not (properties_block_ast a))
  in
  let ast = normalize_continuation_headings ast in
  let ast =
    if single_block_content then
      List.map
        (fun part ->
           if fst (pair_of part) = "Heading" then flatten_content_heading part
           else part)
        ast
    else ast
  in
  let ast =
    if level_offset = 0 then ast
    else List.map (shift_heading_level level_offset) ast
  in
  let ast =
    match export_options.keep_only_level_n with
    | Some n when (not single_block_content) && n > 0 -> keep_only_level_n ast n
    | _ -> ast
  in
  let ast = replace_block_and_page_reference_and_embed ~resolvers ~st ast in
  let config =
    { map_fns =
        (if export_options.remove_page_ref_brackets then
           [ remove_page_ref_brackets ]
         else [])
    ; mapcat_fns =
        (if export_options.remove_emphasis then [ remove_emphasis ] else [])
        @ (if export_options.remove_tags then [ remove_tags ] else [])
    ; coll_fns = [] }
  in
  if config.map_fns <> [] || config.mapcat_fns <> [] || config.coll_fns <> []
  then List.map (walk_block_ast config) ast
  else ast

let prepare_ast ~(resolvers : resolvers) ~(content : string) ~(format : string)
    ~(options : value) : block_ast list =
  prepare_ast_core ~single_block_content:false ~level_offset:0 ~resolvers ~content ~format
    ~options

(* ---------- OPML ---------- *)

let first_char_string (s : string) : string option =
  if String.length s = 0 then None else Some (String.sub s 0 1)

let time_range_to_string (range : value) : string =
  match mget range "start", mget range "stop" with
  | start_v, stop_v when start_v <> Nil && stop_v <> Nil ->
      timestamp_to_string start_v ^ "--" ^ timestamp_to_string stop_v
  | _ -> ""

let rec opml_inline ~(st : state) (inline : value) : simple_ast list =
  let t = ast_type inline in
  let c = ast_content inline in
  match t with
  | "Emphasis" -> (
      match coll c with
      | [ em; inline_coll ] ->
          let em_type =
            match coll em with
            | String s :: _ -> s
            | _ -> ""
          in
          let wrap symbol =
            let inner =
              with_bound_state st
                (fun s -> s.outside_em_symbol <- first_char_string symbol)
                (fun () ->
                  List.concat_map (opml_inline ~st) (coll inline_coll))
            in
            [ raw_text symbol ] @ inner @ [ raw_text symbol ]
          in
          (match em_type with
           | "Bold" ->
               wrap (if st.outside_em_symbol = Some "*" then "__" else "**")
           | "Italic" ->
               wrap (if st.outside_em_symbol = Some "*" then "_" else "*")
           | "Underline" ->
               List.concat_map
                 (fun i -> space :: opml_inline ~st i)
                 (coll inline_coll)
           | "Strike_through" -> wrap "~~"
           | "Highlight" -> wrap "^^"
           | _ -> invalid_arg ("invalid emphasis type: " ^ em_type))
      | _ -> [])
  | "Break_Line" | "Hard_Break_Line" -> [ space ]
  | "Verbatim" -> [ raw_text (value_string c) ]
  | "Code" -> [ raw_text ("`" ^ value_string c ^ "`") ]
  | "Tag" -> [ raw_text ("#" ^ hashtag_value_to_string c) ]
  | "Spaces" -> []
  | "Plain" -> [ raw_text (value_string c) ]
  | "Link" -> [ raw_text (Option.value ~default:"" (mstr c "full_text")) ]
  | "Nested_link" -> [ raw_text (Option.value ~default:"" (mstr c "content")) ]
  | "Target" -> [ raw_text ("<<" ^ value_string c ^ ">>") ]
  | "Subscript" ->
      [ raw_text "_{" ]
      @ List.concat_map (fun i -> space :: opml_inline ~st i) (coll c)
      @ [ raw_text "}" ]
  | "Superscript" ->
      [ raw_text "^{" ]
      @ List.concat_map (fun i -> space :: opml_inline ~st i) (coll c)
      @ [ raw_text "}" ]
  | "Footnote_Reference" ->
      [ raw_text ("[" ^ Option.value ~default:"" (mstr c "name") ^ "]") ]
  | "Cookie" -> (
      match coll c with
      | String "Absolute" :: current :: total :: _ ->
          [ raw_text ("[" ^ value_string current ^ "/" ^ value_string total ^ "]") ]
      | String "Percent" :: percent :: _ ->
          [ raw_text ("[" ^ value_string percent ^ "%]") ]
      | _ -> [])
  | "Latex_Fragment" -> opml_latex_fragment c
  | "Macro" ->
      let name = Option.value ~default:"" (mstr c "name") in
      let args =
        List.filter_map (function String s -> Some s | _ -> None)
          (mcoll c "arguments")
      in
      let text =
        if name = "cloze" then String.concat "," args
        else
          "{{" ^ name
          ^ (if args = [] then "" else "(" ^ String.concat "," args ^ ")")
          ^ "}}"
      in
      [ raw_text text ]
  | "Entity" -> [ raw_text (Option.value ~default:"" (mstr c "unicode")) ]
  | "Timestamp" -> (
      match coll c with
      | String kind :: ts :: _ ->
          let ts_text =
            match kind, ts with
            | "Clock", _ ->
                (match coll ts with
                 | String "Started" :: inner :: _ -> timestamp_to_string inner
                 | String "Stopped" :: inner :: _ -> time_range_to_string inner
                 | _ -> timestamp_to_string ts)
            | "Range", _ -> time_range_to_string ts
            | _ -> timestamp_to_string ts
          in
          let prefix =
            match kind with
            | "Scheduled" -> "SCHEDULED: "
            | "Deadline" -> "DEADLINE: "
            | "Closed" -> "CLOSED: "
            | "Clock" -> "CLOCK: "
            | _ -> ""
          in
          [ raw_text (prefix ^ ts_text) ]
      | _ -> [])
  | "Radio_Target" -> [ raw_text ("<<<" ^ value_string c ^ ">>>") ]
  | "Email" ->
      let local = Option.value ~default:"" (mstr c "local_part") in
      let domain = Option.value ~default:"" (mstr c "domain") in
      [ raw_text ("<" ^ local ^ "@" ^ domain ^ ">") ]
  | "Inline_Hiccup" | "Inline_Html" -> [ raw_text (value_string c) ]
  | "Export_Snippet" | "Inline_Source_Block" -> []
  | "" -> []
  | _ -> invalid_arg ("opml inline ast not implemented: " ^ t)

and opml_latex_fragment (ast_content : value) : simple_ast list =
  match coll ast_content with
  | String kind :: content :: _ ->
      let wrapper = if kind = "Displayed" then "$$" else "$" in
      [ space; raw_text (wrapper ^ value_string content ^ wrapper); space ]
  | _ -> []

type opml_item =
  { level : int
  ; mutable text : string
  ; mutable children_rev : opml_item list
  }

type opml_builder =
  { mutable roots_rev : opml_item list
  ; mutable stack : opml_item list (* deepest first, strictly increasing levels upward *)
  ; mutable current : opml_item option
  }

let new_opml_item level text = { level; text; children_rev = [] }

let add_opml_item (b : opml_builder) ~(level : int) ~(text : string) : opml_item =
  let rec drop_ge = function
    | item :: rest when item.level >= level -> drop_ge rest
    | stack -> stack
  in
  let stack = drop_ge b.stack in
  let item = new_opml_item level text in
  (match stack with
   | parent :: _ -> parent.children_rev <- item :: parent.children_rev
   | [] -> b.roots_rev <- item :: b.roots_rev);
  b.stack <- item :: stack;
  b.current <- Some item;
  item

let ensure_opml_item (b : opml_builder) : opml_item =
  match b.current with
  | Some item -> item
  | None -> add_opml_item b ~level:1 ~text:""

let append_opml_text (b : opml_builder) (text : string) : unit =
  if text <> "" then
    let item = ensure_opml_item b in
    item.text <- item.text ^ text

let opml_inlines_to_string ~(st : state) (inline_coll : value) : string =
  simple_asts_to_string (List.concat_map (opml_inline ~st) (coll inline_coll))

let join_value_strings (xs : value list) : string =
  String.concat " " (List.map value_string xs)

let opml_heading_text ~(st : state) (c : value) : string =
  let marker = mstr c "marker" in
  let priority = mstr c "priority" in
  let prefix =
    (match marker with
     | Some m when m <> "" -> [ raw_text m; space ]
     | _ -> [])
    @
    match priority with
    | Some p when p <> "" -> [ raw_text (priority_to_string p); space ]
    | _ -> []
  in
  let title_asts =
    prefix @ List.concat_map (opml_inline ~st) (mcoll c "title")
  in
  let rec drop_spaces = function
    | Space :: rest -> drop_spaces rest
    | xs -> xs
  in
  simple_asts_to_string (drop_spaces title_asts)

let rec opml_process ~(st : state) (b : opml_builder) (ast : block_ast) : unit =
  let t, c = pair_of ast in
  match t with
  | "Heading" ->
      let level = mint c "level" |> Option.value ~default:1 in
      ignore (add_opml_item b ~level ~text:(opml_heading_text ~st c))
  | "Paragraph" ->
      append_opml_text b
        (simple_asts_to_string
           (space :: List.concat_map (opml_inline ~st) (coll c)))
  | "List" -> opml_process_list ~st b c
  | "Example" -> append_opml_text b (join_value_strings (coll c))
  | "Src" -> append_opml_text b (join_value_strings (mcoll c "lines"))
  | "Quote" ->
      List.iter
        (fun node -> opml_process ~st b { node; meta = no_meta })
        (coll c)
  | "Latex_Fragment" ->
      append_opml_text b (simple_asts_to_string (opml_latex_fragment c))
  | "Latex_Environment" -> (
      match ast_rest ast.node with
      | [ String name; options; String content ] ->
          let options = value_string options in
          append_opml_text b
            ("\\begin{" ^ name ^ "}" ^ options ^ "\n" ^ content ^ "\n\\end{"
             ^ name ^ "}")
      | _ -> ())
  | "Displayed_Math" -> append_opml_text b ("$$" ^ value_string c ^ "$$")
  | "Footnote_Definition" -> (
      match ast_rest ast.node with
      | [ name; inline_coll ] ->
          append_opml_text b
            ("[^" ^ value_string name ^ "]: " ^ opml_inlines_to_string ~st inline_coll)
      | _ -> ())
  | "Directive" | "Results" | "Property_Drawer" | "Export" | "CommentBlock"
  | "Custom" | "Drawer" | "Horizontal_Rule" | "Table" | "Comment" | "Raw_Html"
  | "Hiccup" | "Paragraph_Sep" ->
      ()
  | "Paragraph_line" -> invalid_arg "Paragraph_line is mldoc internal ast"
  | "" -> ()
  | _ -> invalid_arg ("opml block ast not implemented: " ^ t)

and opml_process_list ~(st : state) (b : opml_builder) (list_items : value) : unit =
  (* Explicit markdown lists are rare in Logseq exports because outliner bullets
     parse as headings. Preserve their textual content in reading order. *)
  let rec walk_item item =
    List.iter
      (fun node -> opml_process ~st b { node; meta = no_meta })
      (mcoll item "content");
    List.iter walk_item (mcoll item "items")
  in
  List.iter walk_item (coll list_items)

let escape_attr (b : Buffer.t) (s : string) : unit =
  String.iter
    (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '"' -> Buffer.add_string b "&quot;"
      | '\n' | '\r' | '\t' -> Buffer.add_char b ' '
      | c -> Buffer.add_char b c)
    s

let rec render_opml_item (out : Buffer.t) (depth : int) (item : opml_item) : unit =
  let children = List.rev item.children_rev in
  Buffer.add_string out (String.make (2 * depth) ' ');
  Buffer.add_string out "<outline text=\"";
  escape_attr out item.text;
  if children = [] then Buffer.add_string out "\"/>\n"
  else begin
    Buffer.add_string out "\">\n";
    List.iter (render_opml_item out (depth + 1)) children;
    Buffer.add_string out (String.make (2 * depth) ' ');
    Buffer.add_string out "</outline>\n"
  end

let escape_text (b : Buffer.t) (s : string) : unit =
  String.iter
    (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | c -> Buffer.add_char b c)
    s

let opml ~(resolvers : resolvers) ~(content : string) ~(format : string)
    ~(options : value) ~(title : string) : string =
  let ast = prepare_ast ~resolvers ~content ~format ~options in
  let st = default_state ~export_options:default_export_options in
  let builder = { roots_rev = []; stack = []; current = None } in
  List.iter (opml_process ~st builder) ast;
  let roots = List.rev builder.roots_rev in
  let out = Buffer.create 1024 in
  Buffer.add_string out
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head>\n    <title>";
  escape_text out title;
  Buffer.add_string out "</title>\n  </head>\n  <body>\n";
  List.iter (render_opml_item out 2) roots;
  Buffer.add_string out "  </body>\n</opml>";
  Buffer.contents out

(* Direct structured-tree rendering. The tree relation comes from the DB;
   only each block's own content is parsed as markup. *)
let keep_only_depth (options : value) : int option =
  mint (mget options "other-options") "keep-only-level<=N"

let filter_export_depth depth max_depth
    (nodes : Export_file.export_node list) : Export_file.export_node list =
  match max_depth with
  | None -> nodes
  | Some max_depth ->
      let rec loop depth nodes =
        if depth > max_depth then []
        else
          List.map
            (fun (n : Export_file.export_node) ->
               { n with export_children = loop (depth + 1) n.export_children })
            nodes
      in
      loop depth nodes

let append_opml_content_ast ~(first : bool) ~(st : state) (b : opml_builder)
    (ast : block_ast) : unit =
  let t, c = pair_of ast in
  match t with
  | "Heading" ->
      if first then append_opml_text b (opml_heading_text ~st c)
      else opml_process ~st b ast
  | "Paragraph" ->
      append_opml_text b
        (simple_asts_to_string
           ((if first then [] else [ space ])
            @ List.concat_map (opml_inline ~st) (coll c)))
  | _ -> opml_process ~st b ast

let rec render_opml_export_node ~(resolvers : resolvers) ~(format : string)
    ~(options : value) ~(st : state) (b : opml_builder)
    (node : Export_file.export_node) (level : int) : unit =
  let item = add_opml_item b ~level ~text:"" in
  b.current <- Some item;
  let saved_stack = b.stack and saved_current = b.current in
  let ast =
    prepare_ast_core ~single_block_content:true ~level_offset:(level - 1)
      ~resolvers ~content:node.export_content ~format ~options
  in
  List.iteri
    (fun i part -> append_opml_content_ast ~first:(i = 0) ~st b part)
    ast;
  b.stack <- saved_stack;
  b.current <- saved_current;
  List.iter
    (fun child ->
       render_opml_export_node ~resolvers ~format ~options ~st b child
         (level + 1))
    node.export_children

let opml_tree ~(resolvers : resolvers) ~(nodes : Export_file.export_node list)
    ~(format : string) ~(options : value) ~(title : string) : string =
  let nodes = filter_export_depth 1 (keep_only_depth options) nodes in
  let st = default_state ~export_options:default_export_options in
  let builder = { roots_rev = []; stack = []; current = None } in
  List.iter
    (fun node ->
       render_opml_export_node ~resolvers ~format ~options ~st builder node 1)
    nodes;
  let roots = List.rev builder.roots_rev in
  let out = Buffer.create 1024 in
  Buffer.add_string out
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head>\n    <title>";
  escape_text out title;
  Buffer.add_string out "</title>\n  </head>\n  <body>\n";
  List.iter (render_opml_item out 2) roots;
  Buffer.add_string out "  </body>\n</opml>";
  Buffer.contents out

(* ---------- HTML ---------- *)

type html_node =
  | HText of string
  | HElement of string * (string * string) list * html_node list

let helem tag ?(attrs = []) children = HElement (tag, attrs, children)

let hiccup_known_tags =
  [ "a"; "abbr"; "address"; "area"; "article"; "aside"; "audio"; "b"
  ; "base"; "bdi"; "bdo"; "blockquote"; "body"; "br"; "button"; "canvas"
  ; "caption"; "cite"; "code"; "col"; "colgroup"; "data"; "datalist"
  ; "dd"; "del"; "dfn"; "div"; "dl"; "dt"; "em"; "embed"; "fieldset"
  ; "figcaption"; "figure"; "footer"; "form"; "h1"; "h2"; "h3"; "h4"
  ; "h5"; "h6"; "head"; "header"; "hr"; "html"; "i"; "iframe"; "img"
  ; "input"; "ins"; "kbd"; "keygen"; "label"; "legend"; "li"; "link"
  ; "main"; "map"; "mark"; "meta"; "meter"; "nav"; "noscript"; "object"
  ; "ol"; "optgroup"; "option"; "output"; "p"; "param"; "pre"; "progress"
  ; "q"; "rb"; "rp"; "rt"; "rtc"; "ruby"; "s"; "samp"; "script"
  ; "section"; "select"; "small"; "source"; "span"; "strong"; "style"
  ; "sub"; "sup"; "table"; "tbody"; "td"; "template"; "textarea"
  ; "tfoot"; "th"; "thead"; "time"; "title"; "tr"; "track"; "u"; "ul"
  ; "var"; "video"; "details"; "summary"; "wbr" ]

let hiccup_banned_tags =
  [ "script"; "style"; "link"; "meta"; "base"; "object"; "embed"
  ; "head"; "html"; "body"; "title"; "template"; "keygen"; "param" ]

let split_tag_spec spec =
  let n = String.length spec in
  let rec tag_end i =
    if i >= n then n
    else match spec.[i] with '.' | '#' -> i | _ -> tag_end (i + 1)
  in
  let m = tag_end 0 in
  let id = ref "" and cls = Buffer.create 8 in
  let rec scan i =
    if i < n then begin
      let rec piece_end j =
        if j >= n then j
        else match spec.[j] with '.' | '#' -> j | _ -> piece_end (j + 1)
      in
      let j = piece_end (i + 1) in
      let piece = String.sub spec (i + 1) (j - i - 1) in
      (match spec.[i] with
       | '#' -> id := piece
       | '.' ->
           if Buffer.length cls > 0 then Buffer.add_char cls ' ';
           Buffer.add_string cls piece
       | _ -> ());
      scan j
    end
  in
  scan m;
  (String.sub spec 0 m, !id, Buffer.contents cls)

let hiccup_event_attr name =
  String.length name > 2 && name.[0] = 'o' && name.[1] = 'n'

let hiccup_bad_url_attr name value =
  (name = "href" || name = "src" || name = "xlink:href" || name = "formaction")
  && String.length (Unicode.trim value) >= 11
  && String.lowercase_ascii (String.sub (Unicode.trim value) 0 11) = "javascript:"

let hiccup_attr_value = function
  | String s | Keyword s | Symbol s -> Some s
  | Int64 i -> Some (Int64.to_string i)
  | Float f -> Some (Common_util.js_string_of_float f)
  | Bool true -> Some ""
  | Bool false | Nil -> None
  | _ -> None

let hiccup_attrs kvs =
  List.filter_map
    (fun (k, v) ->
      match k with
      | Keyword raw | String raw | Symbol raw -> (
          let name = String.lowercase_ascii raw in
          match hiccup_attr_value v with
          | Some value
            when not (hiccup_event_attr name)
                 && name <> "srcdoc"
                 && not (hiccup_bad_url_attr name value) ->
              Some (name, value)
          | _ -> None)
      | _ -> None)
    kvs

let rec hiccup_of_value (v : value) : html_node list =
  match v with
  | String s -> [ HText s ]
  | Vector (Keyword spec :: rest) | List (Keyword spec :: rest) -> (
      let raw_tag, spec_id, spec_cls = split_tag_spec spec in
      let tag = String.lowercase_ascii raw_tag in
      if
        (not (List.mem tag hiccup_known_tags))
        || List.mem tag hiccup_banned_tags
      then []
      else
        let attrs, children, map_id, map_cls =
          match rest with
          | Map kvs :: children ->
              let attrs = hiccup_attrs kvs in
              let pick name = Option.value ~default:"" (List.assoc_opt name attrs) in
              ( List.filter (fun (n, _) -> n <> "id" && n <> "class") attrs
              , children
              , pick "id"
              , pick "class" )
          | children -> ([], children, "", "")
        in
        let id = if map_id <> "" then map_id else spec_id in
        let attrs = if id <> "" then ("id", id) :: attrs else attrs in
        let cls =
          match spec_cls, map_cls with
          | "", c | c, "" -> c
          | a, b -> a ^ " " ^ b
        in
        let attrs = if cls <> "" then ("class", cls) :: attrs else attrs in
        [ helem tag ~attrs (List.concat_map hiccup_of_value children) ])
  | Vector xs | List xs -> List.concat_map hiccup_of_value xs
  | Nil -> []
  | other -> [ HText (value_string other) ]

let parse_hiccup (s : string) : html_node list =
  try hiccup_of_value (Edn_util.read_string s)
  with _ -> [ HText s ]

let rec html_inline page_prefix (inline : value) : html_node list =
  let t = ast_type inline in
  let c = ast_content inline in
  match t with
  | "Emphasis" -> (
      match coll c with
      | [ em; inline_coll ] ->
          let em_type =
            match coll em with String s :: _ -> s | _ -> ""
          in
          let tag =
            match em_type with
            | "Bold" -> "b"
            | "Italic" -> "i"
            | "Underline" -> "ins"
            | "Strike_through" -> "del"
            | "Highlight" -> "mark"
            | _ -> "b"
          in
          [ helem tag (List.concat_map (html_inline page_prefix) (coll inline_coll)) ]
      | _ -> [])
  | "Break_Line" | "Hard_Break_Line" -> [ helem "br" [] ]
  | "Verbatim" | "Code" -> [ helem "code" [ HText (value_string c) ] ]
  | "Tag" -> [ helem "a" [ HText ("#" ^ hashtag_value_to_string c) ] ]
  | "Spaces" -> []
  | "Plain" -> [ HText (value_string c) ]
  | "Link" ->
      let full_text = Option.value ~default:"" (mstr c "full_text") in
      let url = coll (mget c "url") in
      let href =
        match url with
        | String "Page_ref" :: String page :: _ ->
            Some (page_prefix ^ Common_util.encode_uri_component page)
        | String "Search" :: String s :: _ -> Some s
        | String "File" :: String s :: _ -> Some s
        | String "Complex" :: m :: _ ->
            let protocol = Option.value ~default:"" (mstr m "protocol") in
            let link = Option.value ~default:"" (mstr m "link") in
            if protocol = "" && link = "" then None else Some (protocol ^ "://" ^ link)
        | _ -> None
      in
      let is_image =
        String.length full_text >= 2
        && String.sub full_text 0 2 = "!["
        && not (String.length full_text >= 3 && String.sub full_text 0 3 = "![[")
      in
      (match href, is_image with
       | Some src, true ->
           let label_text =
             mcoll c "label"
             |> List.filter_map (fun inline ->
                 if ast_type inline = "Plain" then Some (value_string (ast_content inline))
                 else None)
             |> String.concat ""
           in
           [ helem "img" ~attrs:[ "alt", label_text; "src", src ] [] ]
       | Some href, false ->
           let label = List.concat_map (html_inline page_prefix) (mcoll c "label") in
           let label =
             match url, label with
             | String "Page_ref" :: _, ([] | [ HText "" ]) -> [ HText full_text ]
             | _ -> label
           in
           [ helem "a" ~attrs:[ "href", href ] label ]
       | None, _ -> [ helem "a" [ HText full_text ] ])
  | "Nested_link" -> [ helem "a" [ HText (Option.value ~default:"" (mstr c "content")) ] ]
  | "Target" -> [ helem "a" [ HText (value_string c) ] ]
  | "Subscript" -> [ helem "sub" (List.concat_map (html_inline page_prefix) (coll c)) ]
  | "Superscript" -> [ helem "sup" (List.concat_map (html_inline page_prefix) (coll c)) ]
  | "Footnote_Reference" ->
      let name = Option.value ~default:"" (mstr c "name") in
      [ helem "sup"
          [ helem "a" ~attrs:[ "href", "#fnd." ^ name ] [ HText name ] ] ]
  | "Cookie" -> (
      match coll c with
      | String "Absolute" :: current :: total :: _ ->
          [ helem "span"
              [ HText ("[" ^ value_string current ^ "/" ^ value_string total ^ "]") ] ]
      | String "Percent" :: percent :: _ ->
          [ helem "span" [ HText ("[" ^ value_string percent ^ "%]") ] ]
      | _ -> [])
  | "Latex_Fragment" -> [ html_latex_fragment c ]
  | "Macro" ->
      let name = Option.value ~default:"" (mstr c "name") in
      let args =
        List.filter_map (function String s -> Some s | _ -> None)
          (mcoll c "arguments")
      in
      let text =
        if name = "cloze" then String.concat "," args
        else
          "{{" ^ name
          ^ (if args = [] then "" else "(" ^ String.concat "," args ^ ")")
          ^ "}}"
      in
      [ helem "code" [ HText text ] ]
  | "Entity" -> [ HText (Option.value ~default:"" (mstr c "unicode")) ]
  | "Timestamp" -> (
      match coll c with
      | String kind :: ts :: _ ->
          let ts_text =
            match kind with
            | "Clock" -> (
                match coll ts with
                | String "Started" :: inner :: _ -> timestamp_to_string inner
                | String "Stopped" :: inner :: _ -> time_range_to_string inner
                | _ -> timestamp_to_string ts)
            | "Range" -> time_range_to_string ts
            | _ -> timestamp_to_string ts
          in
          let prefix =
            match kind with
            | "Scheduled" -> "SCHEDULED: "
            | "Deadline" -> "DEADLINE: "
            | "Closed" -> "CLOSED: "
            | "Clock" -> "CLOCK: "
            | _ -> ""
          in
          [ helem "span" [ HText (prefix ^ ts_text) ] ]
      | _ -> [])
  | "Email" ->
      let local = Option.value ~default:"" (mstr c "local_part") in
      let domain = Option.value ~default:"" (mstr c "domain") in
      [ HText (local ^ "@" ^ domain) ]
  | "Inline_Hiccup" -> parse_hiccup (value_string c)
  | "Radio_Target" | "Inline_Html" | "Export_Snippet" | "Inline_Source_Block" -> []
  | "" -> []
  | _ -> invalid_arg ("html inline ast not implemented: " ^ t)

and html_latex_fragment (ast_content : value) : html_node =
  match coll ast_content with
  | String kind :: content :: _ ->
      let wrapper = if kind = "Displayed" then "$$" else "$" in
      helem "span" [ HText (wrapper ^ value_string content ^ wrapper) ]
  | _ -> helem "span" []

type html_item =
  { level : int
  ; mutable body_rev : html_node list
  ; mutable children_rev : html_item list
  }

type html_builder =
  { page_prefix : string
  ; mutable roots_rev : html_item list
  ; mutable stack : html_item list
  ; mutable current : html_item option
  }

let html_builder options =
  let page_prefix =
    match mstr options "graph-name" with
    | Some graph -> "logseq://graph/" ^ Common_util.encode_uri_component graph ^ "?page="
    | None -> "#/page/"
  in
  { page_prefix; roots_rev = []; stack = []; current = None }

let new_html_item level body = { level; body_rev = List.rev body; children_rev = [] }

let add_html_item (b : html_builder) ~(level : int) ~(body : html_node list) : html_item =
  let rec drop_ge = function
    | item :: rest when item.level >= level -> drop_ge rest
    | stack -> stack
  in
  let stack = drop_ge b.stack in
  let item = new_html_item level body in
  (match stack with
   | parent :: _ -> parent.children_rev <- item :: parent.children_rev
   | [] -> b.roots_rev <- item :: b.roots_rev);
  b.stack <- item :: stack;
  b.current <- Some item;
  item

let ensure_html_item (b : html_builder) : html_item =
  match b.current with
  | Some item -> item
  | None -> add_html_item b ~level:1 ~body:[]

let append_html_nodes (b : html_builder) (nodes : html_node list) : unit =
  if nodes <> [] then
    let item = ensure_html_item b in
    item.body_rev <- List.rev nodes @ item.body_rev

let html_inlines b (inline_coll : value) : html_node list =
  List.concat_map (html_inline b.page_prefix) (coll inline_coll)

let rec render_html_list b (list_items : value) : html_node =
  helem "ul"
    (List.map
       (fun item ->
         let content =
           List.concat_map
             (fun node -> html_content_blocks b { node; meta = no_meta })
             (mcoll item "content")
         in
         let nested =
           match mcoll item "items" with
           | [] -> []
           | items -> [ render_html_list b (Vector items) ]
         in
         helem "li" (content @ nested))
       (coll list_items))

and html_table b (ast_content : value) : html_node =
  let row tag row_v =
    helem "tr"
      (List.map
         (fun col -> helem tag (html_inlines b col))
         (coll row_v))
  in
  let header =
    [ helem "tr"
        (List.map (fun col -> helem "th" (html_inlines b col))
           (mcoll ast_content "header")) ]
  in
  let rows =
    List.concat_map
      (fun group -> List.map (row "td") (coll group))
      (mcoll ast_content "groups")
  in
  helem "table" ~attrs:[ "style", "width:100%" ] (header @ rows)

and html_quote b (block_coll : value) : html_node =
  helem "blockquote"
    (List.concat_map
       (fun node -> html_content_blocks b { node; meta = no_meta })
       (coll block_coll))

and html_content_blocks b (ast : block_ast) : html_node list =
  let t, c = pair_of ast in
  match t with
  | "Paragraph" -> [ helem "p" (html_inlines b c) ]
  | "Paragraph_Sep" ->
      let n = value_int c |> Option.value ~default:0 in
      List.init (max 0 n) (fun _ -> helem "br" [])
  | "List" -> [ render_html_list b c ]
  | "Example" ->
      [ helem "pre" [ HText (String.concat "" (List.map value_string (coll c))) ] ]
  | "Src" ->
      let attrs =
        match mstr c "language" with
        | Some language when language <> "" -> [ "data-lang", language ]
        | _ -> []
      in
      [ helem "pre" ~attrs [ HText (String.concat "" (List.map value_string (mcoll c "lines"))) ] ]
  | "Quote" -> [ html_quote b c ]
  | "Latex_Fragment" -> [ html_latex_fragment c ]
  | "Latex_Environment" -> (
      match ast_rest ast.node with
      | [ String name; options; String content ] ->
          [ helem "pre"
              [ HText ("\\begin{" ^ name ^ "}" ^ value_string options)
              ; helem "br" []
              ; HText content
              ; helem "br" []
              ; HText ("\\end{" ^ name ^ "}") ] ]
      | _ -> [])
  | "Displayed_Math" -> [ helem "span" [ HText ("$$" ^ value_string c ^ "$$") ] ]
  | "Footnote_Definition" -> (
      match ast_rest ast.node with
      | [ name; inline_coll ] ->
          let name_s = value_string name in
          [ helem "div"
              (html_inlines b inline_coll
               @ [ helem "sup" ~attrs:[ "id", "fnd." ^ name_s ]
                     [ HText (name_s ^ "↩") ] ]) ]
      | _ -> [])
  | "Horizontal_Rule" -> [ helem "hr" [] ]
  | "Table" -> [ html_table b c ]
  | "Comment" -> [ HText ("<!---\n" ^ value_string c ^ "\n-->\n") ]
  | "Hiccup" -> parse_hiccup (value_string c)
  | "Directive" | "Results" | "Property_Drawer" | "Export" | "CommentBlock"
  | "Custom" | "Drawer" | "Raw_Html" ->
      []
  | "Heading" ->
      (* Inside list/quote content a heading contributes only its inline title. *)
      html_inlines b (mget c "title")
  | "Paragraph_line" -> invalid_arg "Paragraph_line is mldoc internal ast"
  | "" -> []
  | _ -> invalid_arg ("html block ast not implemented: " ^ t)

let html_heading_body b (c : value) : html_node list =
  let prefix =
    (match mstr c "marker" with
     | Some marker when marker <> "" -> [ HText (marker ^ " ") ]
     | _ -> [])
    @
    match mstr c "priority" with
    | Some priority when priority <> "" ->
        [ HText (priority_to_string priority ^ " ") ]
    | _ -> []
  in
  prefix @ html_inlines b (mget c "title")

let html_process (b : html_builder) (ast : block_ast) : unit =
  let t, c = pair_of ast in
  match t with
  | "Heading" ->
      let level = mint c "level" |> Option.value ~default:1 in
      ignore (add_html_item b ~level ~body:(html_heading_body b c))
  | "List" | "Paragraph" | "Paragraph_Sep" | "Example" | "Src" | "Quote"
  | "Latex_Fragment" | "Latex_Environment" | "Displayed_Math" | "Footnote_Definition"
  | "Horizontal_Rule" | "Table" | "Comment" | "Hiccup" ->
      append_html_nodes b (html_content_blocks b ast)
  | "Directive" | "Results" | "Property_Drawer" | "Export" | "CommentBlock"
  | "Custom" | "Drawer" | "Raw_Html" ->
      ()
  | "Paragraph_line" -> invalid_arg "Paragraph_line is mldoc internal ast"
  | "" -> ()
  | _ -> invalid_arg ("html block ast not implemented: " ^ t)

(* Pretty printer matching the XML serializer shape used by master closely:
   mixed-content elements stay compact; element-only content is indented. *)
let add_attrs (b : Buffer.t) (attrs : (string * string) list) : unit =
  List.iter
    (fun (name, value) ->
      Buffer.add_char b ' ';
      Buffer.add_string b name;
      Buffer.add_string b "=\"";
      escape_attr b value;
      Buffer.add_char b '"')
    attrs

let void_tag = function
  | "br" | "hr" | "img" | "input" | "meta" | "link" -> true
  | _ -> false

let rec compact_html (b : Buffer.t) (node : html_node) : unit =
  match node with
  | HText s -> escape_text b s
  | HElement (tag, attrs, children) ->
      Buffer.add_char b '<';
      Buffer.add_string b tag;
      add_attrs b attrs;
      if void_tag tag then Buffer.add_string b "/>"
      else if children = [] then begin
        Buffer.add_char b '>';
        Buffer.add_string b "</";
        Buffer.add_string b tag;
        Buffer.add_char b '>'
      end
      else begin
        Buffer.add_char b '>';
        List.iter (compact_html b) children;
        Buffer.add_string b "</";
        Buffer.add_string b tag;
        Buffer.add_char b '>'
      end

let has_direct_text (children : html_node list) : bool =
  List.exists (function HText s -> s <> "" | HElement _ -> false) children

let compact_table_tag = function "table" | "tr" | "td" | "th" -> true | _ -> false

let rec pretty_html (b : Buffer.t) (depth : int) (node : html_node) : unit =
  match node with
  | HText s ->
      Buffer.add_string b (String.make (2 * depth) ' ');
      escape_text b s
  | HElement (tag, attrs, children) ->
      Buffer.add_string b (String.make (2 * depth) ' ');
      Buffer.add_char b '<';
      Buffer.add_string b tag;
      add_attrs b attrs;
      if void_tag tag then Buffer.add_string b "/>"
      else if children = [] then begin
        Buffer.add_char b '>';
        Buffer.add_string b "</";
        Buffer.add_string b tag;
        Buffer.add_char b '>'
      end
      else if has_direct_text children || compact_table_tag tag then begin
        Buffer.add_char b '>';
        List.iter (compact_html b) children;
        Buffer.add_string b "</";
        Buffer.add_string b tag;
        Buffer.add_char b '>'
      end
      else begin
        Buffer.add_string b ">\n";
        List.iteri
          (fun i child ->
            pretty_html b (depth + 1) child;
            if i + 1 < List.length children then Buffer.add_char b '\n')
          children;
        Buffer.add_char b '\n';
        Buffer.add_string b (String.make (2 * depth) ' ');
        Buffer.add_string b "</";
        Buffer.add_string b tag;
        Buffer.add_char b '>'
      end

let compact_nodes_to_string (nodes : html_node list) : string =
  let b = Buffer.create 256 in
  List.iter (compact_html b) nodes;
  Buffer.contents b

let inline_html_tag = function
  | "a" | "b" | "br" | "code" | "del" | "i" | "img" | "ins" | "mark"
  | "span" | "sub" | "sup" ->
      true
  | _ -> false

let rec compact_only (node : html_node) : bool =
  match node with
  | HText _ -> true
  | HElement (tag, _, children) ->
      inline_html_tag tag && List.for_all compact_only children

let rec render_html_item (out : Buffer.t) (depth : int) (item : html_item) : unit =
  let children = List.rev item.children_rev in
  let body = List.rev item.body_rev in
  Buffer.add_string out (String.make (2 * depth) ' ');
  if body = [] then Buffer.add_string out "<li/>\n"
  else if has_direct_text body || List.for_all compact_only body then begin
    Buffer.add_string out "<li>";
    Buffer.add_string out (compact_nodes_to_string body);
    Buffer.add_string out "</li>\n"
  end
  else begin
    Buffer.add_string out "<li>\n";
    List.iteri
      (fun i node ->
        pretty_html out (depth + 1) node;
        if i + 1 < List.length body then Buffer.add_char out '\n')
      body;
    Buffer.add_char out '\n';
    Buffer.add_string out (String.make (2 * depth) ' ');
    Buffer.add_string out "</li>\n"
  end;
  if children <> [] then begin
    Buffer.add_string out (String.make (2 * depth) ' ');
    Buffer.add_string out "<ul>\n";
    List.iter (render_html_item out (depth + 1)) children;
    Buffer.add_string out (String.make (2 * depth) ' ');
    Buffer.add_string out "</ul>\n"
  end

let html ~(resolvers : resolvers) ~(content : string) ~(format : string)
    ~(options : value) : string =
  let ast = prepare_ast ~resolvers ~content ~format ~options in
  let builder = html_builder options in
  List.iter (html_process builder) ast;
  let roots = List.rev builder.roots_rev in
  let out = Buffer.create 1024 in
  Buffer.add_string out "<ul>\n";
  List.iter (render_html_item out 1) roots;
  Buffer.add_string out "</ul>";
  Buffer.contents out


let append_html_content_ast ~(first : bool) (b : html_builder)
    (ast : block_ast) : unit =
  let t, c = pair_of ast in
  match t with
  | "Heading" ->
      if first then append_html_nodes b (html_heading_body b c)
      else html_process b ast
  | "Paragraph" when first -> append_html_nodes b (html_inlines b c)
  | "Directive" | "Results" | "Property_Drawer" | "Export" | "CommentBlock"
  | "Custom" | "Drawer" | "Raw_Html" ->
      ()
  | "Paragraph_line" -> invalid_arg "Paragraph_line is mldoc internal ast"
  | "" -> ()
  | _ -> append_html_nodes b (html_content_blocks b ast)

let rec render_html_export_node ~(resolvers : resolvers) ~(format : string)
    ~(options : value) (b : html_builder) (node : Export_file.export_node)
    (level : int) : unit =
  let item = add_html_item b ~level ~body:[] in
  b.current <- Some item;
  let saved_stack = b.stack and saved_current = b.current in
  let ast =
    prepare_ast_core ~single_block_content:true ~level_offset:(level - 1)
      ~resolvers ~content:node.export_content ~format ~options
  in
  List.iteri
    (fun i part -> append_html_content_ast ~first:(i = 0) b part)
    ast;
  b.stack <- saved_stack;
  b.current <- saved_current;
  List.iter
    (fun child ->
       render_html_export_node ~resolvers ~format ~options b child (level + 1))
    node.export_children

let html_tree ~(resolvers : resolvers) ~(nodes : Export_file.export_node list)
    ~(format : string) ~(options : value) : string =
  let nodes = filter_export_depth 1 (keep_only_depth options) nodes in
  let builder = html_builder options in
  List.iter
    (fun node -> render_html_export_node ~resolvers ~format ~options builder node 1)
    nodes;
  let roots = List.rev builder.roots_rev in
  let out = Buffer.create 1024 in
  Buffer.add_string out "<ul>\n";
  List.iter (render_html_item out 1) roots;
  Buffer.add_string out "</ul>";
  Buffer.contents out
