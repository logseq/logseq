(* Keep query cells in Transit so SCI sees keywords, UUIDs and tagged
   entities even when they occur inside named rows or tuples. *)
let evaluate ~entity_attr kind source rows =
  let input = Wire.Array [Wire.Keyword kind; Wire.String source; Wire.Array rows] in
  let lookup eid attr =
    entity_attr eid attr |> Ds_wire.transit_of_value |> Transit_codec.to_string
  in
  Sci_runtime.eval (Transit_codec.to_string input) lookup |> Transit_codec.of_string

let apply_edn ~entity_attr source rows =
  evaluate ~entity_attr "transform" source rows

(* Master macros receive the result after any result transform. Preserve
   projected properties before the query resource converts blocks to UUIDs. *)
let function_macro_rows ~property_title ~property_ref_content rows =
  let properties = function
    | Wire.Map entries ->
        List.concat_map
          (function
            | _, Wire.Set _ -> []
            | Wire.Keyword ident, value when Db_property.property ident ->
                let local_name =
                  match String.rindex_opt ident '/' with
                  | Some i -> String.sub ident (i + 1) (String.length ident - i - 1)
                  | None -> ident
                in
                let value =
                  match value with
                  | Wire.Map entries ->
                      (match Plain_value.map_get "block/title" entries with
                       | Some title -> title
                       | None ->
                           (match Plain_value.map_get "logseq.property/value" entries with
                            | Some value -> value
                            | None ->
                                (match Plain_value.map_get "db/id" entries with
                                 | Some (Wire.Int id) -> property_ref_content ident id
                                 | _ -> Wire.Nil)))
                  | _ -> value
                in
                let aliases = [ Wire.Keyword local_name, value; Wire.Keyword ident, value ] in
                (match property_title ident with
                 | Some title when title <> local_name -> (Wire.Keyword title, value) :: aliases
                 | _ -> aliases)
            | _ -> [])
          entries
    | _ -> []
  in
  List.map (fun row -> Wire.kw_map [ "block/properties", Wire.Map (properties row) ]) rows

let eval_function_macro rows source =
  evaluate ~entity_attr:(fun _ _ -> invalid_arg "Unexpected entity in query properties")
    "macro" source rows
