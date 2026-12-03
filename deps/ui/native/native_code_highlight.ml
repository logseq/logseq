module State = Codemirror_ml_state
module Language = Codemirror_ml_language.Language
module Lezer = Codemirror_ml_lezer_highlight.Highlight

module Catalog = Codemirror_ml_language_data_builtin.Make (struct
  type 'a t = 'a
  let return = Fun.id
  let map f value = f value
end)

module Description = Catalog.Catalog.Description

type span = { first : int; last : int; style : string }

let catalog : unit Catalog.Catalog.description list = Catalog.languages ()

let languages () =
  Logseq_native_modes.names ()
  @ List.map (fun entry -> State.Utf16.to_utf8 (Description.name entry)) catalog

let built_in_language lang =
  let lang = String.trim lang in
  let name = State.Utf16.of_utf8 lang in
  let entry =
    match Description.match_language_name ~fuzzy:false catalog name with
    | Some _ as entry -> entry
    | None -> Description.match_filename catalog
        (State.Utf16.of_utf8 ("code." ^ String.lowercase_ascii lang))
  in
  match Option.map Description.load entry with
  | Some (Ok support) -> Some (Language.Support.language support)
  | _ -> None

let extension lang =
  let language =
    match Logseq_native_modes.find lang with
    | Some _ as language -> language
    | None -> built_in_language lang
  in
  match language with
  | Some language ->
      let parser = Language.extension language in
      (* EDN uses the Clojure parser. Scheme and Common Lisp stream parsers
         mark structural delimiters independently of their syntax styles. *)
      (match Language.name language with
       | "clojure" | "scheme" | "commonlisp" ->
           State.Extension.group
             [ parser; Codemirror_ml_language.Editor_highlight.bracket_matching () ]
       | _ -> parser)
  | None -> State.Extension.group []

(* Map Lezer tags to the palette used by the web code editor. *)
let syntax_classes =
  let open Lezer.Tags in
    [ [heading], "header"
    ; [keyword], "keyword"
    ; [bracket], "bracket"
    ; [atom; bool; null; color], "atom"
    ; [number], "number"
    ; [standard variable_name], "builtin"
    ; [definition name], "def"
    ; [property_name], "property"
    ; [attribute_name], "attribute"
    ; [variable_name], "variable"
    ; [type_name; class_name], "type"
    ; [operator], "operator"
    ; [comment], "comment"
    ; [quote], "quote"
    ; [tag_name], "tag"
    ; [link; url], "link"
    ; [invalid], "error"
    ; [string; character; attribute_value], "string"
    ; [regexp; escape], "string-2"
    ; [meta], "meta"
    ]

(* Web CodeMirror leaves structural delimiters unstyled in Go and Rust. *)
let syntax_classes_without_brackets =
  List.filter (fun (_, style) -> style <> "bracket") syntax_classes

let language_scope name =
  let language_data = lazy (Option.map Language.data (Logseq_native_modes.find name)) in
  fun node_type ->
    match Lezer_common.Node_type.prop node_type Language.language_data_prop,
          Lazy.force language_data with
    | Some data, Some expected -> data == expected
    | _ -> false

let is_rust = language_scope "rust"
let is_go = language_scope "go"
let is_clojure = language_scope "clojure"
let is_ocaml = language_scope "ocaml"
let is_erlang = language_scope "erlang"

let highlighter =
  Lezer.Highlighter.of_tags
    ~scope:(fun top ->
      not (is_rust top || is_go top || is_clojure top || is_ocaml top || is_erlang top))
    syntax_classes

let ocaml_highlighter =
  let open Lezer.Tags in
  Lezer.Highlighter.of_tags ~scope:is_ocaml
    (syntax_classes @ [ [special variable_name], "variable-2" ])

let erlang_highlighter =
  let open Lezer.Tags in
  Lezer.Highlighter.of_tags ~scope:is_erlang
    (syntax_classes @ [ [definition variable_name], "def"; [macro_name], "variable-2" ])

let clojure_highlighter =
  let open Lezer in
  let tagged = Highlighter.of_tags (syntax_classes @ [ [Tags.character], "string-2" ]) in
  Highlighter.make ~scope:is_clojure
    ~style:(function
      (* Lezer uses the unmodified keyword tag for symbols in call position. *)
      | [tag] when Tag.equal tag Tags.keyword -> Some "clojure-operator"
      | [tag] when Tag.equal tag Tags.number -> Some "clojure-number"
      | [] -> Some "clojure-untagged"
      | tags -> Highlighter.style tagged tags) ()

