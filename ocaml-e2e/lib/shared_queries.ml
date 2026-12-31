(** Query workflows shared by the web and native drivers. *)

open Fest.Promise

let keyword = Const.name "orchard"
let matching_block = "Map the " ^ keyword

let create_query (d : E2e_driver.t) blocks =
  let* () = d.new_page () in
  let* () = d.new_blocks (blocks @ [ "" ]) in
  let* () = d.run_slash_command "Query" in
  d.add_query_text_filter keyword

let query_updates_after_block_edit (d : E2e_driver.t) =
  let candidate = Const.text "Sketch the layout" in
  let* () = create_query d [ matching_block; candidate ] in
  let* () = d.wait_for_query_results ~view:Table [matching_block] in
  let* () = d.open_block ~block_text:candidate in
  let* () = d.press_key "End" in
  let* () = d.input_text (" of the " ^ keyword) in
  let* () = d.exit_edit () in
  d.wait_for_query_results ~view:Table [matching_block; candidate ^ " of the " ^ keyword]

let query_view_switch_keeps_match (d : E2e_driver.t) =
  let* () = create_query d [ matching_block ] in
  let* () = d.wait_for_query_results ~view:Table [matching_block] in
  let* () = d.set_query_view List in
  let* () = d.wait_for_query_results ~view:List [matching_block] in
  let* () = d.set_query_view Gallery in
  let* () = d.wait_for_query_results ~view:Gallery [matching_block] in
  let* () = d.set_query_view Table in
  d.wait_for_query_results ~view:Table [matching_block]
