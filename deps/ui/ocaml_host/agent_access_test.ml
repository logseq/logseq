open Agent_contract
open Agent_access
module A = Agent_host
module J = Yojson.Safe
open J.Util

let source = "11111111-1111-4111-8111-111111111111"
let selected = "22222222-2222-4222-8222-222222222222"
let following = "33333333-3333-4333-8333-333333333333"
let initial =
  {window="window"; generation=1; repo="/not-for-disclosure/private"; workspace=1; focus=3;
   panes=[{id=2; kind="page"; document=Some source}; {id=3; kind="chats"; document=None}];
   selection=2,[selected]; revision=7; enabled=["layout";"chats"]; platform="macOS";
   theme="dark"; locale="en"; version="1"; layout=true; plugin_panes=[]}

let session ?(principal=Chats 3) ?(once=false) ?(root=Whole_graph) permissions =
  let access = grant ~principal ~source:2 ~permissions ~root initial in
  A.create_session ~id:"fixture" ~access ~once

let run ?(read_state=fun () -> initial) ?(valid=fun () -> true) ?(focus=fun _ _ -> assert false)
    session name args =
  let output = ref None in
  let select ~repo:_ ~root ids = Js.Promise.resolve
    (match root with Whole_graph -> ids | Subtree id -> List.filter ((=) id) ids) in
  let job = A.execute ~select ~read_state ~valid ~focus session name (`Assoc args) in
  ignore (Js.Promise.then_ (fun result -> output := Some result; Js.Promise.resolve ()) job);
  Host.drain ();
  Option.get !output

let expect code result = assert (result |> member "error" |> member "code" = `String code)
let context_arg s = ["context", run s "listCapabilities" [] |> member "context"]
let () =
  let writer = session [App_read;Graph_read;Graph_write] in
  List.iter (fun (name,field) ->
    let tool = List.find (fun (t:tool) -> t.name = name) tools in
    assert (schema tool.input |> member "properties" |> member field |> member "minItems" = `Int 1);
    let target = if field = "nodes" then [] else ["targetId", `String source] in
    let args = context_arg writer @ ["key", `String "empty"; field, `List []] @ target in
    expect "invalidArguments" (run writer name args))
    ["createTasks","titles"; "insertBlockTree","blocks"; "upsertNodes","nodes"; "moveBlocks","blockIds"];
  let plan : Agent_mutation.plan = {name="moveBlocks"; revision=7; destination=None;
    edits=[]; ops=[]; operation="move-blocks"} in
  let move = ["key", `String "move"; "targetId", `String source; "blockIds", `List [`String selected]] in
  let fingerprint = A.mutation_fingerprint plan.name (`Assoc move) in
  let acquire () = Agent_ledger.acquire writer.ledger ~key:"move" ~fingerprint in
  let entry = match acquire () with Start entry -> entry | _ -> assert false in
  Agent_ledger.committing entry plan;
  Agent_ledger.uncertain entry;
  expect "conflict" (run writer plan.name (context_arg writer @ move));
  (match acquire () with Reconcile _ -> () | _ -> failwith "move reconciliation remained busy");
  let read = session [App_read] in
  let discover = run read "listCapabilities" [] in
  let names = discover |> member "operations" |> to_list |> List.map (fun v -> member "name" v |> to_string) in
  assert (names = ["listCapabilities";"getAppContext";"listPanes"]);
  let redacted = run read "getAppContext" [] in
  assert (member "documentId" redacted = `Null && member "selection" redacted = `List []);
  assert (not (String.contains (J.to_string redacted) '/'));
  expect "denied" (run read "getPage" []);
  expect "denied" (run read "focusPane" []);
  expect "unsupported" (run read "rawQuery" []);
  expect "invalidArguments" (run read "getAppContext" ["window",`String "other"]);
  let allowed = session [App_read;Graph_read] in
  let ctx = run allowed "getAppContext" [] in
  assert (member "selection" ctx = `List [`String selected]);
  assert (member "sourcePaneId" ctx = `Int 2 && member "focusedPaneId" ctx = `Int 3);
  assert (member "documentId" ctx = `String source);
  let args = context_arg allowed in
  assert (List.length (run allowed "listPanes" args |> member "panes" |> to_list) = 2);
  expect "staleContext" (run read "listPanes" args);
  expect "invalidArguments" (run allowed "listPanes" (args @ args));
  let other = {initial with selection=3,[selected]} in
  expect "staleContext" (run ~read_state:(fun () -> other) allowed "listPanes" args);
  assert (run ~read_state:(fun () -> other) allowed "getAppContext" [] |> member "selection" = `List []);
  let bounded = session ~root:(Subtree source) [App_read;Graph_read] in
  assert (run bounded "getAppContext" [] |> member "selection" = `List []);
  let navigated =
    {initial with
     panes=List.map (fun pane -> if pane.id = 2 then {pane with document=Some following} else pane) initial.panes;
     selection=2,[following]; revision=8} in
  let tracking = session ~root:(Subtree source) [App_read;Graph_read] in
  let before_move = context_arg tracking in
  let moved = run ~read_state:(fun () -> navigated) tracking "getAppContext" [] in
  assert (member "documentId" moved = `String following);
  assert (member "selection" moved = `List [`String following]);
  expect "staleContext" (run ~read_state:(fun () -> navigated) tracking "listPanes" before_move);
  assert (Atomic.get tracking.access.live);
  assert (List.length (run ~read_state:(fun () -> navigated) tracking "listPanes"
    ["context", member "context" moved] |> member "panes" |> to_list) = 2);
  let fixed = session ~principal:Mcp ~root:(Subtree source) [App_read;Graph_read] in
  expect "staleContext" (run ~read_state:(fun () -> navigated) fixed "getAppContext" []);
  assert (not (Atomic.get fixed.access.live));
  let ineligible =
    {initial with
     panes=List.map (fun pane -> if pane.id = 2 then {pane with kind="plugin"; document=None} else pane) initial.panes} in
  List.iter (fun changed ->
    let s = session [App_read] in
    expect "staleContext" (run ~read_state:(fun () -> changed) s "getAppContext" []);
    expect "denied" (run s "getAppContext" []))
    [{initial with generation=2}; {initial with window="another"}; {initial with repo="other"};
     {initial with workspace=2}; {initial with panes=[]}; ineligible; {initial with enabled=[]}];
  expect "denied" (run ~read_state:(fun () -> reject Denied) read "getAppContext" []);
  expect "cancelled" (run ~valid:(fun () -> false) read "getAppContext" []);
  let after = ref false in
  expect "staleContext" (run ~read_state:(fun () ->
    if !after then other else (after:=true; initial)) read "getAppContext" []);
  let once = session ~principal:Mcp ~once:true [App_read] in
  ignore (context_arg once);
  assert (member "sourcePaneId" (run once "getAppContext" []) = `Int 2);
  expect "denied" (run once "getAppContext" []);
  let nav = session [App_read;Navigate] in
  let focus_args = context_arg nav in
  let state = ref initial in
  let args = ("paneId",`Int 2)::focus_args in
  let result = run ~read_state:(fun () -> !state) ~focus:(fun before pane ->
    assert (before = initial && pane = 2); state := {before with focus=pane};
    `Assoc ["workspaceId",`Int 1; "paneId",`Int pane]) nav "focusPane" args in
  assert (member "paneId" result = `Int 2);
  expect "staleContext" (run ~read_state:(fun () -> !state) nav "focusPane" args);
  let target = "study/queue" in
  let visible = { initial with plugin_panes = [target, Some 4];
    panes = initial.panes @ [{id=4; kind="plugin"; document=None}] } in
  let read_state () = visible in
  let plugin_session = session [App_read;Navigate] in
  let args = ["context", run ~read_state plugin_session "listCapabilities" [] |> member "context"] in
  let actions = run ~read_state plugin_session "listPluginActions" args |> member "actions" |> to_list in
  assert (List.map (member "target") actions = [`String target]);
  expect "denied" (run ~read_state (session [App_read]) "listPluginActions" args);
  expect "denied" (run ~read_state plugin_session "openPluginPane" (("target",`String "other/queue")::args));
  let args = ("target",`String target)::args in
  expect "cancelled" (run ~read_state ~valid:(fun () -> false) plugin_session "openPluginPane" args);
  expect "unsupported" (run plugin_session "openPluginPane" args);
  let switched = session [App_read;Navigate] in
  let ctx = run ~read_state switched "listCapabilities" [] |> member "context" in
  expect "staleContext" (run ~read_state:(fun () -> {visible with repo="other-graph"})
    switched "openPluginPane" ["context",ctx; "target",`String target]);
  assert (not (Atomic.get switched.access.live));
  let result = run ~read_state ~focus:(fun _ id ->
    `Assoc ["workspaceId",`Int 1; "paneId",`Int id]) plugin_session "openPluginPane" args in
  assert (member "paneId" result = `Int 4);
  expect "staleContext" (run ~read_state plugin_session "openPluginPane" args);
  revoke nav.access;
  expect "denied" (run nav "listCapabilities" []);
  print_endline "agent grants, source vs focus, revocation, exact inputs and context invalidation: OK"

