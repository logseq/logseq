open Cli_effect.Infix

type page = { id : int64; uuid : string }
type node = {
  uuid : string;
  raw : Melange_edn_melange.any;
  bot_authored : bool;
  children : node list;
}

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

(* A namespace root can be parentless or directly under the built-in Library. *)
let root_page =
  "(or-join [?p]
     (not [?p :block/parent _])
     (and [?p :block/parent ?library] [?library :block/title \"Library\"]
          [?library :logseq.property/built-in? true]))
   (not [?p :logseq.property/deleted-at _])"

let lookup_named_page config repo ~name ~class_ident =
  query config repo
    ("[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?name ?ident :where
       [?p :block/name ?name] [?p :block/tags ?class] [?class :db/ident ?ident] "
     ^ root_page ^ "]")
    [ Edn_util.string name; kw class_ident ]
  >>= fun result ->
  match values result with
  | [] -> Cli_effect.pure None
  | [ value ] -> Cli_effect.pure (Some (page value))
  | _ -> failwith ("More than one active page matches " ^ name)

let register_page config repo name =
  let ensure ~name ~class_ident create =
    let find () = lookup_named_page config repo ~name ~class_ident in
    find () >>= function
    | Some page -> Cli_effect.pure page
    | None ->
        create () >>= fun _ ->
        find () >>= function
        | Some page -> Cli_effect.pure page
        | None -> failwith ("Cannot register " ^ name)
  in
  ensure ~name:"bot" ~class_ident:"logseq.class/Tag"
    (fun () ->
      let op =
        Edn_util.vector
          [ kw "create-page";
            Edn_util.vector
              [ Edn_util.string "bot"; Edn_util.map [ kw "class?", Edn_util.bool true ] ] ]
      in
      Add.apply_outliner_ops config repo (Vec.singleton op))
  >>= fun tag ->
  query config repo
    ("[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?name ?tag :where
       [?p :block/name ?name] [?p :block/tags ?tag] [?p :block/tags :logseq.class/Page] "
     ^ root_page ^ "]")
    [ Edn_util.string name; Edn_util.int64 tag.id ]
  >>= fun result ->
  match values result with
  | [ value ] -> Cli_effect.pure (page value)
  | [] ->
    ensure ~name ~class_ident:"logseq.class/Page"
      (fun () -> Add.create_page config repo name (Add.generate_uuid ()))
    >>= fun bot ->
    let op =
      Edn_util.vector
        [ kw "batch-set-property";
          Edn_util.vector
            [ Edn_util.vector [ Edn_util.uuid bot.uuid ]; kw "block/tags";
              Edn_util.int64 tag.id; Edn_util.map [] ] ]
    in
    Cli_effect.map (fun _ -> bot) (Add.apply_outliner_ops config repo (Vec.singleton op))
  | _ -> failwith ("More than one registered Bot page matches " ^ name)

module Bot_ids = Set.Make (Int64)

let bot_page_ids config repo =
  Cli_effect.map (fun result -> List.filter_map Edn_util.as_int64 (values result) |> Bot_ids.of_list)
    (query config repo
       "[:find [?page ...] :where
         [?page :block/name _] [?page :block/tags ?tag]
         [?tag :block/name \"bot\"] [?tag :block/tags :logseq.class/Tag]
         (not [?tag :logseq.property/deleted-at _])
         (not [?page :logseq.property/deleted-at _])]" [])

let children ?(bot_pages = Bot_ids.empty) config repo root =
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
           let author =
             Option.bind (Edn_util.get raw "logseq.property/created-by-ref")
               (fun author -> Edn_util.get_int64 author "db/id")
           in
           { uuid = Option.get (Edn_util.get_string raw "block/uuid");
             raw; bot_authored = Option.exists (fun id -> Bot_ids.mem id bot_pages) author;
             children = tree id })
  in
  Cli_effect.pure (tree root.id)

let tags node =
  Edn_util.get node.raw "block/tags"
  |> Option.map values |> Option.value ~default:[]
  |> List.filter_map (fun tag -> Edn_util.get_int64 tag "db/id")

let journal config repo ~(bot_page : page) =
  let year, month, day = Time.local_date (Time.now ()) in
  let date = (year * 10_000) + (month * 100) + day in
  lookup_page config repo ":block/journal-day" (Edn_util.int date) >>= function
  | None -> Cli_effect.pure []
  | Some today ->
      bot_page_ids config repo >>= fun bot_pages ->
      let bot_pages = Bot_ids.add bot_page.id bot_pages in
      Cli_effect.map
        (List.filter (fun node ->
             not node.bot_authored && Option.exists
               (fun refs ->
                 List.exists (fun ref_ -> Edn_util.get_string ref_ "block/uuid" = Some bot_page.uuid)
                   (values refs))
               (Edn_util.get node.raw "block/refs")))
        (children ~bot_pages config repo today)

