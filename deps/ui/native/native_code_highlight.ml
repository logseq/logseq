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
    ; [atom; bool; null], "atom"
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

let rust_data = lazy (Option.map Language.data (Logseq_native_modes.find "rust"))

let is_rust node_type =
  match Lezer_common.Node_type.prop node_type Language.language_data_prop,
        Lazy.force rust_data with
  | Some data, Some rust -> data == rust
  | _ -> false

let highlighter =
  Lezer.Highlighter.of_tags ~scope:(fun top -> not (is_rust top)) syntax_classes

let rust_highlighter =
  let open Lezer.Tags in
  Lezer.Highlighter.of_tags ~scope:is_rust
    (syntax_classes
     @ [ [function_ (definition variable_name)], "def"
       ; [type_name], "rust-type"
       ; [namespace], "rust-namespace" ])

(* Primitive spellings in the CodeMirror 5 Rust mode's atom rule. *)
let is_rust_primitive = function
  | "isize" | "usize" | "char" | "bool" | "str"
  | "u8" | "u16" | "u32" | "u64" | "i8" | "i16" | "i32" | "i64"
  | "f16" | "f32" | "f64" -> true
  | _ -> false

let spans tree text =
  let byte = ref 0 and unit = ref 0 in
  let rec byte_at offset =
    if !unit >= offset || !byte >= String.length text then !byte
    else
      let decode = String.get_utf_8_uchar text !byte in
      let uchar = Uchar.utf_decode_uchar decode in
      let width = if Uchar.to_int uchar > 0xffff then 2 else 1 in
      if !unit + width > offset then !byte
      else begin
        byte := !byte + Uchar.utf_decode_length decode;
        unit := !unit + width;
        byte_at offset
      end
  in
  let spans = ref [] in
  let put_style first last style =
    let first = byte_at first in
    let last = byte_at last in
    if first < last then
      let add style = spans := { first; last; style } :: !spans in
      match style with
      | "rust-type" | "rust-namespace" ->
          if is_rust_primitive (String.sub text first (last - first)) then add "atom"
          else if style = "rust-type" then add "type"
      | _ -> add style
  in
  Lezer.highlight_tree ~put_style tree [highlighter; rust_highlighter];
  Array.of_list (List.rev !spans)
