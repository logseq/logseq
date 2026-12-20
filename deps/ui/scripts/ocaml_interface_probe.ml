module IF = Merlin_index_format.Index_format

module String_set = Set.Make (String)
module String_map = Map.Make (String)

let replace_all text ~pat ~rep =
  if pat = "" then invalid_arg "empty pattern";
  let lp = String.length pat and lt = String.length text in
  let b = Buffer.create lt in
  let rec loop i =
    if i >= lt then ()
    else if i + lp <= lt && String.sub text i lp = pat then begin
      Buffer.add_string b rep;
      loop (i + lp)
    end else begin
      Buffer.add_char b text.[i];
      loop (i + 1)
    end
  in
  loop 0;
  Buffer.contents b

let normalize_source path =
  let path = replace_all path ~pat:"/.melange_src/" ~rep:"/" in
  if Filename.check_suffix path ".pp.ml" then
    String.sub path 0 (String.length path - String.length ".pp.ml") ^ ".ml"
  else path

let read_lines file =
  let ic = open_in_bin file in
  let rec loop acc =
    match input_line ic with
    | line -> loop (line :: acc)
    | exception End_of_file -> close_in ic; List.rev acc
  in
  loop []

let add_source map comp_unit source =
  let source = normalize_source source in
  let old = match String_map.find_opt comp_unit map with
    | Some set -> set
    | None -> String_set.empty
  in
  String_map.add comp_unit (String_set.add source old) map

let load_sources files =
  List.fold_left (fun map file ->
      let cmt = Ocaml_typing.Cmt_format.read_cmt file in
      match cmt.Ocaml_typing.Cmt_format.cmt_sourcefile with
      | Some source -> add_source map cmt.Ocaml_typing.Cmt_format.cmt_modname source
      | None -> map)
    String_map.empty files

let comp_unit_of_uid (uid : Ocaml_typing.Shape.Uid.t) =
  match uid with
  | Ocaml_typing.Shape.Uid.Compilation_unit comp_unit -> Some comp_unit
  | Ocaml_typing.Shape.Uid.Item { comp_unit; _ } -> Some comp_unit
  | Ocaml_typing.Shape.Uid.Local_opaque_item { comp_unit; _ } -> Some comp_unit
  | Ocaml_typing.Shape.Uid.Internal | Ocaml_typing.Shape.Uid.Predef _ -> None

type usage = {
  external_use : bool;
  internal_use : bool;
  occurrence_count : int;
  external_files : string list;
}

let usage_of index sources uid =
  match IF.Uid_map.find_opt uid index.IF.defs with
  | None -> { external_use = false; internal_use = false; occurrence_count = 0; external_files = [] }
  | Some lids ->
      let comp_unit = comp_unit_of_uid uid in
      let internal_sources = match comp_unit with
        | Some unit -> (match String_map.find_opt unit sources with Some set -> set | None -> String_set.empty)
        | None -> String_set.empty
      in
      let files = IF.Lid_set.fold (fun acc lid ->
          let located = IF.Lid.to_lid lid in
          normalize_source located.loc.loc_start.pos_fname :: acc)
        [] lids
      in
      let counts = List.fold_left (fun tbl file ->
          let old = match Hashtbl.find_opt tbl file with Some n -> n | None -> 0 in
          Hashtbl.replace tbl file (old + 1); tbl)
        (Hashtbl.create 17) files
      in
      let internal_use = Hashtbl.fold (fun file count acc ->
          acc || (String_set.mem file internal_sources && count > 1)) counts false
      in
      let external_files = List.sort_uniq String.compare
          (List.filter (fun file -> not (String_set.mem file internal_sources)) files)
      in
      { external_use = external_files <> []; internal_use;
        occurrence_count = List.length files; external_files }

let value_uid item =
  match item with
  | Ocaml_typing.Types.Sig_value (_, value_description, _) -> Some value_description.Ocaml_typing.Types.val_uid
  | _ -> None

