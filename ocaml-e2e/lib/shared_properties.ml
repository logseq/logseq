(** Block metadata workflows shared by the web and native drivers. *)

open Fest.Promise

let block_description_survives_navigation (d : E2e_driver.t) =
  let* () = d.new_page () in
  let* page = d.current_page_name () in
  let* () = d.new_blocks [ Const.text "Research notes" ] in
  let value = Const.text "Ideas for the next field study" in
  let* () = d.set_text_property ~name:"Description" ~value in
  let* () = d.new_page () in
  let* () = d.exit_edit () in
  let* () = d.search_open page in
  d.wait_for_text_property ~value

let tagged_block_appears_in_tag_objects (d : E2e_driver.t) =
  let tag = Const.name "Field studies" in
  let block_text = Const.text "Catalog the field notes" in
  let* () = d.new_page () in
  let* () = d.new_blocks [ block_text ^ " #[[" ^ tag ^ "]]" ] in
  let* () = d.press_key "Escape" in
  let* () = d.search_open tag in
  d.wait_for_tagged_object ~block_text
