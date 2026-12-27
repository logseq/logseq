let ( let* ) = Ui_task.bind
let wmap kvs = Wire.Map (List.map (fun (k, v) -> Wire.kw k, v) kvs)

type block_reveal =
  { target_uuid : string
  ; page_uuid : string option
  ; zoom : bool
  }

let page_uuid_of_block block =
  Option.bind (Wire.get block "block/page") (fun page ->
    match Wire.as_uuid page with
    | Some _ as uuid -> uuid
    | None -> Wire.map_get_uuid page "block/uuid")

let resolve ~invoke repo uuid =
  let invoke name args = invoke name (Wire.String repo :: args) in
  let entity_fields = function
    | Wire.Tagged ("datascript/Entity", fields) -> fields
    | fields -> fields in
  let* response = invoke "thread-api/get-blocks"
    [Wire.Array [wmap ["id", Wire.Uuid uuid;
      "opts", wmap ["children?", Wire.Bool false]]]] in
  match Wire.elems response with
  | [pair] -> (match Wire.block_of_pair pair with
    | Some (Wire.Map _ as original) ->
        let id = match Wire.get original "db/id" with
          | Some id -> id
          | None -> failwith "Search block is missing db/id" in
        let* parents = invoke "thread-api/get-block-parents" [id; Wire.Int 1000] in
        let parents = List.map entity_fields (Wire.elems parents) in
        (* Parents are root-first. Only ancestors participate in the
           property-origin redirect; their original chain decides zoom. *)
        let origin_parent = List.find_map (fun parent ->
          match Wire.get parent "logseq.property/created-from-property" with
          | None | Some Wire.Nil | Some (Wire.Bool false) -> None
          | Some _ -> (match Wire.get parent "block/parent" with
            | None | Some Wire.Nil -> None
            | Some parent -> Some (entity_fields parent))) parents in
        let* origin = match origin_parent with
          | None -> Ui_task.resolve Wire.Nil
          | Some parent when Wire.map_get_uuid parent "block/uuid" <> None ->
              Ui_task.resolve parent
          | Some parent ->
              let id = match parent with
                | (Wire.Int _ | Wire.Int64 _) as id -> id
                | parent -> (match Wire.get parent "db/id" with
                  | Some id -> id
                  | None -> failwith "Search property-origin parent is missing db/id") in
              invoke "thread-api/pull"
                [Wire.Array [Wire.kw "db/id"; Wire.kw "block/uuid";
                  wmap ["block/page", Wire.Array [Wire.kw "block/uuid"]]]; id] in
        let target = if origin = Wire.Nil then original else origin in
        let target_uuid = match Wire.map_get_uuid target "block/uuid" with
          | Some uuid -> uuid
          | None -> failwith "Search reveal target is missing block/uuid" in
        let* page_uuid = match page_uuid_of_block target with
          | Some _ as page -> Ui_task.resolve page
          | None ->
              let* block = invoke "thread-api/pull"
                [Wire.Array [wmap ["block/page", Wire.Array [Wire.kw "block/uuid"]]];
                 Wire.Array [Wire.kw "block/uuid"; Wire.Uuid target_uuid]] in
              Ui_task.resolve (page_uuid_of_block block) in
        let zoom = List.exists (fun parent ->
          Wire.get parent "block/collapsed?" = Some (Wire.Bool true)) parents in
        Ui_task.resolve (Some {target_uuid; page_uuid; zoom})
    | _ -> Ui_task.resolve None)
  | _ -> Ui_task.resolve None
