(* frontend.handler.export.common-impl — shared helpers for the
   block-ast -> simple-ast -> string export pipeline.
   Source: src/main/frontend/handler/export/common_impl.cljs

   The renderer threads formatting state through each block. *)

open Datascript

module CV = Clj_value

(* ---------------- ast & meta ---------------- *)

type block_meta =
  { origin_ast : value option
  ; heading_prefix : value option
  }

let no_meta = { origin_ast = None; heading_prefix = None }

type block_ast =
  { node : value
  ; meta : block_meta
  }

let ast_type (node : value) : string =
  match node with
  | Vector (String t :: _) | List (String t :: _) -> t
  | _ -> ""

let ast_content (node : value) : value =
  match node with
  | Vector (_ :: c :: _) | List (_ :: c :: _) -> c
  | _ -> Nil

let ast_rest (node : value) : value list =
  match node with
  | Vector (_ :: rest) -> rest
  | List (_ :: rest) -> rest
  | _ -> []

let pair_of (a : block_ast) : string * value = (ast_type a.node, ast_content a.node)

let mk_node (t : string) (c : value) : value = Vector [ String t; c ]

let mk_block_ast node meta : block_ast = { node; meta }

let mk_paragraph_ast (inline_coll : value) (meta : block_meta) : block_ast =
  { node = Vector [ String "Paragraph"; inline_coll ]; meta }

(* ---------------- dynamic var ports ---------------- *)

(* cljs *state* :export-options submap. *)
type indent_style =
  | Indent_dashes
  | Indent_spaces
  | Indent_no_indent
  | Unknown_indent_style of string

type export_options =
  { indent_style : indent_style
  ; remove_page_ref_brackets : bool
  ; remove_emphasis : bool
  ; remove_tags : bool
  ; remove_properties : bool
  ; keep_only_level_n : int option (* :keep-only-level<=N *)
  ; newline_after_block : bool
  }

(* cljs *state* — flat mutable record standing in for the nested map:
   :current-level, :outside-em-symbol, :indent-after-break-line?,
   :newline-after-block {:current-block-is-first-heading-block?}. *)
type state =
  { mutable current_level : int
  ; mutable outside_em_symbol : string option
  ; mutable indent_after_break_line : bool
  ; mutable nab_first_heading : bool
  ; export_options : export_options
  }

let indent_style_of_string = function
  | "dashes" -> Indent_dashes
  | "spaces" -> Indent_spaces
  | "no-indent" -> Indent_no_indent
  | style -> Unknown_indent_style style

let default_export_options =
  { indent_style = Indent_dashes
  ; remove_page_ref_brackets = false
  ; remove_emphasis = false
  ; remove_tags = false
  ; remove_properties = true
  ; keep_only_level_n = None
  ; newline_after_block = false
  }

let default_state ~(export_options : export_options) : state =
  { current_level = 1
  ; outside_em_symbol = None
  ; indent_after_break_line = false
  ; nab_first_heading = true
  ; export_options
  }

(* cljs (binding [*state* ...]) — run f with [patch] applied, restore
   every mutable field afterwards. *)
