module Vec = Rrbvec

let ids config repo tags =
  let entity = Edn_util.symbol "?e" in
  let clauses = Vec.map (fun tag ->
      Cli_primitive.V (Edn_util.vector_t_vec
        (Vec.of_array [|entity; Edn_util.keyword "block/tags"; tag|]))) tags in
  let query = Cli_primitive.make_datascript_query ~find:(Vec.singleton entity)
    ~where:clauses () |> Cli_primitive.datascript_query_to_edn in
  Cli_effect.map (fun rows ->
    match Edn_util.as_seq rows with
    | Some rows -> Vec.filter_map (fun row -> Edn_util.as_int64 (Edn_util.unwrap_row row)) rows
    | None -> invalid_arg "tag query must return a sequence")
    (Transport.thread_api_q config ~repo
       ~query:(Edn_util.vector_t_vec (Vec.singleton (Edn_util.any query))))
