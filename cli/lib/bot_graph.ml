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

let registered_page config repo ~name ~tag =
  query config repo
    ("[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?name ?tag :where
       [?p :block/name ?name] [?p :block/tags ?tag] [?p :block/tags :logseq.class/Page] "
     ^ root_page ^ "]")
    [ Edn_util.string name; Edn_util.int64 tag.id ]
  |> Cli_effect.map (fun result ->
    match values result with
    | [] -> None
    | [ value ] -> Some (page value)
    | _ -> failwith ("More than one registered Bot page matches " ^ name))

let find_bot config repo name =
  lookup_named_page config repo ~name:"bot" ~class_ident:"logseq.class/Tag" >>= function
  | None -> Cli_effect.pure None
  | Some tag -> registered_page config repo ~name ~tag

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
  registered_page config repo ~name ~tag >>= function
  | Some bot -> Cli_effect.pure bot
  | None ->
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
    "[:find [(pull ?b [* {:block/refs [:block/uuid :block/title]
                           :logseq.property/status [:db/id :db/ident]
                           :logseq.property.repeat/recur-unit [:db/ident]
                           :logseq.property.repeat/recur-frequency [:logseq.property/value]
                           :logseq.property.repeat/repeat-type [:db/ident]
                           :block/tags [:db/id :db/ident]}]) ...] :in $ ?page :where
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

let journal_day time =
  let year, month, day = Time.local_date time in
  (year * 10_000) + (month * 100) + day

let journal_page config repo day =
  lookup_page config repo ":block/journal-day" (Edn_util.int day)

let ensure_journal config repo day =
  journal_page config repo day >>= function
  | Some page -> Cli_effect.pure page
  | None ->
      let title = Printf.sprintf "%04d-%02d-%02d" (day / 10000) (day / 100 mod 100) (day mod 100) in
      Add.create_page config repo title (Add.generate_uuid ()) >>= fun _ ->
      journal_page config repo day >>= function
      | Some page -> Cli_effect.pure page
      | None -> failwith ("Could not create Journal page for " ^ title)

let creator_key = "logseq.property/created-by-ref"

let authored_by (bot_page : page) node =
  Option.bind (Edn_util.get node.raw creator_key)
    (fun value -> Edn_util.get_int64 value "db/id") = Some bot_page.id

let journal config repo ~(bot_page : page) =
  journal_page config repo (journal_day (Time.now ())) >>= function
  | None -> Cli_effect.pure []
  | Some today ->
      bot_page_ids config repo >>= fun bot_pages ->
      let bot_pages = Bot_ids.add bot_page.id bot_pages in
      Cli_effect.map
        (List.filter (fun node ->
             Option.is_none (Edn_util.get node.raw "logseq.property.node/display-type")
             && (if node.bot_authored then authored_by bot_page node else Option.exists
               (fun refs ->
                 List.exists (fun ref_ -> Edn_util.get_string ref_ "block/uuid" = Some bot_page.uuid)
                   (values refs))
               (Edn_util.get node.raw "block/refs"))))
        (children ~bot_pages config repo today)

let revision config repo =
  query config repo "[:find ?rev . :in $ :where [(get $ :max-tx) ?rev]]" []
  |> Cli_effect.map (fun result -> Option.get (Edn_util.as_int64 result))

let create_child_page_op ~(bot_page : page) name uuid =
  (* The namespace resolver accepts a UUID for the root, so a same-named
     tag or page cannot shadow the registered Bot page. *)
  Add.create_page_op (bot_page.uuid ^ "/" ^ name) uuid

let child_page config repo ~(bot_page : page) name =
  query config repo
    "[:find [(pull ?p [:db/id :block/uuid]) ...] :in $ ?bot ?name :where
      [?p :block/parent ?bot] [?p :block/name ?name]
      [?p :block/tags :logseq.class/Page]
      (not [?bot :logseq.property/deleted-at _])
      (not [?p :logseq.property/deleted-at _])]"
    [ Edn_util.int64 bot_page.id; Edn_util.string name ]
  >>= fun result ->
  match values result with
  | [] -> Cli_effect.pure None
  | [ value ] -> Cli_effect.pure (Some (page value))
  | _ -> failwith ("More than one active " ^ name ^ " page under the Bot page")

