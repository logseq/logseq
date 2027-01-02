module U = Unicode_samples

(* Declarative UI tree contract: total validation, closed vocabulary. *)

let pass_count = ref 0

let check_one name json expected_ok =
  match Plugin_ui.decode json, expected_ok with
  | Ok _, true -> incr pass_count; Printf.printf "PASS %s\n%!" name
  | Error error, false -> incr pass_count; Printf.printf "PASS %s (%s)\n%!" name (Plugin_ui.error_name error)
  | Ok _, false -> failwith (name ^ ": decode should have failed")
  | Error error, true -> failwith (name ^ ": " ^ Plugin_ui.error_name error)

let check_decode name json expected_ok =
  check_one name json expected_ok;
  let rec extend = function
    | Json.Object fields ->
        Json.Object (List.map (function
          | (("content" | "label" | "placeholder" | "value") as key), Json.String value ->
              key, Json.String (value ^ (" " ^ U.e_nfd ^ U.yosh ^ " " ^ U.hebrew ^ " " ^ U.devanagari ^ " " ^ U.woman_technologist_medium ^ U.un_flag))
          | key, value -> key, extend value) fields)
    | Json.Array items -> Json.Array (Array.map extend items)
    | value -> value
  in
  let variant = extend json in
  if variant <> json then check_one (name ^ " with Unicode") variant expected_ok

let obj kvs = Json.Object kvs
let str s = Json.String s
let num n = Json.Number n
let cb slot = obj ["slot", num slot]
let move x y = obj ["type", str "move"; "x", num x; "y", num y]
let line x y = obj ["type", str "line"; "x", num x; "y", num y]
let cubic x1 y1 x2 y2 x y =
  obj ["type", str "cubic"; "x1", num x1; "y1", num y1;
    "x2", num x2; "y2", num y2; "x", num x; "y", num y]
let close_cmd = obj ["type", str "close"]
let positioned key x y child =
  obj ["type", str "node"; "key", str key; "x", num x; "y", num y; "child", child]
let positioned_measure key x y measure child =
  obj ["type", str "node"; "key", str key; "x", num x; "y", num y;
    "measure", Json.Bool measure; "child", child]
let canvas_path key commands =
  obj ["type", str "path"; "key", str key; "x", num 0.; "y", num 0.;
    "commands", Json.Array commands; "stroke", str "#334455"; "strokeWidth", num 2.]
let canvas_layer ?x ?y key shapes =
  let base = ["type", str "layer"; "key", str key; "shapes", Json.Array shapes] in
  let base = match x with Some v -> ("x", num v) :: base | None -> base in
  let base = match y with Some v -> ("y", num v) :: base | None -> base in
  obj base
let shape_circle cx cy r extra =
  obj (["type", str "circle"; "cx", num cx; "cy", num cy; "r", num r] @ extra)
let shape_rect x y width height extra =
  obj (["type", str "rect"; "x", num x; "y", num y; "width", num width; "height", num height] @ extra)
let shape_line x1 y1 x2 y2 extra =
  obj (["type", str "line"; "x1", num x1; "y1", num y1; "x2", num x2; "y2", num y2] @ extra)
let shape_path commands extra =
  obj (["type", str "path"; "commands", Json.Array commands] @ extra)

