(copy_files ../../web/sdk_json.ml*)
(copy_files ../../plugin_api/logseq.ml)

(melange.emit
 (target js)
 (modules (:standard \ core_bundle web_bundle))
 (module_systems esm)
 (libraries logseq_ui_contracts_web melange.js)
 (preprocess (pps melange.ppx)))

(copy_files ../../plugin_api/LSPlugin.workspace.ts)
(rule
 (targets core_bundle.ml web_bundle.ml)
 (deps
  ../build.mjs entry.mjs LSPlugin.workspace.ts
  (alias melange))
 (action (run sh -c "node \"$DUNE_SOURCEROOT/core_plugins/build.mjs\"")))