let () =
  let full = session [App_read; Graph_read; Graph_write; Navigate] in
  let ops = run full "listCapabilities" [] |> member "operations" |> to_list in
  assert (List.length ops = 16);
  let names = List.map (fun op -> member "name" op |> to_string) ops in
  assert (List.mem "createTasks" names);
  assert (List.sort_uniq String.compare names |> List.length = List.length names);
  let blocked = session [Graph_read] in
  expect "denied" (run blocked "createTasks" []);
  expect "denied" (run blocked "insertBlockTree" []);
  let limited = session ~root:(Subtree source) [App_read; Graph_read] in
  expect "unsupported" (run limited "listPages" (context_arg limited));
  assert (try ignore (session ~root:(Subtree selected) [Graph_read]); false
          with Reject Denied -> true);
  let outline = [`Assoc ["title",`String "Example";"depth",`Int 0]] in
  let insert = ["targetId",`String selected;"blocks",`List outline;"key",`String "one"] in
  expect "invalidArguments"
    (run full "insertBlockTree" (("approved",`Bool true) :: insert @ context_arg full));
  expect "staleContext"
    (run full "insertBlockTree" (("context",`String "unknown") :: insert));
  assert (try ignore (Agent_mutation.outline ~fresh:(fun () -> source) selected
    [`Assoc ["title",`String "Bad depth";"depth",`Int 1]]); false
    with Reject (Invalid "depth") -> true);
  let wide = List.init 20000 (fun n -> Printf.sprintf "00000000-0000-4000-8000-%012d" n) in
  let start = Sys.time () in
  let result = run ~read_state:(fun () -> {initial with selection=2,wide}) full "getAppContext" [] in
  let elapsed = Sys.time () -. start in
  let bytes = String.length (J.to_string result) in
  assert (List.length (result |> member "selection" |> to_list) = max_rows);
  assert (member "selectionTruncated" result = `Bool true && bytes < max_bytes);
  Printf.printf "20k selection contract projection, CPU %.3f ms, %d bytes\n" (elapsed *. 1000.) bytes;
  let escape = String.make 13000 '\001' in
  let output = Agent_graph.output ~expired:(fun () -> false) (0,None,[source,escape,0]) in
  assert (member "items" output = `List [] && member "truncated" output = `String "bytes")
