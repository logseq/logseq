open Herdr_client

let terminal ?parent ?(dies=false) ?(status="working") address =
  {address; parent; status; dies; title = address; created = "1"}

let () =
  let remote = Herdr_client.terminal (Yojson.Safe.from_string
    {|{"address":"box/t2","parent":"t1","created_ms":1,"state":"live","die_with_parent":true,"status":{"state":"blocked"}}|}) in
  let trees = forest [
    terminal "t1"; remote; terminal "box/t1";
    terminal ~parent:"box/t2" "box/t3";
    terminal ~parent:"missing" "t4"] in
  match trees with
  | [first; local; orphan] ->
      assert (first.item.address = "box/t1" && first.blocked = 1);
      assert (local.children = [] && orphan.orphan);
      assert (affected first = ["box/t1"; "box/t2"])
  | _ -> failwith "Unexpected terminal hierarchy"

let () =
  let roots = forest [
    terminal "root"; terminal ~parent:"root" "child";
    terminal ~parent:"child" "grandchild";
    terminal ~parent:"grandchild" ~status:"blocked" "waiting";
    terminal ~parent:"root" "sibling"] in
  let rows waiting = visible_rows ~waiting ~folded:["child"] roots
    |> List.map (fun row -> row.node.item.address, row.depth, row.expanded) in
  assert (rows true = ["root",0,true; "child",1,true; "grandchild",2,true; "waiting",3,false]);
  assert (rows false = ["root",0,true; "child",1,false; "sibling",1,false])

let () =
  let root = terminal "root" in
  let child = terminal ~parent:"root" ~dies:true "child" in
  let grandchild = terminal ~parent:"child" ~dies:true "grandchild" in
  let sibling = terminal ~parent:"root" "sibling" in
  let niece = terminal ~parent:"sibling" ~dies:true "niece" in
  match forest [root; child; grandchild; sibling; niece] with
  | [node] ->
      assert (node.item.address = "root");
      assert (affected node = ["root"; "child"; "grandchild"]);
      (match forest [sibling; niece] with
       | [survivor] ->
           assert (survivor.item.address = "sibling" && survivor.orphan);
           (match survivor.children with
            | [sole] -> assert (not sole.orphan && sole.item.address = "niece")
            | _ -> failwith "Expected one surviving child");
           assert (affected survivor = ["sibling"; "niece"])
       | _ -> failwith "Expected the surviving pair to promote")
  | _ -> failwith "Expected one root"
