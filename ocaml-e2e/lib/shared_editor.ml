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

let assert_contents_eventually (d : E2e_driver.t) expected =
  let rec loop n =
    let* tree = d.blocks_tree () in
    if contents_of_tree tree = expected then Js.Promise.resolve ()
    else if n <= 0 then (
      assert_contents expected tree;
      Js.Promise.resolve ())
    else
      let* () = d.wait_ms 100. in
      loop (n - 1)
  in
  loop 30

let assert_tree_eventually (d : E2e_driver.t) expected =
  let rec loop n =
    let* tree = d.blocks_tree () in
    if E2e_driver.equal_tree tree expected then Js.Promise.resolve ()
    else if n <= 0 then (
      Fest.deep_equal (E2e_driver.equal_tree tree expected) true Fest.expect;
      Js.Promise.resolve ())
    else
      let* () = d.wait_ms 100. in
      loop (n - 1)
  in
  loop 30

let assert_editing_text_eventually (d : E2e_driver.t) expected =
  let rec loop n =
    let* actual = d.editing_text () in
    if actual = expected then Js.Promise.resolve ()
    else if n <= 0 then (
      Fest.deep_equal actual expected Fest.expect;
      Js.Promise.resolve ())
    else
      let* () = d.wait_ms 100. in
      loop (n - 1)
  in
  loop 20


let alpha = Const.text "alpha"
let beta = Const.text "beta"

let insert_edit_and_readback (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ alpha ] in
      let* () = d.input_text (" " ^ beta) in
      let* () = assert_editing_text_eventually d (Some (alpha ^ " " ^ beta)) in
      Js.Promise.resolve ())

let enter_creates_sibling_blocks (d : E2e_driver.t) =
  let first = Const.text "first" in
  let second = Const.text "second" in
  fresh_page d (fun () ->
      let* () = d.new_blocks [ first ] in
      let* () = d.press_key "Enter" in
      let* () = d.input_text second in
      let* () = d.exit_edit () in
      let* () = assert_contents_eventually d [ first; second ] in
      Js.Promise.resolve ())

let backspace_merges_at_block_start (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ alpha; beta ] in
      let* () = d.press_key "Home" in
      let* () = d.press_key "Backspace" in
      (* Closing the editor takes a save snapshot. Wait for the merge to
         move editing from the deleted block to its surviving sibling. *)
      let* () = assert_editing_text_eventually d (Some (alpha ^ beta)) in
      let* () = d.exit_edit () in
      let* () = assert_contents_eventually d [ alpha ^ beta ] in
      Js.Promise.resolve ())

let delete_joins_next_block_at_end (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ alpha; beta ] in
      let* () = d.press_key "ArrowUp" in
      let* () = d.press_key "End" in
      let* () = d.press_key "Delete" in
      let* () = d.exit_edit () in
      let* () = assert_contents_eventually d [ alpha ^ beta ] in
      Js.Promise.resolve ())

let indent_outdent_nested_structure (d : E2e_driver.t) =
  let parent = Const.text "parent" in
  let child = Const.text "child" in
  let grandchild = Const.text "grandchild" in
  fresh_page d (fun () ->
      let* () = d.new_blocks [ parent; child ] in
      let* () = d.indent () in
      let* () = d.press_key "Enter" in
      let* () = d.input_text grandchild in
      let* () = d.indent () in
      let* () = d.outdent () in
      let* () = d.exit_edit () in
      let expected =
        [ E2e_driver.node parent
            [ E2e_driver.leaf child; E2e_driver.leaf grandchild ]
        ]
      in
      let* () = assert_tree_eventually d expected in
      Js.Promise.resolve ())

let copy_paste_preserves_structure (d : E2e_driver.t) =
  let copy_one = Const.text "copy one" in
  let copy_two = Const.text "copy two" in
  fresh_page d (fun () ->
      let* () = d.new_blocks [ copy_one; copy_two ] in
      let* () = d.select_blocks 2 in
      let* () = d.copy () in
      let* () = d.open_last_block () in
      let* () = d.press_key "End" in
      let* () = d.press_key "Enter" in
      let* () = d.paste () in
      (* Structured paste is asynchronous on native hosts. Wait until its
         documented focus handoff reaches the last inserted block before
         closing the editor. *)
      let* () = assert_editing_text_eventually d (Some copy_two) in
      let* () = d.exit_edit () in
      let* () =
        assert_contents_eventually d
          [ copy_one; copy_two; copy_one; copy_two ]
      in
      Js.Promise.resolve ())

let plain_text_paste_edits_current_block (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* () = d.new_blocks [ "before-after" ] in
      let* () = d.press_key "Home" in
      let* () = iter_seq (fun _ -> d.press_key "ArrowRight") (List.init 7 (fun i -> i)) in
      let* () = d.clipboard_write (Const.text "middle") in
      let* () = d.paste () in
      let* () = assert_editing_text_eventually d (Some ("before-" ^ Const.text "middle" ^ "after")) in
      Js.Promise.resolve ())

let undo_redo_restores_structure (d : E2e_driver.t) =
  let undo_one = Const.text "undo one" in
  let undo_two = Const.text "undo two" in
  fresh_page d (fun () ->
      let* () = d.new_blocks [ undo_one; undo_two ] in
      let* () = d.select_blocks 2 in
      let* () = d.copy () in
      let* () = d.open_last_block () in
      let* () = d.press_key "End" in
      let* () = d.press_key "Enter" in
      let* () = d.paste () in
      let* () = assert_editing_text_eventually d (Some undo_two) in
      let* () = d.wait_ms 400. in
      let* () = d.undo () in
      let* () = d.exit_edit () in
      let* () = assert_contents_eventually d [ undo_one; undo_two; "" ] in
      let* () = d.redo () in
      let* () = d.exit_edit () in
      let* () =
        assert_contents_eventually d
          [ undo_one; undo_two; undo_one; undo_two ]
      in
      Js.Promise.resolve ())

let search_opens_created_page (d : E2e_driver.t) =
  fresh_page d (fun () ->
      let* page_name = d.current_page_name () in
      let* () = d.new_blocks [ Const.text "searchable body" ] in
      let* () = d.exit_edit () in
      let* () = d.new_page () in
      let* () = d.search_open page_name in
      let* landed = d.current_page_name () in
      Fest.deep_equal landed page_name Fest.expect;
      Js.Promise.resolve ())
