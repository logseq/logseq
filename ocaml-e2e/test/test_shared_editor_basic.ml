(** First shared-scenario lane: the canonical editor/outliner/clipboard
    slice running on the web Playwright driver.  The same scenario module is
    intended to run unchanged against the native semantic driver once its
    control endpoint lands. *)


let shared_test name scenario =
  Fest.Promise.test name (fun () ->
      Fixtures.with_page_open (fun env ->
          scenario (E2e_driver_web.of_env env)))

let () = shared_test "shared-insert-edit-and-readback" Shared_editor.insert_edit_and_readback
let () = shared_test "shared-enter-creates-sibling-blocks" Shared_editor.enter_creates_sibling_blocks
let () = shared_test "shared-backspace-merges-at-block-start" Shared_editor.backspace_merges_at_block_start
let () = shared_test "shared-plain-text-paste-edits-current-block" Shared_editor.plain_text_paste_edits_current_block
