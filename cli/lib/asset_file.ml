let kw = Edn_util.keyword

type t = { extension : string; size : int; checksum : string }

let extension path =
  let base = Filename.basename path in
  match String.rindex_opt base '.' with
  | Some index when index + 1 < String.length base ->
      Some (String.sub base (index + 1) (String.length base - index - 1)
            |> String.lowercase_ascii)
  | _ -> None

let directory config repo =
  Filename.concat
    (Filename.concat (Filename.concat config.Cli_config.root_dir "graphs")
       (Graph_dir.graph_dir_name_of_repo repo))
    "assets"

let checksum path =
  try Some (Cli_platform.Crypto.sha256_hex (Cli_unix.read_binary_file path))
  with _ -> None

let describe ~extension path =
  match checksum path with
  | None ->
      Error (Error.make ~context:(Edn_util.map [ kw "path", Edn_util.string path ])
        Error.Asset_checksum_failed "asset checksum failed")
  | Some checksum ->
      Ok { extension; size = (Cli_unix.stat path).Cli_unix.st_size; checksum }

let tag_id config repo =
  let selector = Edn_util.vector_t_vec (Vec.singleton (kw "db/id")) in
  let lookup = Edn_util.vector [ kw "db/ident"; kw "logseq.class/Asset" ] in
  Transport.thread_api_pull config ~repo ~selector ~lookup
  |> Cli_effect.map (fun entity ->
      match Edn_util.get_int64 entity "db/id" with
      | Some id -> Ok id
      | None -> Error (Error.make Error.Asset_tag_not_found "asset tag not found"))

let with_metadata (block : Block.t) tag { extension; size; checksum } =
  let property ident value = Property.{ key = Key_ident (Edn_util.keyword_t ident); value } in
  { block with
    tags = Vec.push_front block.tags (Selector.Tag_id tag);
    properties = Vec.prepend_array block.properties
      [| property "logseq.property.asset/type" (Edn_util.string extension);
         property "logseq.property.asset/size" (Edn_util.int64 (Int64.of_int size));
         property "logseq.property.asset/checksum" (Edn_util.string checksum) |] }
