(** Shared editor/outliner/clipboard scenarios.  These functions are the
    canonical cross-platform cases: they use only {!E2e_driver.t} and may
    run against web or native drivers. *)

open Fest.Promise

let rec iter_seq f = function
  | [] -> Js.Promise.resolve ()
  | x :: rest ->
      let* () = f x in
      iter_seq f rest

let fresh_page (d : E2e_driver.t) body =
  let* () = d.new_page () in
  body ()

let contents_of_tree tree = List.map (fun n -> n.E2e_driver.content) tree

let assert_contents expected tree =
  Fest.deep_equal (contents_of_tree tree) expected Fest.expect

let insert_edit_and_readback (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "alpha" ] in
      let* () = d.input_text " beta" in
      let* content = d.editing_text () in
      Fest.deep_equal content (Some "alpha beta") Fest.expect;
      Js.Promise.resolve ())

let enter_creates_sibling_blocks (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "first" ] in
      let* () = d.press_key "Enter" in
      let* () = d.input_text "second" in
      let* () = d.exit_edit () in
      let* tree = d.blocks_tree () in
      assert_contents [ "first"; "second" ] tree;
      Js.Promise.resolve ())

let backspace_merges_at_block_start (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "alpha"; "beta" ] in
      let* () = d.press_key "Home" in
      let* () = d.press_key "Backspace" in
      let* () = d.exit_edit () in
      let* tree = d.blocks_tree () in
      assert_contents [ "alphabeta" ] tree;
      Js.Promise.resolve ())

let delete_joins_next_block_at_end (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "alpha"; "beta" ] in
      let* () = d.press_key "ArrowUp" in
      let* () = d.press_key "End" in
      let* () = d.press_key "Delete" in
      let* () = d.exit_edit () in
      let* tree = d.blocks_tree () in
      assert_contents [ "alphabeta" ] tree;
      Js.Promise.resolve ())

let indent_outdent_nested_structure (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "parent"; "child" ] in
      let* () = d.press_key "Tab" in
      let* () = d.new_blocks [ "grandchild" ] in
      let* () = d.press_key "Tab" in
      let* () = d.press_key "Shift+Tab" in
      let* () = d.exit_edit () in
      let* tree = d.blocks_tree () in
      let expected =
        [ E2e_driver.node "parent"
            [ E2e_driver.leaf "child"; E2e_driver.leaf "grandchild" ]
        ]
      in
      Fest.deep_equal (E2e_driver.equal_tree tree expected) true Fest.expect;
      Js.Promise.resolve ())

let copy_paste_preserves_structure (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "copy parent"; "copy child"; "copy sibling" ] in
      let* () = d.press_key "ArrowUp" in
      let* () = d.press_key "Tab" in
      let* () = d.press_key "ArrowDown" in
      let* () = d.select_blocks 3 in
      let* () = d.copy () in
      let* () = d.new_blocks [ "" ] in
      let* () = d.wait_ms 300. in
      let* () = d.paste () in
      let* () = d.exit_edit () in
      let* tree = d.blocks_tree () in
      assert_contents
        [ "copy parent"; "copy sibling"; ""; "copy parent"; "copy sibling" ]
        tree;
      Js.Promise.resolve ())

let plain_text_paste_edits_current_block (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "before-after" ] in
      let* () = d.press_key "Home" in
      let* () = iter_seq (fun _ -> d.press_key "ArrowRight") (List.init 7 (fun i -> i)) in
      let* () = d.clipboard_write "middle" in
      let* () = d.paste () in
      let* content = d.editing_text () in
      Fest.deep_equal content (Some "before-middleafter") Fest.expect;
      Js.Promise.resolve ())

let undo_redo_restores_structure (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "undo one"; "undo two" ] in
      let* () = d.select_blocks 2 in
      let* () = d.copy () in
      let* () = d.new_blocks [ "" ] in
      let* () = d.wait_ms 300. in
      let* () = d.paste () in
      let* () = d.wait_ms 400. in
      let* () = d.undo () in
      let* () = d.exit_edit () in
      let* tree = d.blocks_tree () in
      assert_contents [ "undo one"; "undo two"; "" ] tree;
      let* () = d.redo () in
      let* () = d.exit_edit () in
      let* tree = d.blocks_tree () in
      assert_contents [ "undo one"; "undo two"; "undo one"; "undo two" ] tree;
      Js.Promise.resolve ())

let search_opens_created_page (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* page_name = d.current_page_name () in
      let* () = d.new_blocks [ "searchable body" ] in
      let* () = d.exit_edit () in
      let* () = d.new_page () in
      let* () = d.search_open page_name in
      let* landed = d.current_page_name () in
      Fest.deep_equal landed page_name Fest.expect;
      Js.Promise.resolve ())
