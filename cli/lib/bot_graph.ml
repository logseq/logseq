open Cli_effect.Infix

type page = { id : int64; uuid : string }
type node = { uuid : string; raw : Melange_edn_melange.any; children : node list }

let kw = Edn_util.keyword
let parse = Melange_edn_melange.of_edn_string
let values result = Edn_util.as_seq result |> Option.get |> Vec.to_list

let query config repo expression args =
  Transport.thread_api_q config ~repo
    ~query:(Edn_util.vector_t (parse expression :: args))

let page value =
  {
    id = Option.get (Edn_util.get_int64 value "db/id");
    uuid = Option.get (Edn_util.get_string value "block/uuid");
  }

let lookup_page config repo attr input =
  let expression =
    "[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?value "
    ^ ":where [?p " ^ attr ^ " ?value] "
    ^ "(not [?p :logseq.property/deleted-at _])]"
  in
  query config repo expression [ input ] >>= fun result ->
  match values result with
  | [] -> Cli_effect.pure None
  | [ value ] -> Cli_effect.pure (Some (page value))
  | _ -> failwith "More than one active bot page matches"

let register_tag config repo name =
  let full_name = "bot/" ^ name in
  let find () =
    Cli_effect.map
      (fun result ->
        match values result with
        | [] -> None
        | [ value ] -> Some (page value)
        | _ -> failwith ("More than one active tag matches #" ^ full_name))
      (query config repo
         "[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?name :where
           [?p :block/name ?name] [?p :block/tags ?class]
           [?p :logseq.property.class/extends ?parent]
           [?parent :block/name \"bot\"] [?parent :block/tags ?class]
           [?class :db/ident :logseq.class/Tag]
           (not [?parent :logseq.property/deleted-at _])
           (not [?p :logseq.property/deleted-at _])]"
         [ Edn_util.string name ])
  in
  find () >>= function
  | Some tag -> Cli_effect.pure tag
  | None ->
      let op =
        Edn_util.vector
          [ kw "create-page";
            Edn_util.vector
              [ Edn_util.string full_name;
                Edn_util.map
                  [ (kw "class?", Edn_util.bool true);
                    (kw "split-namespace?", Edn_util.bool true) ] ] ]
      in
      Add.apply_outliner_ops config repo (Vec.singleton op) >>= fun _ ->
      find () >>= function
      | Some tag -> Cli_effect.pure tag
      | None -> failwith ("Cannot register tag #" ^ full_name)

let children config repo root =
  query config repo
    "[:find [(pull ?b [* {:block/refs [:block/uuid :block/title]}]) ...] :in $ ?page :where
      [?b :block/page ?page] [?b :block/parent _]
      (not [?b :logseq.property/deleted-at _])]"
    [ Edn_util.int64 root.id ]
  >>= fun result ->
  let by_parent = Hashtbl.create 16 in
  List.iter
    (fun value ->
      let parent =
        Edn_util.get value "block/parent" |> Option.get
        |> Fun.flip Edn_util.get_int64 "db/id" |> Option.get
      in
      let siblings = Hashtbl.find_opt by_parent parent |> Option.value ~default:[] in
      Hashtbl.replace by_parent parent (value :: siblings))
    (values result);
  let order block = Edn_util.get_string block "block/order" in
  let rec tree parent =
    Hashtbl.find_opt by_parent parent |> Option.value ~default:[]
    |> List.sort (fun a b -> compare (order a) (order b))
    |> List.map (fun raw ->
           let id = Option.get (Edn_util.get_int64 raw "db/id") in
           { uuid = Option.get (Edn_util.get_string raw "block/uuid");
             raw; children = tree id })
  in
  Cli_effect.pure (tree root.id)

let tags node =
  Edn_util.get node.raw "block/tags"
  |> Option.map values |> Option.value ~default:[]
  |> List.filter_map (fun tag -> Edn_util.get_int64 tag "db/id")

let journal config repo ~tag =
  let year, month, day = Time.local_date (Time.now ()) in
  let date = (year * 10_000) + (month * 100) + day in
  lookup_page config repo ":block/journal-day" (Edn_util.int date) >>= function
  | None -> Cli_effect.pure []
  | Some today ->
      Cli_effect.map
        (List.filter (fun node -> List.mem tag.id (tags node)))
        (children config repo today)

