(* Selectors shared by click-to-edit dispatchers. Keeping them dependency-free
   avoids coupling property cells to the editor key handler graph. *)

let block_edit_exclusions_except_links =
  "button, input, audio, video, details, summary, \
   sup.fn, [contenteditable=true], .cloze, \
   .cloze-revealed, .query-table, .image-resize, \
   .view-action-type, .ui-fenced-code-editor, \
   .block-editor, .prefix-link, .asset-container, .is-pdf, \
   .video-embed-shell, .video-embed-frame, \
   .video-embed-resize-handle, .ls-comment-row, \
   [data-pressable]"

let block_edit_exclusions = "a, " ^ block_edit_exclusions_except_links