let schedule config repo ~bot_page =
  child_page config repo ~bot_page "schedule" >>= function
  | None -> Cli_effect.pure []
  | Some page ->
      bot_page_ids config repo >>= fun bot_pages ->
      children ~bot_pages:(Bot_ids.add bot_page.id bot_pages) config repo page

let memory config repo ~bot_page =
  child_page config repo ~bot_page "memory" >>= function
  | None -> Cli_effect.pure (None, [])
  | Some page ->
      Cli_effect.map (fun nodes -> (Some page, nodes)) (children config repo page)

let status_key = "logseq.property/status"
let todo = "logseq.property/status.todo"
let doing = "logseq.property/status.doing"
let completed = "logseq.property/status.done"
let scheduled_key = "logseq.property/scheduled"
let task = "logseq.class/Task"

let status node =
  Option.bind (Edn_util.get node.raw status_key)
    (fun value -> Edn_util.get_string value "db/ident")

let has_task_tag node =
  Option.exists (fun tags ->
    List.exists (fun tag -> Edn_util.get_string tag "db/ident" = Some task) (values tags))
    (Edn_util.get node.raw "block/tags")

let rec journal_tasks ~claimed nodes =
  List.concat_map
    (fun node ->
      let children = journal_tasks ~claimed node.children in
      if not node.bot_authored
         && Option.is_none (Edn_util.get node.raw "logseq.property.node/display-type")
         && ((status node = Some todo
              && Option.exists (fun title -> String.trim title <> "")
                   (Edn_util.get_string node.raw "block/title"))
             || (status node = Some doing && List.mem_assoc node.uuid claimed))
      then [ { node with children } ]
      else children)
    nodes

let submitted_tasks ~claimed nodes =
  let rec strip node =
    let committed = if status node = Some doing then List.assoc_opt node.uuid claimed else None in
    let live_content () =
      let raw = Edn_util.remove status_key node.raw in
      match Edn_util.get raw "block/tags" with
      | None -> raw
      | Some tags ->
          match List.filter (fun tag -> Edn_util.get_string tag "db/ident" <> Some task) (values tags) with
          | [] -> Edn_util.remove "block/tags" raw
          | tags -> Edn_util.assoc "block/tags" (Edn_util.vector tags) raw
    in
    let raw = match committed with Some raw -> raw | None -> live_content () in
    { node with raw; children = List.map strip node.children }
  in
  List.map strip nodes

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
               || String.starts_with ~prefix:"logseq.property.repeat/" key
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
let progress_title = "Bot progress"
let progress_prefix = progress_title ^ ": "
let title block = Edn_util.get_string block.raw "block/title"
let is_plan_block block = block.bot_authored && title block = Some progress_title

let op method_ args = Edn_util.vector [ kw method_; Edn_util.vector args ]
let target uuid = Edn_util.vector [ Edn_util.uuid uuid ]

let save_title uuid title =
  let value = Edn_util.map
    [ kw "block/uuid", Edn_util.uuid uuid; kw "block/title", Edn_util.string title ]
  in
  op "logseq.outliner/save-block-input" [ value; Edn_util.map [] ]

