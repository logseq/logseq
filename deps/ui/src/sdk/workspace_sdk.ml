(* Host adapter for linked workspace providers. Keep the synchronous calls
   pure and bounded by visible geometry or one projected block. *)
module J = Json
let int i = Json.Number (float i)
let member key obj = Option.get (J.get key obj)
let string v = Option.get (J.as_string v)
let boolean = function J.Bool b -> b | _ -> invalid_arg "Expected a boolean"
let dimension v =
  let n = Option.get (J.as_number v) in
  if not (n >= 0. && n <= 16_777_216. && Float.is_integer n) then invalid_arg "Invalid dimension";
  int_of_float n
let list f v = Array.to_list (Array.map f (Option.get (J.as_array v)))

let request key method_ input =
  Json.stringify (Object ["key", String key; "method", String method_; "input", Object input])

let dispatch key payload =
  let open Workspace_runtime in
  match key with
  | "logseq.layout" -> invoke layout payload
  | "logseq.sidebar" -> invoke sidebar payload
  | "logseq.flashcards" -> invoke flashcards payload
  | _ -> invalid_arg ("Unknown workspace provider " ^ key)

let call key method_ input =
  dispatch key (request key method_ input) |> Js.Json.parseExn |> Sdk_json.of_js

module Layout = struct
  module Providers = Workspace_providers.Layout
  let revision = Providers.revision
  let invoke method_ input decode =
    Providers.resolve ~linked:(fun () -> decode (call "logseq.layout" method_ input))
      method_ (fun _ callback -> decode (Workspace_providers.project callback method_ input))

  type window = { first:int; count:int; limit:int; show_more:bool; show_new:bool }
  let tabs ~count ~active ~width ~previous =
    invoke "tabs" ["count", int count; "active", int active;
      "previous", int previous; "width", Option.fold ~none:Json.Null ~some:int width]
      (fun result ->
        let field k = dimension (member k result) in
        let first = field "first" and visible = field "count" and limit = field "limit" in
        if first + visible > count || limit = 0 ||
           (visible > 0 && (active < first || active >= first + visible)) then
          invalid_arg "Invalid tab window";
        { first; count = visible; limit; show_more = boolean (member "showMore" result);
          show_new = boolean (member "showNew" result) })

  let arrange ~width shares =
    invoke "arrange" ["width", int width;
      "shares", Array (Array.of_list (List.map (fun s -> Json.Number s) shares))]
      (fun result ->
        let rect edge = function
          | J.Array [|left; size|] ->
              let x = dimension left and w = dimension size in
              if w = 0 || x < edge then invalid_arg "Invalid pane bounds";
              x + w, (x,w)
          | _ -> invalid_arg "Invalid pane position" in
        let places = Option.get (J.as_array result) in
        if Array.length places <> List.length shares then invalid_arg "Invalid pane count";
        snd (List.fold_left_map rect 0 (Array.to_list places)))

  (* The four input combinations are immutable within one provider revision. *)
  let modes : (int * [ `Panes | `Single | `Tool ]) option array = Array.make 4 None
  let canvas ~tiled ~tool =
    let i = (if tiled then 2 else 0) + Bool.to_int tool in
    match modes.(i) with
    | Some (version, mode) when version = !(Providers.version) -> mode
    | _ ->
        let mode = invoke "canvas" ["tiled", Bool tiled; "tool", Bool tool] (fun result ->
          match string result with
          | "panes" -> `Panes
          | "single" when not (tiled || tool) -> `Single
          | "tool" when tool && not tiled -> `Tool
          | _ -> invalid_arg "Invalid workspace canvas") in
        modes.(i) <- Some (!(Providers.version), mode);
        mode
end

(* Slot projections see identifiers and presentation state only. Host-owned
   controls retain their native event handlers, labels and shortcuts. *)
module Tab = struct
  include Workspace_providers.Tab

  let badge ~id ~index ~active ~paired ~closable =
    resolve ~linked:(fun () -> None) "badge" (fun _ callback ->
      let result = Workspace_providers.project callback "badge"
        ["id", int id; "index", int index; "active", Bool active;
         "split", Bool paired; "closable", Bool closable] in
      match member "badge" result with
      | J.Null -> None
      | J.String value when value <> "" && String.length value <= 24 &&
          not (String.exists (fun c -> Char.code c < 32) value) -> Some value
      | _ -> invalid_arg "Expected a short tab badge")
end

module Answer_footer = struct
  include Workspace_providers.Answer_footer

  let presentation ~actions ~show_due =
    resolve ~linked:(fun () -> actions, show_due) "ratings" (fun _ callback ->
      let result = Workspace_providers.project callback "ratings"
        ["ratings", Array (Array.of_list (List.map (fun id -> J.String id) actions));
         "split", Bool (not show_due)] in
      let order = list string (member "ratings" result) in
      if List.sort String.compare actions <> List.sort String.compare order then
        invalid_arg "Expected each rating exactly once";
      let intervals = boolean (member "showIntervals" result) in
      order, show_due && intervals)
end

module Sidebar = struct
  let revision = Workspace_providers.Sidebar.revision
  let sections result =
    let read key decode =
      let items = list decode (member key result) in
      if List.length (List.sort_uniq compare items) <> List.length items then
        invalid_arg "Duplicate sidebar section";
      items in
    let header = read "header" (function
      | J.String "graph" -> `Graph | J.String "navigation" -> `Navigation
      | _ -> invalid_arg "Invalid sidebar header") in
    let body = read "body" (function
      | J.String "favorites" -> `Favorites | J.String "recents" -> `Recents
      | _ -> invalid_arg "Invalid sidebar body") in
    if header = [] && body = [] then invalid_arg "Empty sidebar";
    `Sections (header, body)

  let content () =
    Workspace_providers.Sidebar.resolve "sections"
      ~linked:(fun () -> sections (call "logseq.sidebar" "sections" []))
      (fun key -> function
        | `Surface -> `Surface key
        | `Sections callback -> sections (Workspace_providers.project callback "sections" []))
end

module Pane = struct
  type action = string * string * string * Plugin_ui.action_tone
  type descriptor = { key: string; properties: string list; slots: string list;
                      actions: action list }
  let describe key =
    let data = call key "describe" [] in
    let action item =
      let field k = string (member k item) in
      let tone = match Plugin_ui.action_tone (field "tone") with
        | Some tone -> tone
        | None -> invalid_arg "Invalid pane action tone" in
      field "id", field "label", field "shortcut", tone in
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
