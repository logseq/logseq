(** Asset behavior shared by the web and native lanes. *)

open Fest.Promise

(* A 32 × 24 PNG used as clipboard setup on both platforms. *)
let fixture_png =
  "iVBORw0KGgoAAAANSUhEUgAAACAAAAAYCAIAAAAUMWhjAAAAJElEQVR4nGMQaWqnKWIYtWDUglELRi0YtWDUglELRi0YGhYAACfZVy7h5P/zAAAAAElFTkSuQmCC"

let pasted_image_asset_survives_restart (d : E2e_driver.t) =
  let* () = d.new_page () in
  let* page = d.current_page_name () in
  let* () = d.clipboard_write_png ~base64:fixture_png in
  let* () = d.paste () in
  let* asset = d.wait_for_image_asset () in
  let* () = d.restart_app () in
  let* () = d.search_open page in
  let* restored = d.wait_for_image_asset () in
  Fest.deep_equal restored asset Fest.expect;
  Js.Promise.resolve ()
