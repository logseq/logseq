(* Only the host constructs plans. Keep the exact outliner operations with
   their preview until a decision is made, then retain just the receipt. *)
open Agent_contract
open Agent_access
open Promise_ext
module G = Agent_graph
module J = Yojson.Safe
open J.Util

type edit = {
  uuid : string;
  before : string option;
  title : string;
  parent : string option;
  depth : int;
}

type plan = {
  name : string;
  revision : int;
  destination : G.node option;
  edits : edit list;
  ops : Wire.t list;
  operation : string;
}

let title node =
  let value = node |> member "title" |> to_string in
  (* This contract edits plain titles. Never let a title implicitly resolve
     other pages, add references or create a namespace outside the preview. *)
  if Str_util.trim value = "" || List.exists (Str_util.contains value) ["[["; "(("; "\000"]
  then reject (Invalid "title");
  value

let distinct ids =
  if List.length (List.sort_uniq String.compare ids) <> List.length ids then
    reject (Invalid "duplicate uuid")

let nonempty name args =
  match args |> member name |> to_list with
  | [] -> reject (Invalid name)
  | items -> items

let outline ~fresh target rows =
  let edits = ref [] in
  let rec siblings parent depth acc = function
    | [] -> List.rev acc, []
    | row :: rest as input ->
        let level = row |> member "depth" |> to_int in
        if level < depth then List.rev acc, input
        else if level > depth then reject (Invalid "depth")
        else
          let uuid = fresh () and title = title row in
          edits := { uuid; title; before=None; parent=Some parent; depth } :: !edits;
          let children, next = siblings uuid (depth+1) [] rest in
          let fields = if children = [] then [] else [Wire.kw "children", Wire.Array children] in
          let block = Wire.Map ([Wire.kw "title", Wire.String title;
                                 Wire.kw "uuid", Wire.String uuid] @ fields) in
          siblings parent depth (block :: acc) next in
  let blocks,_ = siblings target 0 [] rows in
  List.rev !edits, Wire.Array blocks

let prepare ~repo ~root (tool:tool) args =
  let name = tool.name in
  let fresh = Ui_services.env_random_uuid in
  let inspect = G.inspect ~move:(tool.op = Move) ~repo ~root in
  let build endpoint fields =
    Runtime.invoke2 endpoint (Wire.String repo) (Wire.Map fields) in
  match tool.op with
  | Insert | Tasks | Move ->
      let target = args |> member "targetId" |> to_string in
      let moving = if tool.op <> Move then [] else
        List.map to_string (nonempty "blockIds" args) in
      distinct (target :: moving);
      let* revision, nodes = inspect (target :: moving) in
      let destination = Some (List.hd nodes) in
      if List.exists (fun (n:G.node) -> n.built_in) nodes then reject Denied;
      let base = Wire.kw "targetId", Wire.String target in
      if tool.op <> Move then (
        let rows = if tool.op = Tasks then
            List.map (fun title -> `Assoc ["title", title; "depth", `Int 0]) (nonempty "titles" args)
          else nonempty "blocks" args in
        let edits, blocks = outline ~fresh target rows in
        let* plan = build "thread-api/api-build-insert-block-tree" [base; Wire.kw "blocks",blocks] in
        if Wire.get plan "pages" <> Some (Wire.Array []) then reject Denied;
        let ops,_ = Sdk_api.build_inserts plan false in
        let* ops = if tool.op <> Tasks then Js.Promise.resolve ops else (
          let prop = "logseq.property/status" in
          let* values = Runtime.invoke2 "thread-api/get-property-closed-values"
              (Wire.String repo) (Wire.kw prop) in
          let todo = List.find_map (fun row ->
            let row = Properties_data.untag row in
            if Properties_data.getk row "db/ident" = Some (prop ^ ".todo")
            then Properties_data.geti row "db/id" else None) (Wire.elems values) in
          match todo with
          | None -> reject Missing
          | Some id ->
              let ids = List.map (fun e -> e.uuid) edits in
              Js.Promise.resolve (ops @ [Outliner_ops.batch_set_property ids prop (Wire.Int id) ~entity_id:true])) in
        Js.Promise.resolve {name; revision; destination; edits; ops; operation="insert-blocks"})
      else (
        let edits = List.map (fun (n:G.node) ->
          if n.page || n.parent = None || root = Subtree n.uuid then reject Denied;
          {uuid=n.uuid; before=Some n.title; title=n.title; parent=Some target; depth=0})
          (List.tl nodes) in
        let* plan = build "thread-api/api-build-move-blocks" [base;
          Wire.kw "blockIds", G.ids moving; Wire.kw "position", Wire.String "last-child"] in
        let ops,_ = Sdk_api.build_move plan false in
        Js.Promise.resolve {name; revision; destination; edits; ops; operation="move-blocks"})
  | Upsert ->
      let nodes = nonempty "nodes" args in
      let id v = v |> member "uuid" |> to_string_option in
      let targets = List.filter_map id nodes in
      distinct targets;
      let* revision, existing = inspect targets in
      let edit row =
        let title = title row in
        match id row with
        | None ->
            if root <> Whole_graph then reject Denied;
            if String.contains title '/' || Str_util.trim title <> title then reject (Invalid "title");
            let uuid = fresh () in
            {uuid; before=None; title; parent=None; depth=0},
            Outliner_ops.op "create-page" [Wire.String title; Wire.Map [
              Wire.kw "uuid", Wire.Uuid uuid; Wire.kw "require-planned-uuid?", Wire.Bool true;
              Wire.kw "split-namespace?", Wire.Bool false]]
        | Some uuid ->
            let n = List.find (fun (n:G.node) -> n.uuid = uuid) existing in
            if n.page || n.built_in || Str_util.contains n.title "[[" then reject Denied;
            {uuid; before=Some n.title; title; parent=n.parent; depth=0},
            Outliner_ops.op "save-block" [
              Wire.Map [Wire.kw "block/uuid", Wire.Uuid uuid; Wire.kw "block/title", Wire.String title];
              Wire.Map [Wire.kw "retract-attributes?", Wire.Bool false]] in
      let edits,ops = List.split (List.map edit nodes) in
      Js.Promise.resolve {name; revision; destination=None; edits; ops; operation="apply-outliner-ops"}
  | _ -> reject Unsupported

let changed plan = List.map (fun edit -> edit.uuid) plan.edits
let receipt key plan revision =
  `Assoc ["key", `String key; "changed", strings (changed plan);
          "revision", `String (string_of_int revision)]

let reconcile ~repo ~root key plan =
  (* A matching parent and a newer graph revision cannot prove that a
     last-child reorder committed. Keep the receipt uncertain. *)
  if plan.operation = "move-blocks" || plan.name = "createTasks" then reject Conflict;
  let* revision, nodes = G.inspect ~repo ~root (changed plan) in
  if revision <= plan.revision || not (List.for_all2 (fun (n:G.node) edit ->
      n.title = edit.title && n.parent = edit.parent) nodes plan.edits)
  then reject Conflict;
  Js.Promise.resolve (receipt key plan revision)

let commit ~repo ~before_commit plan =
  Sdk_util.apply_ops_for_repo ~origin:User_edit ~resolve_refs:false ~before_commit repo plan.ops
    (Wire.Map [Wire.kw "outliner-op", Wire.kw plan.operation;
               Wire.kw "outliner/expected-tx", Wire.Int plan.revision])
