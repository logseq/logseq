(* Inspect syntax before PPX expansion. Restrict rules to operations where
   the text role or the budget is visible at the call site. *)
open Parsetree

let failed = ref false

let report loc rule advice =
  let open Location in
  let p = loc.loc_start in
  failed := true;
  Printf.printf "%s:%d:%d-%d: %s %s\n" p.pos_fname p.pos_lnum
    (1 + p.pos_cnum - p.pos_bol) loc.loc_end.pos_lnum rule advice

let name e =
  match e.pexp_desc with
  | Pexp_ident id | Pexp_field (_, id) -> Longident.last id.txt
  | _ -> ""

let has_word words s =
  List.exists (fun word -> List.mem word words) (String.split_on_char '_' s)

let text e =
  has_word ["title"; "text"; "label"; "query"; "page"; "tag"; "message"; "content"] (name e)

let budget = has_word ["max"; "limit"; "budget"; "cap"; "bytes"; "units"; "size"]

let integer e =
  match e.pexp_desc with
  | Pexp_constant {pconst_desc = Pconst_integer (s, None); _} -> int_of_string_opt s
  | _ -> None

let rec bounded e =
  budget (name e) ||
  match e.pexp_desc with
  | Pexp_apply (f, args) when List.mem (name f) ["min"; "-"; "+"] ->
      List.exists (fun (_, arg) -> bounded arg) args
  | _ -> false

(* Exceptions apply to one call only, never a file or its children. *)
let justified e =
  List.exists (function
    | {attr_name = {txt = "unicode.allow"; _};
       attr_payload = PStr [{pstr_desc = Pstr_eval
         ({pexp_desc = Pexp_constant {pconst_desc = Pconst_string (reason, _, _); _}; _}, _); _}]; _} ->
        String.trim reason <> ""
    | _ -> false) e.pexp_attributes

let inspect tree =
  let base = Ast_iterator.default_iterator in
  let strings = ref ["String"] in
  let bind_module m rhs =
    let alias =
      match rhs.pmod_desc with
      | Pmod_ident id ->
          (match Longident.flatten id.txt with
           | ["Stdlib"; "String"] -> true
           | [name] -> List.mem name !strings
           | _ -> false)
      | _ -> false
    in
    strings := List.filter ((<>) m) !strings;
    if alias then strings := m :: !strings
  in
  let rec path e =
    match e.pexp_desc with
    | Pexp_constraint (inner, _) | Pexp_coerce (inner, _, _) -> path inner
    | Pexp_ident id ->
        (match Longident.flatten id.txt with
         | [m; op] when List.mem m !strings -> "String." ^ op
         | ["String"; _] -> ""
         | "Stdlib" :: rest -> String.concat "." rest
         | parts -> String.concat "." parts)
    | _ -> ""
  in
  let rec check_size e =
    match e.pexp_desc with
    | Pexp_apply (f, [_, arg]) when path f = "String.length" && text arg ->
        if not (justified e) then report e.pexp_loc "unicode-size" "Use an explicit UTF-8 byte or UTF-16 unit count."
    | Pexp_apply (f, args) when List.mem (path f) ["+"; "-"; "min"; "max"] ->
        List.iter (fun (_, arg) -> check_size arg) args
    | _ -> ()
  in
  let expr self e =
    (if not (justified e) then match e.pexp_desc with
     | Pexp_apply (f, args) ->
         (match path f, List.map snd args with
          | "String.sub", [s; start; len] when
              ((text s || name s = "s" || integer start = Some 0) && bounded len)
              || (integer start = Some 0 && Option.value ~default:0 (integer len) > 0) ->
              report e.pexp_loc "unicode-cut" "Use a scalar-safe or grapheme-safe text limit."
          | "String.sub", ([_] | [_; _]) ->
              report e.pexp_loc "unicode-cut" "Keep the substring bounds visible at the call site."
          | "U16.to_string", [{pexp_desc = Pexp_apply (sub, [_; _; _, len]); _}]
            when path sub = "U16.sub_u" && bounded len ->
              report e.pexp_loc "unicode-cut" "Use Worker_text.truncate_utf8 with a unit budget."
          | ("String.lowercase_ascii" | "String.uppercase_ascii"), [s] when text s ->
              report e.pexp_loc "unicode-case" "Choose the page, tag or search casing policy."
          | "Buffer.add_utf_8_uchar", _ ->
              report e.pexp_loc "unicode-encoding" "Keep packed UTF-8 bytes separate from host text."
          | ":=", [target; rhs] when budget (name target) -> check_size rhs
          | "Char.code", [{pexp_desc = Pexp_apply (get, [_, s; _]); _}]
            when path get = "String.get" && text s ->
              report e.pexp_loc "unicode-unit" "Read scalars or explicitly request UTF-16 units."
          | ("<" | ">" | "<=" | ">=" | "="), operands
            when List.exists (fun x -> match integer x with
              | Some (0xd800 | 0xdbff | 0xdc00 | 0xdfff) -> true | _ -> false) operands ->
              report e.pexp_loc "unicode-surrogate" "Use Moji.Utf16 or the shared escape decoder."
          | _ -> ())
     | _ -> ());
    let saved = !strings in
    base.expr self e;
    strings := saved
  in
  let value_binding self binding =
    (* Report at the binding, before references can escape their scope. *)
    let rhs = binding.pvb_expr in
    if path rhs = "String.sub" && not (justified rhs) then
      report rhs.pexp_loc "unicode-cut" "Avoid aliasing String.sub. Use an explicit text operation.";
    (match binding.pvb_pat.ppat_desc with
     | Ppat_var id when budget id.txt -> check_size binding.pvb_expr
     | _ -> ());
    base.value_binding self binding
  in
  (* A local module is also a structure item. Restore bindings on exit
     from each expression and nested structure. *)
  let structure_item self item =
    base.structure_item self item;
    match item.pstr_desc with
    | Pstr_module {pmb_name = {txt = Some m; _}; pmb_expr; _} -> bind_module m pmb_expr
    | _ -> ()
  in
  let structure self items =
    let saved = !strings in
    base.structure self items;
    strings := saved
  in
  let iterator = {base with expr; value_binding; structure_item; structure} in
  iterator.structure iterator tree

let () =
  try
    for i = 1 to Array.length Sys.argv - 1 do
      let file = Sys.argv.(i) in
      In_channel.with_open_bin file (fun input ->
        let lexbuf = Lexing.from_channel input in
        Location.init lexbuf file;
        inspect (Parse.implementation lexbuf))
    done;
    if !failed then exit 1
  with exn -> Location.report_exception Format.err_formatter exn; exit 2
