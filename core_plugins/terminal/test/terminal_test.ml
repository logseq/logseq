open Plugin_test
open Test_check

let test_terminal_ids page a b =
  let module C = Core_plugins in
  let module L = Layout_model in
  let layout = L.of_page (L.Page page) in
  let layout = L.split_leaf layout (L.active layout).focus L.H (L.Terminal a) in
  let terminal = (L.active layout).focus in
  let minimized = L.minimize_leaf layout terminal in
  let other = L.open_workspace minimized (L.Terminal b) in
  check "A minimized terminal in a different workspace stays alive"
    (List.sort String.compare (C.terminal_ids other) = [a; b]);
  let closed = L.close_workspace other other.active_ws in
  check "Closing a workspace frees only its terminal"
    (C.terminal_ids closed = [a]);
  check "Closing a minimized pane releases its shell"
    (C.terminal_ids (L.close_leaf_real closed terminal) = [])

let () = Plugin_test.run (fun ~finish ->
  test_terminal_ids "first" "terminal-a" "terminal-b";
  let mixed = {js|é-é-漢字-한글-العربية-עברית-नमस्ते-👩🏽‍💻-🇯🇵-✈️-𠮷|js} in
  test_terminal_ids mixed (mixed ^ "a") (mixed ^ "b");
  finish ())