(* Delimiters of the Web Clojure mode, including JavaScript whitespace. *)
let clojure_delimiter uchar =
  let codepoint = Uchar.to_int uchar in
  if codepoint < 0x80 then
    String.contains " \t\r\n\011\012\\[]\"(),;@^`{}~" (Char.chr codepoint)
  else
    (codepoint >= 0x2000 && codepoint <= 0x200a)
    || List.mem codepoint [0xa0; 0x1680; 0x2028; 0x2029; 0x202f; 0x205f; 0x3000; 0xfeff]

let clojure_delimiter_at text byte =
  byte = String.length text
  || clojure_delimiter (Uchar.utf_decode_uchar (String.get_utf_8_uchar text byte))

let utf8_scalar_start text byte =
  let rec scan byte =
    if byte > 0 && Char.code text.[byte] land 0xc0 = 0x80 then scan (byte - 1)
    else byte
  in
  scan byte

let clojure_symbol_start text first =
  let rec starts_symbol byte =
    byte = 0
    || match text.[byte - 1] with
       | '#' | '\'' -> starts_symbol (byte - 1)
       | _ -> clojure_delimiter_at text (utf8_scalar_start text (byte - 1))
  in
  starts_symbol first

let clojure_list_head tree start =
  let module Tree = Lezer_common.Tree in
  let module Node = Tree.Syntax_node in
  let token = Tree.resolve_inner ~side:Right tree start in
  let rec follows_open_paren operator =
    match Node.prev_sibling operator with
    | Some node when Node.name node = "LineComment" -> follows_open_paren node
    | Some node -> Node.name node = "("
    | None -> false
  in
  match Node.parent token with
  | Some operator when follows_open_paren operator -> Node.parent operator
  | _ -> None

let rec clojure_symbol_end text byte =
  if byte = String.length text then byte
  else
    let scalar = String.get_utf_8_uchar text byte in
    if clojure_delimiter (Uchar.utf_decode_uchar scalar) then byte
    else clojure_symbol_end text (byte + Uchar.utf_decode_length scalar)

let clojure_radix_end text byte =
  if byte < String.length text && text.[byte] = 'r' then begin
    let is_digit = function
      | '0' .. '9' | 'a' .. 'z' | 'A' .. 'Z' -> true
      | _ -> false
    in
    let rec scan index =
      if index < String.length text && is_digit text.[index] then scan (index + 1)
      else index
    in
    let last = scan (byte + 1) in
    if last > byte + 1 && clojure_delimiter_at text last then last else byte
  end else byte

let rust_punctuation_highlighter =
  let open Lezer in
  Highlighter.make ~scope:is_rust
    ~style:(function
      | [] -> Some "rust-untagged"
      | [tag] when Tag.equal tag Tags.punctuation -> Some "rust-punctuation"
      | _ -> None) ()

let rust_macro_invocation token =
  let module Node = Lezer_common.Syntax_node in
  let parent = Node.parent token in
  let invocation =
    match parent with
    | Some scope when Node.name scope = "ScopedIdentifier" -> Node.parent scope
    | _ -> parent
  in
  match invocation with
  | Some macro ->
      Node.name macro = "MacroInvocation"
      && not (Node.match_context macro ["InnerAttribute"; "MetaItem"])
  | None -> false

let rust_highlighter =
  let open Lezer.Tags in
  Lezer.Highlighter.of_tags ~scope:is_rust
    (syntax_classes_without_brackets
     @ [ [function_ (definition variable_name)], "def"
       ; [definition variable_name], "rust-bound"
       ; [type_name], "rust-type"
       ; [namespace], "rust-namespace"
       ; [variable_name], "rust-variable"
       ; [special variable_name; label_name], "rust-lifetime"
       ; [property_name], "rust-field"
       ; [character], "rust-character"
       ; [modifier], "rust-modifier"
       ; [operator], "rust-operator"
       ; [macro_name], "rust-macro" ])

(* The Web Rust mode recognizes one UTF-16 code unit or a fixed escape as a
   character literal. Keep the native string ink for other Lezer Char nodes. *)