let with_bound_state (st : state) (patch : state -> unit) (f : unit -> 'a) : 'a =
  let saved =
    ( st.current_level, st.outside_em_symbol, st.indent_after_break_line
    , st.nab_first_heading )
  in
  patch st;
  Common_util.protect
    ~finally:(fun () ->
      let l, es, ib, fh = saved in
      st.current_level <- l;
      st.outside_em_symbol <- es;
      st.indent_after_break_line <- ib;
      st.nab_first_heading <- fh)
    f

(* ---------------- value helpers ---------------- *)

let mget = CV.map_get
let mgeto = CV.map_get_opt

let mstr m k =
  match mgeto m k with Some (String s) -> Some s | _ -> None

let mint m k =
  match mgeto m k with
  | Some (Int64 n) -> Datascript.Util.int64_to_int n
  | Some (Float f) -> Some (int_of_float f)
  | _ -> None

let mcoll m k = CV.coll_items (mget m k)

let assoc_v (m : value) (k : attr) (v : value) : value = CV.map_assoc m k v

(* cljs (vector ...) etc on our ast values *)
let vec xs = Vector xs

let remove_nil xs = List.filter (fun v -> v <> Nil) xs

let mapcatv f xs = List.concat_map f xs

let removev p xs = List.filter (fun x -> not (p x)) xs

(* clojure.string bits used below *)
let str_blank (s : string) = Unicode.trim s = ""
let str_triml = Common_util.str_triml
let str_trimr = Common_util.str_trimr

let str_starts (s : string) (pre : string) : bool =
  let n = String.length s and m = String.length pre in
  n >= m && String.sub s 0 m = pre

let split_lines (s : string) : string list =
  let parts =
    List.map
      (fun l ->
        let n = String.length l in
        if n > 0 && l.[n - 1] = '\r' then String.sub l 0 (n - 1) else l)
      (String.split_on_char '\n' s)
  in
  (* clojure.string/split-lines uses Java String.split semantics: trailing
     empty fields are discarded, while interior blank lines are kept. *)
  let rec drop_trailing_empty_rev = function
    | "" :: rest -> drop_trailing_empty_rev rest
    | xs -> xs
  in
  match parts with
  | [ "" ] -> parts
  | _ -> List.rev (drop_trailing_empty_rev (List.rev parts))

(* cljs string/join over mixed values used by raw-text — all args are
   strings in this pipeline. *)
let strs (xs : string list) : string = String.concat "" xs

let repeat_str (n : int) (s : string) : string =
  String.concat "" (List.init (max 0 n) (fun _ -> s))

(* common-util/zero-pad — pad to 2 chars; non-strings stringify. *)
let zero_pad (v : value) : string =
  let s =
    match v with
    | String s -> s
    | Int64 n -> Int64.to_string n
    | Float f -> Common_util.js_string_of_float f
    | _ -> ""
  in
  if String.length s = 1 then "0" ^ s else s

(* ---------------- utils ---------------- *)

(* priority->string *)
let priority_to_string (priority : string) : string =
  "[#" ^ priority ^ "]"

(* repetition-to-string [[[kind] [duration] n]] *)
let repetition_to_string (repetition : value) : string =
  match CV.coll_items repetition with
  | [ Vector [ String kind ] | List [ String kind ]
    ; Vector [ String duration ] | List [ String duration ]
    ; n ] ->
      let kind =
        match kind with
        | "Dotted" -> "."
        | "Plus" -> "+"
        | _ -> "++"
      in
      let ns =
        match n with
        | Int64 i -> Int64.to_string i
        | String s -> s
        | _ -> ""
      in
      kind ^ ns ^ Unicode.lowercase (String.sub duration 0 1)
  | _ -> ""

let scalar_string (v : value) : string =
  match v with
  | String s -> s
  | Int64 n -> Int64.to_string n
  | Float f -> Common_util.js_string_of_float f
  | _ -> ""

(* timestamp-to-string — {:date {:year :month :day} :time {:hour :min}
   :repetition :wday :active} *)
let timestamp_to_string (ts : value) : string =
  let date = mget ts "date" in
  let time = mget ts "time" in
  let open_, close =
    if CV.truthy (mget ts "active") then ("<", ">") else ("[", "]")
  in
  let year = scalar_string (mget date "year") in
  let month = zero_pad (mget date "month") in
  let day = zero_pad (mget date "day") in
  let wday = mstr ts "wday" |> Option.value ~default:"" in
  let hour_v = mgeto time "hour" and min_v = mgeto time "min" in
  let time_s =
    match Option.map zero_pad hour_v, Option.map zero_pad min_v with
    | Some h, Some m -> Printf.sprintf " %s:%s" h m
    | Some h, None -> Printf.sprintf " %s" h
    | _ -> ""
  in
  let repetition_s =
    match mgeto ts "repetition" with
    | Some r when r <> Nil -> " " ^ repetition_to_string r
    | _ -> ""
  in
  Printf.sprintf "%s%s-%s-%s %s%s%s%s" open_ year month day wday time_s
    repetition_s close

(* hashtag-value->string — inline-coll -> "[[page]]"-free text *)
let hashtag_value_to_string (inline_coll : value) : string =
  CV.coll_items inline_coll
  |> List.map (fun inline ->
         match ast_type inline with
         | "Nested_link" -> mstr (ast_content inline) "content" |> Option.value ~default:""
         | "Link" -> mstr (ast_content inline) "full_text" |> Option.value ~default:""
         | "Macro" ->
             let content = ast_content inline in
             let name = Option.value ~default:"" (mstr content "name") in
             let args = mcoll content "arguments" |> List.filter_map (function String value -> Some value | _ -> None) in
             "{{" ^ name ^ (if args = [] then "" else "(" ^ String.concat "," args ^ ")") ^ "}}"
         | "Plain" ->
             (match ast_content inline with String s -> s | _ -> "")
         | _ -> "")
  |> String.concat ""

(* ---------------- block-ast misc ---------------- *)

(* remove-block-ast-pos — [[ast pos] ...] -> [ast ...] *)
let remove_block_ast_pos (pair : value) : block_ast =
  match pair with
  | Vector (b :: _) | List (b :: _) -> { node = b; meta = no_meta }
  | v -> { node = v; meta = no_meta }

let paragraph_plain s = Vector [ String "Plain"; String s ]

(* The hosted cljs worker uses the older npm mldoc parser, where markdown
   "key:: value" continuation lines stay Paragraph nodes. The newer native
   mldoc parser classifies them as Property_Drawer. Rebuild those paragraphs
   from the original source span so DB markdown export follows the hosted
   parser contract instead of the native parser version. Parse the whole
   span at once: inline markup such as emphasis may cross line boundaries,
   and the inline parser already emits Break_Line/Hard_Break_Line nodes. *)
let paragraph_ast_of_source ~source ~(start_pos : int)
    ~(end_pos : int) : block_ast =
  let raw = Gp_utf8.slice source start_pos ~end_:end_pos () in
  let items =
    match
      Gp_mldoc.inline_to_edn raw
        (Gp_mldoc.db_default_config "markdown")
    with
    | [] -> [ paragraph_plain raw ]
    | items -> items
  in
  { node = Vector [ String "Paragraph"; Vector items ]; meta = no_meta }

let normalize_property_drawer ~(content : string) =
  let source = lazy (Gp_utf8.encode content) in
  function
  | (Vector [ Vector (String "Property_Drawer" :: _); pos ]
    | List [ Vector (String "Property_Drawer" :: _); pos ]) as pair -> (
      match
        (CV.map_get_int pos "start_pos", CV.map_get_int pos "end_pos")
      with
      | Some start_pos, Some end_pos when start_pos >= 0 && end_pos >= start_pos ->
          paragraph_ast_of_source ~source:(Lazy.force source) ~start_pos ~end_pos
      | _ -> remove_block_ast_pos pair)
  | pair -> remove_block_ast_pos pair

let properties_block_ast (a : block_ast) : bool =
  fst (pair_of a) = "Properties"

(* Structured export parses one logical block at a time. Heading-looking
   lines in that content are continuation markup, not database children, so
   keep their text inline without treating markdown heading size as literal
   text. *)
let flatten_content_heading (heading_ast : block_ast) : block_ast =
  let t, c = pair_of heading_ast in
  if t <> "Heading" then heading_ast
  else
    let title = mcoll c "title" in
    let title =
      match mstr c "priority" with
      | Some p -> Vector [ String "Plain"; String (priority_to_string p ^ " ") ] :: title
      | None -> title
    in
    let title =
      match mstr c "marker" with
      | Some m -> Vector [ String "Plain"; String (m ^ " ") ] :: title
      | None -> title
    in
    { node = Vector [ String "Paragraph"; Vector title ]; meta = heading_ast.meta }

(* replace-Heading-with-Paragraph — no-indent mode; heading title gets
   [size# marker priority] Plain prefixes; meta {:origin-ast heading}. *)
let replace_heading_with_paragraph (heading_ast : block_ast) : block_ast =
  let t, c = pair_of heading_ast in
  if t = "Heading" then
    let title = mcoll c "title" in
    let title =
      match mstr c "priority" with
      | Some p -> Vector [ String "Plain"; String (priority_to_string p ^ " ") ] :: title
      | None -> title
    in
    let title =
      match mstr c "marker" with
      | Some m -> Vector [ String "Plain"; String (m ^ " ") ] :: title
      | None -> title
    in
    let title =
      match mint c "size" with
      | Some s -> Vector [ String "Plain"; String (repeat_str s "#" ^ " ") ] :: title
      | None -> title
    in
    { node = Vector [ String "Paragraph"; Vector title ]
    ; meta = { no_meta with origin_ast = Some heading_ast.node } }
  else heading_ast

(* keep-only-level<=n — drop blocks until a heading with level <= n
   appears; headings above n also close the run. *)
let keep_only_level_n (coll : block_ast list) (n : int) : block_ast list =
  let rec go accepted acc = function
    | [] -> List.rev acc
    | (ast : block_ast) :: rest ->
        let is_heading = fst (pair_of ast) = "Heading" in
        if (not is_heading) && accepted then go accepted (ast :: acc) rest
        else if not is_heading then go accepted acc rest
        else
          let level_ok =
            match mint (ast_content ast.node) "level" with
            | Some l -> l <= n
            | None -> true (* cljs (<= nil n) is true *)
          in
          if level_ok then go true (ast :: acc) rest else go false acc rest
  in
  (* Text before the first list item sits at the top level, like the
     plain paragraphs long-form export writes, so the depth limit keeps it. *)
  go true [] coll

(* ---------------- inline transformers ---------------- *)

(* remove-emphasis — :mapcat-fns-on-inline-ast; Emphasis [em coll] ->
   coll items. *)
let remove_emphasis (inline : value) : value list =
  match inline with
  | Vector [ String "Emphasis"; c ] | List [ String "Emphasis"; c ] ->
      (match CV.coll_items c with
       | [ _em; coll ] -> CV.coll_items coll
       | _ -> [ inline ])
  | _ -> [ inline ]

(* remove-page-ref-brackets — :map-fns-on-inline-ast *)
let remove_page_ref_brackets (inline : value) : value =
  match inline with
  | Vector [ String "Link"; link ] | List [ String "Link"; link ] ->
      let url = CV.coll_items (mget link "url") in
      let label_empty =
        match mgeto link "label" with
        | None -> true
        | Some l ->
            CV.coll_items l = []
            || l = Vector [ Vector [ String "Plain"; String "" ] ]
            || l = List [ Vector [ String "Plain"; String "" ] ]
            || l = List [ List [ String "Plain"; String "" ] ]
      in
      (match url with
       | String "Page_ref" :: String page :: _ when label_empty ->
           Vector [ String "Plain"; String page ]
       | _ -> inline)
  | _ -> inline

(* remove-tags — :mapcat-fns-on-inline-ast; Tag -> [] *)
let remove_tags (inline : value) : value list =
  match ast_type inline with
  | "Tag" -> []
  | _ -> [ inline ]

(* remove-prefix-spaces-in-Plain — :fns-on-inline-coll; trim leading
   whitespace off the first Plain after a break line (state starts at
   break-line). *)
let remove_prefix_spaces_in_plain (inline_coll : value) : value =
  let r, _after_break_line =
    List.fold_left
      (fun (r, after_break_line) (ast : value) ->
        match ast_type ast with
        | "Plain" ->
            let content = ast_content ast in
            let trimmed =
              match content with String s -> str_triml s | _ -> ""
            in
            if after_break_line then
              if trimmed = "" then (r, false)
              else (r @ [ Vector [ String "Plain"; String trimmed ] ], false)
            else (r @ [ ast ], false)
        | "Break_Line" | "Hard_Break_Line" -> (r @ [ ast ], true)
        | _ -> (r @ [ ast ], false))
      ([], true) (CV.coll_items inline_coll)
  in
  Vector r

(* ---------------- walk-block-ast ---------------- *)

type walk_fns =
  { map_fns : (value -> value) list
  ; mapcat_fns : (value -> value list) list
  ; coll_fns : (value -> value) list
  }

let no_walk_fns = { map_fns = []; mapcat_fns = []; coll_fns = [] }

let walk_block_ast_helper (fns : walk_fns) (inline_coll : value) : value =
  let coll =
    List.fold_left (fun c f -> f c) inline_coll fns.coll_fns
  in
  let items = CV.coll_items coll in
  let items =
    List.map (fun i -> List.fold_left (fun a f -> f a) i fns.map_fns) items
  in
  Vector
    (List.concat_map
       (fun i ->
         List.fold_left
           (fun acc f -> List.concat_map f acc)
           [ i ] fns.mapcat_fns)
       items)

let rec walk_block_ast (fns : walk_fns) (block_ast : block_ast) : block_ast =
  let t, c = pair_of block_ast in
  match t with
  | "Paragraph" ->
      mk_paragraph_ast (walk_block_ast_helper fns c) block_ast.meta
  | "Heading" ->
      { block_ast with
        node =
          mk_node "Heading"
            (assoc_v c "title" (walk_block_ast_helper fns (mget c "title"))) }
  | "List" ->
      (* cljs drops :fns-on-inline-coll for list recursion *)
      let fns' = { fns with coll_fns = [] } in
      { block_ast with
        node = mk_node "List" (walk_block_ast_for_list fns' c) }
  | "Quote" ->
      { block_ast with
        node =
          mk_node "Quote"
            (vec
               (List.map
                  (fun b ->
                    (walk_block_ast fns { node = b; meta = no_meta }).node)
                  (CV.coll_items c))) }
  | "Footnote_Definition" ->
      (match ast_rest block_ast.node with
       | [ name; contents ] ->
           { block_ast with
             node =
               Vector
                 [ String "Footnote_Definition"; name
                 ; walk_block_ast_helper fns contents ] }
       | _ -> block_ast)
  | "Table" ->
      let header =
        vec
          (List.map (fun h -> walk_block_ast_helper fns h) (mcoll c "header"))
      in
      let groups =
        vec
          (List.map
             (fun group ->
               vec
                 (List.map
                    (fun row ->
                      vec
                        (List.map
                           (fun col -> walk_block_ast_helper fns col)
                           (CV.coll_items row)))
                    (CV.coll_items group)))
             (mcoll c "groups"))
      in
      { block_ast with
        node =
          mk_node "Table"
            (assoc_v (assoc_v c "header" header) "groups" groups) }
  | _ -> block_ast

and walk_block_ast_for_list (fns : walk_fns) (list_items : value) : value =
  vec
    (List.map
       (fun (item : value) ->
         let content =
           vec
             (List.map
                (fun b ->
                  (walk_block_ast fns { node = b; meta = no_meta }).node)
                (mcoll item "content"))
         in
         let items = walk_block_ast_for_list fns (mget item "items") in
         assoc_v (assoc_v item "content" content) "items" items)
       (CV.coll_items list_items))

(* ---------------- simple-ast ---------------- *)

type simple_ast =
  | Raw_text of string
  | Space
  | Newline of int
  | Indent of int * int (* level, extra-space-count *)

let raw_text s = Raw_text s
let space = Space
let newline_star n = Newline n
let indent level extra = Indent (level, extra)

let simple_ast_to_string = function
  | Raw_text s -> s
  | Space -> " "
  | Newline n -> repeat_str n "\n"
  | Indent (level, extra) -> repeat_str level "\t" ^ repeat_str extra " "

(* merge-adjacent-spaces&newlines — exact port of the cljs loop. *)
let merge_adjacent_spaces_newlines (asts : simple_ast list) : simple_ast list =
  let rec loop r last_ast last_space_suffix last_newline_suffix = function
    | [] ->
        (match last_ast with
         | Some a -> List.rev (a :: r)
         | None -> List.rev r)
    | ast :: rest ->
        let last_type =
          match last_ast with
          | Some (Raw_text _) -> `raw_text
          | Some Space -> `space
          | Some (Newline _) -> `newline
          | Some (Indent _) -> `indent
          | None -> `none
        in
        (match ast with
         | Space ->
             (match last_type with
              | `space | `newline | `indent ->
                  loop r last_ast last_space_suffix last_newline_suffix rest
              | _ when last_space_suffix || last_newline_suffix ->
                  loop r last_ast last_space_suffix last_newline_suffix rest
              | _ ->
                  let r = match last_ast with Some a -> a :: r | None -> r in
                  loop r (Some ast) false false rest)
         | Newline _ ->
             (match last_type with
              | `space | `indent ->
                  loop r (Some ast) false false rest
              | `newline ->
                  let kept =
                    match last_ast, ast with
                    | Some (Newline a), Newline b when a > b -> last_ast
                    | _ -> Some ast
                  in
                  loop r kept false false rest
              | `raw_text ->
                  if last_newline_suffix then
                    loop r last_ast last_space_suffix last_newline_suffix rest
                  else
                    let r =
                      match last_ast with Some a -> a :: r | None -> r
                    in
                    loop r (Some ast) false false rest
              | `none -> loop r (Some ast) false false rest)
         | Indent _ ->
             (match last_type with
              | `space | `indent -> loop r (Some ast) false false rest
              | `newline ->
                  let r = match last_ast with Some a -> a :: r | None -> r in
                  loop r (Some ast) false false rest
              | `raw_text ->
                  if last_space_suffix then
                    loop r last_ast last_space_suffix last_newline_suffix rest
                  else
                    let r =
                      match last_ast with Some a -> a :: r | None -> r
                    in
                    loop r (Some ast) false false rest
              | `none -> loop r (Some ast) false false rest)
         | Raw_text content ->
             let len = String.length content in
             if len = 0 then
               loop r last_ast last_space_suffix last_newline_suffix rest
             else begin
               let first_ch = content.[0] in
               let last_ch = content.[len - 1] in
               let newline_prefix = first_ch = '\r' || first_ch = '\n' in
               let newline_suffix = last_ch = '\n' in
               let space_prefix = first_ch = ' ' in
               let space_suffix = last_ch = ' ' in
               if newline_prefix then begin
                 let r =
                   match last_type with
                   | `space | `indent | `newline -> r
                   | `raw_text | `none ->
                       (match last_ast with Some a -> a :: r | None -> r)
                 in
                 loop r (Some ast) space_suffix newline_suffix rest
               end
               else if space_prefix then begin
                 let r =
                   match last_type with
                   | `space | `indent -> r
                   | `newline | `raw_text | `none ->
                       (match last_ast with Some a -> a :: r | None -> r)
                 in
                 loop r (Some ast) space_suffix newline_suffix rest
               end
               else begin
                 let r = match last_ast with Some a -> a :: r | None -> r in
                 loop r (Some ast) space_suffix newline_suffix rest
               end
             end)
  in
  loop [] None false false asts

let simple_asts_to_string (asts : simple_ast list) : string =
  asts
  |> merge_adjacent_spaces_newlines
  |> merge_adjacent_spaces_newlines
  |> List.map simple_ast_to_string
  |> String.concat ""
