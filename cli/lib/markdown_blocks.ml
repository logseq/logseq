let sequence value =
  match Edn_util.as_seq value with
  | Some items -> items
  | None -> invalid_arg "invalid markdown response"

let rec decode node =
  let fields key = sequence (Option.get (Edn_util.get node key)) in
  let children = Vec.map decode (fields "children") in
  let properties =
    Vec.map (fun pair ->
      let pair = sequence pair in
      let key = Option.get (Edn_util.as_string (Vec.nth pair 0)) in
      { Property.key = Property.Key_name key; value = Vec.nth pair 1 })
      (fields "properties")
  in
  let properties =
    match Edn_util.get_int node "heading" with
    | None -> properties
    | Some size ->
        Vec.push_front properties
          { Property.key = Property.Key_ident (Edn_util.keyword_t "logseq.property/heading");
            value = Edn_util.int size }
  in
  { (Block.make ?title:(Edn_util.get_string node "title") ~children ()) with
    Block.properties }

let of_response response =
  match Edn_util.get_string response "error" with
  | Some message -> Error (Error.make Error.Invalid_blocks message)
  | None -> Ok (Vec.map decode (sequence response))
