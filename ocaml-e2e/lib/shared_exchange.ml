(** Page EDN interchange through the product's clipboard and import prompt. *)

open Fest.Promise

let exports_current_page_edn (d : E2e_driver.t) =
  let contents = [ "The exported parent"; "The exported child" ] in
  let* () = d.new_page () in
  let* title = d.current_page_name () in
  let* () = d.new_blocks contents in
  let* () = d.press_key "Tab" in
  let* () = d.exit_edit () in
  let* edn = d.export_current_page_edn () in
  let expected =
    [ ":logseq.db.sqlite.export/export-type :page"; ":pages-and-blocks"; ":build/children" ]
    @ List.map (fun text -> ":block/title " ^ Js.Json.stringify (Js.Json.string text))
        (title :: contents)
  in
  let found = List.filter (fun search -> Js.String.includes ~search edn) expected in
  Fest.deep_equal found expected Fest.expect;
  Js.Promise.resolve ()

let imports_page_edn (d : E2e_driver.t) =
  let title = "Shared EDN fixture page" in
  let data = {|{:logseq.db.sqlite.export/export-type :page
                 :pages-and-blocks [{:page {:block/title "Shared EDN fixture page"}
                                     :blocks [{:block/title "Imported parent"
                                               :build/children [{:block/title "Imported child"}]}]}]}|} in
  let* () = d.new_page () in
  let* () = d.exit_edit () in
  let* () = d.import_edn data in
  let* () = d.new_page () in
  let* () = d.new_blocks [ "Read [[" ^ title ^ "]]" ] in
  let* () = d.exit_edit () in
  let* () = d.open_page_reference title in
  Shared_editor.assert_tree_eventually d
    [ E2e_driver.node "Imported parent" [ E2e_driver.leaf "Imported child" ] ]
