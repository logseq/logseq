#directory "+compiler-libs";;
#load "ocamlcommon.cma";;

open Ast_iterator
open Parsetree

let registrations path =
  let uses_test_helper =
    match Filename.basename path with
    | "test_editor_basic.ml" | "test_lui_parity.ml" -> true
    | _ -> false
  in
  let is_registration name =
    match Longident.flatten name with
    | ["Fest"; "Promise"; "test"] -> true
    | ["t"] -> uses_test_helper
    | ["shared_test"] -> true
    | _ -> false
  in
  let iterator =
    { default_iterator with
      value_binding = (fun self binding ->
        match binding.pvb_pat.ppat_desc with
        (* The local registration helper forwards its caller's name to Fest. *)
        | Ppat_var { txt = "t"; _ } when uses_test_helper -> ()
        | Ppat_var { txt = "shared_test"; _ } -> ()
        | _ -> default_iterator.value_binding self binding);
      expr = (fun self expr ->
        (match expr.pexp_desc with
         | Pexp_apply ({ pexp_desc = Pexp_ident { txt; _ }; _ }, args)
           when is_registration txt ->
             let line = expr.pexp_loc.loc_start.pos_lnum in
             (match args with
              | (_, { pexp_desc = Pexp_constant
                       { pconst_desc = Pconst_string (name, _, _); _ }; _ }) :: _
                when name <> "" && not (String.exists (function '\t' | '\r' | '\n' -> true | _ -> false) name) ->
                  Printf.printf "%s\t%d\t%s\n" (Filename.basename path) line name
              | _ -> failwith (Printf.sprintf "%s:%d: expected a literal test name" path line))
         | _ -> ());
        default_iterator.expr self expr) }
  in
  In_channel.with_open_bin path (fun channel ->
    let source = Lexing.from_channel channel in
    Location.init source path;
    iterator.structure iterator (Parse.implementation source))

let () =
  Array.to_list Sys.argv |> List.tl |> List.iter registrations
