(* Host adapter for linked workspace providers. Keep the synchronous calls
   pure and bounded by visible geometry or one projected block. *)
module J = Json
let int i = Json.Number (float i)
let member key obj = Option.get (J.get key obj)
let string v = Option.get (J.as_string v)
let boolean = function J.Bool b -> b | _ -> invalid_arg "Expected a boolean"
let number v = int_of_float (Option.get (J.as_number v))
let list f v = Array.to_list (Array.map f (Option.get (J.as_array v)))

let request key method_ input =
  Json.stringify (Object ["key", String key; "method", String method_; "input", Object input])

let call key method_ input =
  Workspace_runtime.dispatch (request key method_ input) |> Js.Json.parseExn |> Sdk_json.of_js

module Layout = struct
  let invoke = call "logseq.layout"

  type window = { first:int; count:int; limit:int; show_more:bool; show_new:bool }
  let tabs ~count ~active ~width ~previous =
    let result = invoke "tabs" ["count", int count; "active", int active;
      "previous", int previous; "width", Option.fold ~none:Json.Null ~some:int width] in
    { first = number (member "first" result); count = number (member "count" result);
      limit = number (member "limit" result); show_more = boolean (member "showMore" result);
      show_new = boolean (member "showNew" result) }

  let arrange ~width shares =
    let rect = function
      | J.Array [|left; size|] -> number left, number size
      | _ -> invalid_arg "Invalid pane position" in
    invoke "arrange" ["width", int width;
      "shares", Array (Array.of_list (List.map (fun s -> Json.Number s) shares))]
    |> list rect

  let canvas_plan ~tiled ~tool : [ `Panes | `Single | `Tool ] =
    match string (invoke "canvas" ["tiled", Bool tiled; "tool", Bool tool]) with
    | "panes" -> `Panes | "single" -> `Single | "tool" -> `Tool
    | _ -> invalid_arg "Invalid workspace canvas"
  (* Canvas selection has four immutable inputs, including standalone tools. *)
  let modes = Array.init 4 (fun bits -> lazy (
    canvas_plan ~tiled:(bits land 2 <> 0) ~tool:(bits land 1 <> 0)))
  let canvas ~tiled ~tool =
    Lazy.force modes.((if tiled then 2 else 0) + Bool.to_int tool)
end

module Pane = struct
  type action = string * string * string * string
  type descriptor = { key: string; properties: string list; slots: string list;
                      actions: action list }
  let describe key =
    let data = call key "describe" [] in
    let action item =
      let field k = string (member k item) in
      field "id", field "label", field "shortcut", field "color" in
    { key; properties = list string (member "properties" data);
      slots = list string (member "slots" data);
      actions = list action (member "actions" data) }

  let view pane model = call pane.key "view" model

  let pull pane ~repo eid =
    let fields = String.concat " " (List.map (fun k -> ":" ^ k) pane.properties) in
    Runtime.invoke3 "thread-api/pull" (Wire.String repo)
      (Wire.String ("[:block/uuid :block/created-at " ^ fields ^ "]")) (Wire.Int eid)

  let input pane ~now block =
    let properties = List.filter_map (fun k ->
      Option.map (fun value -> k, Workspace_properties.encode value) (Wire.get block k))
      ("block/created-at" :: pane.properties) in
    ["now", Json.Number (Int64.to_float now); "properties", Json.Object properties]

  let preview pane ~now block =
    call pane.key "preview" (input pane ~now block) |> list string

  let patch pane ~now ~action block =
    match call pane.key "apply" (("action", Json.String action) :: input pane ~now block) with
    | J.Object updates when updates <> [] ->
        List.map (fun (key, value) ->
          if not (List.mem key pane.properties) then invalid_arg "Undeclared graph write";
          key, Workspace_properties.decode value) updates
    | _ -> invalid_arg "Expected a non-empty property patch"

  let apply pane ~now ~action block =
    let uuid = match Wire.map_get_uuid block "block/uuid" with
      | None -> invalid_arg "Cannot update a block without a UUID"
      | Some uuid -> uuid in
    let updates = patch pane ~now ~action block in
    Outliner_ops.apply ~opts:(Outliner_ops.op_opts "set-block-property")
      (List.map (fun (key, value) -> Outliner_ops.set_block_property uuid key value) updates)
end
