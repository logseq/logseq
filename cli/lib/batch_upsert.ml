(* Batch entries use the same option validation and actions as individual
   upserts. Only ID selectors expand references, never user content. *)
exception Invalid_item of Error.t

let invalid message = raise (Invalid_item (Error.invalid_options message))
let unwrap = function Ok value -> value | Error err -> raise (Invalid_item err)

let decode text =
  let data =
    try Json_util.value_of_json_string text
    with _ ->
      (try Edn_util.of_edn_string text
       with _ -> invalid "Expected a JSON or EDN array of upserts")
  in
  match Edn_util.as_vector data with
  | Some values when not (Vec.is_empty values) -> values
  | _ -> invalid "Expected a non-empty array of upserts"

let option_text ids key value =
  let text = match Edn_util.as_string_like value with
    | Some text -> text
    | None -> Melange_edn_melange.to_edn_string value in
  if (key = "id" || key = "target-id") && String.starts_with ~prefix:"$" text then
    match Hashtbl.find_opt ids text with
    | Some id -> Int64.to_string id
    | None -> invalid ("Unknown earlier item " ^ text)
  else text

let build config globals ids item =
  let kind = match Edn_util.get_string item "op" with
    | Some ("page" | "block" | "task" | "property" | "tag" as op) -> op
    | _ -> invalid "Expected op page, block, task, property or tag" in
  let alias = match Edn_util.get item "as" with
    | None -> None
    | Some value -> (
        match Edn_util.as_string_like value with
        | Some name when String.trim name <> "" && not (Hashtbl.mem ids ("$" ^ name)) ->
            Some ("$" ^ name)
        | _ -> invalid "Expected a unique non-empty name in as") in
  let path = Vec.of_array [| "upsert"; kind |] in
  let allowed = Cli_parse.allowed_options_for_path path in
  let fields = match Edn_util.as_map item with
    | Some fields -> fields | None -> invalid "Expected an object" in
  let options = Vec.filter_map (fun (field, value) ->
    match Edn_util.as_string_like field with
    | Some ("op" | "as") -> None
    | Some key when Vec.mem key allowed && key <> "dry-run" && key <> "blocks-file" ->
        if Edn_util.is_null value then invalid ("Null option " ^ key);
        Some (key, Some (option_text ids key value))
    | Some key -> invalid ("Unsupported batch option " ^ key)
    | None -> invalid "Expected string or keyword option keys") fields in
  unwrap (Cli_parse.validate_options path options);
  match Cli_parse.parsed_upsert_command options kind with
  | Some (Cli_request.Upsert parsed) -> alias, unwrap (Upsert.build config globals parsed)
  | _ -> invalid "Expected an upsert"

let execute config globals text mode =
  let open Cli_effect in
  let command = Command_id.Upsert_batch in
  let ids = Hashtbl.create 16 in
  let index = ref 0 in
  let fail (err : Error.t) =
    let message = Printf.sprintf "Batch item %d: %s" !index err.message in
    pure (Cli_result.error ~command mode {err with message}) in
  try
    let items = decode text in
    (* Check every shape and reference before any write. Real IDs become
       available as the actions execute on the same graph server. *)
    Vec.iter (fun item ->
      incr index;
      let alias, _ = build config globals ids item in
      Option.iter (fun name -> Hashtbl.add ids name 1L) alias) items;
    Hashtbl.clear ids;
    index := 0;
    let run item =
      incr index;
      let alias, action = build config globals ids item in
      map (fun result ->
        Option.iter (fun err -> raise (Invalid_item err)) result.Cli_result.error;
        let data = Option.value (Cli_result.data_value result) ~default:Edn_util.nil in
        Option.iter (fun name ->
          match Option.bind (Edn_util.get data "result") Edn_util.as_seq with
          | Some values when Vec.length values = 1 ->
              (match Edn_util.as_int64 (Vec.peek_front values) with
               | Some id -> Hashtbl.add ids name id
               | None -> invalid "Named item must return an ID")
          | _ -> invalid "Named item must return exactly one ID") alias;
        data) (Upsert.execute action config)
    in
    catch
      (map (fun results -> Cli_result.ok ~command mode (Cli_result.Items results))
         (map_s run items))
      (function Invalid_item err -> fail err | exn -> error exn)
  with Invalid_item err -> fail err
