(** The enabled shared editor scenarios run here against the Linux SDL host. *)

let shared_test name scenario =
  Fest.Promise.test name (fun () ->
    Native_fixture.with_host (fun fixture ->
      scenario (E2e_driver_native.of_fixture fixture)))

let () = shared_test "shared-insert-edit-and-readback" Shared_editor.insert_edit_and_readback
let () = shared_test "shared-enter-creates-sibling-blocks" Shared_editor.enter_creates_sibling_blocks
let () = shared_test "shared-backspace-merges-at-block-start" Shared_editor.backspace_merges_at_block_start
let () = shared_test "shared-plain-text-paste-edits-current-block" Shared_editor.plain_text_paste_edits_current_block