let tagged_journal_root config repo ~tag uuid =
  Cli_effect.map
    (fun result -> values result <> [])
    (query config repo
       "[:find [?b ...] :in $ ?uuid ?tag :where
         [?b :block/uuid ?uuid] [?b :block/tags ?tag]
         [?b :block/parent ?p] [?p :block/journal-day _]
         (not [?b :logseq.property/deleted-at _])
         (not [?p :logseq.property/deleted-at _])]"
       [ Edn_util.uuid uuid; Edn_util.int64 tag.id ])

let memory config repo name =
  query config repo
    "[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?name :where
      [?p :block/name ?name] [?p :block/parent ?parent]
      [?parent :block/name \"bot-memory\"] [?p :block/tags ?class]
      [?class :db/ident :logseq.class/Page]
      (not [?parent :logseq.property/deleted-at _])
      (not [?p :logseq.property/deleted-at _])]"
    [ Edn_util.string name ]
  >>= fun result ->
  match values result with
  | [] -> Cli_effect.pure (None, [])
  | [ value ] ->
      let page = page value in
      Cli_effect.map (fun nodes -> (Some page, nodes)) (children config repo page)
  | _ -> failwith ("More than one active page matches [[bot-memory/" ^ name ^ "]]")

let is_empty_leaf node =
  node.children = []
  && Option.fold ~none:true ~some:(fun title -> String.trim title = "")
       (Edn_util.get_string node.raw "block/title")
  && tags node = []
  && not
       (Vec.exists
          (fun (key, _) ->
            match Edn_util.as_keyword key with
            | Some ("logseq.property/status" | "logseq.property/scheduled"
                   | "logseq.property/deadline") -> true
            | Some key -> String.starts_with ~prefix:"user.property/" key
            | None -> false)
          (Option.get (Edn_util.as_map node.raw)))

let rec journal_input ~authored nodes =
  List.concat_map
    (fun node ->
      let children = journal_input ~authored node.children in
      if authored node.uuid then children
      else
        let node = { node with children } in
        if is_empty_leaf node then [] else [ node ])
    nodes

let rec context ~include_references node =
  let attrs = Edn_util.as_map node.raw |> Option.get |> Vec.to_list in
  let fields =
    attrs
    |> List.filter (fun (key, _) ->
           match Edn_util.as_keyword key with
           | Some "block/refs" -> include_references
           | Some ("block/title" | "block/uuid" | "block/tags") ->
               true
           | Some key ->
               String.starts_with ~prefix:"user.property/" key
               || (String.starts_with ~prefix:"logseq.property/" key
                   && key <> "logseq.property/created-by-ref")
           | None -> false)
    |> List.sort (fun (a, _) (b, _) ->
           compare (Edn_util.as_keyword a) (Edn_util.as_keyword b))
  in
  Edn_util.map
    ((kw "children", Edn_util.vector (List.map (context ~include_references) node.children))
     :: fields)

let outline ?(include_references = false) nodes =
  Edn_util.vector (List.map (context ~include_references) nodes)
  |> Melange_edn_melange.to_edn_string

let exists config repo uuid =
  Cli_effect.map
    (fun value -> Option.is_some (Edn_util.get_int64 value "db/id"))
    (Add.pull_entity config repo Add.created_id_selector
       (Add.block_uuid_lookup uuid))

let append config repo ~remember_authored ~target ~uuid ~title ~children ~tasks =
  exists config repo uuid >>= function
  | true -> Cli_effect.pure ()
  | false ->
      let block title = Block.make ~uuid:(Add.generate_uuid ()) ~title () in
      let task_blocks = Vec.of_list (List.map block tasks) in
      let children = Vec.append (Vec.of_list (List.map block children)) task_blocks in
      let root = Block.make ~uuid ~title ~children () in
      let blocks =
        Add.flatten_blocks (Vec.singleton root)
        |> Vec.map (fun block ->
               remember_authored (Option.get block.Block.uuid);
               Edn_util.any (Block.to_value block))
      in
      let insert =
        Edn_util.vector
          [ kw "logseq.outliner/insert-blocks-input";
            Edn_util.vector
              [ Edn_util.vector_vec blocks; Edn_util.uuid target;
                Add.insert_opts Block.Last_child ] ]
      in
      let status = Add.normalize_status "todo" in
      let task_uuids = Vec.map (fun t -> Option.get t.Block.uuid) task_blocks in
      let task_ops = Add.metadata_ops task_uuids status Vec.empty Vec.empty in
      let ops = Vec.push_front task_ops insert in
      Add.apply_outliner_ops config repo ops >>= fun _ ->
      exists config repo uuid >>= function
      | true -> Cli_effect.pure ()
      | false -> failwith "The worker did not append the bot block"