let web_rust_character literal =
  let byte_literal = String.starts_with ~prefix:"b'" literal in
  let first = if byte_literal then 2 else 1 in
  let last = String.length literal - 1 in
  let hex first length =
    String.for_all (function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false)
      (String.sub literal first length) in
  last > first && literal.[first - 1] = '\'' && literal.[last] = '\''
  && (match literal.[first] with
      | '\'' -> false
      | '\\' ->
          (match last - first with
           | 1 -> byte_literal
           | 2 ->
               let escapes = if byte_literal then "'\\nrt0" else "'\"nrt0" in
               String.contains escapes literal.[first + 1]
           | 4 -> literal.[first + 1] = 'x' && hex (first + 2) 2
           | 10 -> not byte_literal && literal.[first + 1] = 'u'
                   && literal.[first + 2] = '{' && literal.[last - 1] = '}'
                   && hex (first + 3) 6
           | _ -> false)
      | _ ->
          let scalar = String.get_utf_8_uchar literal first in
          Uchar.utf_decode_length scalar = last - first
          && Uchar.to_int (Uchar.utf_decode_uchar scalar) <= 0xffff)

(* Primitive spellings in the CodeMirror 5 Rust mode's atom rule. *)
let is_rust_primitive = function
  | "isize" | "usize" | "char" | "bool" | "str"
  | "u8" | "u16" | "u32" | "u64" | "i8" | "i16" | "i32" | "i64"
  | "f16" | "f32" | "f64" -> true
  | _ -> false

let rust_definition_keyword_at tree ~line_start start =
  let module Syntax_node = Lezer_common.Syntax_node in
  let token = Lezer_common.Tree.resolve_inner ~side:Right tree start in
  let rec previous_sibling node =
    match Syntax_node.prev_sibling node with
    | Some _ as sibling -> sibling
    | None ->
        (* Patterns may wrap the name or the mut modifier in a conditional binding. *)
        match Syntax_node.parent node with
        | Some parent when Syntax_node.from parent = Syntax_node.from node ->
            previous_sibling parent
        | _ -> None
  in
  (* The Web mode recognizes the declaration within a single line. *)
  match previous_sibling token with
  | Some keyword when Syntax_node.from keyword >= line_start ->
      (match Syntax_node.name keyword with
       | ("type" | "struct" | "enum" | "union" | "let" | "mod") as name -> Some name
       | "mut" ->
           (match previous_sibling keyword with
            | Some let_keyword
              when Syntax_node.name let_keyword = "let"
                   && Syntax_node.from let_keyword >= line_start -> Some "let"
            | _ -> None)
       | _ -> None)
  | _ -> None

let rust_mut_binding_ink text last =
  (* Web treats mut as part of the binding keyword only when an ASCII
     identifier starts after it on the same line. Otherwise mut is the name. *)
  let length = String.length text in
  let rec skip_space byte =
    if byte = length then byte
    else
      let scalar = String.get_utf_8_uchar text byte in
      let codepoint = Uchar.to_int (Uchar.utf_decode_uchar scalar) in
      if codepoint <> 0x0a && codepoint <> 0x0d
         && Codemirror_unicode.Utf16.is_ecmascript_whitespace codepoint
      then skip_space (byte + Uchar.utf_decode_length scalar)
      else byte
  in
  let next = skip_space last in
  if next > last && next < length
     && (match text.[next] with 'A' .. 'Z' | 'a' .. 'z' | '_' -> true | _ -> false)
  then "keyword"
  else "def"

let rust_reference_ink style token =
  match token with
  | "Some" | "None" | "Ok" | "Err" -> Some "builtin"
  | _ when is_rust_primitive token -> Some "atom"
  | ("Self" | "Option")
    when style = "rust-type" || style = "rust-field" || style = "rust-namespace"
         || style = "rust-lifetime" ->
      Some "atom"
  | "union" when style = "rust-field" || style = "rust-namespace" -> Some "keyword"
  | _ when style = "rust-type" -> Some "variable"
  | _ -> None

let go_highlighter =
  let open Lezer.Tags in
  let tagged = Lezer.Highlighter.of_tags
      (syntax_classes_without_brackets
       @ [ [definition type_name; type_name; variable_name; property_name; label_name],
           "go-variable"
         ; [definition_operator], "go-definition-operator"
         ; [deref_operator], "go-deref-operator"
         ; [modifier], "go-modifier"
         ; [punctuation], "go-punctuation" ]) in
  Lezer.Highlighter.make ~scope:is_go
    ~style:(function [] -> Some "go-untagged"
                    | tags -> Lezer.Highlighter.style tagged tags) ()

(* The Web CodeMirror 5 Go mode classifies these by spelling. *)
let go_predeclared_ink = function
  | "any" | "bool" | "byte" | "comparable" | "complex64" | "complex128"
  | "error" | "float32" | "float64" | "int" | "int8" | "int16" | "int32"
  | "int64" | "rune" | "string" | "uint" | "uint8" | "uint16" | "uint32"
  | "uint64" | "uintptr" -> Some "keyword"
  | "append" | "cap" | "close" | "complex" | "copy" | "delete" | "false"
  | "imag" | "iota" | "len" | "make" | "new" | "nil" | "panic" | "print"
  | "println" | "real" | "recover" | "true" -> Some "atom"
  | _ -> None

let go_special_builtins tree text ~start ~first ~last ~add =
  let module Tree = Lezer_common.Tree in
  let module Node = Tree.Syntax_node in
  (* Lezer uses untagged keyword nodes for calls with a type argument. *)
  let rec scan offset byte =
    if byte + 3 <= last then begin
      let name =
        match text.[byte] with
        | 'm' | 'n' ->
            let node = Tree.resolve_inner ~side:Right tree offset in
            if Node.from node = offset then Node.name node else ""
        | _ -> ""
      in
      match name with
      | ("make" | "new") when byte + String.length name <= last ->
          let length = String.length name in
          add byte (byte + length);
          scan (offset + length) (byte + length)
      | _ ->
          let scalar = String.get_utf_8_uchar text byte in
          let width = if Uchar.to_int (Uchar.utf_decode_uchar scalar) > 0xffff then 2 else 1 in
          scan (offset + width) (byte + Uchar.utf_decode_length scalar)
    end
  in
  scan start first

let spans tree text =
  let byte = ref 0 and unit = ref 0 and line_start = ref 0 in
  let rec byte_at offset =
    if !unit >= offset || !byte >= String.length text then !byte
    else
      let decode = String.get_utf_8_uchar text !byte in
      let codepoint = Uchar.to_int (Uchar.utf_decode_uchar decode) in
      let width = if codepoint > 0xffff then 2 else 1 in
      if !unit + width > offset then !byte
      else begin
        byte := !byte + Uchar.utf_decode_length decode;
        unit := !unit + width;
        if codepoint = 0x0a || codepoint = 0x0d then line_start := !unit;
        byte_at offset
      end
  in
  let spans = ref [] in
  let clojure_comment_end = ref 0 in
  let clojure_call_end = ref 0 in
  let add_rust_untagged_operators start stop =
    let module Tree = Lezer_common.Tree in
    let module Node = Tree.Syntax_node in
    (* Rust's generic delimiters are untagged; comparison and shift operators
       already have their own tagged nodes. *)
    let rec scan offset =
      if offset < stop then begin
        let first = byte_at offset in
        let next =
          match text.[first] with
          | '<' | '>' ->
              let node = Tree.resolve_inner ~side:Right tree offset in
              if Node.from node = offset
                 && (Node.name node = "<" || Node.name node = ">") then
                spans := { first; last = first + 1; style = "operator" } :: !spans;
              offset + 1
          | '=' when first >= 2 && text.[first - 2] = '.' && text.[first - 1] = '.' ->
              (* Lezer omits ..= from the tree. Web colors only the equals sign. *)
              let node = Tree.resolve_inner ~side:Right tree offset in
              if Node.name node = "RangeExpression" || Node.name node = "RangePattern" then
                spans := { first; last = first + 1; style = "operator" } :: !spans;
              offset + 1
          | c when Char.code c < 0x80 -> offset + 1
          | _ ->
              let scalar = String.get_utf_8_uchar text first in
              offset + (if Uchar.to_int (Uchar.utf_decode_uchar scalar) > 0xffff then 2 else 1)
        in
        scan next
      end
    in
    scan start
  in
  let add_clojure_symbols start stop =
    let module Tree = Lezer_common.Tree in
    let module Node = Tree.Syntax_node in
    (* Ordinary Clojure symbols carry no Lezer tag. Check the parser's token
       boundaries before using the Web mode's spelling-based classification. *)
    let rec scan offset =
      if offset < stop then begin
        let first = byte_at offset in
        let next =
          match text.[first] with
          | ' ' | '\t' | '\r' | '\n' | ',' -> offset + 1
          | _ ->
              let node = Tree.resolve_inner ~side:Right tree offset in
              let symbol_end = Node.to_ node in
              if Node.name node = "Symbol" && Node.from node = offset && symbol_end <= stop then begin
                let last = byte_at symbol_end in
                (* The Clojure Lezer grammar can reduce a mixed Unicode symbol
                   to its ASCII subset. Unicode adjacency proves that reduction;
                   ASCII neighbors can instead be reader prefixes or numeric
                   tokens. Once expansion starts, consume the delimiter-defined
                   symbol boundary used by the Web mode. *)
                let rec symbol_first byte =
                  if byte = 0 then byte
                  else
                    let previous = utf8_scalar_start text (byte - 1) in
                    if clojure_delimiter_at text previous then byte
                    else symbol_first previous
                in
                let rec symbol_last byte =
                  if byte < String.length text
                     && not (clojure_delimiter_at text byte) then
                    symbol_last (byte + Uchar.utf_decode_length (String.get_utf_8_uchar text byte))
                  else byte
                in
                let expand_first =
                  first > 0
                  && Char.code text.[utf8_scalar_start text (first - 1)] >= 0x80
                in
                let expand_last =
                  last < String.length text && Char.code text.[last] >= 0x80
                in
                let first = if expand_first then symbol_first first else first in
                let last = if expand_last then symbol_last last else last in
                if first >= !clojure_call_end
                   && clojure_symbol_start text first && clojure_delimiter_at text last then begin
                  let symbol = String.sub text first (last - first) in
                  let style =
                    if Native_clojure_keywords.is_keyword symbol then "keyword" else "variable"
                  in
                  spans := { first; last; style } :: !spans
                end;
                symbol_end
              end else offset + 1
        in
        scan next
      end
    in
    scan start
  in
  let put_style start stop style =
    let first = byte_at start in
    let start_of_line = !line_start in
    let last = byte_at stop in
    if first < last then
      let add ?(first = first) ink =
        let first = max first !clojure_call_end in
        if first < last then spans := { first; last; style = ink } :: !spans
      in
      if style = "rust-macro" then begin
        (* Lezer uses macro_name for both macro bangs and operator bangs. *)
        let module Node = Lezer_common.Syntax_node in
        let token = Lezer_common.Tree.resolve_inner ~side:Right tree start in
        if rust_macro_invocation token then
          if text.[first] = '!' then begin
            (* Web includes the adjacent bang in the macro name token. *)
            match !spans with
            | ({ style = "variable-3"; last = name_end; _ } as name) :: rest
              when name_end = first ->
                spans := { name with last } :: rest
            | _ -> add "operator"
          end else begin
            let name = String.sub text first (last - first) in
            match name, rust_reference_ink "rust-type" name with
            | "union", _ -> add "keyword"
            | _, Some ("atom" | "builtin" as ink) -> add ink
            | _ ->
                let adjacent_bang = last < String.length text && text.[last] = '!' in
                let ascii_name = String.for_all (function
                  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true
                  | _ -> false) name in
                add (if adjacent_bang && ascii_name then "variable-3" else "variable")
          end
        else if Node.name token = "!"
                && (Node.match_context token ["EmptyType"]
                    || Node.match_context token ["UnaryExpression"; "LogicOp"]) then
          add "operator"
      end else
      match style with
      | "clojure-operator" ->
          let symbol = String.sub text first (last - first) in
          let whole = clojure_delimiter_at text last in
          let head =
            if first >= !clojure_call_end && clojure_symbol_start text first
            then clojure_list_head tree start
            else None
          in
          (match head with
           | Some form when symbol = "comment" && whole ->
               let module Node = Lezer_common.Syntax_node in
               (* The opening and closing parens of the form keep bracket ink. *)
               let body_end =
                 match Node.last_child form with
                 | Some closing when Node.name closing = ")" -> Node.from closing
                 | _ -> Node.to_ form
               in
               clojure_comment_end := body_end;
               let last = byte_at body_end in
               spans := { first; last; style = "comment" } :: !spans
           | Some _ when whole ->
               add (if Native_clojure_keywords.is_keyword symbol then "keyword" else "builtin")
           | Some _ when not whole && Char.code text.[last] >= 0x80 ->
               (* Preserve the Web call token when Lezer ends the operator
                  at a Unicode character. The tail's parser spans are clipped. *)
               let last = clojure_symbol_end text last in
               spans := { first; last; style = "builtin" } :: !spans;
               clojure_call_end := last
           | _ ->
               (match String.index_opt symbol '/' with
                | Some slash when slash > 0 && slash + 1 < String.length symbol -> add "builtin"
                | _ -> add "keyword"))
      | "clojure-number" ->
          let last = max last (clojure_radix_end text last) in
          spans := { first; last; style = "number" } :: !spans
      | "rust-character" ->
          add (if web_rust_character (String.sub text first (last - first))
               then "string-2" else "string")
      | "meta rust-character" -> add "meta string"
      | "rust-modifier" ->
          add (if last - first = 3 && String.sub text first 3 = "mut" then
                 if rust_definition_keyword_at tree ~line_start:start_of_line start = Some "let"
                 then rust_mut_binding_ink text last else "variable"
               else "keyword")
      | "meta rust-modifier" -> add "meta keyword"
      | "rust-lifetime" ->
          (* Web skips the apostrophe and tokenizes the name as Rust code. *)
          let first = if text.[first] = '\'' then first + 1 else first in
          let name = String.sub text first (last - first) in
          let ink = match name with
            | "static" | "union" -> "keyword"
            | _ -> Option.value ~default:"variable" (rust_reference_ink style name)
          in
          add ~first ink
      | "meta rust-lifetime" -> add "meta"
      | "rust-operator" ->
          (* Web skips these operator glyphs and still colors the assignment equals. *)
          (match String.sub text first (last - first) with
           | "&" | "|" | "^" | "%" | "&&" | "||" -> ()
           | "&=" | "|=" | "^=" | "%=" -> add ~first:(first + 1) "operator"
           | _ -> add "operator")
      | "meta rust-operator" -> add "meta operator"
      | "rust-type" | "rust-namespace" | "rust-variable" | "rust-bound" | "rust-field" ->
          let token = String.sub text first (last - first) in
          (match rust_reference_ink style token with
           | Some ink ->
               add (if style <> "rust-field" && Option.is_some
                         (rust_definition_keyword_at tree ~line_start:start_of_line start)
                    then "def" else ink)
           | None when style = "rust-bound" ->
               let ascii_name = String.for_all (function
                 | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true
                 | _ -> false) token in
               add (if ascii_name
                       && rust_definition_keyword_at tree ~line_start:start_of_line start
                          = Some "let"
                    then "def" else "variable")
           | None
             when style = "rust-variable" || style = "rust-field" || style = "rust-namespace" ->
               add "variable"
           | None -> ())
      | "go-definition-operator" ->
          (* Web tokenizes the colon in := as punctuation before styling =. *)
          let first =
            if last - first = 2 && text.[first] = ':' && text.[first + 1] = '='
            then first + 1 else first
          in
          add ~first "operator"
      | "go-variable" ->
          add (Option.value ~default:"variable"
                 (go_predeclared_ink (String.sub text first (last - first))))
      | "go-deref-operator" ->
          (* Web's number rule consumes a dot even without following digits. *)
          add (if last - first = 1 && text.[first] = '.' then "number" else "operator")
      | "go-modifier" ->
          (* Lezer marks pointer type stars as modifiers. *)
          add (if last - first = 1 && text.[first] = '*' then "operator" else "keyword")
      | "go-punctuation" ->
          if last - first = 3 && String.sub text first 3 = "..." then add "number"
      | "go-untagged" ->
          go_special_builtins tree text ~start ~first ~last
            ~add:(fun first last -> spans := { first; last; style = "atom" } :: !spans)
      | _ -> add style
  in
  let put_highlight_style first last style =
    if last > !clojure_comment_end then
      (* A comment form emits a single span and advances the byte cursor to its end. *)
      let first = max first !clojure_comment_end in
      match style with
      | "clojure-untagged" -> add_clojure_symbols first last
      | "rust-untagged" -> add_rust_untagged_operators first last
      | "meta rust-untagged" -> put_style first last "meta"
      | "rust-punctuation" ->
          (* Lezer shares the arrow tag with ranges and other punctuation. *)
          let first = byte_at first in
          let last = byte_at last in
          if last - first = 2 && text.[first + 1] = '>'
             && (text.[first] = '-' || text.[first] = '=') then
            spans := { first; last; style = "operator" } :: !spans
      | style -> put_style first last style
  in
  Lezer.highlight_tree ~put_style:put_highlight_style tree
    [ highlighter; rust_highlighter; rust_punctuation_highlighter; go_highlighter;
      clojure_highlighter; erlang_highlighter; ocaml_highlighter ];
  Array.of_list (List.rev !spans)
