module Vec = Rrbvec

let rec visible entity =
  Edn_util.get_bool entity "logseq.property/hide?" <> Some true
  && Option.is_none (Edn_util.get entity "logseq.property/deleted-at")
  && Option.fold ~none:true ~some:visible (Edn_util.get entity "block/parent")

let ids config repo tags =
  let entity = Edn_util.symbol "?e" in
  let clauses = Vec.map (fun tag ->
      Cli_primitive.V (Edn_util.vector_t_vec
        (Vec.of_array [|entity; Edn_util.keyword "block/tags"; tag|]))) tags in
  (* A recycled or hidden ancestor hides its descendants as well. *)
  let selector = Edn_util.vector_vec (Vec.of_array [|
    Edn_util.keyword "db/id"; Edn_util.keyword "logseq.property/hide?";
    Edn_util.keyword "logseq.property/deleted-at";
    Edn_util.map_vec (Vec.singleton (Edn_util.keyword "block/parent", Edn_util.symbol "..."))
  |]) in
  let pull = Edn_util.list_vec (Vec.of_array [|Edn_util.symbol "pull"; entity; selector|]) in
  let query = Cli_primitive.make_datascript_query ~find:(Vec.singleton pull)
    ~where:clauses () |> Cli_primitive.datascript_query_to_edn in
  Cli_effect.map (fun rows ->
    match Edn_util.as_seq rows with
    | Some rows -> Vec.filter_map (fun row ->
        let entity = Edn_util.unwrap_row row in
        if visible entity then Edn_util.get_int64 entity "db/id" else None) rows
    | None -> invalid_arg "tag query must return a sequence")
    (Transport.thread_api_q config ~repo
       ~query:(Edn_util.vector_t_vec (Vec.singleton (Edn_util.any query))))
