(** Navigation scenarios shared by the web and native drivers. *)

open Fest.Promise

let page_reference_opens_target (d : E2e_driver.t) =
  let target_content = "Content on the reference target" in
  let* () = d.new_page () in
  let* target = d.current_page_name () in
  let* () = d.new_blocks [ target_content ] in
  let* () = d.exit_edit () in
  let* () = d.new_page () in
  let* source = d.current_page_name () in
  Fest.deep_equal (source <> target) true Fest.expect;
  let* () = d.new_blocks [ "See [[" ^ target ^ "]] here" ] in
  let* () = d.exit_edit () in
  let* () = d.open_page_reference target in
  let* landed = d.current_page_name () in
  Fest.deep_equal landed target Fest.expect;
  Shared_editor.assert_tree_eventually d [ E2e_driver.leaf target_content ]

let page_reference_appears_in_linked_references (d : E2e_driver.t) =
  let* () = d.new_page () in
  let* target = d.current_page_name () in
  let* () = d.exit_edit () in
  let* () = d.new_page () in
  let block_text = "Notes from the referring page" in
  let* () = d.new_blocks [ block_text ^ " [[" ^ target ^ "]]" ] in
  let* () = d.exit_edit () in
  let* () = d.search_open target in
  d.wait_for_linked_reference ~block_text

let wait_for_page (d : E2e_driver.t) expected =
  let rec poll remaining =
    let* actual = d.current_page_name () in
    if actual = expected || remaining = 0 then (
      Fest.deep_equal actual expected Fest.expect;
      Js.Promise.resolve ())
    else
      let* () = d.wait_ms 100. in
      poll (remaining - 1)
  in
  poll 50

let history_restores_reference_pages (d : E2e_driver.t) =
  let* () = d.new_page () in
  let* target = d.current_page_name () in
  let* () = d.new_blocks [ "History destination" ] in
  let* () = d.exit_edit () in
  let* () = d.new_page () in
  let* source = d.current_page_name () in
  let reference = "Return to [[" ^ target ^ "]]" in
  let* () = d.new_blocks [ reference ] in
  let* () = d.exit_edit () in
  let* () = d.open_page_reference target in
  let* () = d.history_back () in
  let* () = wait_for_page d source in
  let* () = Shared_editor.assert_tree_eventually d [ E2e_driver.leaf reference ] in
  let* () = d.history_forward () in
  let* () = wait_for_page d target in
  Shared_editor.assert_tree_eventually d [ E2e_driver.leaf "History destination" ]

let saved_page_survives_restart (d : E2e_driver.t) =
  let* () = d.new_page () in
  let* page = d.current_page_name () in
  let contents = [ "Saved before restart"; "A second saved block" ] in
  let* () = d.new_blocks contents in
  let* () = d.exit_edit () in
  let expected = List.map E2e_driver.leaf contents in
  let* () = Shared_editor.assert_tree_eventually d expected in
  let* () = d.restart_app () in
  let* () = d.search_open page in
  Shared_editor.assert_tree_eventually d expected

let block_reference_updates_after_source_edit (d : E2e_driver.t) =
  let source = "Wayfinding" in
  let suffix = " revised" in
  let* () = d.new_page () in
  let* () = d.new_blocks [ source; "" ] in
  let* () = d.insert_block_reference ~block_text:source in
  let* () = d.exit_edit () in
  let* () = d.wait_for_block_reference ~block_text:source in
  let* () = d.open_block ~block_text:source in
  let* () = d.press_key "End" in
  let* () = d.input_text suffix in
  let* () = d.exit_edit () in
  d.wait_for_block_reference ~block_text:(source ^ suffix)

let right_sidebar_page_updates_after_edit (d : E2e_driver.t) =
  let content = "Trail conditions" in
  let suffix = " updated" in
  let* () = d.new_page () in
  let* target = d.current_page_name () in
  let* () = d.new_blocks [ content ] in
  let* () = d.exit_edit () in
  let* () = d.new_page () in
  let* main = d.current_page_name () in
  let* () = d.exit_edit () in
  let* () = d.search_open_in_right_sidebar target in
  let* () = d.wait_for_right_sidebar_block ~block_text:content in
  let* current = d.current_page_name () in
  Fest.deep_equal current main Fest.expect;
  let* () = d.search_open target in
  let* () = d.open_block ~block_text:content in
  let* () = d.press_key "End" in
  let* () = d.input_text suffix in
  let* () = d.exit_edit () in
  d.wait_for_right_sidebar_block ~block_text:(content ^ suffix)
