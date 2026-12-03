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