let revision config repo =
  query config repo "[:find ?rev . :in $ :where [(get $ :max-tx) ?rev]]" []
  |> Cli_effect.map (fun result -> Option.get (Edn_util.as_int64 result))

let create_memory_page_op ~(bot_page : page) uuid =
  (* The namespace resolver accepts a UUID for the root, so a same-named
     tag or page cannot shadow the registered Bot page. *)
  Add.create_page_op (bot_page.uuid ^ "/memory") uuid

let memory_page config repo ~(bot_page : page) =
  query config repo
    "[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?bot :where
      [?p :block/parent ?bot] [?p :block/name \"memory\"]
      [?p :block/tags :logseq.class/Page]
      (not [?bot :logseq.property/deleted-at _])
      (not [?p :logseq.property/deleted-at _])]"
    [ Edn_util.int64 bot_page.id ]
  >>= fun result ->
  match values result with
  | [] -> Cli_effect.pure None
  | [ value ] -> Cli_effect.pure (Some (page value))
  | _ -> failwith "More than one active memory page under the Bot page"

let memory config repo ~bot_page =
  memory_page config repo ~bot_page >>= function
  | None -> Cli_effect.pure (None, [])
  | Some page ->
      Cli_effect.map (fun nodes -> (Some page, nodes)) (children config repo page)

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

