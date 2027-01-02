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
let positioned key x y child =
  obj ["type", str "node"; "key", str key; "x", num x; "y", num y; "child", child]
let positioned_measure key x y measure child =
  obj ["type", str "node"; "key", str key; "x", num x; "y", num y;
    "measure", Json.Bool measure; "child", child]
let canvas_path key commands =
  obj ["type", str "path"; "key", str key; "x", num 0.; "y", num 0.;
    "commands", Json.Array commands; "stroke", str "#334455"; "strokeWidth", num 2.]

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
  check_decode "valid hex color"
    (obj ["type", str "text"; "content", str "x"; "color", str "#ff0080aa"]) true;
  check_decode "valid token color"
    (obj ["type", str "text"; "content", str "x"; "color", str "accent-11"]) true;
  check_decode "invalid color rejected"
    (obj ["type", str "text"; "content", str "x"; "color", str "red;evil"]) false;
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
       "background", str "accent-1"; "offsetX", num 12.5; "offsetY", num (-4.);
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
  (* depth cap: build nesting deeper than max_depth *)
  (let rec nest depth acc =
     if depth = 0 then obj ["type", str "text"; "content", str "leaf"]
     else obj ["type", str "column"; "children", Json.Array [| nest (depth - 1) acc |]]
   in
   check_decode "depth cap enforced" (nest 100 0) false);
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
  Printf.printf "plugin ui contract ok (%d cases)\n%!" !pass_count
