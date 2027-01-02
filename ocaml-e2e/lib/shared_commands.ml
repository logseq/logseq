(** Slash command workflows shared by the web and native drivers. *)

open Fest.Promise

let label = Const.text "Field notes"

let underline_saves_formatted_text (d : E2e_driver.t) =
  let* () = d.new_page () in
  let* () = d.run_slash_command "Underline" in
  let* () = d.input_text label in
  let* () = d.exit_edit () in
  Shared_editor.assert_contents_eventually d [ "<ins>" ^ label ^ "</ins>" ]

let link_form_saves_label_and_url (d : E2e_driver.t) =
  let* () = d.new_page () in
  let* () = d.run_slash_command "Link" in
  let* () = d.submit_link ~url:"https://example.org/field-notes" ~label in
  let* () = d.exit_edit () in
  Shared_editor.assert_contents_eventually d
    [ "[" ^ label ^ "](https://example.org/field-notes)" ]