let remove_description uuid =
  op "batch-remove-property" [ target uuid; kw description ]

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
  let replace block =
    { node with children = List.map (fun child ->
      if child.uuid = block.uuid then block else child) node.children }
  in
  let remove block =
    { node with raw = Edn_util.remove description node.raw;
      children = List.filter (fun child -> child.uuid <> block.uuid) node.children }
  in
  let rec has_human_content block =
    not block.bot_authored || List.exists has_human_content block.children
  in
  match description_block node with
  | Some block when is_plan_block block ->
      if List.exists has_human_content block.children then
        replace { block with bot_authored = false;
          raw = Edn_util.assoc "block/title" (Edn_util.string "") block.raw }
      else remove block
  | Some block ->
      (match Option.map split_progress (title block) with
      | Some (None, true) -> remove block
      | Some (Some original, true) ->
          replace { block with raw = Edn_util.assoc "block/title" (Edn_util.string original) block.raw }
      | _ -> node)
  | None -> node

(* A Description can point to a shared block. Change only a value created
   for and still owned by this root. *)
let owns_description config repo node block =
  query config repo
    "[:find ?block . :in $ ?uuid ?property ?root :where
      [?block :block/uuid ?uuid] [?p :db/ident ?property]
      [?block :logseq.property/created-from-property ?p]
      [?owner :block/uuid ?root] [?owner ?property ?block]
      (not-join [?block ?owner ?property]
        [?other ?property ?block] [(not= ?owner ?other)])]"
    [ Edn_util.uuid block.uuid; kw description; Edn_util.uuid node.uuid ]
  |> Cli_effect.map (fun result -> Option.is_some (Edn_util.as_int64 result))

let text_progress_ops config repo node summary =
  let progress_line = Option.map (( ^ ) progress_prefix) summary in
  match Edn_util.get node.raw description, description_block node, progress_line with
  | None, _, Some text ->
      Cli_effect.pure (Vec.singleton (op "batch-set-property"
        [ target node.uuid; kw description; Edn_util.string text; Edn_util.map [] ]))
  | Some _, Some block, _ ->
      (match title block with
      | None -> Cli_effect.pure Vec.empty
      | Some text ->
          let original, has_progress = split_progress text in
          let next =
            match progress_line, original with
            | Some line, Some original -> Some (original ^ "\n\n" ^ line)
            | Some line, None -> Some line
            | None, _ -> original
          in
          if next = Some text || (progress_line = None && not has_progress) then Cli_effect.pure Vec.empty
          else
            owns_description config repo node block
            |> Cli_effect.map (fun owned ->
                if not owned then Vec.empty
                else Vec.singleton (match next with
                  | None -> remove_description node.uuid
                  | Some title -> save_title block.uuid title)))
  | _ -> Cli_effect.pure Vec.empty

let insert_blocks_op ?(author : page option) ~target blocks =
  let blocks =
    Add.flatten_blocks blocks
    |> Vec.map (fun (block : Block.t) ->
        let block = match author with
          | None -> block
          | Some page ->
              let creator = Property.{
                key = Key_ident (Edn_util.keyword_t creator_key);
                value = Edn_util.int64 page.id;
              } in
              { block with Block.properties = Vec.push_back block.properties creator }
        in
        Edn_util.any (Block.to_value block))
  in
  op "logseq.outliner/insert-blocks-input"
    [ Edn_util.vector_vec blocks; Edn_util.uuid target; Add.insert_opts Block.Last_child ]

let set_property ?(options = []) uuid key value =
  op "batch-set-property" [ target uuid; kw key; value; Edn_util.map options ]

let remove_property uuid key =
  op "batch-remove-property" [ target uuid; kw key ]

let repeated_key = "logseq.property.repeat/repeated?"
let frequency_key = "logseq.property.repeat/recur-frequency"
let unit_key = "logseq.property.repeat/recur-unit"
let repeat_type_key = "logseq.property.repeat/repeat-type"
let temporal_key = "logseq.property.repeat/temporal-property"
let repeat_types = [ "+", "plus"; "++", "double-plus"; ".+", "dotted-plus" ]

let clear_repeat uuid =
  List.map (remove_property uuid)
    [ repeated_key; frequency_key; unit_key; repeat_type_key; temporal_key;
      "logseq.property.repeat/checked-property" ]

