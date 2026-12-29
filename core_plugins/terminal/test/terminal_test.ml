open Plugin_test
open Test_check

let () = Plugin_test.run (fun ~finish ->
  let module C = Core_plugins in
  let module L = Layout_model in
  let layout = L.of_page (L.Page "first") in
  let layout = L.split_leaf layout (L.active layout).focus L.H (L.Terminal "terminal-a") in
  let terminal = (L.active layout).focus in
  let minimized = L.minimize_leaf layout terminal in
  let other = L.open_workspace minimized (L.Terminal "terminal-b") in
  check "A minimized terminal in a different workspace stays alive"
    (List.sort String.compare (C.terminal_ids other) = ["terminal-a"; "terminal-b"]);
  let closed = L.close_workspace other other.active_ws in
  check "Closing a workspace frees only its terminal"
    (C.terminal_ids closed = ["terminal-a"]);
  check "Closing a minimized pane releases its shell"
    (C.terminal_ids (L.close_leaf_real closed terminal) = []);
  finish ())
