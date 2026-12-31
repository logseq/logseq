(copy_files ../../web/sdk_json.ml*)
(copy_files ../../plugin_api/logseq.ml)
(alias (name melange) (deps (alias ../melange)))

(copy_files ../../plugin_api/LSPlugin.workspace.ts)
(rule
 (targets core_bundle.ml web_bundle.ml)
 (deps
  ../build.mjs entry.mjs LSPlugin.workspace.ts
  (alias melange))
 (action (run sh -c "node \"$DUNE_SOURCEROOT/core_plugins/build.mjs\"")))