let repeat_ops uuid (repeat : Bot_session.repeat) =
  let kind = List.assoc repeat.kind repeat_types in
  [ set_property uuid repeated_key (Edn_util.bool true);
    set_property ~options:[ kw "entity-id?", Edn_util.bool false ]
      uuid frequency_key (Edn_util.int repeat.frequency);
    set_property uuid unit_key (kw (unit_key ^ "." ^ repeat.unit_name));
    set_property uuid repeat_type_key (kw (repeat_type_key ^ "." ^ kind));
    set_property uuid temporal_key (kw scheduled_key) ]

let schedule_ops config repo ~bot_page ~uuid (schedule : Bot_session.schedule) =
  child_page config repo ~bot_page "schedule" >>= fun page ->
  let parent, ops = match page with
    | Some page -> page.uuid, Vec.empty
    | None ->
        let id = Add.generate_uuid () in
        id, Vec.singleton (create_child_page_op ~bot_page "schedule" id)
  in
  let block = Block.make ~uuid ~title:schedule.task_title () in
  let insert = insert_blocks_op ~target:parent (Vec.singleton block) in
  let task =
    insert :: set_property uuid status_key (kw todo)
    :: set_property uuid scheduled_key (Edn_util.int64 schedule.scheduled_ms)
    :: Option.fold ~none:[] ~some:(repeat_ops uuid) schedule.repeat
  in
  Cli_effect.pure (Vec.append ops (Vec.of_list task))

let delete_blocks = function
  | [] -> Vec.empty
  | blocks ->
      let uuids = List.map (fun block -> Edn_util.uuid block.uuid) blocks in
      Vec.singleton (op "delete-blocks" [ Edn_util.vector uuids; Edn_util.map [] ])

let plan_step_title (step : Bot_session.plan_step) =
  let mark = match step.status with Pending -> "[ ] " | In_progress -> "[>] " | Completed -> "[x] " in
  mark ^ step.step_title

let plan_progress_ops config repo ~(bot_page : page) node steps =
  let own = authored_by bot_page in
  let rec owned_tree block = own block && List.for_all owned_tree block.children in
  let step_titles = List.map plan_step_title steps in
  let step_blocks () =
    List.map (fun title -> Block.make ~uuid:(Add.generate_uuid ()) ~title ()) step_titles
    |> Vec.of_list
  in
  let insert_steps target =
    insert_blocks_op ~author:bot_page ~target (step_blocks ())
  in
  let update_steps block =
    let current = List.filter own block.children in
    if steps = [] then delete_blocks (List.filter owned_tree current)
    else if List.compare_lengths current step_titles = 0 then
      List.map2 (fun block next ->
        if title block = Some next then None else Some (save_title block.uuid next)) current step_titles
      |> List.filter_map Fun.id |> Vec.of_list
    else if List.for_all owned_tree current then
      Vec.push_back (delete_blocks current) (insert_steps block.uuid)
    else Vec.empty
  in
  match Edn_util.get node.raw description, description_block node with
  | None, _ when steps <> [] ->
      let uuid = Add.generate_uuid () in
      let create = op "create-property-text-block"
        [ Edn_util.uuid node.uuid; kw description; Edn_util.string progress_title;
          Edn_util.map [ kw "new-block-id", Edn_util.uuid uuid ] ]
      in
      let author = op "batch-set-property"
        [ target uuid; kw creator_key; Edn_util.int64 bot_page.id; Edn_util.map [] ]
      in
      Cli_effect.pure (Vec.of_list [ create; author; insert_steps uuid ])
  | Some _, Some block ->
      owns_description config repo node block |> Cli_effect.map (fun owned ->
        if not owned then Vec.empty
        else if own block && is_plan_block block then
          if steps = [] && owned_tree block then Vec.singleton (remove_description node.uuid)
          else if steps = [] then Vec.push_back (update_steps block) (save_title block.uuid "")
          else update_steps block
        else
          match List.find_opt (fun child -> own child && is_plan_block child) block.children with
          | Some plan when steps = [] && owned_tree plan -> delete_blocks [ plan ]
          | Some plan -> update_steps plan
          | None when steps = [] -> Vec.empty
          | None ->
              let plan = Block.make ~uuid:(Add.generate_uuid ()) ~title:progress_title
                ~children:(step_blocks ()) () in
              Vec.singleton (insert_blocks_op ~author:bot_page ~target:block.uuid (Vec.singleton plan)))
  | _ -> Cli_effect.pure Vec.empty

