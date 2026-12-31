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
  let literal () = Melange_edn_melange.to_edn_string value in
  let string () = match Edn_util.as_string value with
    | Some text -> text
    | None -> invalid (key ^ " must be a string") in
  let boolean () = match Edn_util.as_bool value with
    | Some flag -> flag
    | None -> invalid (key ^ " must be a boolean") in
  match key with
  | "restore" | "no-status" | "no-priority" | "no-scheduled" | "no-deadline"
  | "no-repeat" | "no-assignee" ->
      if boolean () then Some "true" else None
  | "hide" | "public" -> Some (string_of_bool (boolean ()))
  | "id" | "target-id" ->
      let text = if Option.is_some (Edn_util.as_int64 value) then literal () else string () in
      if not (String.starts_with ~prefix:"$" text) then Some text
      else (match Hashtbl.find_opt ids text with
        | Some id -> Some (Int64.to_string id)
        | None -> invalid ("Unknown earlier item " ^ text))
  | "scheduled" | "deadline" when Option.is_some (Edn_util.as_int64 value) -> Some (literal ())
  | "update-tags" | "remove-tags" | "update-properties" | "remove-properties"
  | "classes" | "extends" | "remove-extends" | "add-properties" ->
      Some (Option.value (Edn_util.as_string value) ~default:(literal ()))
  | "content" | "blocks" | "page" | "target-page" | "name" | "rename" -> Some (string ())
  | _ -> (match Edn_util.as_string_like value with
      | Some text -> Some text
      | None -> invalid ("Invalid value for " ^ key))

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
  if alias <> None && Option.is_some (Edn_util.get item "blocks") then
    invalid "Use content instead of blocks for a named item";
  let path = Vec.of_array [| "upsert"; kind |] in
  let allowed = Cli_parse.allowed_options_for_path path in
  let fields = match Edn_util.as_map item with
    | Some fields -> fields | None -> invalid "Expected an object" in
  let fields =
    Vec.concat_map
      (fun ((field, value) as pair) ->
        match Edn_util.as_string_like field with
        | Some "assignee" when kind = "task" -> (
            match Edn_util.as_vector value with
            | Some items ->
                if Vec.is_empty items then invalid "Invalid value for assignee";
                Vec.map
                  (fun item ->
                    match Edn_util.as_string_like item with
                    | Some text -> (field, Edn_util.string text)
                    | None -> invalid "Invalid value for assignee")
                  items
            | None -> Vec.singleton pair)
        | _ -> Vec.singleton pair)
      fields
  in
  let options = Vec.filter_map (fun (field, value) ->
    match Edn_util.as_string_like field with
    | Some ("op" | "as") -> None
    | Some key when Vec.mem key allowed && key <> "dry-run" && key <> "blocks-file" ->
        if Edn_util.is_null value then invalid ("Null option " ^ key);
        Option.map (fun text -> key, Some text) (option_text ids key value)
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
    let message = if !index = 0 then err.message
      else Printf.sprintf "Batch item %d: %s" !index err.message in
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
