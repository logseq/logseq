(* Declarative UI tree contract: total validation, closed vocabulary. *)

let pass_count = ref 0

let check_decode name json expected_ok =
  match Plugin_ui.decode json, expected_ok with
  | Ok _, true -> incr pass_count; Printf.printf "PASS %s\n%!" name
  | Error error, false -> incr pass_count; Printf.printf "PASS %s (%s)\n%!" name (Plugin_ui.error_name error)
  | Ok _, false -> failwith (name ^ ": decode should have failed")
  | Error error, true -> failwith (name ^ ": " ^ Plugin_ui.error_name error)

let obj kvs = Json.Object kvs
let str s = Json.String s
let num n = Json.Number n
let cb slot = obj ["slot", num slot]

let () =
  check_decode "simple text"
    (obj ["type", str "text"; "content", str "hello"]) true;
  check_decode "text missing content"
    (obj ["type", str "text"]) false;
  check_decode "unknown node type"
    (obj ["type", str "webview"]) false;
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
  check_decode "scroll child"
    (obj ["type", str "scroll"; "child", obj ["type", str "text"; "content", str "x"]]) true;
  check_decode "spacer px"
    (obj ["type", str "spacer"; "size", num 12.]) true;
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
  Printf.printf "plugin ui contract ok (%d cases)\n%!" !pass_count
