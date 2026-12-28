open Probe_support

(* A native web view can deliver navigation after its graph has gone away.
   Exercise both sides of the model/layout handoff with a reused leaf ID. *)
let browser_commit_probe scheduler =
  let module L = Layout_model in
  let saved_repo = !Runtime.current_repo and saved_state = !Layout_state.st_ref in
  let make repo path =
    let layout = L.of_page (L.Browser ("https://example.org/" ^ path)) in
    let st = { Layout_state.layout = Signal.state scheduler layout;
      preview = Signal.state scheduler None; canvas_width = Signal.state scheduler 0;
      gen = Signal.state scheduler 0; repo = Some repo; last_synced_route = None;
      enabled = true; restore_pending = false; persisted_layout = layout } in
    Layout_state.flush_persist st;
    st in
  let a = make "a" "one" and b = make "b" "two" in
  let leaf = (L.active a.persisted_layout).focus in
  check "browser probe reuses leaf" (leaf = (L.active b.persisted_layout).focus);
  let snapshot st =
    let key = "ls-layout-state-v2-" ^ Option.get st.Layout_state.repo in
    Runtime.signal_get st.layout, Option.get (Ui_services.storage_get key) in
  let before_a = snapshot a and before_b = snapshot b in
  Runtime.current_repo := Some "b";
  List.iter (fun st ->
    Layout_state.st_ref := Some st;
    Browser_pane.commit_url "a" leaf "https://example.org/stale";
    check "late commit changes neither live nor stored layout"
      (snapshot a = before_a && snapshot b = before_b)) [a; b];
  Browser_pane.commit_url "b" leaf "https://example.org/current";
  let layout, stored = snapshot b in
  check "current commit updates only the owner"
    (layout <> fst before_b && stored <> snd before_b && snapshot a = before_a);
  Layout_state.st_ref := saved_state;
  Runtime.current_repo := saved_repo

let () =
  install ();
  browser_commit_probe (Signal.scheduler ())