let item_name item =
  match item with
  | Ocaml_typing.Types.Sig_value (id, _, _) -> "value " ^ Ocaml_typing.Ident.name id
  | Ocaml_typing.Types.Sig_type (id, _, _, _) -> "type " ^ Ocaml_typing.Ident.name id
  | Ocaml_typing.Types.Sig_typext (id, _, _, _) -> "extension " ^ Ocaml_typing.Ident.name id
  | Ocaml_typing.Types.Sig_module (id, _, _, _, _) -> "module " ^ Ocaml_typing.Ident.name id
  | Ocaml_typing.Types.Sig_modtype (id, _, _) -> "module type " ^ Ocaml_typing.Ident.name id
  | Ocaml_typing.Types.Sig_class (id, _, _, _) -> "class " ^ Ocaml_typing.Ident.name id
  | Ocaml_typing.Types.Sig_class_type (id, _, _, _) -> "class type " ^ Ocaml_typing.Ident.name id

let usage_report index sources cmt_file =
  match Ocaml_typing.Cmt_format.read cmt_file with
  | Some cmi, Some cmt ->
      Printf.printf "module %s\n" cmt.Ocaml_typing.Cmt_format.cmt_modname;
      List.iter (fun item ->
          match value_uid item with
          | Some uid ->
              let usage = usage_of index sources uid in
              Printf.printf "%s external=%b internal=%b occurrences=%d%s\n%!"
                (item_name item) usage.external_use usage.internal_use usage.occurrence_count
                (if usage.external_files = [] then "" else " files=" ^ String.concat "," usage.external_files)
          | None -> ())
        cmi.Ocaml_typing.Cmi_format.cmi_sign
  | _ -> prerr_endline ("not a cmt with cmi: " ^ cmt_file); exit 1

let write_filtered project_root index sources full cmt_file output =
  match Ocaml_typing.Cmt_format.read cmt_file with
  | Some cmi, Some cmt ->
      let total = ref 0 in
      let hidden = ref 0 in
      let dead_exports = ref 0 in
      let kept = if full then cmi.Ocaml_typing.Cmi_format.cmi_sign else List.filter (fun item ->
          match value_uid item with
          | None -> true
          | Some uid ->
              incr total;
              let usage = usage_of index sources uid in
              let keep = usage.external_use || not usage.internal_use in
              if keep && not usage.external_use then incr dead_exports;
              if not keep then incr hidden;
              keep)
        cmi.Ocaml_typing.Cmi_format.cmi_sign
      in
      let resolve_dir dir =
        if Filename.is_relative dir then Filename.concat project_root dir else dir
      in
      let paths = cmt.Ocaml_typing.Cmt_format.cmt_loadpath in
      let store = Ocaml_utils.Local_store.fresh () in
      Ocaml_utils.Local_store.with_store store (fun () ->
          Ocaml_utils.Load_path.init
            ~auto_include:Ocaml_utils.Load_path.no_auto_include
            ~visible:(List.map resolve_dir paths.Ocaml_utils.Load_path.visible)
            ~hidden:(List.map resolve_dir paths.Ocaml_utils.Load_path.hidden);
          let oc = open_out_bin output in
          let fmt = Format.formatter_of_out_channel oc in
          Ocaml_typing.Printtyp.printed_signature cmt.Ocaml_typing.Cmt_format.cmt_modname fmt kept;
          Format.pp_print_flush fmt ();
          close_out oc);
      Printf.printf "%s\t%d\t%d\t%d\n%!" output !total !hidden !dead_exports
  | _ -> prerr_endline ("not a cmt with cmi: " ^ cmt_file); exit 1

let () =
  let index_file = ref "" in
  let cmts_file = ref "" in
  let targets_file = ref "" in
  let project_root = ref "" in
  let specs = [
    ("--index", Arg.Set_string index_file, "project ocaml-index file");
    ("--cmts", Arg.Set_string cmts_file, "newline-separated cmt list");
    ("--targets", Arg.Set_string targets_file, "tab-separated target cmt and output mli list");
    ("--project-root", Arg.Set_string project_root, "deps/ui project root for relative compiler load paths")
  ] in
  Arg.parse specs (fun _ -> ()) "ocaml_interface_probe";
  if !index_file = "" || !cmts_file = "" || !targets_file = "" || !project_root = "" then begin
    prerr_endline "--index, --cmts, --targets and --project-root are required"; exit 2
  end;
  let index = IF.read_exn ~file:!index_file in
  let sources = load_sources (read_lines !cmts_file) in
  read_lines !targets_file
  |> List.iter (fun line ->
      match String.split_on_char '\t' line with
      | [cmt; output] -> write_filtered !project_root index sources false cmt output
      | [cmt; output; "full"] -> write_filtered !project_root index sources true cmt output
      | _ -> prerr_endline ("invalid target line: " ^ line); exit 2)