let rec journal_input nodes =
  List.concat_map
    (fun node ->
      let children = journal_input node.children in
      if node.bot_authored then children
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
               || String.starts_with ~prefix:"logseq.property/" key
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

let description = "logseq.property/description"
let progress_prefix = "Bot progress: "

let split_progress text =
  match String.rindex_opt text '\n' with
  | None when String.starts_with ~prefix:progress_prefix text -> (None, true)
  | Some i when i > 0 && text.[i - 1] = '\n'
                && String.starts_with ~prefix:progress_prefix
                     (String.sub text (i + 1) (String.length text - i - 1)) ->
      (Some (String.sub text 0 (i - 1)), true)
  | _ -> (Some text, false)

let description_block node =
  let id block = Edn_util.get_int64 block "db/id" in
  Option.bind (Edn_util.get node.raw description) (fun ref_ ->
    Option.bind (id ref_) (fun target ->
      List.find_opt (fun child -> id child.raw = Some target) node.children))

let without_progress node =
  (* Description text is stored as a property value child. Keep the original
     outline (including the value's identity) while a status line is present. *)
  match description_block node with
  | Some block ->
      (match Option.map split_progress (Edn_util.get_string block.raw "block/title") with
      | Some (None, true) ->
          { node with raw = Edn_util.remove description node.raw;
            children = List.filter (fun child -> child.uuid <> block.uuid) node.children }
      | Some (Some original, true) ->
          let children = List.map (fun child ->
            if child.uuid <> block.uuid then child
            else { child with raw = Edn_util.assoc "block/title" (Edn_util.string original) child.raw })
            node.children
          in
          { node with children }
      | _ -> node)
  | None -> node

let progress_op config repo node summary =
  let target = Edn_util.vector [ Edn_util.uuid node.uuid ] in
  let progress_line = Option.map (( ^ ) progress_prefix) summary in
  let op method_ args = Edn_util.vector [ kw method_; Edn_util.vector args ] in
  match Edn_util.get node.raw description, description_block node, progress_line with
  | None, _, Some text ->
      Cli_effect.pure (Some (op "batch-set-property"
        [ target; kw description; Edn_util.string text; Edn_util.map [] ]))
  | Some _, Some block, _ ->
      (match Edn_util.get_string block.raw "block/title" with
      | None -> Cli_effect.pure None
      | Some text ->
          let original, has_progress = split_progress text in
          let next =
            match progress_line, original with
            | Some line, Some original -> Some (original ^ "\n\n" ^ line)
            | Some line, None -> Some line
            | None, _ -> original
          in
          if next = Some text || (progress_line = None && not has_progress) then Cli_effect.pure None
          else
            (* A Description can also point to a shared block. Edit only a
               property value created for and still owned by this root. *)
            query config repo
              "[:find ?block . :in $ ?uuid ?property ?root :where
                [?block :block/uuid ?uuid] [?p :db/ident ?property]
                [?block :logseq.property/created-from-property ?p]
                [?owner :block/uuid ?root] [?owner ?property ?block]
                (not-join [?block ?owner ?property]
                  [?other ?property ?block] [(not= ?owner ?other)])]"
              [ Edn_util.uuid block.uuid; kw description; Edn_util.uuid node.uuid ]
            |> Cli_effect.map (fun result ->
                Option.map (fun _ ->
                  match next with
                  | None -> op "batch-remove-property" [ target; kw description ]
                  | Some title ->
                      let value = Edn_util.map
                        [ kw "block/uuid", Edn_util.uuid block.uuid;
                          kw "block/title", Edn_util.string title ]
                      in
                      op "logseq.outliner/save-block-input" [ value; Edn_util.map [] ])
                  (Edn_util.as_int64 result)))
  | _ -> Cli_effect.pure None

let input_uuids nodes =
  let rec collect ids node = List.fold_left collect (node.uuid :: ids) node.children in
  List.fold_left collect [] nodes

let creation_revision config repo uuid =
  query config repo "[:find ?tx . :in $ ?uuid :where [?b :block/uuid ?uuid ?tx]]"
    [ Edn_util.uuid uuid ]
  |> Cli_effect.map Edn_util.as_int64

let stable_uuid seed =
  let hash = Digest.to_hex (Digest.string seed) in
  let part = String.sub hash in
  let variant = "89ab".[(int_of_string ("0x" ^ part 16 1)) land 3] in
  Printf.sprintf "%s-%s-3%s-%c%s-%s"
    (part 0 8) (part 8 4) (part 13 3) variant (part 17 3) (part 20 12)

let reaction_uuid ~(bot_page : page) target =
  stable_uuid ("journal-bot:eyes:" ^ bot_page.uuid ^ ":" ^ target)

let acknowledge config repo ~bot_page uuids =
  if uuids = [] then Cli_effect.pure ()
  else
    query config repo
      "[:find ?uuid ?target :in $ ?bot [?uuid ...] :where
        [?target :block/uuid ?uuid] [?target :block/parent _]
        (not [?target :logseq.property/deleted-at _])
        (not-join [?target ?bot]
          [?reaction :logseq.property.reaction/target ?target]
          [?reaction :logseq.property.reaction/emoji-id \"eyes\"]
          [?reaction :logseq.property/created-by-ref ?bot])]"
      [ Edn_util.int64 bot_page.id; Edn_util.vector (List.map Edn_util.uuid uuids) ]
    >>= fun result ->
    let now = Time.time_to_epoch_ms (Time.now ()) in
    let reactions =
      values result |> List.map (fun row ->
        match values row with
        | [ uuid; target ] ->
            let uuid = Option.get (Edn_util.as_string_like uuid) in
            Edn_util.map
              [ kw "block/uuid", Edn_util.uuid (reaction_uuid ~bot_page uuid);
                kw "block/created-at", Edn_util.int64 now;
                kw "logseq.property.reaction/emoji-id", Edn_util.string "eyes";
                kw "logseq.property.reaction/target", target;
                kw "logseq.property/created-by-ref", Edn_util.int64 bot_page.id ]
        | _ -> failwith "Invalid Journal bot reaction target")
    in
    match reactions with
    | [] -> Cli_effect.pure ()
    | _ ->
        let op =
          Edn_util.vector
            [ kw "transact";
              Edn_util.vector
                [ Edn_util.vector reactions;
                  Edn_util.map [ kw "outliner-op", kw "toggle-reaction" ] ] ]
        in
        Cli_effect.map ignore (Add.apply_outliner_ops config repo (Vec.singleton op))

let append_ops ~bot_page ~target ~uuid ~title ~children ~tasks ~attachments =
      let block title = Block.make ~uuid:(Add.generate_uuid ()) ~title () in
      let task_blocks = Vec.of_list (List.map block tasks) in
      let children = Vec.append (Vec.append (Vec.of_list (List.map block children)) task_blocks) attachments in
      let root = Block.make ~uuid ~title ~children () in
      let blocks =
        Add.flatten_blocks (Vec.singleton root)
        |> Vec.map (fun (block : Block.t) ->
               let creator = Property.{
                 key = Key_ident (Edn_util.keyword_t "logseq.property/created-by-ref");
                 value = Edn_util.int64 bot_page.id;
               } in
               let block = { block with Block.properties = Vec.push_back block.properties creator } in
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
      Vec.push_front task_ops insert

let commit config repo ~revision ops =
  let guard = Edn_util.vector
    [ kw "logseq.outliner/commit-at-revision";
      Edn_util.vector [ Edn_util.int64 revision; Edn_util.vector_vec ops ] ]
  in
  Add.apply_outliner_ops config repo (Vec.singleton guard)
  |> Cli_effect.map (fun result -> Option.get (Edn_util.get_bool result "result"))

let rec ensure_memory_page config repo ~bot_page =
  revision config repo >>= fun revision ->
  memory_page config repo ~bot_page >>= function
  | Some _ -> Cli_effect.pure ()
  | None ->
      let op = create_memory_page_op ~bot_page (Add.generate_uuid ()) in
      commit config repo ~revision (Vec.singleton op) >>= fun committed ->
      if committed then Cli_effect.pure ()
      else ensure_memory_page config repo ~bot_page