let progress_ops config repo ~bot_page node ~clear = function
  | Bot_session.Summary summary -> text_progress_ops config repo node (if clear then None else Some summary)
  | Bot_session.Plan steps -> plan_progress_ops config repo ~bot_page node (if clear then [] else steps)

let input_uuids nodes =
  let rec collect ids node = List.fold_left collect (node.uuid :: ids) node.children in
  List.fold_left collect [] nodes

let block_exists config repo uuid =
  query config repo "[:find ?b . :in $ ?uuid :where [?b :block/uuid ?uuid]]"
    [ Edn_util.uuid uuid ]
  |> Cli_effect.map (fun result -> not (Edn_util.is_null result))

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
      let insert = insert_blocks_op ~author:bot_page ~target (Vec.singleton root) in
      let status = Add.normalize_status "todo" in
      let task_uuids = Vec.map (fun t -> Option.get t.Block.uuid) task_blocks in
      let task_ops = Add.metadata_ops task_uuids status Vec.empty Vec.empty in
      Vec.push_front task_ops insert

let write config repo ops =
  if Vec.is_empty ops then Cli_effect.pure ()
  else Cli_effect.map ignore (Add.apply_outliner_ops config repo ops)

let write_tasks config repo ops tx =
  if tx = [] then write config repo ops
  else
    Transport.thread_api_apply_outliner_ops config ~repo
      ~ops:(Edn_util.vector_t_vec ops)
      ~options:(Edn_util.map_t_vec
        (Vec.singleton (kw "additional-tx", Edn_util.vector tx)))
    |> Cli_effect.map ignore

let task_cas node attr old_value value =
  let block = Edn_util.vector [ kw "block/uuid"; Edn_util.uuid node.uuid ] in
  Edn_util.vector [ kw "db.fn/cas"; block; kw attr; old_value; value ]

let schedule_guards node scheduled_ms =
  let ms = Edn_util.int64 scheduled_ms in
  let parent = Option.get (Edn_util.get node.raw "block/parent") in
  let id = Edn_util.int64 (Option.get (Edn_util.get_int64 parent "db/id")) in
  [ task_cas node scheduled_key ms ms; task_cas node "block/parent" id id ]

let task_transition ?scheduled_ms node ~from ~into =
  let block = Edn_util.vector [ kw "block/uuid"; Edn_util.uuid node.uuid ] in
  let ident name = Edn_util.vector [ kw "db/ident"; kw name ] in
  let from = ident from in
  let cas = task_cas node in
  match into with
  | Some next ->
      let status = cas status_key from (ident next) in
      let guards = Option.fold ~none:[] ~some:(schedule_guards node) scheduled_ms in
      if next = doing || Option.is_some scheduled_ms then
        let title = Option.get (Edn_util.get node.raw "block/title") in
        guards @ [ cas "block/title" title title; status ]
      else [ status ]
  | None ->
      let retract attr value = Edn_util.vector [ kw "db/retract"; block; kw attr; value ] in
      let status = [ cas status_key from from; retract status_key from ] in
      if has_task_tag node then status @ [ retract "block/tags" (ident task) ] else status

let ensure_child_page config repo ~bot_page name =
  child_page config repo ~bot_page name >>= function
  | Some _ -> Cli_effect.pure ()
  | None ->
      let op = create_child_page_op ~bot_page name (Add.generate_uuid ()) in
      write config repo (Vec.singleton op)