let () =
  check_decode "simple text"
    (obj ["type", str "text"; "content", str "hello"]) true;
  check_decode "text missing content"
    (obj ["type", str "text"]) false;
  check_decode "unknown node type"
    (obj ["type", str "webview"]) false;
  let layout_node kind layout =
    obj ["type", str kind; "layout", layout; "children", Json.Array [||]] in
  check_decode "column layout key" (layout_node "column" (str "tiles")) true;
  check_decode "row does not accept layout" (layout_node "row" (str "tiles")) false;
  check_decode "layout token cannot be authored" (layout_node "column" (str "1:1")) false;
  check_decode "layout key is a string" (layout_node "column" (num 1.)) false;
  check_decode "unknown keys rejected"
    (obj ["type", str "text"; "content", str "x"; "style", str "evil"]) false;
  check_decode "button with callback"
    (obj ["type", str "button"; "label", str "go"; "onPress", cb 2.]) true;
  check_decode "button without callback rejected"
    (obj ["type", str "button"; "label", str "go"]) false;
  check_decode "button slot zero rejected"
    (obj ["type", str "button"; "label", str "go"; "onPress", cb 0.]) false;
  check_decode "button malformed callback"
    (obj ["type", str "button"; "label", str "go"; "onPress", str "hack"]) false;
  check_decode "grid with columns"
    (obj ["type", str "grid"; "columns", Json.Number 7.;
       "children", Json.Array [|obj ["type", str "text"; "content", str "d"]|]])
    true;
  check_decode "grid rejects fractional columns"
    (obj ["type", str "grid"; "columns", Json.Number 24.9; "children", Json.Array [||]])
    false;
  check_decode "grid rejects zero columns"
    (obj ["type", str "grid"; "columns", Json.Number 0.; "children", Json.Array [||]])
    false;
  check_decode "grid rejects 25 columns"
    (obj ["type", str "grid"; "columns", Json.Number 25.; "children", Json.Array [||]])
    false;
  check_decode "nested column row"
    (obj ["type", str "column"; "children", Json.Array [|
       obj ["type", str "row"; "children", Json.Array [|
         obj ["type", str "text"; "content", str "a"];
         obj ["type", str "divider"];
       |]];
     |]]) true;
  let check_invalid_color name json expected =
    match Plugin_ui.decode json with
    | Error (Plugin_ui.Invalid_color actual) when actual = expected ->
        incr pass_count; Printf.printf "PASS %s (ui:invalid-color:%s)\n%!" name actual
    | Error error ->
        failwith (name ^ ": expected Invalid_color " ^ expected ^ ", got " ^ Plugin_ui.error_name error)
    | Ok _ -> failwith (name ^ ": decode should have failed with Invalid_color " ^ expected)
  in
  check_decode "valid hex color"
    (obj ["type", str "text"; "content", str "x"; "color", str "#ff0080aa"]) true;
  check_decode "valid 6-digit hex color"
    (obj ["type", str "text"; "content", str "x"; "color", str "#12abEF"]) true;
  check_decode "valid transparent color"
    (obj ["type", str "text"; "content", str "x"; "color", str "transparent"]) true;
  check_decode "valid token color"
    (obj ["type", str "text"; "content", str "x"; "color", str "accent"]) true;
  List.iter (fun token ->
    check_decode ("canonical semantic token text: " ^ token)
      (obj ["type", str "text"; "content", str "x"; "color", str token]) true;
    check_decode ("canonical semantic token column: " ^ token)
      (obj ["type", str "column"; "background", str token; "borderColor", str token; "children", Json.Array [||]]) true;
    check_decode ("canonical semantic token circle: " ^ token)
      (obj ["type", str "circle"; "diameter", num 12.; "fill", str token; "stroke", str token]) true;
    check_decode ("canonical semantic token math: " ^ token)
      (obj ["type", str "math"; "tex", str "x"; "color", str token]) true)
    Plugin_ui.semantic_colors;
  List.iter (fun bad ->
    check_invalid_color ("text rejects invalid color: " ^ bad)
      (obj ["type", str "text"; "content", str "x"; "color", str bad]) bad;
    check_invalid_color ("column background rejects invalid color: " ^ bad)
      (obj ["type", str "column"; "background", str bad; "children", Json.Array [||]]) bad;
    check_invalid_color ("column borderColor rejects invalid color: " ^ bad)
      (obj ["type", str "column"; "borderColor", str bad; "children", Json.Array [||]]) bad;
    check_invalid_color ("canvas background rejects invalid color: " ^ bad)
      (obj ["type", str "canvas"; "background", str bad; "children", Json.Array [||]]) bad;
    check_invalid_color ("circle fill rejects invalid color: " ^ bad)
      (obj ["type", str "circle"; "diameter", num 12.; "fill", str bad]) bad;
    check_invalid_color ("circle stroke rejects invalid color: " ^ bad)
      (obj ["type", str "circle"; "diameter", num 12.; "fill", str "accent"; "stroke", str bad]) bad;
    check_invalid_color ("path stroke rejects invalid color: " ^ bad)
      (obj ["type", str "canvas"; "children", Json.Array [|
         obj ["type", str "path"; "key", str "edge"; "x", num 0.; "y", num 0.;
           "commands", Json.Array [| move 0. 0.; line 1. 1. |];
           "stroke", str bad; "strokeWidth", num 2.]
       |]]) bad;
    check_invalid_color ("math color rejects invalid color: " ^ bad)
      (obj ["type", str "math"; "tex", str "x"; "color", str bad]) bad;
    check_invalid_color ("rich-text background rejects invalid color: " ^ bad)
      (obj ["type", str "rich-text"; "runs", Json.Array [|
         obj ["kind", str "text"; "text", str "tag"; "background", str bad]
       |]]) bad)
    ["red;evil"; "muted-fg"; "text-primary"; "surface-elevated"; "accent-11";
     "accent-1"; "#fff"; "#12345"; "#1234567"; "#gggggg"; ""; "red";
     "hsl(var(--background))"];
  (match Plugin_ui.decode (obj ["type", str "text"; "content", str "x"; "color", num 42.]) with
   | Error (Plugin_ui.Invalid_field "color") ->
       incr pass_count; Printf.printf "PASS text rejects non-string color\n%!"
   | Error error -> failwith ("text non-string color: unexpected " ^ Plugin_ui.error_name error)
   | Ok _ -> failwith "text non-string color should fail");
  check_decode "link https"
    (obj ["type", str "link"; "label", str "x"; "url", str "https://example.com"]) true;
  check_decode "link javascript scheme rejected"
    (obj ["type", str "link"; "label", str "x"; "url", str "javascript:alert(1)"]) false;
  check_decode "image https valid"
    (obj ["type", str "image"; "url", str "https://example.com/a.png";
       "width", num 100.; "maxHeight", num 100.]) true;
  check_decode "image graph asset valid"
    (obj ["type", str "image"; "url", str "asset:diagrams/a.png"; "alt", str "diagram"]) true;
  check_decode "image traversal rejected"
    (obj ["type", str "image"; "url", str "asset:../secret.png"]) false;
  check_decode "image javascript scheme rejected"
    (obj ["type", str "image"; "url", str "javascript:alert(1)"]) false;
  check_decode "image fractional dimension rejected"
    (obj ["type", str "image"; "url", str "https://example.com/a.png"; "width", num 1.5]) false;
  check_decode "math valid"
    (obj ["type", str "math"; "tex", str "x^2"; "display", Json.Bool false]) true;
  check_decode "math missing tex"
    (obj ["type", str "math"]) false;
  check_decode "math unknown key rejected"
    (obj ["type", str "math"; "tex", str "x"; "html", str "evil"]) false;
  List.iter (fun variant ->
    check_decode ("action tone " ^ variant)
      (obj ["type", str "button"; "label", str "Continue"; "onPress", cb 2.;
            "variant", str variant]) true) ["secondary"; "accent"; "success"; "info"; "warning"; "danger"];
  check_decode "arbitrary tone rejected"
    (obj ["type", str "button"; "label", str "Continue"; "onPress", cb 2.;
          "variant", str "#112233"]) false;
  check_decode "search field requires change action" (obj ["type", str "search-field"]) false;
  check_decode "search field accepts typed text and actions"
    (obj ["type", str "search-field"; "value", str (U.han_grin ^ "x"); "onChange", cb 1.; "onSubmit", cb 2.]) true;
  let item id = obj ["id", str id; "label", str ("A" ^ U.grin_nfd ^ "中"); "icon", str "world"] in
  let navigation kind items props =
    obj (["type", str kind; "items", Json.Array items; "onSelect", cb 3.] @ props) in
  let tabs items = navigation "tab-list" items ["onClose", cb 4.; "onReorder", cb 5.] in
  let action = obj ["icon", str "plus"; "label", str "New"; "onPress", cb 6.] in
  let group actions = navigation "tab-list" [||]
    ["heading", str "Tabs"; "headingActions", Json.Array actions] in
  (match Plugin_ui.decode (group [|action|]) with
   | Ok node when Plugin_ui.callbacks node = [3; 6] -> incr pass_count
   | _ -> failwith "heading actions must be registered with the broker");
  check_decode "heading actions require a heading"
    (navigation "tab-list" [||] ["headingActions", Json.Array [|action|]]) false;
  check_decode "heading actions require a callback"
    (group [|obj ["icon", str "plus"; "label", str "New"]|]) false;
  check_decode "heading action limit" (group (Array.make 4 action)) false;
  check_decode "dock shortcuts" (navigation "shortcut-dock" [|item "x"|] []) true;
  check_decode "dock rejects tab actions" (navigation "shortcut-dock" [||] ["onClose", cb 2.]) false;
  check_decode "tab identity independent of label" (tabs [|item "x"; item "y"|]) true;
  check_decode "duplicate tab identity" (tabs [|item "x"; item "x"|]) false;
  check_decode "invalid item id" (tabs [|item ""|]) false;
  check_decode "tab items respect the tree budget"
    (tabs (Array.init 513 (fun i -> item (string_of_int i)))) false;
  check_decode "tab items reject arbitrary styles"
    (tabs [|obj ["id", str "x"; "label", str "X"; "style", str "color"]|]) false;
  check_decode "tab list rejects raw actions"
    (navigation "tab-list" [||] ["onReorder", str "action"]) false;
  (match Plugin_ui.decode (tabs [|item "one"|]) with
   | Ok node when Plugin_ui.callbacks node = [3; 4; 5] -> incr pass_count
   | _ -> failwith "tab actions must be registered with the broker");
  check_decode "text-input change required"
    (obj ["type", str "text-input"]) false;
  check_decode "text-input full"
    (obj ["type", str "text-input"; "value", str "v"; "onChange", cb 3.; "onSubmit", cb 4.]) true;
  check_decode "progress bounds"
    (obj ["type", str "progress"; "value", num 1.5]) false;
  check_decode "progress valid"
    (obj ["type", str "progress"; "value", num 0.5]) true;
  check_decode "block embed valid"
    (obj ["type", str "block"; "uuid", str "00000000-0000-0000-0000-000000000099"]) true;
  check_decode "block embed read-only"
    (obj ["type", str "block"; "uuid", str "00000000-0000-0000-0000-000000000099";
       "editable", Json.Bool false]) true;
  check_decode "block embed missing uuid"
    (obj ["type", str "block"]) false;
  check_decode "block embed malformed uuid"
    (obj ["type", str "block"; "uuid", str "not-a-uuid"]) false;
  check_decode "block embed unknown key"
    (obj ["type", str "block"; "uuid", str "00000000-0000-0000-0000-000000000099";
       "html", str "evil"]) false;
  let input kind multiline = obj ["type", str kind; "onChange", cb 1.; "multiline", multiline] in
  check_decode "multiline" (input "text-input" (Json.Bool true)) true;
  check_decode "invalid multiline" (input "text-input" (num 1.)) false;
  check_decode "single-line search only" (input "search-field" (Json.Bool true)) false;
  let transcript orientation token = obj ["type", str "scroll"; "orientation", str orientation;
    "anchor", str "end"; "resetToken", num token; "child", obj ["type", str "divider"]] in
  check_decode "end-pinned transcript" (transcript "vertical" 0.) true;
  check_decode "no horizontal transcript" (transcript "horizontal" 1.) false;
  check_decode "anchor required"
    (obj ["type", str "scroll"; "resetToken", num 1.; "child", obj ["type", str "divider"]]) false;
  check_decode "invalid token" (transcript "vertical" 0.5) false;
  check_decode "scroll child"
    (obj ["type", str "scroll"; "child", obj ["type", str "text"; "content", str "x"]]) true;
  check_decode "spacer px"
    (obj ["type", str "spacer"; "size", num 12.]) true;
  check_decode "canvas empty"
    (obj ["type", str "canvas"; "children", Json.Array [||]]) true;
  check_decode "canvas missing children"
    (obj ["type", str "canvas"]) false;
  check_decode "canvas positioned node"
    (obj ["type", str "canvas"; "children", Json.Array [|
       positioned "root" 10.5 20.
         (obj ["type", str "text"; "content", str "root"])
     |]]) true;
  check_decode "canvas positioned block embed"
    (obj ["type", str "canvas"; "children", Json.Array [|
       positioned "block" 0. 0.
         (obj ["type", str "block"; "uuid", str "00000000-0000-0000-0000-000000000099"])
     |]]) true;
  check_decode "canvas positioned measure flag"
    (obj ["type", str "canvas"; "children", Json.Array [|
       positioned_measure "root" 0. 0. true
         (obj ["type", str "text"; "content", str "root"])
     |]]) true;
  check_decode "canvas positioned rejects non-boolean measure"
    (obj ["type", str "canvas"; "children", Json.Array [|
       obj ["type", str "node"; "key", str "root"; "x", num 0.; "y", num 0.;
         "measure", str "yes"; "child", obj ["type", str "text"; "content", str "root"]]
     |]]) false;
  check_decode "canvas path with line and cubic"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_path "edge" [| move 0. 0.; line 100. 40.; cubic 120. 40. 140. 80. 160. 80. |]
     |]]) true;
  check_decode "canvas path with close command"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_path "poly" [| move 0. 0.; line 100. 0.; line 50. 80.; close_cmd |]
     |]]) true;
  check_decode "canvas path rejects close with extra keys"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_path "poly" [| move 0. 0.; obj ["type", str "close"; "x", num 1.] |]
     |]]) false;
  check_decode "canvas layer with all four shape kinds"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "graph" [|
         shape_circle 10. 20. 8. ["fill", str "#112233"; "stroke", str "accent"; "strokeWidth", num 2.];
         shape_circle 40. 20. 5. ["stroke", str "#445566"];
         shape_rect 0. 0. 80. 40. ["fill", str "surface-raised"];
         shape_rect 90. 10. 60. 30. ["radius", num 6.; "fill", str "#ffffff"; "stroke", str "#000000"; "strokeWidth", num 1.5];
         shape_line 10. 20. 90. 10. ["stroke", str "#667788"; "strokeWidth", num 1.25];
         shape_line 0. 0. 50. 50. ["stroke", str "border"];
         shape_path [| move 0. 0.; line 20. 10.; cubic 25. 15. 30. 5. 40. 0.; close_cmd |]
           ["fill", str "#223344"; "stroke", str "#556677"; "strokeWidth", num 2.];
         shape_path [| move 5. 5.; line 15. 25. |] ["stroke", str "#8899aa"];
       |]
     |]]) true;
  check_decode "canvas layer with explicit origin and empty shapes"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer ~x:(-12.5) ~y:48. "empty" [||]
     |]]) true;
  check_decode "canvas layer defaults origin to zero"
    (match Plugin_ui.decode
       (obj ["type", str "canvas"; "children", Json.Array [|
          canvas_layer "default-origin" [| shape_line 0. 0. 10. 10. ["stroke", str "#112233"] |]
        |]]) with
     | Ok (Plugin_ui.Canvas { children = [| Plugin_ui.Canvas_layer { key = "default-origin"; x = 0.; y = 0.; shapes } |]; _ })
       when Array.length shapes = 1 ->
         obj ["type", str "divider"]
     | _ -> failwith "canvas layer default origin mismatch") true;
  check_decode "canvas layer rejects missing fill and stroke on circle"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_circle 0. 0. 10. [] |]
     |]]) false;
  check_decode "canvas layer rejects missing fill and stroke on rect"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_rect 0. 0. 20. 10. [] |]
     |]]) false;
  check_decode "canvas layer rejects missing fill and stroke on path"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_path [| move 0. 0.; line 10. 10. |] [] |]
     |]]) false;
  check_decode "canvas layer rejects zero circle radius"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_circle 0. 0. 0. ["fill", str "#112233"] |]
     |]]) false;
  check_decode "canvas layer rejects negative circle radius"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_circle 0. 0. (-5.) ["fill", str "#112233"] |]
     |]]) false;
  check_decode "canvas layer rejects out-of-range coordinates"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_circle 1000001. 0. 5. ["fill", str "#112233"] |]
     |]]) false;
  check_decode "canvas layer rejects zero rect width"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_rect 0. 0. 0. 10. ["fill", str "#112233"] |]
     |]]) false;
  check_decode "canvas layer rejects negative rect radius"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_rect 0. 0. 20. 10. ["radius", num (-1.); "fill", str "#112233"] |]
     |]]) false;
  check_decode "canvas layer rejects line missing stroke"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_line 0. 0. 10. 10. [] |]
     |]]) false;
  check_decode "canvas layer rejects invalid shape color"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_circle 0. 0. 5. ["fill", str "red;evil"] |]
     |]]) false;
  check_decode "canvas layer rejects zero stroke width"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_line 0. 0. 10. 10. ["stroke", str "#112233"; "strokeWidth", num 0.] |]
     |]]) false;
  check_decode "canvas layer rejects excessive stroke width"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_line 0. 0. 10. 10. ["stroke", str "#112233"; "strokeWidth", num 65.] |]
     |]]) false;
  check_decode "canvas layer rejects unknown shape type"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| obj ["type", str "ellipse"; "cx", num 0.; "cy", num 0.; "r", num 5.; "fill", str "#112233"] |]
     |]]) false;
  check_decode "canvas layer rejects unknown shape key"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_circle 0. 0. 5. ["fill", str "#112233"; "evil", str "1"] |]
     |]]) false;
  check_decode "canvas layer rejects unknown layer key"
    (obj ["type", str "canvas"; "children", Json.Array [|
       obj ["type", str "layer"; "key", str "bad"; "shapes", Json.Array [||]; "html", str "evil"]
     |]]) false;
  check_decode "canvas layer rejects duplicate key with node and path"
    (obj ["type", str "canvas"; "children", Json.Array [|
       positioned "dup" 0. 0. (obj ["type", str "text"; "content", str "a"]);
       canvas_layer "dup" [||]
     |]]) false;
  check_decode "canvas layer rejects duplicate key with path"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_path "dup" [| move 0. 0.; line 1. 1. |];
       canvas_layer "dup" [||]
     |]]) false;
  check_decode "canvas layer rejects path without initial move"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "bad" [| shape_path [| line 10. 10. |] ["stroke", str "#112233"] |]
     |]]) false;
  (* large batched graph: 1,000 circles + 2,000 edges across layers exceeds
     max_children (512) per layer if treated as UI children, but decodes
     cleanly under the dedicated paint-layer budget *)
  check_decode "canvas layer accepts 1000 circles and 2000 edges across layers"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "edges"
         (Array.init 2000 (fun i ->
            let f = float_of_int i in
            shape_line f 0. (f +. 20.) 40. ["stroke", str "#334455"; "strokeWidth", num 1.]));
       canvas_layer "nodes"
         (Array.init 1000 (fun i ->
            let f = float_of_int i in
            shape_circle f 20. 6. ["fill", str "#445566"]));
     |]]) true;
  check_decode "canvas layer rejects more than 2048 shapes in one layer"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "too-many"
         (Array.init 2049 (fun i ->
            shape_circle (float_of_int i) 0. 4. ["fill", str "#112233"]))
     |]]) false;
  check_decode "canvas layers enforce tree-wide paint shape budget"
    (obj ["type", str "canvas"; "children",
      Json.Array
        (Array.init 5 (fun layer_idx ->
           canvas_layer ("l" ^ string_of_int layer_idx)
             (Array.init 2000 (fun i ->
                shape_circle (float_of_int i) 0. 4. ["fill", str "#112233"]))))]) false;
  check_decode "canvas layers enforce tree-wide paint command budget"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_layer "heavy-paths"
         (Array.init 200 (fun _ ->
            shape_path
              (Array.init 100 (fun j -> if j = 0 then move 0. 0. else line (float_of_int j) 1.))
              ["stroke", str "#112233"]))
     |]]) false;
  check_decode "canvas path requires initial move"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_path "edge" [| line 100. 40. |]
     |]]) false;
  check_decode "canvas path rejects unknown command"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_path "edge" [| obj ["type", str "quadratic"; "x", num 1.; "y", num 2.] |]
     |]]) false;
  check_decode "canvas path rejects incomplete cubic"
    (obj ["type", str "canvas"; "children", Json.Array [|
       canvas_path "edge" [| move 0. 0.; obj ["type", str "cubic"; "x1", num 1.; "y1", num 2.] |]
     |]]) false;
  check_decode "canvas positioned rejects out-of-range x"
    (obj ["type", str "canvas"; "children", Json.Array [|
       positioned "root" 10000001. 0.
         (obj ["type", str "text"; "content", str "root"])
     |]]) false;
  check_decode "canvas positioned rejects empty key"
    (obj ["type", str "canvas"; "children", Json.Array [|
       positioned "" 0. 0.
         (obj ["type", str "text"; "content", str "root"])
     |]]) false;
  check_decode "canvas rejects duplicate child keys"
    (obj ["type", str "canvas"; "children", Json.Array [|
       positioned "same" 0. 0. (obj ["type", str "text"; "content", str "a"]);
       positioned "same" 10. 0. (obj ["type", str "text"; "content", str "b"])
     |]]) false;
  check_decode "canvas path rejects bad stroke color"
    (obj ["type", str "canvas"; "children", Json.Array [|
       obj ["type", str "path"; "key", str "edge"; "x", num 0.; "y", num 0.;
         "commands", Json.Array [| move 0. 0.; line 1. 1. |];
         "stroke", str "red;evil"; "strokeWidth", num 2.]
     |]]) false;
  check_decode "canvas path rejects zero stroke width"
    (obj ["type", str "canvas"; "children", Json.Array [|
       obj ["type", str "path"; "key", str "edge"; "x", num 0.; "y", num 0.;
         "commands", Json.Array [| move 0. 0.; line 1. 1. |];
         "stroke", str "#334455"; "strokeWidth", num 0.]
     |]]) false;
  check_decode "canvas viewport callback valid"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "onViewport", cb 7.]) true;
  check_decode "canvas viewport malformed callback"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "onViewport", str "hack"]) false;
  check_decode "canvas wheel callback valid"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "onWheel", cb 10.]) true;
  check_decode "canvas wheel malformed callback"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "onWheel", str "hack"]) false;
  check_decode "canvas measure callback valid"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "onMeasure", cb 9.]) true;
  check_decode "canvas measure malformed callback"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "onMeasure", str "hack"]) false;
  check_decode "canvas panEnabled false valid"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "panEnabled", Json.Bool false]) true;
  check_decode "canvas rejects non-boolean panEnabled"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "panEnabled", num 0.]) false;
  check_decode "canvas input props valid"
    (obj ["type", str "canvas"; "children", Json.Array [||];
       "background", str "surface"; "offsetX", num 12.5; "offsetY", num (-4.);
       "scale", num 1.25; "onPointer", cb 6.]) true;
  check_decode "canvas rejects zero scale"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "scale", num 0.]) false;
  check_decode "canvas pointer malformed callback"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "onPointer", str "hack"]) false;
  check_decode "container background valid"
    (obj ["type", str "column"; "background", str "#223344"; "children", Json.Array [||]]) true;
  check_decode "container background invalid"
    (obj ["type", str "row"; "background", str "red;evil"; "children", Json.Array [||]]) false;
  check_decode "canvas unknown key rejected"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "html", str "evil"]) false;
  check_decode "text typography line height and weight"
    (obj ["type", str "text"; "content", str "x"; "size", num 16.; "weight", num 300.; "lineHeight", num 20.]) true;
  check_decode "circle valid"
    (obj ["type", str "circle"; "diameter", num 16.; "fill", str "#ffffff"; "stroke", str "#334455"; "strokeWidth", num 1.5]) true;
  check_decode "circle bad fill rejected"
    (obj ["type", str "circle"; "diameter", num 16.; "fill", str "red;evil"]) false;
  check_decode "slider normalized valid"
    (obj ["type", str "slider"; "value", num 0.5; "label", str "width"; "onChange", cb 12.]) true;
  check_decode "slider out of range rejected"
    (obj ["type", str "slider"; "value", num 1.5; "label", str "width"; "onChange", cb 12.]) false;
  check_decode "overlay with aligned child valid"
    (obj ["type", str "overlay"; "alignment", str "center"; "children", Json.Array [|
       obj ["type", str "text"; "content", str "base"];
       obj ["type", str "align"; "alignment", str "bottom-trailing";
         "child", obj ["type", str "text"; "content", str "floating"]];
     |]]) true;
  check_decode "overlay empty rejected"
    (obj ["type", str "overlay"; "children", Json.Array [||]]) false;
  check_decode "hoverable valid"
    (obj ["type", str "hoverable"; "opacity", num 0.5; "onHover", cb 13.;
       "child", obj ["type", str "text"; "content", str "x"]]) true;
  check_decode "hoverable opacity rejected"
    (obj ["type", str "hoverable"; "opacity", num 2.; "onHover", cb 13.;
       "child", obj ["type", str "text"; "content", str "x"]]) false;
  check_decode "generic rich text flow"
    (obj ["type", str "rich-text"; "runs", Json.Array [|
       obj ["kind", str "text"; "text", str "plain "; "bold", Json.Bool true];
       obj ["kind", str "link"; "text", str "Page"; "target", obj ["kind", str "page"; "name", str "Page"]];
       obj ["kind", str "image"; "url", str "asset:one.png"; "alt", str "one"];
     |]]) true;
  check_decode "rich text highlighted run"
    (obj ["type", str "rich-text"; "runs", Json.Array [|
       obj ["kind", str "text"; "text", str "tag"; "background", str "#fff8c5"];
     |]]) true;
  check_decode "rich text invalid highlight rejected"
    (obj ["type", str "rich-text"; "runs", Json.Array [|
       obj ["kind", str "text"; "text", str "tag"; "background", str "yellow;evil"];
     |]]) false;
  check_decode "video media valid"
    (obj ["type", str "media"; "kind", str "video"; "url", str "https://example.com/a.mp4";
       "width", num 376.; "height", num 196.]) true;
  check_decode "audio media valid"
    (obj ["type", str "media"; "kind", str "audio"; "url", str "https://example.com/a.mp3"]) true;
  check_decode "media kind rejected"
    (obj ["type", str "media"; "kind", str "iframe"; "url", str "https://example.com/a.mp4"]) false;
  check_decode "media javascript url rejected"
    (obj ["type", str "media"; "kind", str "video"; "url", str "javascript:alert(1)"]) false;
  check_decode "media fractional dimension rejected"
    (obj ["type", str "media"; "kind", str "video"; "url", str "https://example.com/a.mp4"; "width", num 1.5]) false;
  check_decode "kanban-specific rich text name rejected"
    (obj ["type", str "kanban-rich-text"; "runs", Json.Array [||]]) false;
  check_decode "canvas pencil cursor valid"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "cursor", str "pencil"]) true;
  check_decode "canvas rejects unknown cursor"
    (obj ["type", str "canvas"; "children", Json.Array [||]; "cursor", str "crosshair"]) false;
  check_decode "row layout props valid"
    (obj ["type", str "row"; "paddingHorizontal", num 24.; "paddingVertical", num 8.;
       "main", str "center"; "widthViewport", num 1.; "heightViewport", num 0.5;
       "flexWrap", Json.Bool true; "children", Json.Array [||]]) true;
  check_decode "column layout props valid"
    (obj ["type", str "column"; "paddingHorizontal", num 24.; "paddingVertical", num 8.;
       "main", str "space-between"; "widthViewport", num 0.5; "heightViewport", num 1.;
       "children", Json.Array [||]]) true;
  check_decode "row rejects invalid main alignment"
    (obj ["type", str "row"; "main", str "middle"; "children", Json.Array [||]]) false;
  check_decode "row rejects fractional horizontal padding"
    (obj ["type", str "row"; "paddingHorizontal", num 1.5; "children", Json.Array [||]]) false;
  check_decode "column rejects zero viewport width"
    (obj ["type", str "column"; "widthViewport", num 0.; "children", Json.Array [||]]) false;
  check_decode "row rejects non-boolean flexWrap"
    (obj ["type", str "row"; "flexWrap", str "yes"; "children", Json.Array [||]]) false;
  check_decode "column rejects row-only flexWrap"
    (obj ["type", str "column"; "flexWrap", Json.Bool true; "children", Json.Array [||]]) false;
  check_decode "row shrink valid"
    (obj ["type", str "row"; "shrink", num 0.; "children", Json.Array [||]]) true;
  check_decode "row shrink negative rejected"
    (obj ["type", str "row"; "shrink", num (-1.); "children", Json.Array [||]]) false;
  (* Declarative host-managed hover/pressed styling & cursor on column/row *)
  let check_error name json expected_err =
    match Plugin_ui.decode json with
    | Error error when Plugin_ui.error_name error = expected_err ->
        incr pass_count; Printf.printf "PASS %s (%s)\n%!" name expected_err
    | Error error ->
        failwith (name ^ ": expected " ^ expected_err ^ ", got " ^ Plugin_ui.error_name error)
    | Ok _ -> failwith (name ^ ": decode should have failed with " ^ expected_err)
  in
  let stack_with kind extra =
    obj (("type", str kind) :: ("children", Json.Array [||]) :: extra)
  in
  (match Plugin_ui.decode
     (stack_with "column"
        [ "hoverBackground", str "accent"
        ; "hoverBorderColor", str "#112233aa"
        ; "hoverOpacity", num 0.85
        ; "pressedBackground", str "#223344"
        ; "pressedOpacity", num 0.6
        ; "cursor", str "pointer" ]) with
   | Ok (Plugin_ui.Column c)
     when c.hover_background = Some "accent"
       && c.hover_border_color = Some "#112233aa"
       && c.hover_opacity = Some 0.85
       && c.pressed_background = Some "#223344"
       && c.pressed_opacity = Some 0.6
       && c.cursor = Some `pointer ->
       incr pass_count; Printf.printf "PASS column hover/pressed/cursor decoded\n%!"
   | Ok _ -> failwith "column hover/pressed/cursor decoded: unexpected fields"
   | Error error -> failwith ("column hover/pressed/cursor decoded: " ^ Plugin_ui.error_name error));
  (match Plugin_ui.decode
     (stack_with "row"
        [ "hoverBackground", str "#abcdef"
        ; "hoverBorderColor", str "border"
        ; "hoverOpacity", num 0.
        ; "pressedBackground", str "secondary"
        ; "pressedOpacity", num 1.
        ; "cursor", str "text" ]) with
   | Ok (Plugin_ui.Row r)
     when r.hover_background = Some "#abcdef"
       && r.hover_border_color = Some "border"
       && r.hover_opacity = Some 0.
       && r.pressed_background = Some "secondary"
       && r.pressed_opacity = Some 1.
       && r.cursor = Some `text ->
       incr pass_count; Printf.printf "PASS row hover/pressed/cursor decoded\n%!"
   | Ok _ -> failwith "row hover/pressed/cursor decoded: unexpected fields"
   | Error error -> failwith ("row hover/pressed/cursor decoded: " ^ Plugin_ui.error_name error));
  List.iter (fun kind ->
    List.iter (fun cursor ->
      check_decode (kind ^ " cursor " ^ cursor)
        (stack_with kind ["cursor", str cursor]) true)
      ["default"; "pointer"; "text"];
    List.iter (fun field ->
      check_error (kind ^ " " ^ field ^ " rejects bad hex")
        (stack_with kind [field, str "#fff"]) "ui:invalid-color";
      check_error (kind ^ " " ^ field ^ " rejects css injection")
        (stack_with kind [field, str "red;evil"]) "ui:invalid-color";
      check_error (kind ^ " " ^ field ^ " rejects empty string")
        (stack_with kind [field, str ""]) "ui:invalid-color";
      check_error (kind ^ " " ^ field ^ " rejects non-string")
        (stack_with kind [field, num 1.]) ("ui:invalid-" ^ field))
      ["hoverBackground"; "hoverBorderColor"; "pressedBackground"];
    List.iter (fun field ->
      check_decode (kind ^ " " ^ field ^ " accepts 0")
        (stack_with kind [field, num 0.]) true;
      check_decode (kind ^ " " ^ field ^ " accepts 1")
        (stack_with kind [field, num 1.]) true;
      check_error (kind ^ " " ^ field ^ " rejects negative")
        (stack_with kind [field, num (-0.01)]) ("ui:invalid-" ^ field);
      check_error (kind ^ " " ^ field ^ " rejects above 1")
        (stack_with kind [field, num 1.01]) ("ui:invalid-" ^ field);
      check_error (kind ^ " " ^ field ^ " rejects nan")
        (stack_with kind [field, num nan]) ("ui:invalid-" ^ field);
      check_error (kind ^ " " ^ field ^ " rejects infinity")
        (stack_with kind [field, num infinity]) ("ui:invalid-" ^ field);
      check_error (kind ^ " " ^ field ^ " rejects non-number")
        (stack_with kind [field, str "0.5"]) ("ui:invalid-" ^ field))
      ["hoverOpacity"; "pressedOpacity"];
    List.iter (fun bad ->
      check_error (kind ^ " cursor rejects " ^ bad)
        (stack_with kind ["cursor", str bad]) "ui:invalid-cursor")
      [""; "pencil"; "grab"; "auto"; "POINTER"];
    check_error (kind ^ " cursor rejects non-string")
      (stack_with kind ["cursor", num 1.]) "ui:invalid-cursor";
    check_error (kind ^ " rejects unknown hoverShadow key")
      (stack_with kind ["hoverShadow", str "0 1px 2px black"]) "ui:unknown-keys";
    check_error (kind ^ " rejects unknown pressedBorderColor key")
      (stack_with kind ["pressedBorderColor", str "#112233"]) "ui:unknown-keys")
    ["column"; "row"];
  check_decode "column flex sizing and cross stretch valid"
    (obj ["type", str "column"; "cross", str "stretch";
       "minWidth", num 0.; "minHeight", num 40.; "maxHeight", num 4096.;
       "grow", num 1.5; "flexBasis", num 0.; "children", Json.Array [||]]) true;
  check_decode "row flex sizing and cross stretch valid"
    (obj ["type", str "row"; "cross", str "stretch";
       "minWidth", num 4096.; "minHeight", num 0.; "maxHeight", num 0.;
       "grow", num 16.; "flexBasis", num 240.; "children", Json.Array [||]]) true;
  check_decode "column rejects invalid cross alignment"
    (obj ["type", str "column"; "cross", str "baseline"; "children", Json.Array [||]]) false;
  check_decode "row rejects non-string cross alignment"
    (obj ["type", str "row"; "cross", num 1.; "children", Json.Array [||]]) false;
  check_decode "column rejects negative minWidth"
    (obj ["type", str "column"; "minWidth", num (-1.); "children", Json.Array [||]]) false;
  check_decode "column rejects fractional minHeight"
    (obj ["type", str "column"; "minHeight", num 1.5; "children", Json.Array [||]]) false;
  check_decode "column rejects oversized maxHeight"
    (obj ["type", str "column"; "maxHeight", num 4097.; "children", Json.Array [||]]) false;
  check_decode "row rejects oversized flexBasis"
    (obj ["type", str "row"; "flexBasis", num 4097.; "children", Json.Array [||]]) false;
  check_decode "row rejects negative grow"
    (obj ["type", str "row"; "grow", num (-0.1); "children", Json.Array [||]]) false;
  check_decode "column rejects excessive grow"
    (obj ["type", str "column"; "grow", num 16.5; "children", Json.Array [||]]) false;
  check_decode "grid layout props valid"
    (obj ["type", str "grid"; "columns", num 3.; "cross", str "stretch";
       "minWidth", num 0.; "minHeight", num 120.; "grow", num 1.;
       "children", Json.Array [||]]) true;
  check_decode "grid rejects invalid cross alignment"
    (obj ["type", str "grid"; "columns", num 2.; "cross", str "baseline"; "children", Json.Array [||]]) false;
  check_decode "grid rejects negative minWidth"
    (obj ["type", str "grid"; "columns", num 2.; "minWidth", num (-1.); "children", Json.Array [||]]) false;
  check_decode "grid rejects oversized minHeight"
    (obj ["type", str "grid"; "columns", num 2.; "minHeight", num 4097.; "children", Json.Array [||]]) false;
  check_decode "grid rejects excessive grow"
    (obj ["type", str "grid"; "columns", num 2.; "grow", num 17.; "children", Json.Array [||]]) false;
  check_decode "grid rejects unknown stack flexBasis"
    (obj ["type", str "grid"; "columns", num 2.; "flexBasis", num 100.; "children", Json.Array [||]]) false;
  check_decode "text rich typography props valid"
    (obj ["type", str "text"; "content", str "done";
       "strikethrough", Json.Bool true; "maxLines", num 2.;
       "whiteSpace", str "pre-wrap"; "ellipsis", Json.Bool true]) true;
  check_decode "text whiteSpace normal and nowrap valid"
    (obj ["type", str "row"; "children", Json.Array [|
       obj ["type", str "text"; "content", str "a"; "whiteSpace", str "normal"; "maxLines", num 1.];
       obj ["type", str "text"; "content", str "b"; "whiteSpace", str "nowrap"; "maxLines", num 64.];
     |]]) true;
  check_decode "text rejects non-boolean strikethrough"
    (obj ["type", str "text"; "content", str "x"; "strikethrough", str "yes"]) false;
  check_decode "text rejects non-boolean ellipsis"
    (obj ["type", str "text"; "content", str "x"; "ellipsis", num 1.]) false;
  check_decode "text rejects zero maxLines"
    (obj ["type", str "text"; "content", str "x"; "maxLines", num 0.]) false;
  check_decode "text rejects excessive maxLines"
    (obj ["type", str "text"; "content", str "x"; "maxLines", num 65.]) false;
  check_decode "text rejects fractional maxLines"
    (obj ["type", str "text"; "content", str "x"; "maxLines", num 1.5]) false;
  check_decode "text rejects invalid whiteSpace"
    (obj ["type", str "text"; "content", str "x"; "whiteSpace", str "pre-line"]) false;
  check_decode "rich text strikethrough run valid"
    (obj ["type", str "rich-text"; "runs", Json.Array [|
       obj ["kind", str "text"; "text", str "done"; "bold", Json.Bool true;
            "italic", Json.Bool true; "strikethrough", Json.Bool true];
     |]]) true;
  check_decode "rich text rejects non-boolean strikethrough"
    (obj ["type", str "rich-text"; "runs", Json.Array [|
       obj ["kind", str "text"; "text", str "done"; "strikethrough", str "yes"];
     |]]) false;
  check_decode "horizontal scroll valid"
    (obj ["type", str "scroll"; "orientation", str "horizontal";
       "child", obj ["type", str "text"; "content", str "x"]]) true;
  check_decode "scroll orientation rejected"
    (obj ["type", str "scroll"; "orientation", str "diagonal";
       "child", obj ["type", str "text"; "content", str "x"]]) false;
  check_decode "generic drop target"
    (obj ["type", str "drop-target"; "key", str "target"; "group", str "group";
       "child", obj ["type", str "text"; "content", str "x"]]) true;
  check_decode "drop target rejects empty key"
    (obj ["type", str "drop-target"; "key", str ""; "group", str "group";
       "child", obj ["type", str "text"; "content", str "x"]]) false;
  check_decode "generic drag source"
    (obj ["type", str "drag-source"; "key", str "item"; "group", str "group";
       "activationDelayMs", num 100.; "activationTolerancePx", num 5.;
       "child", obj ["type", str "text"; "content", str "x"];
       "onDragStart", cb 21.; "onDragOver", cb 22.; "onDrop", cb 23.; "onDragCancel", cb 24.]) true;
  check_decode "drag source rejects malformed callback"
    (obj ["type", str "drag-source"; "key", str "item"; "group", str "group";
       "child", obj ["type", str "text"; "content", str "x"]; "onDrop", str "hack"]) false;
  check_decode "drag source rejects excessive activation delay"
    (obj ["type", str "drag-source"; "key", str "item"; "group", str "group";
       "activationDelayMs", num 1001.;
       "child", obj ["type", str "text"; "content", str "x"]]) false;
  (* depth cap: exact max_depth (64) succeeds while 65 and deeper fail *)
  (let rec nest depth acc =
     if depth = 0 then obj ["type", str "text"; "content", str "leaf"]
     else obj ["type", str "column"; "children", Json.Array [| nest (depth - 1) acc |]]
   in
   let depth_64 = nest 64 0 in
   check_decode "exact max_depth 64 accepted" depth_64 true;
   check_decode "depth 65 rejected" (nest 65 0) false;
   check_decode "depth cap enforced" (nest 100 0) false;
   (match Plugin_protocol.decode_request ~operation:37 (Json.Array [| str "board"; depth_64 |]) with
    | Ok (Plugin_protocol.Set_ui_tree ("board", tree)) when Result.is_ok (Plugin_ui.decode tree) ->
        incr pass_count; Printf.printf "PASS setUiTree protocol decode passes depth-64 UI tree\n%!"
    | _ -> failwith "setUiTree protocol decode rejected depth-64 UI tree");
   (match Plugin_protocol.decode_request ~operation:37 (Json.Array [| str "bad/key"; depth_64 |]) with
    | Error Plugin_protocol.Invalid_request ->
        incr pass_count; Printf.printf "PASS setUiTree protocol decode rejects invalid surface key\n%!"
    | _ -> failwith "setUiTree protocol decode accepted invalid surface key");
   (match Plugin_protocol.decode_request ~operation:37 (Json.Array [| str "board"; nest 130 0 |]) with
    | Error Plugin_protocol.Resource_limit ->
        incr pass_count; Printf.printf "PASS setUiTree protocol decode rejects >256 JSON depth\n%!"
    | _ -> failwith "setUiTree protocol decode accepted >256 JSON depth");
   (match Plugin_protocol.decode_request ~operation:37
            (Json.Array [| str "board"; obj ["type", str "text"; "content", str "x"; "size", num Float.nan] |]) with
    | Error Plugin_protocol.Invalid_request ->
        incr pass_count; Printf.printf "PASS setUiTree protocol decode rejects non-finite float\n%!"
    | _ -> failwith "setUiTree protocol decode accepted non-finite float");
   (match Plugin_protocol.decode_request ~operation:37
            (Json.Array [| str "board"; obj ["type", str "text"; "content", str "a"; "content", str "b"] |]) with
    | Error Plugin_protocol.Invalid_request ->
        incr pass_count; Printf.printf "PASS setUiTree protocol decode rejects duplicate keys\n%!"
    | _ -> failwith "setUiTree protocol decode accepted duplicate keys"));
  (* width cap: more children than max_children *)
  check_decode "children cap enforced"
    (obj ["type", str "column"; "children",
      Json.Array (Array.make 600 (obj ["type", str "divider"]))]) false;
  (match Plugin_ui.decode
     (obj ["type", str "canvas"; "onViewport", cb 7.; "onMeasure", cb 9.; "children", Json.Array [|
        positioned "button" 0. 0.
          (obj ["type", str "button"; "label", str "go"; "onPress", cb 8.])
      |]]) with
   | Ok tree when Plugin_ui.callbacks tree = [7; 9; 8] ->
       incr pass_count; Printf.printf "PASS canvas callbacks enumerated\n%!"
   | Ok tree ->
       failwith ("canvas callbacks enumerated: unexpected slots "
                 ^ string_of_int (List.length (Plugin_ui.callbacks tree)))
   | Error error ->
       failwith ("canvas callbacks enumerated: " ^ Plugin_ui.error_name error));
  (match Plugin_ui.decode
     (obj ["type", str "drag-source"; "key", str "item"; "group", str "group";
        "child", obj ["type", str "button"; "label", str "go"; "onPress", cb 8.];
        "onDragStart", cb 21.; "onDragOver", cb 22.; "onDrop", cb 23.; "onDragCancel", cb 24.]) with
   | Ok tree when Plugin_ui.callbacks tree = [21; 22; 23; 24; 8] ->
       incr pass_count; Printf.printf "PASS drag callbacks enumerated\n%!"
   | Ok tree ->
       failwith ("drag callbacks enumerated: unexpected slots "
                 ^ string_of_int (List.length (Plugin_ui.callbacks tree)))
   | Error error ->
       failwith ("drag callbacks enumerated: " ^ Plugin_ui.error_name error));
  check_decode "column with onPress and onContextMenu"
    (obj ["type", str "column"; "onPress", cb 31.; "onContextMenu", cb 32.;
       "children", Json.Array [| obj ["type", str "text"; "content", str "card"] |]]) true;
  check_decode "row with onPress and onContextMenu"
    (obj ["type", str "row"; "onPress", cb 33.; "onContextMenu", cb 34.;
       "children", Json.Array [| obj ["type", str "text"; "content", str "item"] |]]) true;
  check_decode "column rejects malformed onPress"
    (obj ["type", str "column"; "onPress", str "hack"; "children", Json.Array [||]]) false;
  check_decode "column rejects zero-slot onContextMenu"
    (obj ["type", str "column"; "onContextMenu", cb 0.; "children", Json.Array [||]]) false;
  check_decode "row rejects malformed onContextMenu"
    (obj ["type", str "row"; "onContextMenu", num 5.; "children", Json.Array [||]]) false;
  (match Plugin_ui.decode
     (obj ["type", str "column"; "onPress", cb 41.; "onContextMenu", cb 42.;
        "children", Json.Array [|
          obj ["type", str "row"; "onPress", cb 43.; "onContextMenu", cb 44.;
            "children", Json.Array [|
              obj ["type", str "button"; "label", str "go"; "onPress", cb 45.]
            |]]
        |]]) with
   | Ok tree when Plugin_ui.callbacks tree = [41; 42; 43; 44; 45] ->
       incr pass_count; Printf.printf "PASS container callbacks enumerated\n%!"
   | Ok tree ->
       failwith ("container callbacks enumerated: unexpected slots "
                 ^ string_of_int (List.length (Plugin_ui.callbacks tree)))
   | Error error ->
       failwith ("container callbacks enumerated: " ^ Plugin_ui.error_name error));


  (* date-picker contract validation *)
  let dp fields = obj (("type", str "date-picker") :: fields) in
  check_one "date-picker unset value" (dp ["onPick", cb 1.]) true;
  check_one "date-picker null value" (dp ["value", Json.Null; "onPick", cb 1.]) true;
  check_one "date-picker valid date" (dp ["value", str "2026-04-15"; "onPick", cb 1.]) true;
  check_one "date-picker min year boundary 1000-01-01" (dp ["value", str "1000-01-01"; "onPick", cb 1.]) true;
  check_one "date-picker max year boundary 9999-12-31" (dp ["value", str "9999-12-31"; "onPick", cb 1.]) true;
  check_one "date-picker year 0999 rejected" (dp ["value", str "0999-12-31"; "onPick", cb 1.]) false;
  check_one "date-picker year 10000 rejected" (dp ["value", str "10000-01-01"; "onPick", cb 1.]) false;
  check_one "date-picker leap day 2024" (dp ["value", str "2024-02-29"; "onPick", cb 1.]) true;
  check_one "date-picker century leap day 2000" (dp ["value", str "2000-02-29"; "onPick", cb 1.]) true;
  check_one "date-picker non-leap century 1900 rejected" (dp ["value", str "1900-02-29"; "onPick", cb 1.]) false;
  check_one "date-picker non-leap 2026-02-29 rejected" (dp ["value", str "2026-02-29"; "onPick", cb 1.]) false;
  check_one "date-picker feb 30 rejected" (dp ["value", str "2026-02-30"; "onPick", cb 1.]) false;
  check_one "date-picker apr 31 rejected" (dp ["value", str "2026-04-31"; "onPick", cb 1.]) false;
  check_one "date-picker month 13 rejected" (dp ["value", str "2026-13-01"; "onPick", cb 1.]) false;
  check_one "date-picker month 00 rejected" (dp ["value", str "2026-00-10"; "onPick", cb 1.]) false;
  check_one "date-picker day 00 rejected" (dp ["value", str "2026-04-00"; "onPick", cb 1.]) false;
  check_one "date-picker year 0000 rejected" (dp ["value", str "0000-01-01"; "onPick", cb 1.]) false;
  check_one "date-picker year 0099 rejected" (dp ["value", str "0099-01-01"; "onPick", cb 1.]) false;
  check_one "date-picker unpadded date rejected" (dp ["value", str "2026-4-5"; "onPick", cb 1.]) false;
  check_one "date-picker empty string rejected" (dp ["value", str ""; "onPick", cb 1.]) false;
  check_one "date-picker unicode suffix rejected" (dp ["value", str ("2026-04-15" ^ U.chinese); "onPick", cb 1.]) false;
  check_one "date-picker non-string value rejected" (dp ["value", num 20260415.; "onPick", cb 1.]) false;
  check_one "date-picker time rejected when includeTime false"
    (dp ["value", str "2026-04-15T09:30"; "onPick", cb 1.]) false;
  check_one "date-picker date accepted when includeTime true"
    (dp ["value", str "2026-04-15"; "includeTime", Json.Bool true; "onPick", cb 1.]) true;
  check_one "date-picker valid datetime 00:00"
    (dp ["value", str "2026-04-15T00:00"; "includeTime", Json.Bool true; "onPick", cb 1.]) true;
  check_one "date-picker valid datetime 23:59"
    (dp ["value", str "2026-04-15T23:59"; "includeTime", Json.Bool true; "onPick", cb 1.]) true;
  check_one "date-picker DST spring-forward wall-clock datetime accepted"
    (dp ["value", str "2027-03-14T02:30"; "includeTime", Json.Bool true; "onPick", cb 1.]) true;
  check_one "date-picker min/max boundary datetimes accepted"
    (dp ["value", str "1000-01-01T00:00"; "includeTime", Json.Bool true; "onPick", cb 1.]) true;
  check_one "date-picker max boundary datetime accepted"
    (dp ["value", str "9999-12-31T23:59"; "includeTime", Json.Bool true; "onPick", cb 1.]) true;
  check_one "date-picker year 0999 datetime rejected"
    (dp ["value", str "0999-12-31T23:59"; "includeTime", Json.Bool true; "onPick", cb 1.]) false;
  (match Plugin_ui.parse_date_picker_value ~include_time:true "2027-03-14T02:30" with
   | Some (2027, 3, 14, 2, 30) ->
       incr pass_count; Printf.printf "PASS date-picker civil parser retains DST gap fields\n%!"
   | _ -> failwith "date-picker civil parser failed on 2027-03-14T02:30");
  check_one "date-picker hour 24 rejected"
    (dp ["value", str "2026-04-15T24:00"; "includeTime", Json.Bool true; "onPick", cb 1.]) false;
  check_one "date-picker hour 25 rejected"
    (dp ["value", str "2026-04-15T25:00"; "includeTime", Json.Bool true; "onPick", cb 1.]) false;
  check_one "date-picker minute 60 rejected"
    (dp ["value", str "2026-04-15T12:60"; "includeTime", Json.Bool true; "onPick", cb 1.]) false;
  check_one "date-picker space separator rejected"
    (dp ["value", str "2026-04-15 12:30"; "includeTime", Json.Bool true; "onPick", cb 1.]) false;
  check_one "date-picker seconds rejected"
    (dp ["value", str "2026-04-15T12:30:00"; "includeTime", Json.Bool true; "onPick", cb 1.]) false;
  check_one "date-picker invalid date with valid time rejected"
    (dp ["value", str "2026-02-30T09:30"; "includeTime", Json.Bool true; "onPick", cb 1.]) false;
  check_one "date-picker non-boolean includeTime rejected"
    (dp ["includeTime", str "true"; "onPick", cb 1.]) false;
  check_one "date-picker missing onPick rejected"
    (dp ["value", str "2026-04-15"]) false;
  check_one "date-picker malformed onPick rejected"
    (dp ["onPick", str "hack"]) false;
  check_one "date-picker malformed onClear rejected"
    (dp ["onPick", cb 1.; "onClear", Json.Null]) false;
  check_one "date-picker unknown key rejected"
    (dp ["onPick", cb 1.; "extra", str "nope"]) false;
  (match Plugin_ui.decode (dp ["value", str "2026-02-30"; "onPick", cb 1.]) with
   | Error (Plugin_ui.Invalid_field "value") ->
       incr pass_count; Printf.printf "PASS date-picker invalid value error code\n%!"
   | Ok _ -> failwith "date-picker invalid value should have failed"
   | Error error -> failwith ("date-picker invalid value wrong error: " ^ Plugin_ui.error_name error));
  (match Plugin_ui.decode (dp ["onPick", cb 31.]) with
   | Ok tree when Plugin_ui.callbacks tree = [31] ->
       incr pass_count; Printf.printf "PASS date-picker callbacks without onClear\n%!"
   | Ok _ -> failwith "date-picker callbacks without onClear mismatch"
   | Error error -> failwith ("date-picker callbacks without onClear: " ^ Plugin_ui.error_name error));
  (match Plugin_ui.decode
     (dp ["value", str "2026-04-15T09:30"; "includeTime", Json.Bool true;
          "onPick", cb 31.; "onClear", cb 32.]) with
   | Ok (Plugin_ui.Date_picker { value = Some "2026-04-15T09:30"; include_time = true; on_pick = 31; on_clear = Some 32 } as tree)
     when Plugin_ui.callbacks tree = [31; 32] ->
       incr pass_count; Printf.printf "PASS date-picker decoded fields and callbacks\n%!"
   | Ok _ -> failwith "date-picker decoded fields mismatch"
   | Error error -> failwith ("date-picker decoded fields: " ^ Plugin_ui.error_name error));

  (* keyed node identity and sibling uniqueness *)
  check_decode "keyed text valid"
    (obj ["type", str "text"; "key", str "card-1"; "content", str "hello"]) true;
  check_decode "keyed column, row, grid, divider, block valid"
    (obj ["type", str "column"; "key", str "root"; "children", Json.Array [|
       obj ["type", str "row"; "key", str "r1"; "children", Json.Array [|
         obj ["type", str "text"; "key", str "t1"; "content", str "a"];
         obj ["type", str "divider"; "key", str "d1"];
       |]];
       obj ["type", str "grid"; "key", str "g1"; "columns", num 2.; "children", Json.Array [|
         obj ["type", str "block"; "key", str "b1"; "uuid", str "00000000-0000-0000-0000-000000000099"];
         obj ["type", str "spacer"; "key", str "s1"; "size", num 8.];
       |]];
     |]]) true;
  check_decode "keyed Unicode sibling key within 128 UTF-8 bytes"
    (obj ["type", str "column"; "children", Json.Array [|
       obj ["type", str "text"; "key", str (U.chinese ^ "-" ^ U.woman_technologist_medium); "content", str "u"];
       obj ["type", str "text"; "key", str U.hebrew; "content", str "h"];
     |]]) true;
  check_decode "mixed keyed and unkeyed siblings valid"
    (obj ["type", str "column"; "children", Json.Array [|
       obj ["type", str "text"; "content", str "header"];
       obj ["type", str "text"; "key", str "card-1"; "content", str "one"];
       obj ["type", str "text"; "key", str "card-2"; "content", str "two"];
       obj ["type", str "divider"];
     |]]) true;
  check_decode "same key allowed in separate containers and nested child"
    (obj ["type", str "row"; "children", Json.Array [|
       obj ["type", str "column"; "key", str "col-1"; "children", Json.Array [|
         obj ["type", str "text"; "key", str "shared"; "content", str "a"];
         obj ["type", str "text"; "key", str "col-1"; "content", str "nested-same"];
       |]];
       obj ["type", str "column"; "key", str "col-2"; "children", Json.Array [|
         obj ["type", str "text"; "key", str "shared"; "content", str "b"];
       |]];
     |]]) true;
  let check_invalid_key name json =
    match Plugin_ui.decode json with
    | Error (Plugin_ui.Invalid_field "key") ->
        incr pass_count; Printf.printf "PASS %s (ui:invalid-key)\n%!" name
    | Error error ->
        failwith (name ^ ": expected ui:invalid-key, got " ^ Plugin_ui.error_name error)
    | Ok _ ->
        failwith (name ^ ": decode should have failed with ui:invalid-key")
  in
  check_invalid_key "empty node key rejected"
    (obj ["type", str "text"; "key", str ""; "content", str "x"]);
  check_invalid_key "control char node key rejected"
    (obj ["type", str "text"; "key", str "card\n1"; "content", str "x"]);
  check_invalid_key "DEL char node key rejected"
    (obj ["type", str "text"; "key", str "card\x7f1"; "content", str "x"]);
  check_invalid_key "overlong ASCII node key rejected"
    (obj ["type", str "text"; "key", str (String.make 129 'k'); "content", str "x"]);
  check_invalid_key "overlong UTF-8 node key rejected"
    (obj ["type", str "text"; "key", str (String.concat "" (List.init 43 (fun _ -> "中"))); "content", str "x"]);
  check_invalid_key "non-string node key rejected"
    (obj ["type", str "text"; "key", num 1.; "content", str "x"]);
  check_invalid_key "column rejects duplicate sibling keys"
    (obj ["type", str "column"; "children", Json.Array [|
       obj ["type", str "text"; "key", str "dup"; "content", str "a"];
       obj ["type", str "text"; "key", str "dup"; "content", str "b"];
     |]]);
  check_invalid_key "row rejects duplicate sibling keys"
    (obj ["type", str "row"; "children", Json.Array [|
       obj ["type", str "text"; "key", str "dup"; "content", str "a"];
       obj ["type", str "button"; "key", str "dup"; "label", str "b"; "onPress", cb 1.];
     |]]);
  check_invalid_key "grid rejects duplicate sibling keys"
    (obj ["type", str "grid"; "columns", num 2.; "children", Json.Array [|
       obj ["type", str "text"; "key", str "cell"; "content", str "1"];
       obj ["type", str "text"; "key", str "cell"; "content", str "2"];
     |]]);
  check_invalid_key "overlay rejects duplicate sibling keys"
    (obj ["type", str "overlay"; "children", Json.Array [|
       obj ["type", str "text"; "key", str "ov"; "content", str "base"];
       obj ["type", str "text"; "key", str "ov"; "content", str "top"];
     |]]);
  check_invalid_key "button children reject duplicate sibling keys"
    (obj ["type", str "button"; "label", str "go"; "onPress", cb 1.; "children", Json.Array [|
       obj ["type", str "text"; "key", str "part"; "content", str "a"];
       obj ["type", str "text"; "key", str "part"; "content", str "b"];
     |]]);
  check_invalid_key "column rejects duplicate key between keyed node and drop-target"
    (obj ["type", str "column"; "children", Json.Array [|
       obj ["type", str "text"; "key", str "card-1"; "content", str "a"];
       obj ["type", str "drop-target"; "key", str "card-1"; "group", str "cards";
         "child", obj ["type", str "text"; "content", str "b"]];
     |]]);
  check_invalid_key "column rejects duplicate drag-source sibling keys"
    (obj ["type", str "column"; "children", Json.Array [|
       obj ["type", str "drag-source"; "key", str "card-1"; "group", str "cards";
         "child", obj ["type", str "text"; "content", str "a"]];
       obj ["type", str "drag-source"; "key", str "card-1"; "group", str "cards";
         "child", obj ["type", str "text"; "content", str "b"]];
     |]]);
  (match Plugin_ui.decode
     (obj ["type", str "column"; "children", Json.Array [|
        obj ["type", str "button"; "key", str "save"; "label", str "Save"; "onPress", cb 14.];
        obj ["type", str "drop-target"; "key", str "slot-1"; "group", str "board";
          "child", obj ["type", str "text"; "content", str "x"]];
        obj ["type", str "drag-source"; "key", str "card-1"; "group", str "board";
          "child", obj ["type", str "text"; "content", str "y"]];
      |]]) with
   | Ok (Plugin_ui.Column column) ->
       let keys = Array.map Plugin_ui.node_key column.children in
       if keys <> [| Some "save"; Some "slot-1"; Some "card-1" |] then
         failwith "node_key mismatch on keyed / drop-target / drag-source children";
       (match Plugin_ui.unwrap_keyed column.children.(0) with
        | Plugin_ui.Button { label = "Save"; _ } -> ()
        | _ -> failwith "unwrap_keyed did not unwrap Keyed button");
       if Plugin_ui.callbacks (Plugin_ui.Column column) <> [14] then
         failwith "callbacks did not traverse Keyed node";
       incr pass_count; Printf.printf "PASS keyed node_key, unwrap_keyed, and callbacks\n%!"
   | Ok _ -> failwith "expected Column"
   | Error error -> failwith ("keyed metadata decode: " ^ Plugin_ui.error_name error));
  (* select *)
  let opt ?icon ?disabled value label =
    obj (["value", str value; "label", str label]
         @ (match icon with Some i -> ["icon", str i] | None -> [])
         @ (match disabled with Some d -> ["disabled", Json.Bool d] | None -> []))
  in
  let select_node ?value ?placeholder ?label ?disabled options =
    obj (["type", str "select"; "options", Json.Array options; "onChange", cb 31.]
         @ (match value with Some v -> ["value", v] | None -> [])
         @ (match placeholder with Some p -> ["placeholder", p] | None -> [])
         @ (match label with Some l -> ["label", l] | None -> [])
         @ (match disabled with Some d -> ["disabled", d] | None -> []))
  in
  check_decode "select minimal valid"
    (select_node [| opt "todo" "Todo"; opt ~icon:"check" ~disabled:true "done" "Done" |]) true;
  check_decode "select full valid"
    (select_node ~value:(str "todo") ~placeholder:(str "Pick status")
       ~label:(str "Status") ~disabled:(Json.Bool false)
       [| opt "todo" "Todo"; opt "done" "Done" |]) true;
  check_decode "select null value valid"
    (select_node ~value:Json.Null ~placeholder:(str "None") [| opt "a" "A" |]) true;
  check_decode "select empty options valid"
    (select_node [||]) true;
  check_decode "select missing onChange rejected"
    (obj ["type", str "select"; "options", Json.Array [| opt "a" "A" |]]) false;
  check_decode "select invalid value type rejected"
    (select_node ~value:(num 1.) [| opt "a" "A" |]) false;
  check_decode "select invalid disabled type rejected"
    (select_node ~disabled:(str "yes") [| opt "a" "A" |]) false;
  check_decode "select duplicate option values rejected"
    (select_node [| opt "dup" "First"; opt "dup" "Second" |]) false;
  check_one "select empty option value rejected"
    (select_node [| opt "" "Empty" |]) false;
  check_one "select empty option label rejected"
    (select_node [| opt "a" "" |]) false;
  check_one "select oversized option value rejected"
    (select_node [| opt (String.make 257 'x') "Long" |]) false;
  check_decode "select invalid option icon rejected"
    (select_node [| opt ~icon:"Bad_Icon!" "a" "A" |]) false;
  check_one "select empty option icon rejected"
    (select_node [| opt ~icon:"" "a" "A" |]) false;
  check_decode "select unknown option key rejected"
    (select_node [| obj ["value", str "a"; "label", str "A"; "style", str "x"] |]) false;
  check_decode "select option cap enforced"
    (select_node (Array.init 257 (fun i -> opt ("v" ^ string_of_int i) "Item"))) false;
  check_decode "select unknown top-level key rejected"
    (obj ["type", str "select"; "options", Json.Array [||]; "onChange", cb 31.; "html", str "x"]) false;
  (match Plugin_ui.decode (select_node [| opt "a" "A" |]) with
   | Ok tree when Plugin_ui.callbacks tree = [31] ->
       incr pass_count; Printf.printf "PASS select callbacks enumerated\n%!"
   | _ -> failwith "select callbacks must be enumerated");
  (* popover *)
  let trigger_btn = obj ["type", str "button"; "label", str "Open"; "onPress", cb 41.] in
  let content_btn = obj ["type", str "button"; "label", str "Action"; "onPress", cb 42.] in
  let popover_node ?open_ ?side ?align ?offset ?(trigger = trigger_btn) ?(content = content_btn) () =
    obj (["type", str "popover"; "trigger", trigger; "content", content; "onDismiss", cb 40.]
         @ (match open_ with Some v -> ["open", v] | None -> [])
         @ (match side with Some v -> ["side", v] | None -> [])
         @ (match align with Some v -> ["align", v] | None -> [])
         @ (match offset with Some v -> ["offset", v] | None -> []))
  in
  check_decode "popover defaults valid"
    (popover_node ~open_:(Json.Bool false) ()) true;
  List.iter (fun side ->
    List.iter (fun align ->
      check_decode ("popover " ^ side ^ "/" ^ align)
        (popover_node ~open_:(Json.Bool true) ~side:(str side) ~align:(str align) ~offset:(num 12.) ()) true)
      ["start"; "center"; "end"])
    ["above"; "below"; "left"; "right"];
  check_decode "popover offset boundary 0 and 64 valid"
    (popover_node ~open_:(Json.Bool true) ~offset:(num 0.) ()) true;
  check_decode "popover offset 64 valid"
    (popover_node ~open_:(Json.Bool true) ~offset:(num 64.) ()) true;
  check_decode "popover negative offset rejected"
    (popover_node ~open_:(Json.Bool true) ~offset:(num (-1.)) ()) false;
  check_decode "popover oversized offset rejected"
    (popover_node ~open_:(Json.Bool true) ~offset:(num 64.5) ()) false;
  check_decode "popover invalid side rejected"
    (popover_node ~open_:(Json.Bool true) ~side:(str "top") ()) false;
  check_decode "popover invalid align rejected"
    (popover_node ~open_:(Json.Bool true) ~align:(str "stretch") ()) false;
  check_decode "popover missing open rejected" (popover_node ()) false;
  check_decode "popover non-boolean open rejected"
    (popover_node ~open_:(num 1.) ()) false;
  check_decode "popover missing onDismiss rejected"
    (obj ["type", str "popover"; "open", Json.Bool true; "trigger", trigger_btn; "content", content_btn]) false;
  check_decode "popover missing trigger rejected"
    (obj ["type", str "popover"; "open", Json.Bool true; "content", content_btn; "onDismiss", cb 40.]) false;
  check_decode "popover missing content rejected"
    (obj ["type", str "popover"; "open", Json.Bool true; "trigger", trigger_btn; "onDismiss", cb 40.]) false;
  check_decode "popover unknown key rejected"
    (obj ["type", str "popover"; "open", Json.Bool true; "trigger", trigger_btn; "content", content_btn;
          "onDismiss", cb 40.; "modal", Json.Bool true]) false;
  (match Plugin_ui.decode (popover_node ~open_:(Json.Bool true) ()) with
   | Ok tree when Plugin_ui.callbacks tree = [40; 41; 42] ->
       incr pass_count; Printf.printf "PASS popover callbacks enumerated\n%!"
   | _ -> failwith "popover callbacks must enumerate onDismiss, trigger, and content");
  (* split *)
  let first_pane = obj ["type", str "button"; "label", str "Left"; "onPress", cb 51.] in
  let second_pane = obj ["type", str "button"; "label", str "Right"; "onPress", cb 52.] in
  let split_node ?fraction ?first_width ?gap ?label ?on_resize () =
    obj (["type", str "split"; "first", first_pane; "second", second_pane]
         @ (match fraction with Some v -> ["fraction", v] | None -> [])
         @ (match first_width with Some v -> ["firstWidth", v] | None -> [])
         @ (match gap with Some v -> ["gap", v] | None -> [])
         @ (match label with Some v -> ["label", v] | None -> [])
         @ (match on_resize with Some v -> ["onResize", v] | None -> []))
  in
  check_decode "split defaults valid" (split_node ()) true;
  (match Plugin_ui.decode (split_node ()) with
   | Ok (Plugin_ui.Split s) when s.sizing = Split_fraction 0.5 && s.gap = 4 && s.on_resize = None ->
       incr pass_count; Printf.printf "PASS split default sizing and gap\n%!"
   | _ -> failwith "split defaults should be Fraction 0.5 and gap 4");
  check_decode "split fraction valid"
    (split_node ~fraction:(num 0.35) ~gap:(num 8.) ~label:(str "Editor split") ~on_resize:(cb 50.) ()) true;
  check_decode "split fraction bounds 0.05 and 0.95 valid"
    (split_node ~fraction:(num 0.05) ()) true;
  check_decode "split fraction 0.95 valid"
    (split_node ~fraction:(num 0.95) ()) true;
  check_decode "split fraction too small rejected"
    (split_node ~fraction:(num 0.04) ()) false;
  check_decode "split fraction too large rejected"
    (split_node ~fraction:(num 0.96) ()) false;
  check_decode "split firstWidth valid"
    (split_node ~first_width:(num 240.) ~gap:(num 0.) ~on_resize:(cb 50.) ()) true;
  check_decode "split firstWidth bounds 40 and 4096 valid"
    (split_node ~first_width:(num 40.) ()) true;
  check_decode "split firstWidth 4096 valid"
    (split_node ~first_width:(num 4096.) ()) true;
  check_decode "split firstWidth too small rejected"
    (split_node ~first_width:(num 39.) ()) false;
  check_decode "split firstWidth too large rejected"
    (split_node ~first_width:(num 4097.) ()) false;
  check_decode "split fractional firstWidth rejected"
    (split_node ~first_width:(num 240.5) ()) false;
  check_decode "split fraction and firstWidth mutually exclusive"
    (split_node ~fraction:(num 0.4) ~first_width:(num 200.) ()) false;
  check_decode "split gap out of bounds rejected"
    (split_node ~gap:(num 65.) ()) false;
  check_decode "split negative gap rejected"
    (split_node ~gap:(num (-1.)) ()) false;
  check_decode "split missing first rejected"
    (obj ["type", str "split"; "second", second_pane]) false;
  check_decode "split missing second rejected"
    (obj ["type", str "split"; "first", first_pane]) false;
  check_decode "split invalid onResize rejected"
    (split_node ~on_resize:(str "bad") ()) false;
  check_decode "split unknown key rejected"
    (obj ["type", str "split"; "first", first_pane; "second", second_pane; "orientation", str "vertical"]) false;
  (match Plugin_ui.decode (split_node ~fraction:(num 0.5) ~on_resize:(cb 50.) ()) with
   | Ok tree when Plugin_ui.callbacks tree = [50; 51; 52] ->
       incr pass_count; Printf.printf "PASS split callbacks enumerated\n%!"
   | _ -> failwith "split callbacks must enumerate onResize, first, and second");
  Printf.printf "plugin ui contract ok (%d cases)\n%!" !pass_count
