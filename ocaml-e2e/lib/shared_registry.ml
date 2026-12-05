(** Single registration source for platform-neutral shared scenarios.

    Platform lanes filter this list through their supported capabilities and
    then bind each scenario to their own fixture lifecycle.  Do not copy the
    scenario list into individual lane files. *)

type capability = Os_clipboard

type scenario =
  { name : string
  ; capabilities : capability list
  ; run : E2e_driver.t -> unit Js.Promise.t
  }

let scenario ?(capabilities = []) name run = { name; capabilities; run }

let all =
  [ scenario "shared-page-reference-opens-target" Shared_navigation.page_reference_opens_target
  ; scenario "shared-history-restores-reference-pages" Shared_navigation.history_restores_reference_pages
  ; scenario "shared-saved-page-survives-restart" Shared_navigation.saved_page_survives_restart
  ; scenario "shared-exports-current-page-edn" Shared_exchange.exports_current_page_edn
  ; scenario "shared-imports-page-edn" Shared_exchange.imports_page_edn
  ; scenario ~capabilities:[ Os_clipboard ] "shared-pasted-image-asset-survives-restart"
      Shared_assets.pasted_image_asset_survives_restart
  ; scenario "shared-page-reference-appears-in-linked-references"
      Shared_navigation.page_reference_appears_in_linked_references
  ; scenario "shared-insert-edit-and-readback" Shared_editor.insert_edit_and_readback
  ; scenario "shared-enter-creates-sibling-blocks" Shared_editor.enter_creates_sibling_blocks
  ; scenario "shared-backspace-merges-at-block-start" Shared_editor.backspace_merges_at_block_start
  ; scenario ~capabilities:[ Os_clipboard ] "shared-plain-text-paste-edits-current-block"
      Shared_editor.plain_text_paste_edits_current_block
  ; scenario "shared-delete-joins-next-block-at-end" Shared_editor.delete_joins_next_block_at_end
  ; scenario "shared-indent-outdent-nested-structure" Shared_editor.indent_outdent_nested_structure
  ; scenario ~capabilities:[ Os_clipboard ] "shared-copy-paste-preserves-structure"
      Shared_editor.copy_paste_preserves_structure
  ; scenario "shared-undo-redo-restores-structure" Shared_editor.undo_redo_restores_structure
  ; scenario "shared-search-opens-created-page" Shared_editor.search_opens_created_page
  ; scenario "shared-right-sidebar-toggles-open-state" Shared_editor.right_sidebar_toggles_open_state
  ; scenario "shared-block-description-survives-navigation"
      Shared_properties.block_description_survives_navigation
  ; scenario "shared-tagged-block-appears-in-tag-objects"
      Shared_properties.tagged_block_appears_in_tag_objects
  ; scenario "shared-query-updates-after-block-edit" Shared_queries.query_updates_after_block_edit
  ; scenario "shared-query-view-switch-keeps-match" Shared_queries.query_view_switch_keeps_match
  ; scenario "shared-underline-saves-formatted-text" Shared_commands.underline_saves_formatted_text
  ; scenario "shared-link-form-saves-label-and-url" Shared_commands.link_form_saves_label_and_url
  ; scenario "shared-block-reference-updates-after-source-edit"
      Shared_navigation.block_reference_updates_after_source_edit
  ; scenario "shared-right-sidebar-page-updates-after-edit"
      Shared_navigation.right_sidebar_page_updates_after_edit
  ]

let supported supported_capabilities =
  List.filter
    (fun entry ->
      List.for_all (fun capability -> List.mem capability supported_capabilities) entry.capabilities)
    all
