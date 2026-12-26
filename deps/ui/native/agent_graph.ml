open Promise_ext
open Agent_contract
module J = Yojson.Safe

let request ~repo ~root name selector =
  let scope = match root with
    | Agent_access.Whole_graph -> Wire.Nil
    | Subtree uuid -> Wire.Uuid uuid in
  let* result = Runtime.invoke "thread-api/agent-read"
    [Wire.String repo; scope; Wire.String name; selector] in
  match Wire.elems result with
  | [_; Wire.String "denied"; _] -> reject Denied
  | [_; Wire.String "notFound"; _] -> reject Missing
  | [Wire.Int revision; reason; rows] ->
      Js.Promise.resolve (revision, reason, Wire.elems rows)
  | _ -> reject Failed

let read ~repo ~root name selector =
      let* revision, reason, rows = request ~repo ~root name selector in
      let truncated = match reason with
        | Wire.Nil -> None
        | Wire.String (("time"|"bytes"|"depth"|"rows") as why) -> Some why
        | _ -> reject Failed in
      let row w = match Wire.elems w with
        | [Wire.Uuid uuid; Wire.String title; Wire.Int depth] -> uuid, title, depth
        | _ -> reject Failed in
      Js.Promise.resolve (revision, truncated, List.map row rows)

let output ~expired (_, reason, rows) =
  let encode (uuid, title, depth) =
    (`Assoc ["uuid", `String uuid; "depth", `Int depth;
      "title", if title = "" then `Null else `String title]) in
  let page = Agent_page.collect ~max_rows ~max_bytes:(max_bytes - 64) ~max_depth
      ~expired ~depth:(fun (_,_,depth) -> depth) ~encode (List.to_seq rows) in
  let reason = match page.truncated with
    | Some Agent_page.Bytes -> Some "bytes"
    | Some Time -> Some "time"
    | Some Depth -> Some "depth"
    | Some Rows | None -> reason in
  `Assoc ["items", `List page.items;
          "truncated", (match reason with None -> `Null | Some r -> `String r)]

let query ~repo ~root ~expired tool args =
  let selector = match tool.op with
    | Page | Block -> Wire.Uuid J.Util.(args |> member "uuid" |> to_string)
    | Search -> Wire.String J.Util.(args |> member "query" |> to_string)
    | Pages | Tags | Properties -> Wire.Nil
    | _ -> reject Unsupported in
  let* result = read ~repo ~root tool.name selector in
  Js.Promise.resolve (output ~expired result)

let check_target ~repo ~root ~kind uuid =
  let* revision, reason, rows = read ~repo ~root kind (Wire.Uuid uuid) in
  match reason, rows with
  | None, [(found,_,0)] when found = uuid -> Js.Promise.resolve revision
  | Some _, _ -> reject Limit
  | _ -> reject Missing

let ids uuids = Wire.Array (List.map (fun uuid -> Wire.Uuid uuid) uuids)

let selection ~repo ~root selected =
  let* _, reason, uuids = request ~repo ~root "selection" (ids selected) in
  if reason <> Wire.Nil then reject Limit;
  Js.Promise.resolve (List.map (function Wire.Uuid id -> id | _ -> reject Failed) uuids)

type node = { uuid:string; title:string; parent:string option; page:bool; built_in:bool }

let inspect ?(move=false) ~repo ~root uuids =
  let operation = if move then "inspectMove" else "inspect" in
  let* revision, reason, rows = request ~repo ~root operation (ids uuids) in
  if reason <> Wire.Nil then reject Limit;
  let node w = match Wire.elems w with
    | [Wire.Uuid uuid; Wire.String title; parent; Wire.Bool page; Wire.Bool built_in] ->
        let parent = match parent with
          | Wire.Uuid id -> Some id | Wire.Nil -> None | _ -> reject Failed in
        { uuid; title; parent; page; built_in }
    | _ -> reject Failed in
  let nodes = List.map node rows in
  if List.map (fun n -> n.uuid) nodes <> uuids then reject Denied;
  Js.Promise.resolve (revision,nodes)
