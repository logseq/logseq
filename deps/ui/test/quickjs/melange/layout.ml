open Logseq
module Layout = Layout_model

(* A workspace preview. Leaf ids survive minimize and restore. *)
let () = ignore (ready (fun () ->
  let model = state (Layout.of_page Layout.Home) in
  let update f = set model (f (get model)) in
  let split dir = update (fun m ->
    Layout.split_leaf m (Layout.active m).focus dir (Layout.Plugin ("flashcards", None))) in
  let rec preview = function
    | Layout.Leaf leaf ->
        let id = leaf.leaf_id in
        column [| text ("Pane " ^ string_of_int id);
                  button "Minimize" (fun () -> update (fun m -> Layout.minimize_leaf m id)) |]
    | Split { dir; a; b; _ } ->
        let group = match dir with H -> row | V -> column in
        group [| preview a; preview b |]
  in
  popup ~key:"layout" ~title:"Layout" (fun () ->
    let ws = Layout.active (get model) in
    let restore (item : Layout.minimized) =
      button "Restore" (fun () -> update (fun m -> Layout.restore_leaf m item.pane.leaf_id)) in
    column [| row [| button "Split right" (fun () -> split H);
                     button "Split down" (fun () -> split V) |];
              preview ws.root;
              row (Array.of_list (List.map restore ws.minimized)) |])))
