(** First shared-scenario lane: the canonical editor/outliner/clipboard
    slice running on the web Playwright driver.  The same scenario module is
    intended to run unchanged against the native semantic driver once its
    control endpoint lands. *)


let shared_test name scenario =
  Fest.Promise.test name (fun () ->
      Fixtures.with_page_open (fun env ->
          scenario (E2e_driver_web.of_env env)))

let () = shared_test "shared-page-reference-opens-target" Shared_navigation.page_reference_opens_target
let () = shared_test "shared-history-restores-reference-pages" Shared_navigation.history_restores_reference_pages
let () = shared_test "shared-saved-page-survives-restart" Shared_navigation.saved_page_survives_restart
let () = shared_test "shared-exports-current-page-edn" Shared_exchange.exports_current_page_edn
let () = shared_test "shared-imports-page-edn" Shared_exchange.imports_page_edn
let () = shared_test "shared-pasted-image-asset-survives-restart"
  Shared_assets.pasted_image_asset_survives_restart
let () = shared_test "shared-page-reference-appears-in-linked-references"
  Shared_navigation.page_reference_appears_in_linked_references
let () = shared_test "shared-insert-edit-and-readback" Shared_editor.insert_edit_and_readback
let () = shared_test "shared-enter-creates-sibling-blocks" Shared_editor.enter_creates_sibling_blocks
let () = shared_test "shared-backspace-merges-at-block-start" Shared_editor.backspace_merges_at_block_start
let () = shared_test "shared-plain-text-paste-edits-current-block" Shared_editor.plain_text_paste_edits_current_block
let () = shared_test "shared-delete-joins-next-block-at-end" Shared_editor.delete_joins_next_block_at_end
let () = shared_test "shared-indent-outdent-nested-structure" Shared_editor.indent_outdent_nested_structure
let () = shared_test "shared-copy-paste-preserves-structure" Shared_editor.copy_paste_preserves_structure
let () = shared_test "shared-undo-redo-restores-structure" Shared_editor.undo_redo_restores_structure
let () = shared_test "shared-search-opens-created-page" Shared_editor.search_opens_created_page

let () = shared_test "shared-right-sidebar-toggles-open-state" Shared_editor.right_sidebar_toggles_open_state

let () = shared_test "shared-block-description-survives-navigation"
  Shared_properties.block_description_survives_navigation

let () = shared_test "shared-tagged-block-appears-in-tag-objects"
  Shared_properties.tagged_block_appears_in_tag_objects

let () = shared_test "shared-query-updates-after-block-edit"
  Shared_queries.query_updates_after_block_edit

let () = shared_test "shared-query-view-switch-keeps-match"
  Shared_queries.query_view_switch_keeps_match

let () = shared_test "shared-underline-saves-formatted-text"
  Shared_commands.underline_saves_formatted_text

let () = shared_test "shared-link-form-saves-label-and-url"
  Shared_commands.link_form_saves_label_and_url

let () = shared_test "shared-block-reference-updates-after-source-edit"
  Shared_navigation.block_reference_updates_after_source_edit

let () = shared_test "shared-right-sidebar-page-updates-after-edit"
  Shared_navigation.right_sidebar_page_updates_after_edit
